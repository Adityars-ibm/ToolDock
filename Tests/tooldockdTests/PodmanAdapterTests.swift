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

    @Test("parseContainerInspect parses full ports, mounts, sorting, and multi-bindings")
    func parseContainerInspectFull() throws {
        let json = #"""
        [{
          "Id": "abcdef0123456789fedcba",
          "ImageName": "docker.io/library/postgres:16",
          "Config": { "Image": "postgres:16" },
          "State": { "Status": "running" },
          "NetworkSettings": {
            "Ports": {
              "8080/tcp": [
                { "HostIp": "0.0.0.0", "HostPort": "18080" },
                { "HostIp": "127.0.0.1", "HostPort": "8080" }
              ],
              "5432/tcp": null,
              "5353/udp": []
            }
          },
          "Mounts": [
            { "Type": "volume", "Source": "/var/lib/pg", "Destination": "/var/lib/postgresql/data", "RW": true },
            { "Type": "bind", "Source": "/host/cfg", "Destination": "/etc/pg.conf", "RW": false },
            { "Type": "bind", "Source": "/host/default-rw", "Destination": "/mnt/rw" }
          ]
        }]
        """#

        let info = try PodmanAdapter.parseContainerInspect(from: json)
        #expect(info.containerId == "abcdef0123456789fedcba")
        #expect(info.image == "docker.io/library/postgres:16")
        #expect(info.state == "running")
        #expect(info.ports == [
            ContainerPortMapping(containerPort: "5353", proto: "udp", hostIp: nil, hostPort: nil),
            ContainerPortMapping(containerPort: "5432", proto: "tcp", hostIp: nil, hostPort: nil),
            ContainerPortMapping(containerPort: "8080", proto: "tcp", hostIp: "0.0.0.0", hostPort: "18080"),
            ContainerPortMapping(containerPort: "8080", proto: "tcp", hostIp: "127.0.0.1", hostPort: "8080"),
        ])
        #expect(info.mounts == [
            ContainerMount(type: "volume", source: "/var/lib/pg", destination: "/var/lib/postgresql/data", rw: true),
            ContainerMount(type: "bind", source: "/host/cfg", destination: "/etc/pg.conf", rw: false),
            ContainerMount(type: "bind", source: "/host/default-rw", destination: "/mnt/rw", rw: true),
        ])
    }

    @Test("parseContainerInspect handles null ports/mounts and image fallbacks")
    func parseContainerInspectFallbacks() throws {
        let jsonConfigImage = #"""
        [{
          "Id": "111",
          "ImageName": "",
          "Config": { "Image": "alpine:3.20" },
          "Image": "sha256:deadbeef",
          "State": { "Status": "exited" },
          "NetworkSettings": { "Ports": null },
          "Mounts": null
        }]
        """#
        let info1 = try PodmanAdapter.parseContainerInspect(from: jsonConfigImage)
        #expect(info1.image == "alpine:3.20")
        #expect(info1.state == "exited")
        #expect(info1.ports.isEmpty)
        #expect(info1.mounts.isEmpty)

        let jsonImageOnly = #"""
        [{
          "Id": "222",
          "Image": "redis:7",
          "State": {}
        }]
        """#
        let info2 = try PodmanAdapter.parseContainerInspect(from: jsonImageOnly)
        #expect(info2.image == "redis:7")
        #expect(info2.state == "unknown")
    }

    @Test("parseContainerInspect throws ERR_INTERNAL on empty array or invalid JSON")
    func parseContainerInspectErrors() {
        for bad in ["[]", "not json", "{}"] {
            do {
                _ = try PodmanAdapter.parseContainerInspect(from: bad)
                Issue.record("Expected error for input: \(bad)")
            } catch let error as IPCErrorPayload {
                #expect(error.code == .internal)
            } catch {
                Issue.record("Unexpected error: \(error)")
            }
        }
    }

    @Test("inspectContainer returns machineRunning=false when VM stopped and does not boot VM")
    func inspectContainerWhenVMStopped() async throws {
        let (dir, env) = try makeFakePodmanBinary()
        defer { try? FileManager.default.removeItem(at: dir) }

        let runner = MockCLIRunner { args, _ in
            if args.starts(with: ["machine", "inspect"]) {
                return CLIResult(exitCode: 0, stdout: #"[{"State":"stopped"}]"#, stderr: "")
            }
            return CLIResult(exitCode: 1, stdout: "", stderr: "unexpected call \(args)")
        }
        let adapter = PodmanAdapter(
            shellEnv: env,
            cliRunner: runner,
            settingsProvider: { AppSettings() },
            logBufferProvider: { LogRingBuffer(serviceId: $0) },
            onStateChange: { _ in },
            onMachineStateChange: { _ in }
        )

        let resp = try await adapter.inspectContainer(service: makeService(id: "pg", container: "pg"))
        #expect(resp.machineRunning == false)
        #expect(resp.inspect == nil)
        let args = await runner.recordedArgs()
        #expect(args == [["machine", "inspect", "podman-machine-default"]])
    }

    @Test("inspectContainer short-circuits while VM is stopping or starting")
    func inspectContainerShortCircuitsDuringTransition() async throws {
        let (dir, env) = try makeFakePodmanBinary()
        defer { try? FileManager.default.removeItem(at: dir) }

        let startedStop = AsyncStream<Void>.makeStream()
        let releaseStop = AsyncStream<Void>.makeStream()

        let runner = MockCLIRunner { args, _ in
            if args.starts(with: ["machine", "stop"]) {
                startedStop.continuation.yield()
                for await _ in releaseStop.stream { break }
                return CLIResult(exitCode: 0, stdout: "", stderr: "")
            }
            return CLIResult(exitCode: 1, stdout: "", stderr: "should not call inspect while stopping")
        }
        let adapter = PodmanAdapter(
            shellEnv: env,
            cliRunner: runner,
            settingsProvider: { AppSettings() },
            logBufferProvider: { LogRingBuffer(serviceId: $0) },
            onStateChange: { _ in },
            onMachineStateChange: { _ in }
        )

        let stopTask = Task { try await adapter.stopMachine() }
        for await _ in startedStop.stream { break }

        let inspectResp = try await adapter.inspectContainer(service: makeService(id: "pg", container: "pg"))
        #expect(inspectResp.machineRunning == false)
        #expect(inspectResp.inspect == nil)

        releaseStop.continuation.yield()
        let stopResult = try await stopTask.value
        #expect(stopResult == .stopped)

        let args = await runner.recordedArgs()
        #expect(args == [["machine", "stop", "podman-machine-default"]])
    }

    @Test("inspectContainer returns machineRunning=true and nil when container is missing")
    func inspectContainerMissing() async throws {
        let (dir, env) = try makeFakePodmanBinary()
        defer { try? FileManager.default.removeItem(at: dir) }

        let runner = MockCLIRunner { args, _ in
            if args.starts(with: ["machine", "inspect"]) {
                return CLIResult(exitCode: 0, stdout: #"[{"State":"running"}]"#, stderr: "")
            }
            if args.contains("inspect") {
                return CLIResult(exitCode: 125, stdout: "[]", stderr: "no such object")
            }
            return CLIResult(exitCode: 0, stdout: "", stderr: "")
        }
        let adapter = PodmanAdapter(
            shellEnv: env,
            cliRunner: runner,
            settingsProvider: { AppSettings(podmanMachineName: "dev-vm") },
            logBufferProvider: { LogRingBuffer(serviceId: $0) },
            onStateChange: { _ in },
            onMachineStateChange: { _ in }
        )

        let resp = try await adapter.inspectContainer(service: makeService(id: "gone", container: "gone"))
        #expect(resp.machineRunning == true)
        #expect(resp.inspect == nil)
        let args = await runner.recordedArgs()
        #expect(args[1] == ["--connection", "dev-vm", "inspect", "gone", "--format", "json"])
    }

    @Test("stopMachine transitions stopping->stopped, stops log streams, handles already stopped, and errors on failure")
    func stopMachineBehavior() async throws {
        let (dir, env) = try makeFakePodmanBinary()
        defer { try? FileManager.default.removeItem(at: dir) }

        actor StopBehavior {
            var result = CLIResult(exitCode: 0, stdout: "", stderr: "")
            func set(_ next: CLIResult) { result = next }
        }
        let behavior = StopBehavior()
        let runner = MockCLIRunner { args, _ in
            if args.starts(with: ["machine", "stop"]) {
                return await behavior.result
            }
            return CLIResult(exitCode: 0, stdout: #"[{"State":"running"}]"#, stderr: "")
        }
        let collector = EventCollector()
        let adapter = PodmanAdapter(
            shellEnv: env,
            cliRunner: runner,
            settingsProvider: { AppSettings() },
            logBufferProvider: { LogRingBuffer(serviceId: $0) },
            onStateChange: { _ in },
            onMachineStateChange: { await collector.addMachineState($0) },
            logStreamFactory: { _, _, _, _ in
                Task { await collector.incLogStart() }
                return PodmanAdapter.LogStreamHandle {
                    Task { await collector.incLogStop() }
                }
            }
        )

        let svc = makeService(id: "pg", container: "pg")
        _ = try await adapter.start(service: svc)
        await adapter.startLogStream(service: svc)

        let state1 = try await adapter.stopMachine()
        #expect(state1 == .stopped)
        try? await Task.sleep(nanoseconds: 50_000_000)
        #expect(await collector.logStreamStops == 1)
        let states1 = await collector.machineStates
        #expect(states1.suffix(2) == [.stopping, .stopped])

        // Benign "is not running" / "already stopped"
        await behavior.set(CLIResult(exitCode: 125, stdout: "", stderr: "Error: podman-machine-default is not running"))
        let state2 = try await adapter.stopMachine()
        #expect(state2 == .stopped)

        await behavior.set(CLIResult(exitCode: 125, stdout: "", stderr: "VM already stopped"))
        let state3 = try await adapter.stopMachine()
        #expect(state3 == .stopped)

        // Failure -> .error
        await behavior.set(CLIResult(exitCode: 1, stdout: "", stderr: "boom"))
        let state4 = try await adapter.stopMachine()
        #expect(state4 == .error)
        #expect(await adapter.machineState() == .error)
    }
}
