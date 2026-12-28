import Darwin
import Foundation
import ToolDockCore

public enum IPCServerError: Error, Sendable, Equatable, LocalizedError {
    case socketAlreadyActive(path: String)
    case socketCreationFailed(errno: Int32, message: String)
    case bindFailed(path: String, errno: Int32, message: String)
    case chmodFailed(path: String, errno: Int32, message: String)
    case listenFailed(errno: Int32, message: String)

    public var errorDescription: String? {
        switch self {
        case .socketAlreadyActive(let path):
            return "Another tooldockd instance is already listening at '\(path)'"
        case .socketCreationFailed(let code, let message):
            return "Failed to create Unix socket (errno \(code)): \(message)"
        case .bindFailed(let path, let code, let message):
            return "Failed to bind Unix socket '\(path)' (errno \(code)): \(message)"
        case .chmodFailed(let path, let code, let message):
            return "Failed to chmod 0600 on Unix socket '\(path)' (errno \(code)): \(message)"
        case .listenFailed(let code, let message):
            return "Failed to listen on Unix socket (errno \(code)): \(message)"
        }
    }
}

public final class IPCServer: @unchecked Sendable {
    private final class ClientSession: @unchecked Sendable {
        let id: UUID
        private let fdLock = NSLock()
        private let writeLock = NSLock()
        private var fd: Int32
        private var closed = false
        private let maxFrameBytes: Int

        init(id: UUID, fd: Int32, maxFrameBytes: Int) {
            self.id = id
            self.fd = fd
            self.maxFrameBytes = maxFrameBytes
        }

        var currentFD: Int32 {
            fdLock.lock(); defer { fdLock.unlock() }
            return closed ? -1 : fd
        }

        func send(_ envelope: IPCEnvelope) {
            guard let data = try? IPCFraming.encodeLine(envelope, maxBytes: maxFrameBytes) else {
                return
            }
            writeLock.lock()
            defer { writeLock.unlock() }
            let socketFD = currentFD
            guard socketFD >= 0 else { return }
            try? UnixSocketSupport.writeAll(fd: socketFD, data: data)
        }

        func sendErrorIgnoringFrameLimit(id: String?, code: IPCErrorCode, message: String) {
            let envelope = IPCEnvelope.errorResponse(id: id, code: code, message: message)
            guard let data = try? IPCFraming.encodeLine(envelope, maxBytes: IPCConstants.maxFrameBytes) else {
                return
            }
            writeLock.lock()
            defer { writeLock.unlock() }
            let socketFD = currentFD
            guard socketFD >= 0 else { return }
            try? UnixSocketSupport.writeAll(fd: socketFD, data: data)
        }

        func close() {
            fdLock.lock()
            guard !closed else {
                fdLock.unlock()
                return
            }
            closed = true
            let socketFD = fd
            fd = -1
            fdLock.unlock()

            if socketFD >= 0 {
                _ = Darwin.shutdown(socketFD, SHUT_RDWR)
                _ = Darwin.close(socketFD)
            }
        }
    }

    public let socketPath: String
    public let maxFrameBytes: Int
    private let supervisor: Supervisor

    private let stateLock = NSLock()
    private var listenFD: Int32 = -1
    private var isStopped = false
    private var didBindSocket = false
    private var clients: [UUID: ClientSession] = [:]
    private let acceptQueue = DispatchQueue(label: "com.tooldock.ipc.server.accept")

    public init(
        socketPath: String,
        supervisor: Supervisor,
        maxFrameBytes: Int = IPCConstants.maxFrameBytes
    ) {
        self.socketPath = socketPath
        self.supervisor = supervisor
        self.maxFrameBytes = maxFrameBytes
    }

    deinit {
        stop()
    }

    /// Validates socket path (`< 104` bytes), probes/unlinks stale socket, binds with `0600`, and starts accepting.
    public func start() throws {
        // Fail fast with path + ENAMETOOLONG when >= 104 bytes.
        var addr = try UnixSocketSupport.makeSockAddrUn(path: socketPath)

        let parentURL = URL(fileURLWithPath: socketPath).deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: parentURL.path) {
            try FileManager.default.createDirectory(at: parentURL, withIntermediateDirectories: true)
        }

        // Probe any existing socket; unlink only if stale/unresponsive.
        if FileManager.default.fileExists(atPath: socketPath) {
            if IPCSocketClient.probe(socketPath: socketPath, timeout: 0.5) {
                throw IPCServerError.socketAlreadyActive(path: socketPath)
            }
            _ = Darwin.unlink(socketPath)
        }

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            let err = errno
            throw IPCServerError.socketCreationFailed(errno: err, message: String(cString: strerror(err)))
        }
        UnixSocketSupport.disableSigPipe(on: fd)

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if bindResult != 0 {
            let err = errno
            _ = Darwin.close(fd)
            throw IPCServerError.bindFailed(path: socketPath, errno: err, message: String(cString: strerror(err)))
        }

        if Darwin.chmod(socketPath, 0o600) != 0 {
            let err = errno
            _ = Darwin.close(fd)
            _ = Darwin.unlink(socketPath)
            throw IPCServerError.chmodFailed(path: socketPath, errno: err, message: String(cString: strerror(err)))
        }

        guard Darwin.listen(fd, 32) == 0 else {
            let err = errno
            _ = Darwin.close(fd)
            _ = Darwin.unlink(socketPath)
            throw IPCServerError.listenFailed(errno: err, message: String(cString: strerror(err)))
        }

        stateLock.lock()
        self.listenFD = fd
        self.didBindSocket = true
        self.isStopped = false
        stateLock.unlock()

        acceptQueue.async { [weak self] in
            self?.runAcceptLoop(listenFD: fd)
        }
    }

    public func stop() {
        stateLock.lock()
        guard !isStopped else {
            stateLock.unlock()
            return
        }
        isStopped = true
        let fd = listenFD
        listenFD = -1
        let shouldUnlink = didBindSocket
        didBindSocket = false
        let activeClients = Array(clients.values)
        clients.removeAll()
        stateLock.unlock()

        if fd >= 0 {
            _ = Darwin.shutdown(fd, SHUT_RDWR)
            _ = Darwin.close(fd)
        }
        for client in activeClients {
            client.close()
        }
        if shouldUnlink {
            _ = Darwin.unlink(socketPath)
        }
    }

    public func broadcast(_ envelope: IPCEnvelope) {
        stateLock.lock()
        let activeClients = Array(clients.values)
        stateLock.unlock()
        for client in activeClients {
            client.send(envelope)
        }
    }

    public func sendEvent(_ envelope: IPCEnvelope, to clientID: UUID) {
        stateLock.lock()
        let client = clients[clientID]
        stateLock.unlock()
        client?.send(envelope)
    }

    // MARK: - Accept & Client Read Loops

    private func runAcceptLoop(listenFD: Int32) {
        while true {
            var clientAddr = sockaddr_un()
            var clientLen = socklen_t(MemoryLayout<sockaddr_un>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.accept(listenFD, sockPtr, &clientLen)
                }
            }

            if clientFD < 0 {
                let err = errno
                if err == EINTR { continue }
                // Socket closed or unrecoverable error during shutdown.
                break
            }

            UnixSocketSupport.disableSigPipe(on: clientFD)
            let session = ClientSession(id: UUID(), fd: clientFD, maxFrameBytes: maxFrameBytes)

            stateLock.lock()
            if isStopped {
                stateLock.unlock()
                session.close()
                break
            }
            clients[session.id] = session
            stateLock.unlock()

            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.handleClient(session)
            }
        }
    }

    private func handleClient(_ session: ClientSession) {
        defer {
            session.close()
            stateLock.lock()
            clients.removeValue(forKey: session.id)
            stateLock.unlock()

            let clientID = session.id
            let sup = supervisor
            Task {
                await sup.clientDisconnected(clientID: clientID)
            }
        }

        var buffer = Data()
        var readBuf = [UInt8](repeating: 0, count: 16_384)
        let maxBytes = maxFrameBytes

        while true {
            let fd = session.currentFD
            guard fd >= 0 else { return }

            let bytesRead = readBuf.withUnsafeMutableBytes { rawBuf -> Int in
                guard let base = rawBuf.baseAddress else { return 0 }
                return Darwin.read(fd, base, rawBuf.count)
            }

            if bytesRead > 0 {
                buffer.append(contentsOf: readBuf[0..<bytesRead])

                while let newlineIndex = buffer.firstIndex(of: 0x0A) {
                    var lineData = buffer.subdata(in: buffer.startIndex..<newlineIndex)
                    buffer.removeSubrange(buffer.startIndex...newlineIndex)
                    if lineData.last == 0x0D { lineData.removeLast() }
                    if lineData.isEmpty { continue }

                    if lineData.count > maxBytes {
                        session.sendErrorIgnoringFrameLimit(
                            id: nil,
                            code: .frameTooLarge,
                            message: "Frame size \(lineData.count) bytes exceeds limit of \(maxBytes) bytes"
                        )
                        return
                    }

                    let envelope: IPCEnvelope
                    do {
                        envelope = try IPCFraming.decodeEnvelope(from: lineData, maxBytes: maxBytes)
                    } catch {
                        session.send(IPCEnvelope.errorResponse(
                            id: nil,
                            code: .invalidRequest,
                            message: error.localizedDescription
                        ))
                        continue
                    }

                    guard envelope.type == .request, let reqID = envelope.id, let reqName = envelope.requestName else {
                        session.send(IPCEnvelope.errorResponse(
                            id: envelope.id,
                            code: .invalidRequest,
                            message: "Invalid or unknown IPC request"
                        ))
                        continue
                    }

                    let clientID = session.id
                    let sup = supervisor
                    Task {
                        let response = await Self.routeRequest(
                            supervisor: sup,
                            clientID: clientID,
                            id: reqID,
                            name: reqName,
                            envelope: envelope
                        )
                        session.send(response)
                    }
                }

                if buffer.count > maxBytes {
                    session.sendErrorIgnoringFrameLimit(
                        id: nil,
                        code: .frameTooLarge,
                        message: "Frame size exceeds limit of \(maxBytes) bytes"
                    )
                    return
                }
            } else if bytesRead == 0 {
                return
            } else {
                let err = errno
                if err == EINTR { continue }
                return
            }
        }
    }

    // MARK: - 21 RPC Router

    private static func routeRequest(
        supervisor: Supervisor,
        clientID: UUID,
        id: String,
        name: IPCRequestName,
        envelope: IPCEnvelope
    ) async -> IPCEnvelope {
        do {
            switch name {
            case .listServices:
                let result = await supervisor.listServices()
                return try IPCEnvelope.successResponse(id: id, result: result)

            case .addService:
                let req = try envelope.decodePayload(AddServiceRequest.self)
                let result = try await supervisor.addService(req)
                return try IPCEnvelope.successResponse(id: id, result: result)

            case .updateService:
                let req = try envelope.decodePayload(UpdateServiceRequest.self)
                let result = try await supervisor.updateService(req)
                return try IPCEnvelope.successResponse(id: id, result: result)

            case .removeService:
                let req = try envelope.decodePayload(ServiceIDRequest.self)
                let result = try await supervisor.removeService(serviceId: req.serviceId)
                return try IPCEnvelope.successResponse(id: id, result: result)

            case .startService:
                let req = try envelope.decodePayload(ServiceIDRequest.self)
                let result = try await supervisor.startService(serviceId: req.serviceId)
                return try IPCEnvelope.successResponse(id: id, result: result)

            case .stopService:
                let req = try envelope.decodePayload(ServiceIDRequest.self)
                let result = try await supervisor.stopService(serviceId: req.serviceId)
                return try IPCEnvelope.successResponse(id: id, result: result)

            case .restartService:
                let req = try envelope.decodePayload(ServiceIDRequest.self)
                let result = try await supervisor.restartService(serviceId: req.serviceId)
                return try IPCEnvelope.successResponse(id: id, result: result)

            case .subscribeLogs:
                let req = try envelope.decodePayload(ServiceIDRequest.self)
                let result = try await supervisor.subscribeLogs(clientID: clientID, serviceId: req.serviceId)
                return try IPCEnvelope.successResponse(id: id, result: result)

            case .unsubscribeLogs:
                let req = try envelope.decodePayload(ServiceIDRequest.self)
                let result = try await supervisor.unsubscribeLogs(clientID: clientID, serviceId: req.serviceId)
                return try IPCEnvelope.successResponse(id: id, result: result)

            case .discoverPodmanContainers:
                let result = try await supervisor.discoverPodmanContainers()
                return try IPCEnvelope.successResponse(id: id, result: result)

            case .inspectContainer:
                let req = try envelope.decodePayload(ServiceIDRequest.self)
                let result = try await supervisor.inspectContainer(serviceId: req.serviceId)
                return try IPCEnvelope.successResponse(id: id, result: result)

            case .startPodmanMachine:
                let result = await supervisor.startPodmanMachine()
                return try IPCEnvelope.successResponse(id: id, result: result)

            case .stopPodmanMachine:
                let result = await supervisor.stopPodmanMachine()
                return try IPCEnvelope.successResponse(id: id, result: result)

            case .ollamaLoadedModels:
                let req = try envelope.decodePayload(ServiceIDRequest.self)
                let result = try await supervisor.ollamaLoadedModels(serviceId: req.serviceId)
                return try IPCEnvelope.successResponse(id: id, result: result)

            case .ollamaUnloadModel:
                let req = try envelope.decodePayload(OllamaUnloadModelRequest.self)
                let result = try await supervisor.ollamaUnloadModel(
                    serviceId: req.serviceId,
                    model: req.model
                )
                return try IPCEnvelope.successResponse(id: id, result: result)

            case .ollamaInstalledModels:
                let req = try envelope.decodePayload(ServiceIDRequest.self)
                let result = try await supervisor.ollamaInstalledModels(serviceId: req.serviceId)
                return try IPCEnvelope.successResponse(id: id, result: result)

            case .ollamaPullModel:
                let req = try envelope.decodePayload(OllamaModelActionRequest.self)
                let result = try await supervisor.ollamaPullModel(
                    serviceId: req.serviceId,
                    model: req.model
                )
                return try IPCEnvelope.successResponse(id: id, result: result)

            case .ollamaLoadModel:
                let req = try envelope.decodePayload(OllamaModelActionRequest.self)
                let result = try await supervisor.ollamaLoadModel(
                    serviceId: req.serviceId,
                    model: req.model
                )
                return try IPCEnvelope.successResponse(id: id, result: result)

            case .ollamaDeleteModel:
                let req = try envelope.decodePayload(OllamaModelActionRequest.self)
                let result = try await supervisor.ollamaDeleteModel(
                    serviceId: req.serviceId,
                    model: req.model
                )
                return try IPCEnvelope.successResponse(id: id, result: result)

            case .getSettings:
                let result = await supervisor.getSettings()
                return try IPCEnvelope.successResponse(id: id, result: result)

            case .updateSettings:
                let req = try envelope.decodePayload(UpdateSettingsRequest.self)
                let result = try await supervisor.updateSettings(req)
                return try IPCEnvelope.successResponse(id: id, result: result)
            }
        } catch let ipcError as IPCErrorPayload {
            return IPCEnvelope.errorResponse(id: id, code: ipcError.code, message: ipcError.message)
        } catch let validationError as ValidationError {
            return IPCEnvelope.errorResponse(id: id, code: .validation, message: validationError.localizedDescription)
        } catch let encodingError as IPCEncodingError {
            return IPCEnvelope.errorResponse(id: id, code: .invalidRequest, message: encodingError.localizedDescription)
        } catch let decodingError as DecodingError {
            return IPCEnvelope.errorResponse(id: id, code: .invalidRequest, message: decodingError.localizedDescription)
        } catch {
            return IPCEnvelope.errorResponse(id: id, code: .internal, message: error.localizedDescription)
        }
    }
}
