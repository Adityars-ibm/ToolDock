import Foundation
import Testing
import ToolDockCore
@testable import tooldockd

private actor FakeCommandAdapter: CommandAdapterProtocol {
    var activeCount = 0
    var maxConcurrent = 0
    var startDelay: TimeInterval = 0.08
    var stopDelay: TimeInterval = 0.0
    var stopAllCalled = false
    var startedIDs: [String] = []
    var stoppedIDs: [String] = []

    func setStartDelay(_ delay: TimeInterval) { startDelay = delay }
    func setStopDelay(_ delay: TimeInterval) { stopDelay = delay }

    func start(service: ServiceDefinition) async throws -> ServiceState {
        activeCount += 1
        maxConcurrent = max(maxConcurrent, activeCount)
        startedIDs.append(service.id)
        if startDelay > 0 {
            try? await Task.sleep(nanoseconds: UInt64(startDelay * 1_000_000_000))
        }
        activeCount -= 1
        return ServiceState(serviceId: service.id, status: .running, pid: 100)
    }

    func stop(service: ServiceDefinition) async throws -> ServiceState {
        if stopDelay > 0 {
            try? await Task.sleep(nanoseconds: UInt64(stopDelay * 1_000_000_000))
        }
        stoppedIDs.append(service.id)
        return .stopped(serviceId: service.id, exitCode: 0)
    }

    func restart(service: ServiceDefinition) async throws -> ServiceState {
        _ = try await stop(service: service)
        return try await start(service: service)
    }

    func inspect(service: ServiceDefinition) async -> ServiceState {
        .stopped(serviceId: service.id)
    }

    func stopAllManaged(gracePeriod: TimeInterval) async {
        stopAllCalled = true
    }
}

private actor FakePodmanAdapter: PodmanAdapterProtocol {
    var vmState: PodmanMachineState = .stopped
    var stopCalls = 0
    var startMachineCalls = 0
    var stopMachineCalls = 0
    var inspectContainerCalls = 0
    var stopLogStreamIDs: [String] = []
    var inspectResult = ContainerInspectResponse(machineRunning: true, inspect: nil)

    func setVMState(_ state: PodmanMachineState) { vmState = state }
    func setInspectResult(_ result: ContainerInspectResponse) { inspectResult = result }

    func machineState() async -> PodmanMachineState { vmState }

    func discoverContainers() async throws -> DiscoverPodmanContainersResponse {
        DiscoverPodmanContainersResponse(machineRunning: vmState == .running, containers: [])
    }

    func inspectContainer(service: ServiceDefinition) async throws -> ContainerInspectResponse {
        inspectContainerCalls += 1
        return inspectResult
    }

    func startMachine() async throws -> PodmanMachineState {
        startMachineCalls += 1
        try? await Task.sleep(nanoseconds: 50_000_000)
        vmState = .running
        return .running
    }

    func stopMachine() async throws -> PodmanMachineState {
        stopMachineCalls += 1
        try? await Task.sleep(nanoseconds: 60_000_000)
        vmState = .stopped
        return .stopped
    }

    func reconcile(services: [ServiceDefinition]) async -> [ServiceState] {
        services.map { .stopped(serviceId: $0.id) }
    }

    func start(service: ServiceDefinition) async throws -> ServiceState {
        vmState = .running
        return ServiceState(serviceId: service.id, status: .running)
    }

    func stop(service: ServiceDefinition) async throws -> ServiceState {
        stopCalls += 1
        return .stopped(serviceId: service.id)
    }

    func restart(service: ServiceDefinition) async throws -> ServiceState {
        ServiceState(serviceId: service.id, status: .running)
    }

    func inspect(service: ServiceDefinition) async -> ServiceState {
        .stopped(serviceId: service.id)
    }

    func stopLogStream(service: ServiceDefinition) async {
        stopLogStreamIDs.append(service.id)
    }
}

private actor FakeOllamaAdapter: OllamaAdapterProtocol {
    var stopAllCalled = false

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

    func loadedModels(service: ServiceDefinition) async throws -> [LoadedOllamaModel] {
        [LoadedOllamaModel(name: "qwen", sizeBytes: 10, sizeVramBytes: 10)]
    }

    func installedModels(service: ServiceDefinition) async throws -> [InstalledOllamaModel] {
        [InstalledOllamaModel(name: "qwen:latest", sizeBytes: 100)]
    }

    func pullModel(service: ServiceDefinition, model: String) async throws -> OllamaPullModelResponse {
        OllamaPullModelResponse(accepted: true, model: model)
    }

    func loadModel(service: ServiceDefinition, model: String) async throws {}

    func unloadModel(service: ServiceDefinition, model: String) async throws {}

    func deleteModel(service: ServiceDefinition, model: String) async throws {}

    func stopAllManaged(gracePeriod: TimeInterval) async {
        stopAllCalled = true
    }
}

private actor KilledGroups {
    var pgids: [Int32] = []
    func record(_ pgid: Int32) { pgids.append(pgid) }
}

@Suite("SupervisorTests")
struct SupervisorTests {
    private func makeFixture(
        services: [ServiceDefinition],
        removeTimeouts: Supervisor.RemoveTimeouts = .default,
        daemonStartupTvSec: UInt64 = 1000,
        bootTime: UInt64? = 500,
        pidsInGroup: @escaping @Sendable (Int32) -> [Int32] = { _ in [] },
        processStartTime: @escaping @Sendable (Int32) -> UInt64? = { _ in nil },
        killedGroups: KilledGroups = KilledGroups()
    ) async throws -> (URL, ToolDockPaths, ConfigStore, FakeCommandAdapter, FakePodmanAdapter, FakeOllamaAdapter, Supervisor) {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("tooldock-sup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let paths = ToolDockPaths(baseDirectory: base)
        let store = ConfigStore(paths: paths)
        let config = ConfigFile(services: services)
        try await store.saveConfig(config)

        let cmd = FakeCommandAdapter()
        let podman = FakePodmanAdapter()
        let ollama = FakeOllamaAdapter()

        let supervisor = Supervisor(
            paths: paths,
            configStore: store,
            initialConfig: config,
            commandAdapter: cmd,
            podmanAdapter: podman,
            ollamaAdapter: ollama,
            checkWorkingDirectoryExists: false,
            removeTimeouts: removeTimeouts,
            daemonStartupTvSec: daemonStartupTvSec,
            bootTimeProvider: { bootTime },
            pidsInGroupProvider: pidsInGroup,
            processStartTimeProvider: processStartTime,
            terminateGroupHandler: { pgid, _ in await killedGroups.record(pgid) },
            logRotationHandler: { _ in }
        )
        return (base, paths, store, cmd, podman, ollama, supervisor)
    }

    private func makeCmd(_ id: String, autoStart: Bool = false) -> ServiceDefinition {
        ServiceDefinition(
            id: id,
            name: id,
            type: .command,
            autoStart: autoStart,
            spec: .command(CommandSpec(shellCommand: "sleep 1", cwd: "/tmp"))
        )
    }

    @Test("Shared 5-launch semaphore caps concurrent command starts across auto-start and start_service")
    func sharedCommandSemaphore() async throws {
        let services = (1...8).map { makeCmd("svc-\($0)", autoStart: $0 <= 4) }
        let (base, paths, _, cmd, _, _, supervisor) = try await makeFixture(services: services)
        defer { try? FileManager.default.removeItem(at: base) }

        await supervisor.startAutoStartServices()
        for i in 5...8 {
            _ = try await supervisor.startService(serviceId: "svc-\(i)")
        }

        try? await Task.sleep(nanoseconds: 500_000_000)

        let peak = await cmd.maxConcurrent
        #expect(peak <= 5)
        #expect(await cmd.startedIDs.count == 8)

        // Verify widget snapshot includes autoStart.
        let snapData = try Data(contentsOf: paths.widgetSnapshotFile)
        let snap = try JSONDecoder().decode(WidgetSnapshot.self, from: snapData)
        let s1 = try #require(snap.services.first(where: { $0.id == "svc-1" }))
        let s8 = try #require(snap.services.first(where: { $0.id == "svc-8" }))
        #expect(s1.autoStart == true)
        #expect(s8.autoStart == false)
    }

    @Test("Returns ERR_OPERATION_IN_PROGRESS on overlapping start requests")
    func overlappingOperationLock() async throws {
        let (base, _, _, _, _, _, supervisor) = try await makeFixture(services: [makeCmd("one")])
        defer { try? FileManager.default.removeItem(at: base) }

        let first = try await supervisor.startService(serviceId: "one")
        #expect(first.state.status == .starting)

        do {
            _ = try await supervisor.startService(serviceId: "one")
            Issue.record("Expected ERR_OPERATION_IN_PROGRESS")
        } catch let error as IPCErrorPayload {
            #expect(error.code == .operationInProgress)
        }
    }

    @Test("update_service while running flags restartRequired without stopping")
    func updateServiceSetsRestartRequired() async throws {
        let svc = makeCmd("web")
        let (base, _, _, _, _, _, supervisor) = try await makeFixture(services: [svc])
        defer { try? FileManager.default.removeItem(at: base) }

        _ = try await supervisor.startService(serviceId: "web")
        try? await Task.sleep(nanoseconds: 200_000_000)

        var updated = svc
        updated.name = "Web Renamed"
        let response = try await supervisor.updateService(UpdateServiceRequest(service: updated))
        #expect(response.restartRequired == true)
        #expect(response.state.status == .running)
        #expect(response.service.name == "Web Renamed")
    }

    @Test("remove_service enforces stop timeout and preserves config on failure")
    func removeServiceTimeoutPreservesConfig() async throws {
        #expect(Supervisor.RemoveTimeouts.default.command == 10.0)
        #expect(Supervisor.RemoveTimeouts.default.ollama == 10.0)
        #expect(Supervisor.RemoveTimeouts.default.podman == 35.0)

        let svc = makeCmd("slow")
        let (base, _, store, cmd, _, _, supervisor) = try await makeFixture(
            services: [svc],
            removeTimeouts: Supervisor.RemoveTimeouts(command: 0.15, ollama: 0.15, podman: 0.3)
        )
        defer { try? FileManager.default.removeItem(at: base) }

        await cmd.setStartDelay(0.01)
        await cmd.setStopDelay(1.0)
        _ = try await supervisor.startService(serviceId: "slow")
        try? await Task.sleep(nanoseconds: 100_000_000)

        do {
            _ = try await supervisor.removeService(serviceId: "slow")
            Issue.record("Expected ERR_INTERNAL on stop timeout")
        } catch let error as IPCErrorPayload {
            #expect(error.code == .internal)
        }

        // Service MUST still be in config.
        let reloaded = try await store.loadConfig()
        #expect(reloaded.services.contains(where: { $0.id == "slow" }))
    }

    @Test("Crash-orphan cleanup discards prior-boot records and enforces startTimeTvSec bounds")
    func crashOrphanCleanup() async throws {
        // Case 1: bootTime mismatch -> nothing killed
        let killedMismatch = KilledGroups()
        let (base1, _, store1, _, _, _, sup1) = try await makeFixture(
            services: [],
            daemonStartupTvSec: 1000,
            bootTime: 999,
            pidsInGroup: { _ in [10] },
            processStartTime: { _ in 900 },
            killedGroups: killedMismatch
        )
        defer { try? FileManager.default.removeItem(at: base1) }

        try await store1.saveRuntimeState(RuntimeStateFile(
            bootTimeTvSec: 500, // old boot
            records: [RuntimeStateRecord(serviceId: "a", pgid: 10, startTimeTvSec: 900)]
        ))
        await sup1.cleanupOrphans()
        #expect(await killedMismatch.pgids.isEmpty)

        // Case 2: same boot -> only matching [startTimeTvSec - 2, daemonStartupTvSec] killed
        let killedSameBoot = KilledGroups()
        let (base2, _, store2, _, _, _, sup2) = try await makeFixture(
            services: [],
            daemonStartupTvSec: 1000,
            bootTime: 500,
            pidsInGroup: { pgid in [pgid] },
            processStartTime: { pid in
                switch pid {
                case 10: return 898 // exactly startTime(900) - 2 -> MATCH
                case 20: return 897 // too old -> NO MATCH
                case 30: return 1001 // newer than daemonStartupTvSec -> NO MATCH
                default: return nil
                }
            },
            killedGroups: killedSameBoot
        )
        defer { try? FileManager.default.removeItem(at: base2) }

        try await store2.saveRuntimeState(RuntimeStateFile(
            bootTimeTvSec: 500,
            records: [
                RuntimeStateRecord(serviceId: "match", pgid: 10, startTimeTvSec: 900),
                RuntimeStateRecord(serviceId: "too-old", pgid: 20, startTimeTvSec: 900),
                RuntimeStateRecord(serviceId: "reused-after-boot", pgid: 30, startTimeTvSec: 900)
            ]
        ))
        await sup2.cleanupOrphans()
        #expect(await killedSameBoot.pgids == [10])
    }

    @Test("Graceful shutdown stops command and ollama but leaves podman containers running")
    func gracefulShutdown() async throws {
        let podmanSvc = ServiceDefinition(
            id: "pg",
            name: "PG",
            type: .podman,
            spec: .podman(PodmanSpec(containerName: "pg"))
        )
        let (base, _, _, cmd, podman, ollama, supervisor) = try await makeFixture(
            services: [makeCmd("c1"), podmanSvc]
        )
        defer { try? FileManager.default.removeItem(at: base) }

        await supervisor.shutdown()
        #expect(await cmd.stopAllCalled == true)
        #expect(await ollama.stopAllCalled == true)
        #expect(await podman.stopCalls == 0)
    }

    @Test("inspectContainer validates service existence and type")
    func inspectContainerValidation() async throws {
        let podmanSvc = ServiceDefinition(
            id: "pg",
            name: "PG",
            type: .podman,
            spec: .podman(PodmanSpec(containerName: "pg"))
        )
        let (base, _, _, _, podman, _, supervisor) = try await makeFixture(
            services: [makeCmd("c1"), podmanSvc]
        )
        defer { try? FileManager.default.removeItem(at: base) }

        do {
            _ = try await supervisor.inspectContainer(serviceId: "missing")
            Issue.record("Expected ERR_NOT_FOUND")
        } catch let error as IPCErrorPayload {
            #expect(error.code == .notFound)
        }

        do {
            _ = try await supervisor.inspectContainer(serviceId: "c1")
            Issue.record("Expected ERR_VALIDATION")
        } catch let error as IPCErrorPayload {
            #expect(error.code == .validation)
        }

        let expected = ContainerInspectResponse(
            machineRunning: true,
            inspect: ContainerInspectInfo(containerId: "abc", image: "postgres:16", state: "running")
        )
        await podman.setInspectResult(expected)
        let actual = try await supervisor.inspectContainer(serviceId: "pg")
        #expect(actual == expected)
        #expect(await podman.inspectContainerCalls == 1)
    }

    @Test("stopPodmanMachine is non-blocking, deduplicates concurrent calls, emits events, and reconciles podman services")
    func stopPodmanMachineLifecycle() async throws {
        let pg = ServiceDefinition(
            id: "pg",
            name: "PG",
            type: .podman,
            spec: .podman(PodmanSpec(containerName: "pg"))
        )
        let (base, _, _, _, podman, _, supervisor) = try await makeFixture(services: [pg])
        defer { try? FileManager.default.removeItem(at: base) }

        actor Events {
            var machineStates: [PodmanMachineState] = []
            var serviceStates: [ServiceState] = []
            func record(_ env: IPCEnvelope) {
                if env.eventName == .podmanMachineStateChanged,
                   let payload = try? env.decodePayload(PodmanMachineStatePayload.self) {
                    machineStates.append(payload.state)
                } else if env.eventName == .serviceStateChanged,
                          let payload = try? env.decodePayload(ServiceState.self) {
                    serviceStates.append(payload)
                }
            }
        }
        let events = Events()
        await supervisor.setEventHandlers(
            onBroadcastEvent: { env in await events.record(env) },
            onClientLogEvent: { _, _ in }
        )

        _ = try await supervisor.startService(serviceId: "pg")
        try? await Task.sleep(nanoseconds: 100_000_000)

        let first = await supervisor.stopPodmanMachine()
        let second = await supervisor.stopPodmanMachine()
        #expect(first.state == .stopping)
        #expect(second.state == .stopping)

        try? await Task.sleep(nanoseconds: 200_000_000)

        #expect(await podman.stopMachineCalls == 1)
        let list = await supervisor.listServices()
        #expect(list.podmanMachineState == .stopped)
        #expect(list.states.first(where: { $0.serviceId == "pg" })?.status == .stopped)

        let machineEvents = await events.machineStates
        #expect(machineEvents.contains(.stopping))
        #expect(machineEvents.last == .stopped)
        let pgEvents = await events.serviceStates.filter { $0.serviceId == "pg" }
        #expect(pgEvents.last?.status == .stopped)
    }
}
