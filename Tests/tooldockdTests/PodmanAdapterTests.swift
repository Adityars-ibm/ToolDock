import Foundation
import Testing
import ToolDockCore
@testable import tooldockd

private actor MockCLIRunner: CLIRunner {
    struct Call: Sendable, Equatable {
        let executable: String
        let arguments: [String]
    }

    var calls: [Call] = []
    private var handler: @Sendable ([String], Int) async -> CLIResult

    init(handler: @escaping @Sendable ([String], Int) async -> CLIResult) {
        self.handler = handler
    }

    func setHandler(_ newHandler: @escaping @Sendable ([String], Int) async -> CLIResult) {
        self.handler = newHandler
    }

    func run(executable: String, arguments: [String], timeout: TimeInterval) async throws -> CLIResult {
        calls.append(Call(executable: executable, arguments: arguments))
        return await handler(arguments, calls.count)
    }

    func recordedArgs() -> [[String]] {
        calls.map(\.arguments)
    }

    func resetCalls() {
        calls.removeAll()
    }
}

private actor EventCollector {
    var serviceStates: [ServiceState] = []
    var machineStates: [PodmanMachineState] = []
    var logStreamStarts = 0
    var logStreamStops = 0

    func addServiceState(_ s: ServiceState) { serviceStates.append(s) }
    func addMachineState(_ s: PodmanMachineState) { machineStates.append(s) }
    func incLogStart() { logStreamStarts += 1 }
    func incLogStop() { logStreamStops += 1 }
}

@Suite("PodmanAdapterTests")
struct PodmanAdapterTests {
    private func makeFakePodmanBinary() throws -> (URL, ShellEnv) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tooldock-podman-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let bin = dir.appendingPathComponent("podman")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: bin)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.path)
        return (dir, ShellEnv(path: dir.path))
    }

    private func makeService(id: String, container: String) -> ServiceDefinition {
        ServiceDefinition(
            id: id,
            name: id,
            type: .podman,
            autoStart: true,
            spec: .podman(PodmanSpec(containerName: container))
        )
    }

    @Test("Discovery returns machineRunning=false without booting VM when stopped")
    func discoverWhenStopped() async throws {
        let (dir, env) = try makeFakePodmanBinary()
        defer { try? FileManager.default.removeItem(at: dir) }

        let runner = MockCLIRunner { args, _ in
            if args.first == "machine" && args.dropFirst().first == "inspect" {
                return CLIResult(exitCode: 0, stdout: #"[{"State":"stopped"}]"#, stderr: "")
            }
            return CLIResult(exitCode: 1, stdout: "", stderr: "should not be called")
        }
        let collector = EventCollector()
        let adapter = PodmanAdapter(
            shellEnv: env,
            cliRunner: runner,
            settingsProvider: { AppSettings() },
            logBufferProvider: { LogRingBuffer(serviceId: $0) },
            onStateChange: { await collector.addServiceState($0) },
            onMachineStateChange: { await collector.addMachineState($0) }
        )

        let result = try await adapter.discoverContainers()
        #expect(result.machineRunning == false)
        #expect(result.containers.isEmpty)
        let args = await runner.recordedArgs()
        #expect(args == [["machine", "inspect", "podman-machine-default"]])
    }

    @Test("Uses --connection flag when non-default podmanMachineName is configured")
    func nonDefaultConnectionFlag() async throws {
        let (dir, env) = try makeFakePodmanBinary()
        defer { try? FileManager.default.removeItem(at: dir) }

        let runner = MockCLIRunner { args, _ in
            if args.starts(with: ["machine", "inspect"]) {
                return CLIResult(exitCode: 0, stdout: #"[{"State":"running"}]"#, stderr: "")
            }
            if args.contains("ps") {
                return CLIResult(
                    exitCode: 0,
                    stdout: #"[{"Names":["pg-dev"],"Image":"postgres:16","State":"running"}]"#,
                    stderr: ""
                )
            }
            return CLIResult(exitCode: 0, stdout: "", stderr: "")
        }
        let adapter = PodmanAdapter(
            shellEnv: env,
            cliRunner: runner,
            settingsProvider: { AppSettings(podmanMachineName: "work-vm") },
            logBufferProvider: { LogRingBuffer(serviceId: $0) },
            onStateChange: { _ in },
            onMachineStateChange: { _ in }
        )

        let discovered = try await adapter.discoverContainers()
        #expect(discovered.machineRunning == true)
        #expect(discovered.containers.count == 1)
        #expect(discovered.containers[0].name == "pg-dev")

        let args = await runner.recordedArgs()
        #expect(args[0] == ["machine", "inspect", "work-vm"])
        #expect(args[1] == ["--connection", "work-vm", "ps", "-a", "--format", "json"])
    }

    @Test("Serializes concurrent starts so podman machine start runs exactly once")
    func serializedVMLock() async throws {
        let (dir, env) = try makeFakePodmanBinary()
        defer { try? FileManager.default.removeItem(at: dir) }

        actor VMState {
            var running = false
            var infoAttempts = 0
            var machineStarts = 0
            func startVM() { machineStarts += 1; running = true }
            func nextInfo() -> Bool {
                infoAttempts += 1
                return infoAttempts >= 2 // fail once, succeed on retry
            }
        }
        let vm = VMState()
        let runner = MockCLIRunner { args, _ in
            if args.starts(with: ["machine", "inspect"]) {
                let isRunning = await vm.running
                return CLIResult(exitCode: 0, stdout: isRunning ? #"[{"State":"running"}]"# : #"[{"State":"stopped"}]"#, stderr: "")
            }
            if args.starts(with: ["machine", "start"]) {
                await vm.startVM()
                try? await Task.sleep(nanoseconds: 50_000_000)
                return CLIResult(exitCode: 0, stdout: "", stderr: "")
            }
            if args.contains("info") {
                let ready = await vm.nextInfo()
                return CLIResult(exitCode: ready ? 0 : 1, stdout: "{}", stderr: ready ? "" : "booting")
            }
            return CLIResult(exitCode: 0, stdout: "", stderr: "")
        }

        let collector = EventCollector()
        let adapter = PodmanAdapter(
            shellEnv: env,
            cliRunner: runner,
            settingsProvider: { AppSettings() },
            logBufferProvider: { LogRingBuffer(serviceId: $0) },
            onStateChange: { await collector.addServiceState($0) },
            onMachineStateChange: { await collector.addMachineState($0) },
            timeouts: PodmanAdapter.Timeouts(infoRetryInterval: 0.05, infoReadinessTotal: 2.0)
        )

        let svcA = makeService(id: "a", container: "c-a")
        let svcB = makeService(id: "b", container: "c-b")

        async let resA = adapter.start(service: svcA)
        async let resB = adapter.start(service: svcB)
        let (stateA, stateB) = try await (resA, resB)

        #expect(stateA.status == .running)
        #expect(stateB.status == .running)
        #expect(await vm.machineStarts == 1)
        let emittedDetails = await collector.serviceStates.compactMap(\.statusDetail)
        #expect(emittedDetails.contains("Booting VM"))
    }

    @Test("Reconciliation skips podman ps when VM is stopped and reports stopped (not error)")
    func reconcileSkipsPsWhenVMStopped() async throws {
        let (dir, env) = try makeFakePodmanBinary()
        defer { try? FileManager.default.removeItem(at: dir) }

        let runner = MockCLIRunner { args, _ in
            if args.starts(with: ["machine", "inspect"]) {
                return CLIResult(exitCode: 0, stdout: #"[{"State":"stopped"}]"#, stderr: "")
            }
            return CLIResult(exitCode: 1, stdout: "", stderr: "unexpected ps call")
        }
        let adapter = PodmanAdapter(
            shellEnv: env,
            cliRunner: runner,
            settingsProvider: { AppSettings() },
            logBufferProvider: { LogRingBuffer(serviceId: $0) },
            onStateChange: { _ in },
            onMachineStateChange: { _ in }
        )

        let states = await adapter.reconcile(services: [makeService(id: "pg", container: "pg")])
        #expect(states.count == 1)
        #expect(states[0].status == .stopped)
        let args = await runner.recordedArgs()
        #expect(args.count == 1)
        #expect(args[0] == ["machine", "inspect", "podman-machine-default"])
    }

    @Test("Idle VM auto-stop guards against unmanaged running containers")
    func idleAutoStopGuard() async throws {
        let (dir, env) = try makeFakePodmanBinary()
        defer { try? FileManager.default.removeItem(at: dir) }

        actor UnmanagedFlag {
            var hasUnmanaged = true
            func set(_ v: Bool) { hasUnmanaged = v }
        }
        let flag = UnmanagedFlag()
        let runner = MockCLIRunner { args, _ in
            if args.starts(with: ["machine", "inspect"]) {
                return CLIResult(exitCode: 0, stdout: #"[{"State":"running"}]"#, stderr: "")
            }
            if args == ["ps", "--format", "json"] {
                let unmanaged = await flag.hasUnmanaged
                return CLIResult(
                    exitCode: 0,
                    stdout: unmanaged ? #"[{"Names":["terminal-redis"],"Image":"redis","State":"running"}]"# : "[]",
                    stderr: ""
                )
            }
            return CLIResult(exitCode: 0, stdout: "", stderr: "")
        }

        let adapter = PodmanAdapter(
            shellEnv: env,
            cliRunner: runner,
            settingsProvider: { AppSettings(autoStopPodmanMachineWhenIdle: true) },
            logBufferProvider: { LogRingBuffer(serviceId: $0) },
            onStateChange: { _ in },
            onMachineStateChange: { _ in }
        )

        let svc = makeService(id: "pg", container: "pg")
        _ = try await adapter.start(service: svc)
        await runner.resetCalls()

        // Stopping while unmanaged container is running must NOT stop VM.
        _ = try await adapter.stop(service: svc)
        var args = await runner.recordedArgs()
        #expect(!args.contains(where: { $0.starts(with: ["machine", "stop"]) }))

        // Once zero containers remain running, VM stop runs.
        _ = try await adapter.start(service: svc)
        await flag.set(false)
        await runner.resetCalls()
        _ = try await adapter.stop(service: svc)
        args = await runner.recordedArgs()
        #expect(args.contains(["machine", "stop", "podman-machine-default"]))
    }

    @Test("Lazy log stream starts once and stops on unsubscribe")
    func lazyLogStream() async throws {
        let (dir, env) = try makeFakePodmanBinary()
        defer { try? FileManager.default.removeItem(at: dir) }

        let collector = EventCollector()
        let adapter = PodmanAdapter(
            shellEnv: env,
            cliRunner: MockCLIRunner { _, _ in CLIResult(exitCode: 0, stdout: "", stderr: "") },
            settingsProvider: { AppSettings() },
            logBufferProvider: { LogRingBuffer(serviceId: $0) },
            onStateChange: { _ in },
            onMachineStateChange: { _ in },
            logStreamFactory: { _, _, _, _ in
                Task { await collector.incLogStart() }
                return PodmanAdapter.LogStreamHandle {
                    Task { await collector.incLogStop() }
                }
            }
        )

        let svc = makeService(id: "pg", container: "pg")
        await adapter.startLogStream(service: svc)
        await adapter.startLogStream(service: svc) // idempotent
        await adapter.stopLogStream(service: svc)
        try? await Task.sleep(nanoseconds: 50_000_000)

        #expect(await collector.logStreamStarts == 1)
        #expect(await collector.logStreamStops == 1)
    }
}
