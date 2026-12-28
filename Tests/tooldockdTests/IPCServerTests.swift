import Darwin
import Foundation
import Testing
import ToolDockCore
@testable import tooldockd

private actor StubPodmanAdapter: PodmanAdapterProtocol {
    var stopLogStreamCount = 0
    var startLogStreamCount = 0

    func machineState() async -> PodmanMachineState { .running }
    func discoverContainers() async throws -> DiscoverPodmanContainersResponse {
        DiscoverPodmanContainersResponse(machineRunning: true, containers: [])
    }
    func inspectContainer(service: ServiceDefinition) async throws -> ContainerInspectResponse {
        ContainerInspectResponse(
            machineRunning: true,
            inspect: ContainerInspectInfo(
                containerId: "0123456789abcdef",
                image: "postgres:16",
                state: "running",
                ports: [ContainerPortMapping(containerPort: "5432", proto: "tcp", hostIp: "127.0.0.1", hostPort: "5432")],
                mounts: [ContainerMount(type: "volume", source: "/data", destination: "/var/lib/postgresql/data", rw: true)]
            )
        )
    }
    func startMachine() async throws -> PodmanMachineState {
        try? await Task.sleep(nanoseconds: 50_000_000)
        return .running
    }
    func stopMachine() async throws -> PodmanMachineState {
        try? await Task.sleep(nanoseconds: 50_000_000)
        return .stopped
    }
    func reconcile(services: [ServiceDefinition]) async -> [ServiceState] {
        services.map { .stopped(serviceId: $0.id) }
    }
    func start(service: ServiceDefinition) async throws -> ServiceState {
        ServiceState(serviceId: service.id, status: .running)
    }
    func stop(service: ServiceDefinition) async throws -> ServiceState {
        .stopped(serviceId: service.id)
    }
    func restart(service: ServiceDefinition) async throws -> ServiceState {
        ServiceState(serviceId: service.id, status: .running)
    }
    func inspect(service: ServiceDefinition) async -> ServiceState {
        .stopped(serviceId: service.id)
    }
    func startLogStream(service: ServiceDefinition) async {
        startLogStreamCount += 1
    }
    func stopLogStream(service: ServiceDefinition) async {
        stopLogStreamCount += 1
    }
}

private actor StubCommandAdapter: CommandAdapterProtocol {
    func start(service: ServiceDefinition) async throws -> ServiceState {
        ServiceState(serviceId: service.id, status: .running)
    }
    func stop(service: ServiceDefinition) async throws -> ServiceState {
        .stopped(serviceId: service.id)
    }
    func restart(service: ServiceDefinition) async throws -> ServiceState {
        ServiceState(serviceId: service.id, status: .running)
    }
    func inspect(service: ServiceDefinition) async -> ServiceState {
        .stopped(serviceId: service.id)
    }
    func stopAllManaged(gracePeriod: TimeInterval) async {}
}

private actor StubOllamaAdapter: OllamaAdapterProtocol {
    var deletedModels: [String] = []
    var loadedModelNames: [String] = []
    var onPullProgress: (@Sendable (OllamaPullProgressEvent) async -> Void)?

    func setPullProgressHandler(_ handler: @escaping @Sendable (OllamaPullProgressEvent) async -> Void) {
        self.onPullProgress = handler
    }

    func start(service: ServiceDefinition) async throws -> ServiceState {
        ServiceState(serviceId: service.id, status: .running)
    }
    func stop(service: ServiceDefinition) async throws -> ServiceState {
        .stopped(serviceId: service.id)
    }
    func restart(service: ServiceDefinition) async throws -> ServiceState {
        ServiceState(serviceId: service.id, status: .running)
    }
    func inspect(service: ServiceDefinition) async -> ServiceState {
        .stopped(serviceId: service.id)
    }
    func loadedModels(service: ServiceDefinition) async throws -> [LoadedOllamaModel] { [] }
    func installedModels(service: ServiceDefinition) async throws -> [InstalledOllamaModel] {
        [InstalledOllamaModel(name: "llama3.2:3b", sizeBytes: 2_000_000_000, parameterSize: "3.2B", quantizationLevel: "Q4_K_M")]
    }
    func pullModel(service: ServiceDefinition, model: String) async throws -> OllamaPullModelResponse {
        if let handler = onPullProgress {
            Task {
                await handler(OllamaPullProgressEvent(
                    serviceId: service.id,
                    model: model,
                    status: "success",
                    completedBytes: 100,
                    totalBytes: 100,
                    done: true
                ))
            }
        }
        return OllamaPullModelResponse(accepted: true, model: model)
    }
    func loadModel(service: ServiceDefinition, model: String) async throws {
        loadedModelNames.append(model)
    }
    func unloadModel(service: ServiceDefinition, model: String) async throws {}
    func deleteModel(service: ServiceDefinition, model: String) async throws {
        deletedModels.append(model)
    }
    func stopAllManaged(gracePeriod: TimeInterval) async {}
}

@Suite("IPCServerTests")
struct IPCServerTests {
    private func makeShortSocketDir() throws -> URL {
        // Keep socket path well under macOS 104-byte sun_path limit.
        let dir = URL(fileURLWithPath: "/tmp/td-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeServer(
        socketDir: URL,
        services: [ServiceDefinition] = [],
        maxFrameBytes: Int = IPCConstants.maxFrameBytes
    ) async throws -> (IPCServer, Supervisor, StubPodmanAdapter, StubOllamaAdapter) {
        let paths = ToolDockPaths(baseDirectory: socketDir, appGroupContainer: socketDir)
        let store = ConfigStore(paths: paths)
        let config = ConfigFile(services: services)
        try await store.saveConfig(config)

        let podman = StubPodmanAdapter()
        let ollama = StubOllamaAdapter()
        let supervisor = Supervisor(
            paths: paths,
            configStore: store,
            initialConfig: config,
            commandAdapter: StubCommandAdapter(),
            podmanAdapter: podman,
            ollamaAdapter: ollama,
            checkWorkingDirectoryExists: false,
            logRotationHandler: { _ in }
        )
        await ollama.setPullProgressHandler { event in
            await supervisor.handleOllamaPullProgress(event)
        }
        let server = IPCServer(
            socketPath: paths.socketPath,
            supervisor: supervisor,
            maxFrameBytes: maxFrameBytes
        )
        await supervisor.setEventHandlers(
            onBroadcastEvent: { env in server.broadcast(env) },
            onClientLogEvent: { clientID, entry in
                if let env = try? IPCEnvelope.event(name: .logLine, payload: entry) {
                    server.sendEvent(env, to: clientID)
                }
            }
        )
        return (server, supervisor, podman, ollama)
    }

    @Test("Binds with 0600 permissions, replaces stale sockets, and routes start_podman_machine")
    func permissionsStaleReplacementAndRPCs() async throws {
        let dir = try makeShortSocketDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let socketPath = dir.appendingPathComponent("td.sock").path

        // Create a stale socket file (bound but closed).
        let staleFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        var addr = try UnixSocketSupport.makeSockAddrUn(path: socketPath)
        _ = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(staleFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        _ = Darwin.close(staleFD)
        #expect(FileManager.default.fileExists(atPath: socketPath))

        let (server, _, _, _) = try await makeServer(socketDir: dir)
        try server.start()
        defer { server.stop() }

        let attrs = try FileManager.default.attributesOfItem(atPath: socketPath)
        let mode = try #require(attrs[.posixPermissions] as? NSNumber).intValue & 0o777
        #expect(mode == 0o600)

        let client = IPCSocketClient(socketPath: socketPath)
        let list: ListServicesResponse = try await client.sendRequest(name: .listServices)
        #expect(list.services.isEmpty)

        let startVM: StartPodmanMachineResponse = try await client.sendRequest(name: .startPodmanMachine)
        #expect(startVM.state == .starting)
        try? await Task.sleep(nanoseconds: 150_000_000)
        let refreshed: ListServicesResponse = try await client.sendRequest(name: .listServices)
        #expect(refreshed.podmanMachineState == .running)
    }

    @Test("Rejects frames exceeding maxFrameBytes with ERR_FRAME_TOO_LARGE and closes connection")
    func frameTooLargeRejection() async throws {
        let dir = try makeShortSocketDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let (server, _, _, _) = try await makeServer(socketDir: dir, maxFrameBytes: IPCConstants.maxFrameBytes)
        try server.start()
        defer { server.stop() }

        let socketPath = dir.appendingPathComponent("td.sock").path
        let fd = try UnixSocketSupport.connect(path: socketPath, timeout: 3.0)
        defer { _ = Darwin.close(fd) }

        // Write > 1 MB line.
        let oversized = Data(repeating: 0x61, count: IPCConstants.maxFrameBytes + 128) + Data([0x0A])
        try UnixSocketSupport.writeAll(fd: fd, data: oversized)

        var responseData = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = Darwin.read(fd, &buf, buf.count)
            if n <= 0 { break }
            responseData.append(contentsOf: buf[0..<n])
            if responseData.contains(0x0A) { break }
        }

        let envelope = try IPCFraming.decodeEnvelope(from: responseData)
        #expect(envelope.ok == false)
        #expect(envelope.error?.code == .frameTooLarge)
    }

    @Test("Auto-unsubscribes disconnected clients so lazy log streams stop")
    func autoUnsubscribeOnDisconnect() async throws {
        let dir = try makeShortSocketDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let podmanSvc = ServiceDefinition(
            id: "pg",
            name: "PG",
            type: .podman,
            spec: .podman(PodmanSpec(containerName: "pg"))
        )
        let (server, _, podman, _) = try await makeServer(socketDir: dir, services: [podmanSvc])
        try server.start()
        defer { server.stop() }

        let client = IPCSocketClient(socketPath: dir.appendingPathComponent("td.sock").path)
        let conn = try client.connectStream()
        let req = try IPCEnvelope.request(
            id: "sub-1",
            name: .subscribeLogs,
            payload: ServiceIDRequest(serviceId: "pg")
        )
        try conn.send(req)

        var gotResponse = false
        for try await env in conn.lines() {
            if env.type == .response && env.id == "sub-1" {
                gotResponse = (env.ok == true)
                break
            }
        }
        #expect(gotResponse)
        #expect(await podman.startLogStreamCount == 1)

        // Disconnect client -> server must trigger stopLogStream automatically.
        conn.close()
        try? await Task.sleep(nanoseconds: 250_000_000)
        #expect(await podman.stopLogStreamCount == 1)
    }

    @Test("Fails fast with ENAMETOOLONG when socket path is >= 104 bytes")
    func longSocketPathRejected() async throws {
        let dir = try makeShortSocketDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let longName = String(repeating: "a", count: 105) + ".sock"
        let longPath = dir.appendingPathComponent(longName).path
        let (server, _, _, _) = try await makeServer(socketDir: dir)
        _ = server

        let paths = ToolDockPaths(baseDirectory: dir, appGroupContainer: dir)
        let store = ConfigStore(paths: paths)
        let sup = Supervisor(
            paths: paths,
            configStore: store,
            initialConfig: ConfigFile(),
            commandAdapter: StubCommandAdapter(),
            podmanAdapter: StubPodmanAdapter(),
            ollamaAdapter: StubOllamaAdapter()
        )
        let longServer = IPCServer(socketPath: longPath, supervisor: sup)

        do {
            try longServer.start()
            Issue.record("Expected pathTooLong error")
        } catch let error as IPCSocketError {
            if case .pathTooLong(let reported, _, let maxBytes) = error {
                #expect(reported == longPath)
                #expect(maxBytes == 104)
            } else {
                Issue.record("Unexpected IPCSocketError: \(error)")
            }
        }
    }

    @Test("Routes Ollama model-management RPCs and broadcasts ollama_pull_progress")
    func ollamaModelManagementRPCs() async throws {
        let dir = try makeShortSocketDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let ollamaSvc = ServiceDefinition(
            id: "ollama",
            name: "Ollama",
            type: .ollama,
            port: 11434,
            spec: .ollama(OllamaSpec())
        )
        let (server, _, _, ollama) = try await makeServer(socketDir: dir, services: [ollamaSvc])
        try server.start()
        defer { server.stop() }

        let client = IPCSocketClient(socketPath: dir.appendingPathComponent("td.sock").path)
        let conn = try client.connectStream()
        defer { conn.close() }

        let installed: OllamaInstalledModelsResponse = try await client.sendRequest(
            name: .ollamaInstalledModels,
            payload: ServiceIDRequest(serviceId: "ollama")
        )
        #expect(installed.models.count == 1)
        #expect(installed.models[0].name == "llama3.2:3b")

        let loadResp: OllamaLoadModelResponse = try await client.sendRequest(
            name: .ollamaLoadModel,
            payload: OllamaModelActionRequest(serviceId: "ollama", model: "llama3.2:3b")
        )
        #expect(loadResp.loaded == true)
        #expect(await ollama.loadedModelNames == ["llama3.2:3b"])

        let deleteResp: OllamaDeleteModelResponse = try await client.sendRequest(
            name: .ollamaDeleteModel,
            payload: OllamaModelActionRequest(serviceId: "ollama", model: "llama3.2:3b")
        )
        #expect(deleteResp.deleted == true)
        #expect(await ollama.deletedModels == ["llama3.2:3b"])

        let pullReq = try IPCEnvelope.request(
            id: "pull-1",
            name: .ollamaPullModel,
            payload: OllamaModelActionRequest(serviceId: "ollama", model: "qwen2.5:3b")
        )
        try conn.send(pullReq)

        var sawAccepted = false
        var sawProgress = false
        for try await env in conn.lines() {
            if env.type == .response && env.id == "pull-1" {
                let decoded = try env.decodeResult(OllamaPullModelResponse.self)
                sawAccepted = decoded.accepted && decoded.model == "qwen2.5:3b"
            } else if env.type == .event && env.eventName == .ollamaPullProgress {
                let progress = try env.decodePayload(OllamaPullProgressEvent.self)
                if progress.serviceId == "ollama" && progress.model == "qwen2.5:3b" && progress.done {
                    sawProgress = true
                }
            }
            if sawAccepted && sawProgress { break }
        }
        #expect(sawAccepted)
        #expect(sawProgress)
    }

    @Test("Routes inspect_container and stop_podman_machine round-trips")
    func inspectContainerAndStopMachineRPCs() async throws {
        let dir = try makeShortSocketDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let podmanSvc = ServiceDefinition(
            id: "pg",
            name: "PG",
            type: .podman,
            spec: .podman(PodmanSpec(containerName: "pg"))
        )
        let (server, _, _, _) = try await makeServer(socketDir: dir, services: [podmanSvc])
        try server.start()
        defer { server.stop() }

        let client = IPCSocketClient(socketPath: dir.appendingPathComponent("td.sock").path)

        let inspectResp: ContainerInspectResponse = try await client.sendRequest(
            name: .inspectContainer,
            payload: ServiceIDRequest(serviceId: "pg")
        )
        #expect(inspectResp.machineRunning == true)
        #expect(inspectResp.inspect?.containerId == "0123456789abcdef")
        #expect(inspectResp.inspect?.image == "postgres:16")
        #expect(inspectResp.inspect?.ports.first?.hostPort == "5432")
        #expect(inspectResp.inspect?.mounts.first?.destination == "/var/lib/postgresql/data")

        let stopVM: StartPodmanMachineResponse = try await client.sendRequest(name: .stopPodmanMachine)
        #expect(stopVM.state == .stopping)
        try? await Task.sleep(nanoseconds: 150_000_000)
        let refreshed: ListServicesResponse = try await client.sendRequest(name: .listServices)
        #expect(refreshed.podmanMachineState == .stopped)
    }
}
