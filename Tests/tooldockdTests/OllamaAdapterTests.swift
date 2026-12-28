import Foundation
import Testing
import ToolDockCore
@testable import tooldockd

private actor MockHTTPTransport: HTTPTransport {
    struct RecordedRequest: Sendable {
        let method: String
        let path: String
        let body: Data?
        let timeout: TimeInterval
    }

    var requests: [RecordedRequest] = []
    private var handler: @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)
    private var streamHandler: (@Sendable (URLRequest) async throws -> (AsyncThrowingStream<String, Error>, HTTPURLResponse))?

    init(
        handler: @escaping @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse),
        streamHandler: (@Sendable (URLRequest) async throws -> (AsyncThrowingStream<String, Error>, HTTPURLResponse))? = nil
    ) {
        self.handler = handler
        self.streamHandler = streamHandler
    }

    func setHandler(_ newHandler: @escaping @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)) {
        self.handler = newHandler
    }

    func send(_ request: URLRequest, timeout: TimeInterval) async throws -> (Data, HTTPURLResponse) {
        let path = request.url?.path ?? ""
        requests.append(RecordedRequest(method: request.httpMethod ?? "GET", path: path, body: request.httpBody, timeout: timeout))
        return try await handler(request)
    }

    func streamLines(_ request: URLRequest, timeout: TimeInterval) async throws -> (AsyncThrowingStream<String, Error>, HTTPURLResponse) {
        let path = request.url?.path ?? ""
        requests.append(RecordedRequest(method: request.httpMethod ?? "GET", path: path, body: request.httpBody, timeout: timeout))
        if let streamHandler {
            return try await streamHandler(request)
        }
        let (data, response) = try await handler(request)
        let lines = String(decoding: data, as: UTF8.self)
            .components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let stream = AsyncThrowingStream<String, Error> { continuation in
            for line in lines { continuation.yield(line) }
            continuation.finish()
        }
        return (stream, response)
    }
}

private func httpResponse(url: URL, status: Int) -> HTTPURLResponse {
    HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
}

@Suite("OllamaAdapterTests")
struct OllamaAdapterTests {
    private func makeTempEnv() throws -> (URL, ToolDockPaths, ShellEnv) {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("tooldock-ollama-\(UUID().uuidString)", isDirectory: true)
        let binDir = base.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        let bin = binDir.appendingPathComponent("ollama")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: bin)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.path)
        return (base, ToolDockPaths(baseDirectory: base), ShellEnv(path: binDir.path))
    }

    private func makeService(port: Int = 11434) -> ServiceDefinition {
        ServiceDefinition(
            id: "ollama",
            name: "Ollama",
            type: .ollama,
            autoStart: false,
            port: port,
            spec: .ollama(OllamaSpec(host: "127.0.0.1", executablePath: "ollama"))
        )
    }

    @Test("Detects external Ollama, rejects stop/restart with ERR_EXTERNAL_MANAGED, and reconciles exit to stopped")
    func externalLifecycleAndReadOnlyProtection() async throws {
        let (base, paths, env) = try makeTempEnv()
        defer { try? FileManager.default.removeItem(at: base) }

        actor Reachable {
            var up = true
            func set(_ v: Bool) { up = v }
        }
        let reachable = Reachable()
        let transport = MockHTTPTransport { req in
            if await reachable.up {
                return (Data(#"{"models":[]}"#.utf8), httpResponse(url: req.url!, status: 200))
            }
            throw URLError(.cannotConnectToHost)
        }

        let adapter = OllamaAdapter(
            shellEnv: env,
            paths: paths,
            transport: transport,
            logBufferProvider: { LogRingBuffer(serviceId: $0) },
            onStateChange: { _ in },
            onRuntimeRecordChange: { _, _ in }
        )
        let svc = makeService()

        let started = try await adapter.start(service: svc)
        #expect(started.status == .running)
        #expect(started.external == true)
        #expect(started.statusDetail == "Managed externally")

        do {
            _ = try await adapter.stop(service: svc)
            Issue.record("Expected ERR_EXTERNAL_MANAGED on stop")
        } catch let error as IPCErrorPayload {
            #expect(error.code == .externalManaged)
        }

        do {
            _ = try await adapter.restart(service: svc)
            Issue.record("Expected ERR_EXTERNAL_MANAGED on restart")
        } catch let error as IPCErrorPayload {
            #expect(error.code == .externalManaged)
        }

        // External Ollama exits -> transitions cleanly to stopped / external = false (NOT error).
        await reachable.set(false)
        let reconciled = await adapter.inspect(service: svc)
        #expect(reconciled.status == .stopped)
        #expect(reconciled.external == false)
        #expect(reconciled.statusDetail == nil)
    }

    @Test("Managed start propagates OLLAMA_HOST and polls /api/tags until ready")
    func managedStartAndReadinessPoll() async throws {
        let (base, paths, env) = try makeTempEnv()
        defer { try? FileManager.default.removeItem(at: base) }

        actor ProbeCounter {
            var count = 0
            func next() -> Int { count += 1; return count }
        }
        let probes = ProbeCounter()
        let transport = MockHTTPTransport { req in
            let n = await probes.next()
            // Probe 1 = external detection (fail), Probe 2 = readiness (fail), Probe 3 = readiness (200 OK).
            if n >= 3 {
                return (Data(#"{"models":[]}"#.utf8), httpResponse(url: req.url!, status: 200))
            }
            throw URLError(.cannotConnectToHost)
        }

        actor EnvCapture {
            var capturedArgs: [String] = []
            var capturedOllamaHost: String?
            var running = false
            func record(args: [String], host: String?) {
                capturedArgs = args
                capturedOllamaHost = host
                running = true
            }
            func stop() { running = false }
        }
        let capture = EnvCapture()

        let adapter = OllamaAdapter(
            shellEnv: env,
            paths: paths,
            transport: transport,
            timeouts: OllamaAdapter.Timeouts(readinessPollInterval: 0.03, readinessTotal: 2.0),
            logBufferProvider: { LogRingBuffer(serviceId: $0) },
            onStateChange: { _ in },
            onRuntimeRecordChange: { _, _ in },
            serveSpawner: { _, args, environment, _, _, _ in
                Task { await capture.record(args: args, host: environment["OLLAMA_HOST"]) }
                final class AliveBox: @unchecked Sendable {
                    private let lock = NSLock()
                    private var value = true
                    var isAlive: Bool {
                        lock.lock(); defer { lock.unlock() }
                        return value
                    }
                    func markDead() {
                        lock.lock(); value = false; lock.unlock()
                    }
                }
                let aliveBox = AliveBox()
                return OllamaServeHandle(
                    pid: 9999,
                    pgid: 9999,
                    startTimeTvSec: 1234,
                    stop: { _ in
                        aliveBox.markDead()
                        await capture.stop()
                    },
                    isRunning: {
                        aliveBox.isAlive
                    }
                )
            }
        )

        let svc = makeService(port: 11439)
        let state = try await adapter.start(service: svc)
        #expect(state.status == .running)
        #expect(state.external == false)
        #expect(state.pid == 9999)
        #expect(await capture.capturedArgs == ["serve"])
        #expect(await capture.capturedOllamaHost == "127.0.0.1:11439")

        let stopped = try await adapter.stop(service: svc)
        #expect(stopped.status == .stopped)
    }

    @Test("Decodes /api/ps and posts keep_alive: 0 to /api/generate on unload")
    func loadedModelsAndUnload() async throws {
        let (base, paths, env) = try makeTempEnv()
        defer { try? FileManager.default.removeItem(at: base) }

        let psJSON = #"{"models":[{"name":"llama3:8b","size":4700000000,"size_vram":4200000000,"expires_at":"2026-12-27T12:00:00Z"}]}"#
        let transport = MockHTTPTransport { req in
            if req.url?.path == "/api/ps" {
                return (Data(psJSON.utf8), httpResponse(url: req.url!, status: 200))
            }
            if req.url?.path == "/api/generate" {
                return (Data(#"{"done":true}"#.utf8), httpResponse(url: req.url!, status: 200))
            }
            return (Data(), httpResponse(url: req.url!, status: 404))
        }

        let adapter = OllamaAdapter(
            shellEnv: env,
            paths: paths,
            transport: transport,
            logBufferProvider: { LogRingBuffer(serviceId: $0) },
            onStateChange: { _ in },
            onRuntimeRecordChange: { _, _ in }
        )
        let svc = makeService()

        let models = try await adapter.loadedModels(service: svc)
        #expect(models.count == 1)
        #expect(models[0].name == "llama3:8b")
        #expect(models[0].sizeBytes == 4_700_000_000)
        #expect(models[0].sizeVramBytes == 4_200_000_000)
        #expect(models[0].expiresAt == "2026-12-27T12:00:00Z")

        try await adapter.unloadModel(service: svc, model: "llama3:8b")
        let recorded = await transport.requests
        let unloadReq = try #require(recorded.last)
        #expect(unloadReq.method == "POST")
        #expect(unloadReq.path == "/api/generate")
        let bodyData = try #require(unloadReq.body)
        let bodyJSON = try JSONSerialization.jsonObject(with: bodyData) as? [String: Any]
        #expect(bodyJSON?["model"] as? String == "llama3:8b")
        #expect(bodyJSON?["keep_alive"] as? Int == 0)
    }

    @Test("Lazily tails ~/.ollama/logs/server.log while subscribed")
    func lazyExternalLogTail() async throws {
        let (base, paths, env) = try makeTempEnv()
        defer { try? FileManager.default.removeItem(at: base) }

        let logDir = paths.ollamaServerLogFile.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        try Data("server booted\n".utf8).write(to: paths.ollamaServerLogFile)

        let buffer = LogRingBuffer(serviceId: "ollama")
        let adapter = OllamaAdapter(
            shellEnv: env,
            paths: paths,
            transport: MockHTTPTransport { req in (Data(), httpResponse(url: req.url!, status: 200)) },
            logBufferProvider: { _ in buffer },
            onStateChange: { _ in },
            onRuntimeRecordChange: { _, _ in }
        )

        let svc = makeService()
        await adapter.startLogStream(service: svc)
        try? await Task.sleep(nanoseconds: 150_000_000)
        let lines = await buffer.snapshot().map(\.text)
        #expect(lines.contains("server booted"))

        await adapter.stopLogStream(service: svc)
    }

    @Test("Supports installedModels, loadModel, and deleteModel including on external Ollama")
    func installedLoadAndDeleteModels() async throws {
        let (base, paths, env) = try makeTempEnv()
        defer { try? FileManager.default.removeItem(at: base) }

        let tagsJSON = """
        {
          "models": [
            {
              "name": "llama3.2:3b",
              "size": 2019393189,
              "modified_at": "2026-12-27T10:00:00Z",
              "digest": "sha256:abc123",
              "details": {
                "parameter_size": "3.2B",
                "quantization_level": "Q4_K_M"
              }
            }
          ]
        }
        """

        let transport = MockHTTPTransport { req in
            switch (req.httpMethod, req.url?.path) {
            case ("GET", "/api/tags"):
                return (Data(tagsJSON.utf8), httpResponse(url: req.url!, status: 200))
            case ("POST", "/api/generate"):
                return (Data(#"{"done":true}"#.utf8), httpResponse(url: req.url!, status: 200))
            case ("DELETE", "/api/delete"):
                return (Data(), httpResponse(url: req.url!, status: 200))
            default:
                return (Data(), httpResponse(url: req.url!, status: 404))
            }
        }

        let adapter = OllamaAdapter(
            shellEnv: env,
            paths: paths,
            transport: transport,
            logBufferProvider: { LogRingBuffer(serviceId: $0) },
            onStateChange: { _ in },
            onRuntimeRecordChange: { _, _ in }
        )
        let svc = makeService()

        // Mark service as external first and verify HTTP model ops still succeed.
        let started = try await adapter.start(service: svc)
        #expect(started.external == true)

        let installed = try await adapter.installedModels(service: svc)
        #expect(installed.count == 1)
        #expect(installed[0].name == "llama3.2:3b")
        #expect(installed[0].sizeBytes == 2_019_393_189)
        #expect(installed[0].modifiedAt == "2026-12-27T10:00:00Z")
        #expect(installed[0].digest == "sha256:abc123")
        #expect(installed[0].parameterSize == "3.2B")
        #expect(installed[0].quantizationLevel == "Q4_K_M")

        try await adapter.loadModel(service: svc, model: "llama3.2:3b")
        try await adapter.deleteModel(service: svc, model: "llama3.2:3b")

        let recorded = await transport.requests
        let loadReq = try #require(recorded.first(where: { $0.method == "POST" && $0.path == "/api/generate" }))
        #expect(loadReq.timeout == 60.0)
        let loadJSON = try JSONSerialization.jsonObject(with: try #require(loadReq.body)) as? [String: Any]
        #expect(loadJSON?["model"] as? String == "llama3.2:3b")
        #expect(loadJSON?["keep_alive"] as? String == "5m")
        #expect(loadJSON?["stream"] as? Bool == false)

        let deleteReq = try #require(recorded.first(where: { $0.method == "DELETE" && $0.path == "/api/delete" }))
        #expect(deleteReq.timeout == 15.0)
        let deleteJSON = try JSONSerialization.jsonObject(with: try #require(deleteReq.body)) as? [String: Any]
        #expect(deleteJSON?["name"] as? String == "llama3.2:3b")
    }

    @Test("Streams NDJSON pull progress and deduplicates concurrent pulls with ERR_OPERATION_IN_PROGRESS")
    func pullProgressAndDeduplication() async throws {
        let (base, paths, env) = try makeTempEnv()
        defer { try? FileManager.default.removeItem(at: base) }

        actor ProgressCollector {
            var events: [OllamaPullProgressEvent] = []
            func append(_ event: OllamaPullProgressEvent) { events.append(event) }
        }
        let collector = ProgressCollector()

        let transport = MockHTTPTransport(
            handler: { req in (Data(), httpResponse(url: req.url!, status: 200)) },
            streamHandler: { req in
                let stream = AsyncThrowingStream<String, Error> { continuation in
                    Task {
                        continuation.yield(#"{"status":"pulling manifest"}"#)
                        try? await Task.sleep(nanoseconds: 80_000_000)
                        continuation.yield(#"{"status":"downloading","completed":50,"total":100}"#)
                        try? await Task.sleep(nanoseconds: 50_000_000)
                        continuation.yield(#"{"status":"success"}"#)
                        continuation.finish()
                    }
                }
                return (stream, httpResponse(url: req.url!, status: 200))
            }
        )

        let adapter = OllamaAdapter(
            shellEnv: env,
            paths: paths,
            transport: transport,
            logBufferProvider: { LogRingBuffer(serviceId: $0) },
            onStateChange: { _ in },
            onRuntimeRecordChange: { _, _ in },
            onPullProgress: { event in await collector.append(event) }
        )
        let svc = makeService()

        let resp = try await adapter.pullModel(service: svc, model: "llama3.2:3b")
        #expect(resp.accepted == true)
        #expect(resp.model == "llama3.2:3b")

        // Duplicate pull while active must be rejected with ERR_OPERATION_IN_PROGRESS.
        do {
            _ = try await adapter.pullModel(service: svc, model: "llama3.2:3b")
            Issue.record("Expected ERR_OPERATION_IN_PROGRESS for duplicate pull")
        } catch let error as IPCErrorPayload {
            #expect(error.code == .operationInProgress)
        }

        try? await Task.sleep(nanoseconds: 300_000_000)

        let events = await collector.events
        let manifestEvent = try #require(events.first(where: { $0.status == "pulling manifest" }))
        #expect(manifestEvent.done == false)
        let downloadEvent = try #require(events.first(where: { $0.status == "downloading" }))
        #expect(downloadEvent.completedBytes == 50)
        #expect(downloadEvent.totalBytes == 100)
        #expect(events.last?.status == "success")
        #expect(events.last?.done == true)
        #expect(events.last?.error == nil)

        // Verify pull request body.
        let pullReq = try #require(await transport.requests.first(where: { $0.path == "/api/pull" }))
        #expect(pullReq.method == "POST")
        let pullJSON = try JSONSerialization.jsonObject(with: try #require(pullReq.body)) as? [String: Any]
        #expect(pullJSON?["name"] as? String == "llama3.2:3b")
        #expect(pullJSON?["stream"] as? Bool == true)
    }

    @Test("Emits error progress event when /api/pull returns error JSON line")
    func pullErrorPropagation() async throws {
        let (base, paths, env) = try makeTempEnv()
        defer { try? FileManager.default.removeItem(at: base) }

        actor ProgressCollector {
            var events: [OllamaPullProgressEvent] = []
            func append(_ event: OllamaPullProgressEvent) { events.append(event) }
        }
        let collector = ProgressCollector()

        let transport = MockHTTPTransport(
            handler: { req in (Data(), httpResponse(url: req.url!, status: 200)) },
            streamHandler: { req in
                let stream = AsyncThrowingStream<String, Error> { continuation in
                    continuation.yield(#"{"error":"pull model manifest: file does not exist"}"#)
                    continuation.finish()
                }
                return (stream, httpResponse(url: req.url!, status: 200))
            }
        )

        let adapter = OllamaAdapter(
            shellEnv: env,
            paths: paths,
            transport: transport,
            logBufferProvider: { LogRingBuffer(serviceId: $0) },
            onStateChange: { _ in },
            onRuntimeRecordChange: { _, _ in },
            onPullProgress: { event in await collector.append(event) }
        )

        _ = try await adapter.pullModel(service: makeService(), model: "missing:latest")
        try? await Task.sleep(nanoseconds: 150_000_000)

        let last = try #require(await collector.events.last)
        #expect(last.done == true)
        #expect(last.error == "pull model manifest: file does not exist")
    }

    @Test("loadModel falls back to /api/embed for embedding-only models")
    func loadEmbeddingModelFallback() async throws {
        let (base, paths, env) = try makeTempEnv()
        defer { try? FileManager.default.removeItem(at: base) }

        let transport = MockHTTPTransport { req in
            switch (req.httpMethod, req.url?.path) {
            case ("POST", "/api/generate"):
                let err = #"{"error":"\"nomic-embed-text:latest\" does not support generate"}"#
                return (Data(err.utf8), httpResponse(url: req.url!, status: 400))
            case ("POST", "/api/embed"):
                return (Data(#"{"model":"nomic-embed-text:latest","embeddings":[]}"#.utf8), httpResponse(url: req.url!, status: 200))
            default:
                return (Data(), httpResponse(url: req.url!, status: 404))
            }
        }

        let adapter = OllamaAdapter(
            shellEnv: env,
            paths: paths,
            transport: transport,
            logBufferProvider: { LogRingBuffer(serviceId: $0) },
            onStateChange: { _ in },
            onRuntimeRecordChange: { _, _ in }
        )

        try await adapter.loadModel(service: makeService(), model: "nomic-embed-text:latest")

        let recorded = await transport.requests
        #expect(recorded.count == 2)
        #expect(recorded[0].path == "/api/generate")
        #expect(recorded[1].path == "/api/embed")
        #expect(recorded[1].timeout == 60.0)
        let embedJSON = try JSONSerialization.jsonObject(with: try #require(recorded[1].body)) as? [String: Any]
        #expect(embedJSON?["model"] as? String == "nomic-embed-text:latest")
        #expect(embedJSON?["input"] as? String == "")
        #expect(embedJSON?["keep_alive"] as? String == "5m")
    }
}
