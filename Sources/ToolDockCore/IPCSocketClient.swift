import Darwin
import Foundation

// MARK: - Errors

public enum IPCSocketError: Error, Sendable, Equatable, LocalizedError {
    case pathTooLong(path: String, byteCount: Int, maxBytes: Int)
    case socketCreationFailed(errno: Int32, message: String)
    case connectFailed(path: String, errno: Int32, message: String)
    case writeFailed(errno: Int32, message: String)
    case readFailed(errno: Int32, message: String)
    case closed
    case timedOut
    case frameTooLarge(actualBytes: Int, maxBytes: Int)
    case unexpectedResponse(String)
    case remoteError(IPCErrorPayload)

    public var errorDescription: String? {
        switch self {
        case .pathTooLong(let path, let byteCount, let maxBytes):
            return "ENAMETOOLONG: socket path '\(path)' is \(byteCount) bytes (must be < \(maxBytes) bytes)"
        case .socketCreationFailed(let code, let message):
            return "Failed to create Unix domain socket (errno \(code)): \(message)"
        case .connectFailed(let path, let code, let message):
            return "Failed to connect to '\(path)' (errno \(code)): \(message)"
        case .writeFailed(let code, let message):
            return "Socket write failed (errno \(code)): \(message)"
        case .readFailed(let code, let message):
            return "Socket read failed (errno \(code)): \(message)"
        case .closed:
            return "Socket connection closed"
        case .timedOut:
            return "Socket operation timed out"
        case .frameTooLarge(let actual, let max):
            return "\(IPCErrorCode.frameTooLarge.rawValue): frame size \(actual) bytes exceeds limit of \(max) bytes"
        case .unexpectedResponse(let detail):
            return "Unexpected IPC response: \(detail)"
        case .remoteError(let payload):
            return payload.errorDescription
        }
    }
}

// MARK: - Low-Level Unix Domain Socket Helpers

public enum UnixSocketSupport {
    /// Builds a `sockaddr_un` after validating the path length fits under macOS's 104-byte limit (including NUL).
    public static func makeSockAddrUn(path: String) throws -> sockaddr_un {
        let utf8 = Array(path.utf8)
        guard utf8.count < IPCConstants.maxUnixSocketPathBytes else {
            throw IPCSocketError.pathTooLong(
                path: path,
                byteCount: utf8.count,
                maxBytes: IPCConstants.maxUnixSocketPathBytes
            )
        }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { buffer in
            buffer.initializeMemory(as: UInt8.self, repeating: 0)
            for (index, byte) in utf8.enumerated() {
                buffer[index] = byte
            }
        }
        return addr
    }

    public static func disableSigPipe(on fd: Int32) {
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    }

    public static func setTimeouts(on fd: Int32, timeout: TimeInterval) {
        let clamped = max(0.05, timeout)
        let seconds = Int(clamped)
        let microseconds = Int32((clamped - Double(seconds)) * 1_000_000)
        var tv = timeval(tv_sec: seconds, tv_usec: microseconds)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    public static func writeAll(fd: Int32, data: Data) throws {
        try data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var offset = 0
            while offset < rawBuffer.count {
                let written = Darwin.write(fd, base.advanced(by: offset), rawBuffer.count - offset)
                if written > 0 {
                    offset += written
                } else if written == -1 {
                    let err = errno
                    if err == EINTR { continue }
                    if err == EAGAIN || err == EWOULDBLOCK {
                        throw IPCSocketError.timedOut
                    }
                    throw IPCSocketError.writeFailed(errno: err, message: String(cString: strerror(err)))
                } else {
                    throw IPCSocketError.closed
                }
            }
        }
    }

    public static func connect(path: String, timeout: TimeInterval = 5.0) throws -> Int32 {
        var addr = try makeSockAddrUn(path: path)
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            let err = errno
            throw IPCSocketError.socketCreationFailed(errno: err, message: String(cString: strerror(err)))
        }
        disableSigPipe(on: fd)
        setTimeouts(on: fd, timeout: timeout)

        let result = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if result != 0 {
            let err = errno
            Darwin.close(fd)
            throw IPCSocketError.connectFailed(
                path: path,
                errno: err,
                message: String(cString: strerror(err))
            )
        }
        return fd
    }
}

// MARK: - Thread-Safe Line Stream Connection

/// Long-lived bidirectional NDJSON connection over a Unix domain socket.
public final class IPCSocketConnection: @unchecked Sendable {
    private let fdLock = NSLock()
    private let writeLock = NSLock()
    private var fd: Int32
    private var isClosed = false
    private let maxFrameBytes: Int

    public init(fd: Int32, maxFrameBytes: Int = IPCConstants.maxFrameBytes) {
        self.fd = fd
        self.maxFrameBytes = maxFrameBytes
    }

    deinit {
        close()
    }

    private func currentFD() -> Int32 {
        fdLock.lock()
        defer { fdLock.unlock() }
        return isClosed ? -1 : fd
    }

    public func send(_ envelope: IPCEnvelope) throws {
        let data: Data
        do {
            data = try IPCFraming.encodeLine(envelope, maxBytes: maxFrameBytes)
        } catch let error as IPCEncodingError {
            if case .frameTooLarge(let actual, let max) = error {
                throw IPCSocketError.frameTooLarge(actualBytes: actual, maxBytes: max)
            }
            throw IPCSocketError.writeFailed(errno: EINVAL, message: error.localizedDescription)
        }

        writeLock.lock()
        defer { writeLock.unlock() }
        let socketFD = currentFD()
        guard socketFD >= 0 else { throw IPCSocketError.closed }
        try UnixSocketSupport.writeAll(fd: socketFD, data: data)
    }

    /// Reads NDJSON envelopes from the socket until EOF, close, or error.
    public func lines() -> AsyncThrowingStream<IPCEnvelope, Error> {
        let maxBytes = self.maxFrameBytes
        return AsyncThrowingStream { continuation in
            continuation.onTermination = { [weak self] _ in
                self?.close()
            }
            let queue = DispatchQueue(label: "com.tooldock.ipc.socket.reader.\(UUID().uuidString)")
            queue.async { [weak self] in
                var buffer = Data()
                var chunk = [UInt8](repeating: 0, count: 16_384)

                while true {
                    // Borrow `self` only briefly to read the FD so an idle blocking `Darwin.read`
                    // never keeps `IPCSocketConnection` alive if all external references are dropped.
                    let socketFD: Int32
                    if let connection = self {
                        socketFD = connection.currentFD()
                    } else {
                        continuation.finish()
                        return
                    }
                    guard socketFD >= 0 else {
                        continuation.finish()
                        return
                    }

                    let bytesRead = chunk.withUnsafeMutableBytes { rawBuf -> Int in
                        guard let base = rawBuf.baseAddress else { return 0 }
                        return Darwin.read(socketFD, base, rawBuf.count)
                    }

                    if bytesRead > 0 {
                        buffer.append(contentsOf: chunk[0..<bytesRead])

                        while let newlineIndex = buffer.firstIndex(of: 0x0A) {
                            let lineRange = buffer.startIndex..<newlineIndex
                            let lineData = buffer.subdata(in: lineRange)
                            buffer.removeSubrange(buffer.startIndex...newlineIndex)

                            var trimmed = lineData
                            if trimmed.last == 0x0D { trimmed.removeLast() }
                            if trimmed.isEmpty { continue }

                            if trimmed.count > maxBytes {
                                self?.close()
                                continuation.finish(throwing: IPCSocketError.frameTooLarge(
                                    actualBytes: trimmed.count,
                                    maxBytes: maxBytes
                                ))
                                return
                            }

                            do {
                                let envelope = try IPCFraming.decodeEnvelope(from: trimmed, maxBytes: maxBytes)
                                continuation.yield(envelope)
                            } catch {
                                continuation.finish(throwing: error)
                                return
                            }
                        }

                        if buffer.count > maxBytes {
                            self?.close()
                            continuation.finish(throwing: IPCSocketError.frameTooLarge(
                                actualBytes: buffer.count,
                                maxBytes: maxBytes
                            ))
                            return
                        }
                    } else if bytesRead == 0 {
                        continuation.finish()
                        return
                    } else {
                        let err = errno
                        if err == EINTR { continue }
                        if (self?.currentFD() ?? -1) < 0 {
                            continuation.finish()
                            return
                        }
                        if err == EAGAIN || err == EWOULDBLOCK {
                            continuation.finish(throwing: IPCSocketError.timedOut)
                        } else {
                            continuation.finish(throwing: IPCSocketError.readFailed(
                                errno: err,
                                message: String(cString: strerror(err))
                            ))
                        }
                        return
                    }
                }
            }
        }
    }

    public func close() {
        fdLock.lock()
        guard !isClosed else {
            fdLock.unlock()
            return
        }
        isClosed = true
        let socketFD = fd
        fd = -1
        fdLock.unlock()

        if socketFD >= 0 {
            _ = Darwin.shutdown(socketFD, SHUT_RDWR)
            _ = Darwin.close(socketFD)
        }
    }
}

// MARK: - Shared Unix Domain Socket Client

public struct IPCSocketClient: Sendable {
    public let socketPath: String
    public let maxFrameBytes: Int

    public init(socketPath: String, maxFrameBytes: Int = IPCConstants.maxFrameBytes) {
        self.socketPath = socketPath
        self.maxFrameBytes = maxFrameBytes
    }

    /// Probes whether a live server is accepting connections at `socketPath`.
    public static func probe(socketPath: String, timeout: TimeInterval = 1.0) -> Bool {
        guard let fd = try? UnixSocketSupport.connect(path: socketPath, timeout: timeout) else {
            return false
        }
        _ = Darwin.close(fd)
        return true
    }

    /// Opens a long-lived streaming connection (caller must close when done).
    public func connectStream(connectTimeout: TimeInterval = 5.0) throws -> IPCSocketConnection {
        let fd = try UnixSocketSupport.connect(path: socketPath, timeout: connectTimeout)
        // Clear read timeout on long-lived streams so idle connections stay open.
        var zero = timeval(tv_sec: 0, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &zero, socklen_t(MemoryLayout<timeval>.size))
        return IPCSocketConnection(fd: fd, maxFrameBytes: maxFrameBytes)
    }

    /// Sends a typed request over a one-shot connection and waits for the matching response.
    public func sendRequest<Payload: Encodable, Result: Decodable>(
        name: IPCRequestName,
        payload: Payload,
        responseType: Result.Type = Result.self,
        id: String = UUID().uuidString,
        timeout: TimeInterval = 15.0
    ) async throws -> Result {
        let request = try IPCEnvelope.request(id: id, name: name, payload: payload)
        let response = try await sendRawRequest(request, timeout: timeout)
        if response.ok == true {
            return try response.decodeResult(Result.self)
        }
        if let err = response.error {
            throw IPCSocketError.remoteError(err)
        }
        throw IPCSocketError.unexpectedResponse("Response marked ok=false without error payload")
    }

    /// Sends an empty-payload typed request over a one-shot connection.
    public func sendRequest<Result: Decodable>(
        name: IPCRequestName,
        responseType: Result.Type = Result.self,
        id: String = UUID().uuidString,
        timeout: TimeInterval = 15.0
    ) async throws -> Result {
        try await sendRequest(
            name: name,
            payload: EmptyPayload(),
            responseType: responseType,
            id: id,
            timeout: timeout
        )
    }

    /// Sends a raw envelope over a one-shot connection and returns the matching response envelope.
    public func sendRawRequest(
        _ request: IPCEnvelope,
        timeout: TimeInterval = 15.0
    ) async throws -> IPCEnvelope {
        let path = self.socketPath
        let maxBytes = self.maxFrameBytes
        let encoded = try IPCFraming.encodeLine(request, maxBytes: maxBytes)
        let expectedID = request.id

        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let fd: Int32
                do {
                    fd = try UnixSocketSupport.connect(path: path, timeout: timeout)
                } catch {
                    continuation.resume(throwing: error)
                    return
                }
                defer {
                    _ = Darwin.shutdown(fd, SHUT_RDWR)
                    _ = Darwin.close(fd)
                }

                do {
                    try UnixSocketSupport.writeAll(fd: fd, data: encoded)
                } catch {
                    continuation.resume(throwing: error)
                    return
                }

                let deadline = Date().addingTimeInterval(timeout)
                var buffer = Data()
                var chunk = [UInt8](repeating: 0, count: 16_384)

                while true {
                    if Date() > deadline {
                        continuation.resume(throwing: IPCSocketError.timedOut)
                        return
                    }

                    let bytesRead = chunk.withUnsafeMutableBytes { rawBuf -> Int in
                        guard let base = rawBuf.baseAddress else { return 0 }
                        return Darwin.read(fd, base, rawBuf.count)
                    }

                    if bytesRead > 0 {
                        buffer.append(contentsOf: chunk[0..<bytesRead])

                        while let newlineIndex = buffer.firstIndex(of: 0x0A) {
                            let lineData = buffer.subdata(in: buffer.startIndex..<newlineIndex)
                            buffer.removeSubrange(buffer.startIndex...newlineIndex)

                            var trimmed = lineData
                            if trimmed.last == 0x0D { trimmed.removeLast() }
                            if trimmed.isEmpty { continue }

                            if trimmed.count > maxBytes {
                                continuation.resume(throwing: IPCSocketError.frameTooLarge(
                                    actualBytes: trimmed.count,
                                    maxBytes: maxBytes
                                ))
                                return
                            }

                            do {
                                let envelope = try IPCFraming.decodeEnvelope(from: trimmed, maxBytes: maxBytes)
                                if envelope.type == .response && (expectedID == nil || envelope.id == expectedID || envelope.id == nil) {
                                    continuation.resume(returning: envelope)
                                    return
                                }
                            } catch {
                                continuation.resume(throwing: error)
                                return
                            }
                        }

                        if buffer.count > maxBytes {
                            continuation.resume(throwing: IPCSocketError.frameTooLarge(
                                actualBytes: buffer.count,
                                maxBytes: maxBytes
                            ))
                            return
                        }
                    } else if bytesRead == 0 {
                        continuation.resume(throwing: IPCSocketError.closed)
                        return
                    } else {
                        let err = errno
                        if err == EINTR { continue }
                        if err == EAGAIN || err == EWOULDBLOCK {
                            continuation.resume(throwing: IPCSocketError.timedOut)
                        } else {
                            continuation.resume(throwing: IPCSocketError.readFailed(
                                errno: err,
                                message: String(cString: strerror(err))
                            ))
                        }
                        return
                    }
                }
            }
        }
    }
}
