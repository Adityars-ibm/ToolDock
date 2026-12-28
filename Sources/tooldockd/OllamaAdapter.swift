import Darwin
import Foundation
import ToolDockCore

// MARK: - HTTP Transport Protocol (Injectable for Tests)

public protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest, timeout: TimeInterval) async throws -> (Data, HTTPURLResponse)
    func streamLines(_ request: URLRequest, timeout: TimeInterval) async throws -> (AsyncThrowingStream<String, Error>, HTTPURLResponse)
}

public extension HTTPTransport {
    func streamLines(_ request: URLRequest, timeout: TimeInterval) async throws -> (AsyncThrowingStream<String, Error>, HTTPURLResponse) {
        let (data, response) = try await send(request, timeout: timeout)
        let lines = String(decoding: data, as: UTF8.self)
            .components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let stream = AsyncThrowingStream<String, Error> { continuation in
            for line in lines {
                continuation.yield(line)
            }
            continuation.finish()
        }
        return (stream, response)
    }
}

public struct URLSessionHTTPTransport: HTTPTransport {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func send(_ request: URLRequest, timeout: TimeInterval) async throws -> (Data, HTTPURLResponse) {
        var req = request
        req.timeoutInterval = timeout
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw IPCErrorPayload(code: .internal, message: "Non-HTTP response from Ollama endpoint")
        }
        return (data, http)
    }

    public func streamLines(_ request: URLRequest, timeout: TimeInterval) async throws -> (AsyncThrowingStream<String, Error>, HTTPURLResponse) {
        var req = request
        req.timeoutInterval = timeout
        let (bytes, response) = try await session.bytes(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw IPCErrorPayload(code: .internal, message: "Non-HTTP response from Ollama endpoint")
        }
        let stream = AsyncThrowingStream<String, Error> { continuation in
            let task = Task {
                do {
                    for try await line in bytes.lines {
                        if Task.isCancelled { break }
                        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty {
                            continuation.yield(trimmed)
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
        return (stream, http)
    }
}

// MARK: - Ollama Serve Process Spawner (Injectable for Tests)

public struct OllamaServeHandle: Sendable {
    public let pid: pid_t
    public let pgid: pid_t
    public let startTimeTvSec: UInt64
    public let stop: @Sendable (_ gracePeriod: TimeInterval) async -> Void
    public let isRunning: @Sendable () -> Bool

    public init(
        pid: pid_t,
        pgid: pid_t,
        startTimeTvSec: UInt64,
        stop: @escaping @Sendable (_ gracePeriod: TimeInterval) async -> Void,
        isRunning: @escaping @Sendable () -> Bool
    ) {
        self.pid = pid
        self.pgid = pgid
        self.startTimeTvSec = startTimeTvSec
        self.stop = stop
        self.isRunning = isRunning
    }
}

public typealias OllamaServeSpawner = @Sendable (
    _ executable: String,
    _ arguments: [String],
    _ environment: [String: String],
    _ serviceId: String,
    _ buffer: LogRingBuffer,
    _ onUnexpectedExit: @escaping @Sendable (Int32) -> Void
) throws -> OllamaServeHandle

// MARK: - OllamaAdapter Actor

public actor OllamaAdapter: OllamaAdapterProtocol {
    public struct Timeouts: Sendable {
        public var externalProbe: TimeInterval
        public var readinessPollInterval: TimeInterval
        public var readinessTotal: TimeInterval
        public var apiRequest: TimeInterval
        public var stopGracePeriod: TimeInterval

        public static let `default` = Timeouts(
            externalProbe: 1.5,
            readinessPollInterval: 0.5,
            readinessTotal: 15.0,
            apiRequest: 5.0,
            stopGracePeriod: 5.0
        )

        public init(
            externalProbe: TimeInterval = 1.5,
            readinessPollInterval: TimeInterval = 0.5,
            readinessTotal: TimeInterval = 15.0,
            apiRequest: TimeInterval = 5.0,
            stopGracePeriod: TimeInterval = 5.0
        ) {
            self.externalProbe = externalProbe
            self.readinessPollInterval = readinessPollInterval
            self.readinessTotal = readinessTotal
            self.apiRequest = apiRequest
            self.stopGracePeriod = stopGracePeriod
        }
    }

    private struct ManagedOllama {
        let handle: OllamaServeHandle
        let startedAt: String
        var intentionalStop: Bool = false
    }

    private struct PullKey: Hashable, Sendable {
        let serviceId: String
        let model: String
    }

    private struct OllamaPSResponse: Decodable {
        struct ModelEntry: Decodable {
            let name: String
            let size: Int64?
            let size_vram: Int64?
            let expires_at: String?
        }
        let models: [ModelEntry]?
    }

    private struct OllamaTagsResponse: Decodable {
        struct ModelDetails: Decodable {
            let parameter_size: String?
            let quantization_level: String?
        }
        struct ModelEntry: Decodable {
            let name: String
            let size: Int64?
            let modified_at: String?
            let digest: String?
            let details: ModelDetails?
        }
        let models: [ModelEntry]?
    }

    private struct OllamaUnloadBody: Encodable {
        let model: String
        let keep_alive: Int
    }

    private struct OllamaLoadBody: Encodable {
        let model: String
        let keep_alive: String
        let stream: Bool
    }

    private struct OllamaEmbedLoadBody: Encodable {
        let model: String
        let input: String
        let keep_alive: String
    }

    private struct OllamaModelNameBody: Encodable {
        let name: String
    }

    private struct OllamaPullBody: Encodable {
        let name: String
        let stream: Bool
    }

    private struct OllamaPullLine: Decodable {
        let status: String?
        let completed: Int64?
        let total: Int64?
        let error: String?
    }

    private struct OllamaErrorBody: Decodable {
        let error: String?
    }

    private let shellEnv: ShellEnv
    private let paths: ToolDockPaths
    private let transport: any HTTPTransport
    private let timeouts: Timeouts
    private let logBufferProvider: @Sendable (String) async -> LogRingBuffer
    private let onStateChange: @Sendable (ServiceState) async -> Void
    private let onRuntimeRecordChange: @Sendable (String, RuntimeStateRecord?) async -> Void
    private let onPullProgress: @Sendable (OllamaPullProgressEvent) async -> Void
    private let serveSpawner: OllamaServeSpawner

    private var managedProcesses: [String: ManagedOllama] = [:]
    private var externalServices: Set<String> = []
    private var logTailTasks: [String: Task<Void, Never>] = [:]
    private var activePullTasks: [PullKey: Task<Void, Never>] = [:]

    public init(
        shellEnv: ShellEnv,
        paths: ToolDockPaths,
        transport: any HTTPTransport = URLSessionHTTPTransport(),
        timeouts: Timeouts = .default,
        logBufferProvider: @escaping @Sendable (String) async -> LogRingBuffer,
        onStateChange: @escaping @Sendable (ServiceState) async -> Void,
        onRuntimeRecordChange: @escaping @Sendable (String, RuntimeStateRecord?) async -> Void,
        onPullProgress: @escaping @Sendable (OllamaPullProgressEvent) async -> Void = { _ in },
        serveSpawner: OllamaServeSpawner? = nil
    ) {
        self.shellEnv = shellEnv
        self.paths = paths
        self.transport = transport
        self.timeouts = timeouts
        self.logBufferProvider = logBufferProvider
        self.onStateChange = onStateChange
        self.onRuntimeRecordChange = onRuntimeRecordChange
        self.onPullProgress = onPullProgress
        self.serveSpawner = serveSpawner ?? Self.systemServeSpawner
    }

    public static func baseURL(for service: ServiceDefinition) throws -> URL {
        guard case .ollama(let spec) = service.spec else {
            throw IPCErrorPayload(code: .validation, message: "Service '\(service.id)' is not an ollama service")
        }
        let port = service.port ?? OllamaSpec.defaultPort
        let trimmedHost = spec.host.trimmingCharacters(in: .whitespacesAndNewlines)
        let formattedHost: String
        if trimmedHost.contains(":") && !trimmedHost.hasPrefix("[") {
            formattedHost = "[\(trimmedHost)]"
        } else {
            formattedHost = trimmedHost
        }
        guard let url = URL(string: "http://\(formattedHost):\(port)") else {
            throw IPCErrorPayload(code: .validation, message: "Invalid Ollama host/port: \(trimmedHost):\(port)")
        }
        return url
    }

    public static func ollamaHostValue(for service: ServiceDefinition) -> String {
        guard case .ollama(let spec) = service.spec else {
            return "\(OllamaSpec.defaultHost):\(OllamaSpec.defaultPort)"
        }
        let port = service.port ?? OllamaSpec.defaultPort
        let host = spec.host.trimmingCharacters(in: .whitespacesAndNewlines)
        if host.contains(":") && !host.hasPrefix("[") {
            return "[\(host)]:\(port)"
        }
        return "\(host):\(port)"
    }

    // MARK: - Probe Helper

    public func probeTags(service: ServiceDefinition) async -> Bool {
        guard let base = try? Self.baseURL(for: service) else { return false }
        var request = URLRequest(url: base.appendingPathComponent("api/tags"))
        request.httpMethod = "GET"
        guard let (_, response) = try? await transport.send(request, timeout: timeouts.externalProbe) else {
            return false
        }
        return (200..<300).contains(response.statusCode)
    }

    // MARK: - ServiceAdapter Lifecycle

    public func start(service: ServiceDefinition) async throws -> ServiceState {
        guard case .ollama(let spec) = service.spec else {
            throw IPCErrorPayload(code: .validation, message: "Service '\(service.id)' is not an ollama service")
        }

        if let existing = managedProcesses[service.id], existing.handle.isRunning() {
            return ServiceState(
                serviceId: service.id,
                status: .running,
                pid: existing.handle.pid,
                startedAt: existing.startedAt,
                external: false
            )
        }

        // Detect already-running external Ollama before attempting to spawn.
        if await probeTags(service: service) {
            externalServices.insert(service.id)
            return ServiceState(
                serviceId: service.id,
                status: .running,
                statusDetail: "Managed externally",
                external: true
            )
        }
        externalServices.remove(service.id)

        guard let resolvedPath = shellEnv.resolveExecutable(spec.executablePath) else {
            throw IPCErrorPayload(
                code: .adapterUnavailable,
                message: "ollama binary not found in PATH: \(spec.executablePath)"
            )
        }

        let hostEnv = Self.ollamaHostValue(for: service)
        let childEnv = shellEnv.mergedEnvironment(overrides: ["OLLAMA_HOST": hostEnv])
        let buffer = await logBufferProvider(service.id)

        let serviceId = service.id
        let handle = try serveSpawner(resolvedPath, ["serve"], childEnv, serviceId, buffer) { [weak self] exitCode in
            Task {
                await self?.handleManagedExit(serviceId: serviceId, exitCode: exitCode)
            }
        }

        let startedAt = ISO8601Timestamp.now()
        managedProcesses[service.id] = ManagedOllama(handle: handle, startedAt: startedAt)
        await onRuntimeRecordChange(
            service.id,
            RuntimeStateRecord(serviceId: service.id, pgid: handle.pgid, startTimeTvSec: handle.startTimeTvSec)
        )

        // Poll GET /api/tags every 500ms up to 15s for readiness.
        let deadline = Date().addingTimeInterval(timeouts.readinessTotal)
        while true {
            if !handle.isRunning() {
                managedProcesses.removeValue(forKey: service.id)
                await onRuntimeRecordChange(service.id, nil)
                throw IPCErrorPayload(
                    code: .internal,
                    message: "Ollama process exited before becoming ready"
                )
            }
            if await probeTags(service: service) {
                return ServiceState(
                    serviceId: service.id,
                    status: .running,
                    pid: handle.pid,
                    startedAt: startedAt,
                    external: false
                )
            }
            if Date() >= deadline {
                if var entry = managedProcesses[service.id] {
                    entry.intentionalStop = true
                    managedProcesses[service.id] = entry
                }
                await handle.stop(timeouts.stopGracePeriod)
                managedProcesses.removeValue(forKey: service.id)
                await onRuntimeRecordChange(service.id, nil)
                throw IPCErrorPayload(
                    code: .internal,
                    message: "Timed out waiting for Ollama /api/tags readiness"
                )
            }
            let nanos = UInt64(max(0.02, timeouts.readinessPollInterval) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: nanos)
        }
    }

    public func stop(service: ServiceDefinition) async throws -> ServiceState {
        if var managed = managedProcesses[service.id] {
            managed.intentionalStop = true
            managedProcesses[service.id] = managed
            await managed.handle.stop(timeouts.stopGracePeriod)
            managedProcesses.removeValue(forKey: service.id)
            await onRuntimeRecordChange(service.id, nil)
            return ServiceState.stopped(serviceId: service.id, exitCode: 0)
        }

        let isExternal: Bool
        if externalServices.contains(service.id) {
            isExternal = true
        } else {
            isExternal = await probeTags(service: service)
        }
        if isExternal {
            externalServices.insert(service.id)
            throw IPCErrorPayload(
                code: .externalManaged,
                message: "Managed externally — stop via Ollama.app or brew services"
            )
        }

        externalServices.remove(service.id)
        return ServiceState.stopped(serviceId: service.id)
    }

    public func restart(service: ServiceDefinition) async throws -> ServiceState {
        if let managed = managedProcesses[service.id], managed.handle.isRunning() {
            _ = try await stop(service: service)
            return try await start(service: service)
        }

        let isExternal: Bool
        if externalServices.contains(service.id) {
            isExternal = true
        } else {
            isExternal = await probeTags(service: service)
        }
        if isExternal {
            externalServices.insert(service.id)
            throw IPCErrorPayload(
                code: .externalManaged,
                message: "Managed externally — restart via Ollama.app or brew services"
            )
        }

        externalServices.remove(service.id)
        return try await start(service: service)
    }

    public func inspect(service: ServiceDefinition) async -> ServiceState {
        if let managed = managedProcesses[service.id], managed.handle.isRunning() {
            return ServiceState(
                serviceId: service.id,
                status: .running,
                pid: managed.handle.pid,
                startedAt: managed.startedAt,
                external: false
            )
        }

        if await probeTags(service: service) {
            externalServices.insert(service.id)
            return ServiceState(
                serviceId: service.id,
                status: .running,
                statusDetail: "Managed externally",
                external: true
            )
        }

        // External Ollama exiting transitions cleanly to stopped/external=false (NOT error).
        externalServices.remove(service.id)
        return ServiceState(
            serviceId: service.id,
            status: .stopped,
            statusDetail: nil,
            external: false
        )
    }

    public func stopAllManaged(gracePeriod: TimeInterval = 5.0) async {
        let entries = Array(managedProcesses)
        guard !entries.isEmpty else { return }

        for (id, _) in entries {
            if var entry = managedProcesses[id] {
                entry.intentionalStop = true
                managedProcesses[id] = entry
            }
        }

        await withTaskGroup(of: Void.self) { group in
            for (id, entry) in entries {
                group.addTask {
                    await entry.handle.stop(gracePeriod)
                    await self.onRuntimeRecordChange(id, nil)
                }
            }
        }
        managedProcesses.removeAll()
        for task in activePullTasks.values {
            task.cancel()
        }
        activePullTasks.removeAll()
        stopAllLogStreams()
    }

    // MARK: - Model APIs (work for both managed and external Ollama instances)

    public func loadedModels(service: ServiceDefinition) async throws -> [LoadedOllamaModel] {
        let base = try Self.baseURL(for: service)
        var request = URLRequest(url: base.appendingPathComponent("api/ps"))
        request.httpMethod = "GET"
        let (data, response) = try await transport.send(request, timeout: timeouts.apiRequest)
        guard (200..<300).contains(response.statusCode) else {
            throw IPCErrorPayload(
                code: .internal,
                message: Self.extractErrorMessage(from: data) ?? "Ollama /api/ps returned HTTP \(response.statusCode)"
            )
        }
        let decoded = try JSONDecoder().decode(OllamaPSResponse.self, from: data)
        return (decoded.models ?? []).map { entry in
            LoadedOllamaModel(
                name: entry.name,
                sizeBytes: entry.size ?? 0,
                sizeVramBytes: entry.size_vram ?? 0,
                expiresAt: entry.expires_at
            )
        }
    }

    public func installedModels(service: ServiceDefinition) async throws -> [InstalledOllamaModel] {
        let base = try Self.baseURL(for: service)
        var request = URLRequest(url: base.appendingPathComponent("api/tags"))
        request.httpMethod = "GET"
        let (data, response) = try await transport.send(request, timeout: timeouts.apiRequest)
        guard (200..<300).contains(response.statusCode) else {
            throw IPCErrorPayload(
                code: .internal,
                message: Self.extractErrorMessage(from: data) ?? "Ollama /api/tags returned HTTP \(response.statusCode)"
            )
        }
        let decoded = try JSONDecoder().decode(OllamaTagsResponse.self, from: data)
        return (decoded.models ?? []).map { entry in
            InstalledOllamaModel(
                name: entry.name,
                sizeBytes: entry.size ?? 0,
                modifiedAt: entry.modified_at,
                digest: entry.digest,
                parameterSize: entry.details?.parameter_size,
                quantizationLevel: entry.details?.quantization_level
            )
        }
    }

    public func pullModel(service: ServiceDefinition, model: String) async throws -> OllamaPullModelResponse {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw IPCErrorPayload(code: .validation, message: "Model name must not be empty")
        }
        let base = try Self.baseURL(for: service)
        let key = PullKey(serviceId: service.id, model: trimmed)
        if activePullTasks[key] != nil {
            throw IPCErrorPayload(
                code: .operationInProgress,
                message: "Pull already in progress for model '\(trimmed)'"
            )
        }

        let serviceId = service.id
        let transport = self.transport
        let emit = self.onPullProgress

        let task = Task { [weak self] in
            await emit(OllamaPullProgressEvent(
                serviceId: serviceId,
                model: trimmed,
                status: "starting",
                done: false
            ))

            var request = URLRequest(url: base.appendingPathComponent("api/pull"))
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            do {
                request.httpBody = try JSONEncoder().encode(OllamaPullBody(name: trimmed, stream: true))
            } catch {
                await emit(OllamaPullProgressEvent(
                    serviceId: serviceId,
                    model: trimmed,
                    status: "error",
                    done: true,
                    error: error.localizedDescription
                ))
                await self?.clearActivePull(key: key)
                return
            }

            do {
                // Use a generous idle timeout for large model downloads.
                let (lines, response) = try await transport.streamLines(request, timeout: 300.0)
                if !(200..<300).contains(response.statusCode) {
                    var errorDetail: String?
                    for try await line in lines {
                        if let parsed = Self.extractErrorMessage(from: Data(line.utf8)) {
                            errorDetail = parsed
                            break
                        }
                    }
                    await emit(OllamaPullProgressEvent(
                        serviceId: serviceId,
                        model: trimmed,
                        status: "error",
                        done: true,
                        error: errorDetail ?? "Ollama /api/pull returned HTTP \(response.statusCode)"
                    ))
                    await self?.clearActivePull(key: key)
                    return
                }

                let decoder = JSONDecoder()
                var sawTerminal = false
                for try await line in lines {
                    if Task.isCancelled {
                        await self?.clearActivePull(key: key)
                        return
                    }
                    guard let entry = try? decoder.decode(OllamaPullLine.self, from: Data(line.utf8)) else {
                        continue
                    }
                    if let err = entry.error, !err.isEmpty {
                        sawTerminal = true
                        await emit(OllamaPullProgressEvent(
                            serviceId: serviceId,
                            model: trimmed,
                            status: "error",
                            completedBytes: entry.completed,
                            totalBytes: entry.total,
                            done: true,
                            error: err
                        ))
                        await self?.clearActivePull(key: key)
                        return
                    }
                    let status = entry.status ?? "pulling"
                    let isSuccess = (status.lowercased() == "success")
                    if isSuccess {
                        sawTerminal = true
                    }
                    await emit(OllamaPullProgressEvent(
                        serviceId: serviceId,
                        model: trimmed,
                        status: status,
                        completedBytes: entry.completed,
                        totalBytes: entry.total,
                        done: isSuccess,
                        error: nil
                    ))
                }

                if !sawTerminal && !Task.isCancelled {
                    await emit(OllamaPullProgressEvent(
                        serviceId: serviceId,
                        model: trimmed,
                        status: "success",
                        done: true,
                        error: nil
                    ))
                }
            } catch is CancellationError {
                // Intentionally silent on cancellation (e.g., daemon shutdown).
            } catch {
                await emit(OllamaPullProgressEvent(
                    serviceId: serviceId,
                    model: trimmed,
                    status: "error",
                    done: true,
                    error: error.localizedDescription
                ))
            }

            await self?.clearActivePull(key: key)
        }

        activePullTasks[key] = task
        return OllamaPullModelResponse(accepted: true, model: trimmed)
    }

    private func clearActivePull(key: PullKey) {
        activePullTasks.removeValue(forKey: key)
    }

    public func loadModel(service: ServiceDefinition, model: String) async throws {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw IPCErrorPayload(code: .validation, message: "Model name must not be empty")
        }
        let base = try Self.baseURL(for: service)
        var request = URLRequest(url: base.appendingPathComponent("api/generate"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(OllamaLoadBody(model: trimmed, keep_alive: "5m", stream: false))

        let (data, response) = try await transport.send(request, timeout: 60.0)
        if (200..<300).contains(response.statusCode) {
            return
        }

        let generateError = Self.extractErrorMessage(from: data)
        if response.statusCode == 400,
           let generateError,
           generateError.lowercased().contains("does not support generate") {
            var embedRequest = URLRequest(url: base.appendingPathComponent("api/embed"))
            embedRequest.httpMethod = "POST"
            embedRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
            embedRequest.httpBody = try JSONEncoder().encode(
                OllamaEmbedLoadBody(model: trimmed, input: "", keep_alive: "5m")
            )
            let (embedData, embedResponse) = try await transport.send(embedRequest, timeout: 60.0)
            guard (200..<300).contains(embedResponse.statusCode) else {
                throw IPCErrorPayload(
                    code: .internal,
                    message: Self.extractErrorMessage(from: embedData) ?? "Ollama /api/embed load returned HTTP \(embedResponse.statusCode)"
                )
            }
            return
        }

        throw IPCErrorPayload(
            code: .internal,
            message: generateError ?? "Ollama /api/generate load returned HTTP \(response.statusCode)"
        )
    }

    public func unloadModel(service: ServiceDefinition, model: String) async throws {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw IPCErrorPayload(code: .validation, message: "Model name must not be empty")
        }
        let base = try Self.baseURL(for: service)
        var request = URLRequest(url: base.appendingPathComponent("api/generate"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(OllamaUnloadBody(model: trimmed, keep_alive: 0))

        let (data, response) = try await transport.send(request, timeout: max(10.0, timeouts.apiRequest))
        guard (200..<300).contains(response.statusCode) else {
            throw IPCErrorPayload(
                code: .internal,
                message: Self.extractErrorMessage(from: data) ?? "Ollama /api/generate unload returned HTTP \(response.statusCode)"
            )
        }
    }

    public func deleteModel(service: ServiceDefinition, model: String) async throws {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw IPCErrorPayload(code: .validation, message: "Model name must not be empty")
        }
        let base = try Self.baseURL(for: service)
        var request = URLRequest(url: base.appendingPathComponent("api/delete"))
        request.httpMethod = "DELETE"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(OllamaModelNameBody(name: trimmed))

        let (data, response) = try await transport.send(request, timeout: 15.0)
        guard (200..<300).contains(response.statusCode) else {
            throw IPCErrorPayload(
                code: .internal,
                message: Self.extractErrorMessage(from: data) ?? "Ollama /api/delete returned HTTP \(response.statusCode)"
            )
        }
    }

    private static func extractErrorMessage(from data: Data) -> String? {
        guard !data.isEmpty,
              let decoded = try? JSONDecoder().decode(OllamaErrorBody.self, from: data),
              let message = decoded.error?.trimmingCharacters(in: .whitespacesAndNewlines),
              !message.isEmpty else {
            return nil
        }
        return message
    }

    // MARK: - Lazy External Log File Tail

    public func startLogStream(service: ServiceDefinition) async {
        // Managed processes already capture stdout/stderr pipes directly.
        if let managed = managedProcesses[service.id], managed.handle.isRunning() {
            return
        }
        if logTailTasks[service.id] != nil {
            return
        }
        let logURL = paths.ollamaServerLogFile
        guard FileManager.default.fileExists(atPath: logURL.path) else {
            return
        }
        let buffer = await logBufferProvider(service.id)
        let task = Task.detached(priority: .utility) {
            await Self.tailFile(url: logURL, tailLines: ToolDockDefaults.defaultLogTail, into: buffer)
        }
        logTailTasks[service.id] = task
    }

    public func stopLogStream(service: ServiceDefinition) async {
        if let task = logTailTasks.removeValue(forKey: service.id) {
            task.cancel()
        }
    }

    public func stopAllLogStreams() {
        let tasks = Array(logTailTasks.values)
        logTailTasks.removeAll()
        for task in tasks {
            task.cancel()
        }
    }

    private static func tailFile(url: URL, tailLines: Int, into buffer: LogRingBuffer) async {
        var offset: UInt64 = 0
        if let content = try? Data(contentsOf: url) {
            offset = UInt64(content.count)
            let text = String(decoding: content, as: UTF8.self)
            let lines = text.components(separatedBy: .newlines).filter { !$0.isEmpty }
            for line in lines.suffix(tailLines) {
                if Task.isCancelled { return }
                await buffer.append(stream: .stdout, text: line)
            }
        }

        var splitter = StreamLineSplitter()
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 500_000_000)
            if Task.isCancelled { return }

            guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let fileSize = (attrs[.size] as? NSNumber)?.uint64Value else {
                continue
            }
            if fileSize < offset {
                // File rotated or truncated.
                offset = 0
                splitter = StreamLineSplitter()
            }
            guard fileSize > offset else { continue }
            guard let handle = try? FileHandle(forReadingFrom: url) else { continue }
            defer { try? handle.close() }
            do {
                try handle.seek(toOffset: offset)
                let newData = handle.readDataToEndOfFile()
                offset += UInt64(newData.count)
                for line in splitter.consume(newData) {
                    if Task.isCancelled { return }
                    await buffer.append(stream: .stdout, text: line)
                }
            } catch {
                continue
            }
        }
    }

    // MARK: - Managed Exit Handling

    private func handleManagedExit(serviceId: String, exitCode: Int32) async {
        guard let managed = managedProcesses.removeValue(forKey: serviceId) else { return }
        await onRuntimeRecordChange(serviceId, nil)
        guard !managed.intentionalStop else { return }

        let state = ServiceState(
            serviceId: serviceId,
            status: .error,
            exitCode: exitCode,
            external: false,
            errorMessage: "Ollama exited unexpectedly with code \(exitCode)"
        )
        await onStateChange(state)
    }

    // MARK: - Default System Spawner

    private static let systemServeSpawner: OllamaServeSpawner = { executable, args, env, _, buffer, onUnexpectedExit in
        let spawned = try ProcessHelpers.spawn(
            executable: executable,
            args: args,
            cwd: nil,
            environment: env
        )

        final class Flag: @unchecked Sendable {
            private let lock = NSLock()
            private var _running = true
            private var _intentional = false
            private let sem = DispatchSemaphore(value: 0)
            private var _signaled = false

            var running: Bool {
                lock.lock(); defer { lock.unlock() }
                return _running
            }
            var intentional: Bool {
                lock.lock(); defer { lock.unlock() }
                return _intentional
            }
            func markIntentional() {
                lock.lock(); _intentional = true; lock.unlock()
            }
            func markExited() {
                lock.lock()
                _running = false
                let shouldSignal = !_signaled
                _signaled = true
                lock.unlock()
                if shouldSignal { sem.signal() }
            }
            func wait(timeout: TimeInterval) {
                _ = sem.wait(timeout: .now() + max(0.05, timeout))
            }
        }

        let flag = Flag()

        let startPipe: @Sendable (Int32, LogStream) -> Void = { fd, stream in
            DispatchQueue.global(qos: .utility).async {
                defer { _ = Darwin.close(fd) }
                var splitter = StreamLineSplitter()
                var readBuf = [UInt8](repeating: 0, count: 8_192)
                let sem = DispatchSemaphore(value: 0)
                while true {
                    let count = readBuf.withUnsafeMutableBytes { raw -> Int in
                        guard let base = raw.baseAddress else { return 0 }
                        return Darwin.read(fd, base, raw.count)
                    }
                    if count > 0 {
                        let lines = splitter.consume(Data(bytes: readBuf, count: count))
                        if !lines.isEmpty {
                            Task {
                                for line in lines {
                                    await buffer.append(stream: stream, text: line)
                                }
                                sem.signal()
                            }
                            sem.wait()
                        }
                    } else if count == 0 {
                        if let tail = splitter.flush() {
                            Task {
                                await buffer.append(stream: stream, text: tail)
                                sem.signal()
                            }
                            sem.wait()
                        }
                        break
                    } else if errno == EINTR {
                        continue
                    } else {
                        break
                    }
                }
            }
        }

        startPipe(spawned.stdoutFD, .stdout)
        startPipe(spawned.stderrFD, .stderr)

        DispatchQueue.global(qos: .utility).async {
            var status: Int32 = 0
            while true {
                let waited = Darwin.waitpid(spawned.pid, &status, 0)
                if waited == spawned.pid || (waited == -1 && errno != EINTR) {
                    break
                }
            }
            let decoded = ProcessHelpers.decodeWaitStatus(status)
            flag.markExited()
            if !flag.intentional {
                onUnexpectedExit(decoded.exitCode)
            }
        }

        return OllamaServeHandle(
            pid: spawned.pid,
            pgid: spawned.pgid,
            startTimeTvSec: spawned.startTimeTvSec,
            stop: { grace in
                flag.markIntentional()
                await ProcessHelpers.terminateProcessGroup(pgid: spawned.pgid, gracePeriod: grace)
                flag.wait(timeout: 1.0)
            },
            isRunning: {
                flag.running
            }
        )
    }
}
