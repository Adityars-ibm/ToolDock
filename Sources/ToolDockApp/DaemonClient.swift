import Foundation
import ToolDockCore

/// Actor wrapping `ToolDockCore.IPCSocketClient` for `ToolDock.app`.
/// - Uses one-shot requests via `IPCSocketClient.sendRequest` for stateless RPCs.
/// - Maintains a persistent `IPCSocketConnection` for daemon push events
///   (`service_state_changed`, `log_line`, `podman_machine_state_changed`)
///   and connection-scoped RPCs (`subscribe_logs`, `unsubscribe_logs`),
///   reconnecting with capped exponential backoff (0.5s – 5s).
actor DaemonClient {
    private let socketClient: IPCSocketClient
    private var eventTask: Task<Void, Never>?
    private var activeConnection: IPCSocketConnection?
    private var pendingStreamResponses: [String: CheckedContinuation<IPCEnvelope, Error>] = [:]
    private var isStopped = false

    private var onEvent: (@Sendable (IPCEnvelope) async -> Void)?
    private var onConnectionStateChanged: (@Sendable (Bool, String?) async -> Void)?

    init(paths: ToolDockPaths? = nil) throws {
        let resolvedPaths = try paths ?? ToolDockPaths.live()
        self.socketClient = IPCSocketClient(socketPath: resolvedPaths.socketPath)
    }

    func start(
        onEvent: @escaping @Sendable (IPCEnvelope) async -> Void,
        onConnectionStateChanged: @escaping @Sendable (Bool, String?) async -> Void
    ) {
        self.onEvent = onEvent
        self.onConnectionStateChanged = onConnectionStateChanged
        self.isStopped = false

        eventTask?.cancel()
        activeConnection?.close()
        activeConnection = nil

        eventTask = Task { [weak self] in
            await self?.runEventLoop()
        }
    }

    func stop() {
        isStopped = true
        eventTask?.cancel()
        eventTask = nil
        activeConnection?.close()
        activeConnection = nil
        failPendingStreamResponses(with: IPCSocketError.closed)
    }

    /// Sends a stateless RPC request over a one-shot Unix domain socket connection.
    func send<Req: Encodable & Sendable, Res: Decodable & Sendable>(
        _ name: IPCRequestName,
        payload: Req,
        responseType: Res.Type = Res.self,
        timeout: TimeInterval = 15.0
    ) async throws -> Res {
        try await socketClient.sendRequest(
            name: name,
            payload: payload,
            responseType: responseType,
            timeout: timeout
        )
    }

    /// Sends an empty-payload stateless RPC request over a one-shot connection.
    func send<Res: Decodable & Sendable>(
        _ name: IPCRequestName,
        responseType: Res.Type = Res.self,
        timeout: TimeInterval = 15.0
    ) async throws -> Res {
        try await socketClient.sendRequest(
            name: name,
            responseType: responseType,
            timeout: timeout
        )
    }

    /// Sends a request on the persistent event stream connection (required for
    /// `subscribe_logs` / `unsubscribe_logs` so `tooldockd` ties the subscription
    /// lifetime to this socket and delivers `log_line` events back on it).
    func sendOnStream<Req: Encodable & Sendable, Res: Decodable & Sendable>(
        _ name: IPCRequestName,
        payload: Req,
        responseType: Res.Type = Res.self,
        timeout: TimeInterval = 10.0
    ) async throws -> Res {
        guard let connection = activeConnection else {
            throw IPCSocketError.closed
        }
        let id = UUID().uuidString
        let request = try IPCEnvelope.request(id: id, name: name, payload: payload)

        let timeoutTask = Task { [weak self] in
            let nanos = UInt64(max(0.05, timeout) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: nanos)
            guard !Task.isCancelled else { return }
            await self?.failPendingStreamResponse(id: id, error: IPCSocketError.timedOut)
        }
        defer { timeoutTask.cancel() }

        let response = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<IPCEnvelope, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                pendingStreamResponses[id] = continuation
                do {
                    try connection.send(request)
                } catch {
                    if let pending = pendingStreamResponses.removeValue(forKey: id) {
                        pending.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            Task { [weak self] in
                await self?.failPendingStreamResponse(id: id, error: CancellationError())
            }
        }

        if response.ok == true {
            return try response.decodeResult(Res.self)
        }
        if let err = response.error {
            throw IPCSocketError.remoteError(err)
        }
        throw IPCSocketError.unexpectedResponse("Response marked ok=false without error payload")
    }

    private func failPendingStreamResponse(id: String, error: Error) {
        if let pending = pendingStreamResponses.removeValue(forKey: id) {
            pending.resume(throwing: error)
        }
    }

    private func runEventLoop() async {
        var backoff: TimeInterval = 0.5
        let maxBackoff: TimeInterval = 5.0

        while !Task.isCancelled && !isStopped {
            do {
                let connection = try socketClient.connectStream()
                activeConnection = connection
                backoff = 0.5

                if let cb = onConnectionStateChanged {
                    // Dispatch asynchronously so `connection.lines()` starts immediately;
                    // otherwise `cb` calling `sendOnStream` (e.g., re-subscribing logs on reconnect)
                    // would deadlock waiting for a response before the read loop begins.
                    Task { await cb(true, nil) }
                }

                for try await envelope in connection.lines() {
                    if Task.isCancelled || isStopped { break }
                    switch envelope.type {
                    case .event:
                        if let handler = onEvent {
                            await handler(envelope)
                        }
                    case .response:
                        if let id = envelope.id, let continuation = pendingStreamResponses.removeValue(forKey: id) {
                            continuation.resume(returning: envelope)
                        }
                    case .request:
                        break
                    }
                }

                connection.close()
                if activeConnection === connection {
                    activeConnection = nil
                }
                failPendingStreamResponses(with: IPCSocketError.closed)

                if !Task.isCancelled && !isStopped, let cb = onConnectionStateChanged {
                    Task { await cb(false, "Disconnected from tooldockd — reconnecting…") }
                }
            } catch {
                activeConnection?.close()
                activeConnection = nil
                failPendingStreamResponses(with: error)

                if Task.isCancelled || isStopped { break }
                if let cb = onConnectionStateChanged {
                    let message = "Waiting for tooldockd: \(error.localizedDescription)"
                    Task { await cb(false, message) }
                }
            }

            if Task.isCancelled || isStopped { break }
            let delayNanos = UInt64(backoff * 1_000_000_000)
            try? await Task.sleep(nanoseconds: delayNanos)
            backoff = min(maxBackoff, backoff * 2.0)
        }
    }

    private func failPendingStreamResponses(with error: Error) {
        let pending = pendingStreamResponses
        pendingStreamResponses.removeAll()
        for (_, continuation) in pending {
            continuation.resume(throwing: error)
        }
    }
}
