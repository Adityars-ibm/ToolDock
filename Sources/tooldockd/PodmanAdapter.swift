import Darwin
import Foundation
import ToolDockCore

public actor PodmanAdapter: PodmanAdapterProtocol {
    public struct Timeouts: Sendable {
        public var machineInspect: TimeInterval
        public var machineStart: TimeInterval
        public var machineStop: TimeInterval
        public var infoProbe: TimeInterval
        public var infoRetryInterval: TimeInterval
        public var infoReadinessTotal: TimeInterval
        public var containerAction: TimeInterval
        public var listContainers: TimeInterval

        public static let `default` = Timeouts(
            machineInspect: 10.0,
            machineStart: 60.0,
            machineStop: 30.0,
            infoProbe: 5.0,
            infoRetryInterval: 1.0,
            infoReadinessTotal: 15.0,
            containerAction: 30.0,
            listContainers: 15.0
        )

        public init(
            machineInspect: TimeInterval = 10.0,
            machineStart: TimeInterval = 60.0,
            machineStop: TimeInterval = 30.0,
            infoProbe: TimeInterval = 5.0,
            infoRetryInterval: TimeInterval = 1.0,
            infoReadinessTotal: TimeInterval = 15.0,
            containerAction: TimeInterval = 30.0,
            listContainers: TimeInterval = 15.0
        ) {
            self.machineInspect = machineInspect
            self.machineStart = machineStart
            self.machineStop = machineStop
            self.infoProbe = infoProbe
            self.infoRetryInterval = infoRetryInterval
            self.infoReadinessTotal = infoReadinessTotal
            self.containerAction = containerAction
            self.listContainers = listContainers
        }
    }

    /// Handle for stopping a lazily spawned `podman logs -f` process.
    public final class LogStreamHandle: @unchecked Sendable {
        private let lock = NSLock()
        private var stopClosure: (() -> Void)?

        public init(onStop: @escaping @Sendable () -> Void) {
            self.stopClosure = onStop
        }

        public func stop() {
            lock.lock()
            let action = stopClosure
            stopClosure = nil
            lock.unlock()
            action?()
        }
    }

    public typealias LogStreamFactory = @Sendable (
        _ executable: String,
        _ arguments: [String],
        _ serviceId: String,
        _ buffer: LogRingBuffer
    ) -> LogStreamHandle

    private let shellEnv: ShellEnv
    private let cliRunner: any CLIRunner
    private let settingsProvider: @Sendable () async -> AppSettings
    private let logBufferProvider: @Sendable (String) async -> LogRingBuffer
    private let onStateChange: @Sendable (ServiceState) async -> Void
    private let onMachineStateChange: @Sendable (PodmanMachineState) async -> Void
    private let timeouts: Timeouts
    private let logStreamFactory: LogStreamFactory

    private var currentMachineState: PodmanMachineState = .stopped
    private var managedRunningServices: Set<String> = []
    private var activeLogStreams: [String: LogStreamHandle] = [:]

    // Serialized VM lock so concurrent starts invoke `podman machine start` once.
    private var vmLockHeld = false
    private var vmLockWaiters: [CheckedContinuation<Void, Never>] = []

    public init(
        shellEnv: ShellEnv,
        cliRunner: any CLIRunner = SystemCLIRunner(),
        settingsProvider: @escaping @Sendable () async -> AppSettings,
        logBufferProvider: @escaping @Sendable (String) async -> LogRingBuffer,
        onStateChange: @escaping @Sendable (ServiceState) async -> Void,
        onMachineStateChange: @escaping @Sendable (PodmanMachineState) async -> Void,
        timeouts: Timeouts = .default,
        logStreamFactory: LogStreamFactory? = nil
    ) {
        self.shellEnv = shellEnv
        self.cliRunner = cliRunner
        self.settingsProvider = settingsProvider
        self.logBufferProvider = logBufferProvider
        self.onStateChange = onStateChange
        self.onMachineStateChange = onMachineStateChange
        self.timeouts = timeouts
        self.logStreamFactory = logStreamFactory ?? { executable, arguments, _, buffer in
            Self.spawnSystemLogStream(
                executable: executable,
                arguments: arguments,
                environment: shellEnv.mergedEnvironment(),
                buffer: buffer
            )
        }
    }

    public func machineState() async -> PodmanMachineState {
        currentMachineState
    }

    // MARK: - VM Connection Helper

    public static func connectionArgs(for machineName: String) -> [String] {
        if machineName != AppSettings.defaultPodmanMachineName && !machineName.isEmpty {
            return ["--connection", machineName]
        }
        return []
    }

    private func resolvePodmanBinary() async throws -> String {
        guard let binary = shellEnv.resolveExecutable("podman") else {
            await updateMachineState(.unavailable)
            throw IPCErrorPayload(
                code: .adapterUnavailable,
                message: "podman binary not found in PATH"
            )
        }
        return binary
    }

    // MARK: - VM Lock

    private func acquireVMLock() async {
        if !vmLockHeld {
            vmLockHeld = true
            return
        }
        await withCheckedContinuation { continuation in
            vmLockWaiters.append(continuation)
        }
    }

    private func releaseVMLock() {
        if let next = vmLockWaiters.first {
            vmLockWaiters.removeFirst()
            next.resume()
        } else {
            vmLockHeld = false
        }
    }

    private func updateMachineState(_ newState: PodmanMachineState) async {
        guard currentMachineState != newState else { return }
        currentMachineState = newState
        await onMachineStateChange(newState)
    }

    // MARK: - Machine Inspection & Startup

    private func inspectMachineLocked(podman: String, machineName: String) async -> PodmanMachineState {
        guard let result = try? await cliRunner.run(
            executable: podman,
            arguments: ["machine", "inspect", machineName],
            timeout: timeouts.machineInspect
        ) else {
            await updateMachineState(.error)
            return .error
        }

        if result.timedOut || result.exitCode != 0 {
            // If the machine doesn't exist or inspect fails, report stopped/error without auto-booting.
            let combined = (result.stdout + result.stderr).lowercased()
            if combined.contains("not found") || combined.contains("does not exist") || combined.contains("no such") {
                await updateMachineState(.stopped)
                return .stopped
            }
            await updateMachineState(.stopped)
            return .stopped
        }

        let parsed = Self.parseMachineState(from: result.stdout)
        await updateMachineState(parsed)
        return parsed
    }

    private func ensureMachineRunningLocked(
        podman: String,
        machineName: String,
        onBooting: (@Sendable () async -> Void)? = nil
    ) async throws {
        let inspected = await inspectMachineLocked(podman: podman, machineName: machineName)
        if inspected == .running {
            return
        }

        if let onBooting {
            await onBooting()
        }
        await updateMachineState(.starting)

        let startResult = try await cliRunner.run(
            executable: podman,
            arguments: ["machine", "start", machineName],
            timeout: timeouts.machineStart
        )
        if startResult.timedOut {
            await updateMachineState(.error)
            throw IPCErrorPayload(
                code: .internal,
                message: "Timed out waiting for 'podman machine start \(machineName)'"
            )
        }
        if startResult.exitCode != 0 {
            let detail = startResult.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            // Treat "already running" benignly and fall through to readiness probe.
            if !detail.lowercased().contains("already running") {
                await updateMachineState(.error)
                throw IPCErrorPayload(
                    code: .internal,
                    message: detail.isEmpty
                        ? "podman machine start failed (exit \(startResult.exitCode))"
                        : "podman machine start failed: \(detail)"
                )
            }
        }

        let baseArgs = Self.connectionArgs(for: machineName)
        let readinessDeadline = Date().addingTimeInterval(timeouts.infoReadinessTotal)
        var lastError = "podman info did not become ready"

        while true {
            let probe = try? await cliRunner.run(
                executable: podman,
                arguments: baseArgs + ["info", "--format", "json"],
                timeout: timeouts.infoProbe
            )
            if let probe, !probe.timedOut, probe.exitCode == 0 {
                await updateMachineState(.running)
                return
            }
            if let probe {
                lastError = probe.timedOut
                    ? "podman info timed out"
                    : probe.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if Date() >= readinessDeadline {
                await updateMachineState(.error)
                throw IPCErrorPayload(
                    code: .internal,
                    message: "Podman machine started but readiness probe failed: \(lastError)"
                )
            }
            let sleepNanos = UInt64(max(0.05, timeouts.infoRetryInterval) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: sleepNanos)
        }
    }

    public func startMachine() async throws -> PodmanMachineState {
        let podman = try await resolvePodmanBinary()
        let settings = await settingsProvider()
        await acquireVMLock()
        defer { releaseVMLock() }

        try await ensureMachineRunningLocked(podman: podman, machineName: settings.podmanMachineName)
        return currentMachineState
    }

    public func stopMachine() async throws -> PodmanMachineState {
        let podman = try await resolvePodmanBinary()
        let settings = await settingsProvider()
        await acquireVMLock()
        defer { releaseVMLock() }

        return await stopMachineLocked(podman: podman, machineName: settings.podmanMachineName)
    }

    private func stopMachineLocked(podman: String, machineName: String) async -> PodmanMachineState {
        await updateMachineState(.stopping)
        let stopResult = try? await cliRunner.run(
            executable: podman,
            arguments: ["machine", "stop", machineName],
            timeout: timeouts.machineStop
        )
        if let stopResult, !stopResult.timedOut {
            let combined = (stopResult.stdout + stopResult.stderr).lowercased()
            let alreadyStopped = combined.contains("is not running") || combined.contains("already stopped")
            if stopResult.exitCode == 0 || alreadyStopped {
                stopAllLogStreams()
                managedRunningServices.removeAll()
                await updateMachineState(.stopped)
                return .stopped
            }
        }
        await updateMachineState(.error)
        return .error
    }

    // MARK: - Discovery & Inspection

    public func discoverContainers() async throws -> DiscoverPodmanContainersResponse {
        let podman = try await resolvePodmanBinary()
        let settings = await settingsProvider()
        let machineName = settings.podmanMachineName

        let state = await inspectMachineLocked(podman: podman, machineName: machineName)
        guard state == .running else {
            return DiscoverPodmanContainersResponse(machineRunning: false, containers: [])
        }

        let args = Self.connectionArgs(for: machineName) + ["ps", "-a", "--format", "json"]
        let result = try await cliRunner.run(
            executable: podman,
            arguments: args,
            timeout: timeouts.listContainers
        )
        if result.timedOut || result.exitCode != 0 {
            let detail = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw IPCErrorPayload(
                code: .internal,
                message: detail.isEmpty ? "podman ps failed (exit \(result.exitCode))" : detail
            )
        }

        let containers = Self.parseContainers(from: result.stdout)
        return DiscoverPodmanContainersResponse(machineRunning: true, containers: containers)
    }

    public func inspectContainer(service: ServiceDefinition) async throws -> ContainerInspectResponse {
        guard case .podman(let spec) = service.spec else {
            throw IPCErrorPayload(code: .validation, message: "Service '\(service.id)' is not a podman service")
        }

        let podman = try await resolvePodmanBinary()
        let settings = await settingsProvider()
        let machineName = settings.podmanMachineName

        if currentMachineState == .starting || currentMachineState == .stopping {
            return ContainerInspectResponse(machineRunning: false, inspect: nil)
        }

        let state = await inspectMachineLocked(podman: podman, machineName: machineName)
        guard state == .running else {
            return ContainerInspectResponse(machineRunning: false, inspect: nil)
        }

        let args = Self.connectionArgs(for: machineName) + ["inspect", spec.containerName, "--format", "json"]
        let result = try await cliRunner.run(
            executable: podman,
            arguments: args,
            timeout: timeouts.listContainers
        )
        if result.timedOut {
            throw IPCErrorPayload(
                code: .internal,
                message: "Timed out inspecting Podman container '\(spec.containerName)'"
            )
        }
        if result.exitCode != 0 {
            return ContainerInspectResponse(machineRunning: true, inspect: nil)
        }

        let info = try Self.parseContainerInspect(from: result.stdout)
        return ContainerInspectResponse(machineRunning: true, inspect: info)
    }

    // MARK: - ServiceAdapter Lifecycle

    public func start(service: ServiceDefinition) async throws -> ServiceState {
        guard case .podman(let spec) = service.spec else {
            throw IPCErrorPayload(code: .validation, message: "Service '\(service.id)' is not a podman service")
        }

        let podman = try await resolvePodmanBinary()
        let settings = await settingsProvider()
        let machineName = settings.podmanMachineName
        let baseArgs = Self.connectionArgs(for: machineName)

        await acquireVMLock()
        do {
            try await ensureMachineRunningLocked(
                podman: podman,
                machineName: machineName,
                onBooting: { [onStateChange] in
                    await onStateChange(ServiceState(
                        serviceId: service.id,
                        status: .starting,
                        statusDetail: "Booting VM"
                    ))
                }
            )
            releaseVMLock()
        } catch {
            releaseVMLock()
            throw error
        }

        let result = try await cliRunner.run(
            executable: podman,
            arguments: baseArgs + ["start", spec.containerName],
            timeout: timeouts.containerAction
        )
        if result.timedOut {
            throw IPCErrorPayload(
                code: .internal,
                message: "Timed out starting Podman container '\(spec.containerName)'"
            )
        }
        if result.exitCode != 0 {
            let detail = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw IPCErrorPayload(
                code: .internal,
                message: detail.isEmpty
                    ? "podman start failed (exit \(result.exitCode))"
                    : "podman start failed: \(detail)"
            )
        }

        managedRunningServices.insert(service.id)
        return ServiceState(
            serviceId: service.id,
            status: .running,
            startedAt: ISO8601Timestamp.now(),
            external: false
        )
    }

    public func stop(service: ServiceDefinition) async throws -> ServiceState {
        guard case .podman(let spec) = service.spec else {
            throw IPCErrorPayload(code: .validation, message: "Service '\(service.id)' is not a podman service")
        }

        let podman = try await resolvePodmanBinary()
        let settings = await settingsProvider()
        let machineName = settings.podmanMachineName
        let baseArgs = Self.connectionArgs(for: machineName)

        let result = try await cliRunner.run(
            executable: podman,
            arguments: baseArgs + ["stop", spec.containerName],
            timeout: timeouts.containerAction
        )
        if result.timedOut {
            throw IPCErrorPayload(
                code: .internal,
                message: "Timed out stopping Podman container '\(spec.containerName)'"
            )
        }
        if result.exitCode != 0 {
            let detail = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw IPCErrorPayload(
                code: .internal,
                message: detail.isEmpty
                    ? "podman stop failed (exit \(result.exitCode))"
                    : "podman stop failed: \(detail)"
            )
        }

        managedRunningServices.remove(service.id)

        if settings.autoStopPodmanMachineWhenIdle {
            await maybeStopIdleMachine(podman: podman, machineName: machineName)
        }

        return ServiceState.stopped(serviceId: service.id, exitCode: 0)
    }

    public func restart(service: ServiceDefinition) async throws -> ServiceState {
        guard case .podman(let spec) = service.spec else {
            throw IPCErrorPayload(code: .validation, message: "Service '\(service.id)' is not a podman service")
        }

        let podman = try await resolvePodmanBinary()
        let settings = await settingsProvider()
        let machineName = settings.podmanMachineName
        let baseArgs = Self.connectionArgs(for: machineName)

        await acquireVMLock()
        do {
            try await ensureMachineRunningLocked(
                podman: podman,
                machineName: machineName,
                onBooting: { [onStateChange] in
                    await onStateChange(ServiceState(
                        serviceId: service.id,
                        status: .starting,
                        statusDetail: "Booting VM"
                    ))
                }
            )
            releaseVMLock()
        } catch {
            releaseVMLock()
            throw error
        }

        let result = try await cliRunner.run(
            executable: podman,
            arguments: baseArgs + ["restart", spec.containerName],
            timeout: timeouts.containerAction
        )
        if result.timedOut {
            throw IPCErrorPayload(
                code: .internal,
                message: "Timed out restarting Podman container '\(spec.containerName)'"
            )
        }
        if result.exitCode != 0 {
            let detail = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw IPCErrorPayload(
                code: .internal,
                message: detail.isEmpty
                    ? "podman restart failed (exit \(result.exitCode))"
                    : "podman restart failed: \(detail)"
            )
        }

        managedRunningServices.insert(service.id)
        return ServiceState(
            serviceId: service.id,
            status: .running,
            startedAt: ISO8601Timestamp.now(),
            external: false
        )
    }

    public func inspect(service: ServiceDefinition) async -> ServiceState {
        let states = await reconcile(services: [service])
        return states.first ?? .stopped(serviceId: service.id)
    }

    /// Reconciles all Podman services in one batch.
    /// Checks `podman machine inspect` first; when the VM is stopped, skips `podman ps`
    /// and reports all Podman services as `.stopped` (not `.error`).
    public func reconcile(services: [ServiceDefinition]) async -> [ServiceState] {
        guard !services.isEmpty else { return [] }
        guard let podman = shellEnv.resolveExecutable("podman") else {
            await updateMachineState(.unavailable)
            return services.map {
                ServiceState(
                    serviceId: $0.id,
                    status: .error,
                    errorMessage: "podman binary not found in PATH"
                )
            }
        }

        let settings = await settingsProvider()
        let machineName = settings.podmanMachineName
        let vmState = await inspectMachineLocked(podman: podman, machineName: machineName)

        guard vmState == .running else {
            for service in services {
                managedRunningServices.remove(service.id)
            }
            return services.map { ServiceState.stopped(serviceId: $0.id) }
        }

        let baseArgs = Self.connectionArgs(for: machineName)
        guard let result = try? await cliRunner.run(
            executable: podman,
            arguments: baseArgs + ["ps", "-a", "--format", "json"],
            timeout: timeouts.listContainers
        ), !result.timedOut, result.exitCode == 0 else {
            return services.map { ServiceState.stopped(serviceId: $0.id) }
        }

        let containers = Self.parseContainers(from: result.stdout)
        var byName: [String: DiscoveredPodmanContainer] = [:]
        for container in containers {
            byName[container.name] = container
            let stripped = container.name.hasPrefix("/") ? String(container.name.dropFirst()) : container.name
            byName[stripped] = container
        }

        return services.map { service in
            guard case .podman(let spec) = service.spec else {
                return ServiceState.stopped(serviceId: service.id)
            }
            let normalized = spec.containerName.hasPrefix("/")
                ? String(spec.containerName.dropFirst())
                : spec.containerName
            guard let match = byName[spec.containerName] ?? byName[normalized] else {
                managedRunningServices.remove(service.id)
                return ServiceState.stopped(serviceId: service.id)
            }
            let stateLower = match.state.lowercased()
            if stateLower == "running" {
                managedRunningServices.insert(service.id)
                return ServiceState(serviceId: service.id, status: .running, external: false)
            } else {
                managedRunningServices.remove(service.id)
                return ServiceState.stopped(serviceId: service.id)
            }
        }
    }

    // MARK: - Optional Idle VM Stop

    private func maybeStopIdleMachine(podman: String, machineName: String) async {
        await acquireVMLock()
        defer { releaseVMLock() }

        guard managedRunningServices.isEmpty else {
            return
        }

        let baseArgs = Self.connectionArgs(for: machineName)
        guard let runningResult = try? await cliRunner.run(
            executable: podman,
            arguments: baseArgs + ["ps", "--format", "json"],
            timeout: timeouts.listContainers
        ), !runningResult.timedOut, runningResult.exitCode == 0 else {
            // Fail safe: never stop VM if we cannot confirm zero running containers.
            return
        }

        let runningContainers = Self.parseContainers(from: runningResult.stdout)
        guard runningContainers.isEmpty else {
            return
        }

        _ = await stopMachineLocked(podman: podman, machineName: machineName)
    }

    // MARK: - Lazy Log Streaming

    public func startLogStream(service: ServiceDefinition) async {
        guard case .podman(let spec) = service.spec else { return }
        if activeLogStreams[service.id] != nil {
            return
        }
        guard let podman = shellEnv.resolveExecutable("podman") else { return }
        let settings = await settingsProvider()
        let args = Self.connectionArgs(for: settings.podmanMachineName)
            + ["logs", "-f", "--tail", "\(ToolDockDefaults.defaultLogTail)", spec.containerName]
        let buffer = await logBufferProvider(service.id)
        let handle = logStreamFactory(podman, args, service.id, buffer)
        activeLogStreams[service.id] = handle
    }

    public func stopLogStream(service: ServiceDefinition) async {
        if let handle = activeLogStreams.removeValue(forKey: service.id) {
            handle.stop()
        }
    }

    public func stopAllLogStreams() {
        let handles = Array(activeLogStreams.values)
        activeLogStreams.removeAll()
        for handle in handles {
            handle.stop()
        }
    }

    // MARK: - JSON Parsing Helpers

    public static func parseMachineState(from jsonOutput: String) -> PodmanMachineState {
        let data = Data(jsonOutput.utf8)
        guard let rawObject = try? JSONSerialization.jsonObject(with: data) else {
            return .stopped
        }

        let dict: [String: Any]?
        if let array = rawObject as? [[String: Any]] {
            dict = array.first
        } else {
            dict = rawObject as? [String: Any]
        }

        let stateValue = (dict?["State"] as? String ?? dict?["state"] as? String ?? "").lowercased()
        switch stateValue {
        case "running":
            return .running
        case "starting":
            return .starting
        case "stopping":
            return .stopping
        case "stopped", "off", "created":
            return .stopped
        case "error":
            return .error
        default:
            return .stopped
        }
    }

    public static func parseContainers(from jsonOutput: String) -> [DiscoveredPodmanContainer] {
        let trimmed = jsonOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "null" else { return [] }
        guard let data = trimmed.data(using: .utf8),
              let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return []
        }

        return array.compactMap { item in
            let name: String
            if let namesArray = item["Names"] as? [String], let first = namesArray.first {
                name = first
            } else if let nameString = item["Names"] as? String {
                name = nameString
            } else if let nameString = item["Name"] as? String {
                name = nameString
            } else {
                return nil
            }
            let normalizedName = name.hasPrefix("/") ? String(name.dropFirst()) : name
            let image = (item["Image"] as? String) ?? ""
            let state = (item["State"] as? String) ?? "unknown"
            return DiscoveredPodmanContainer(name: normalizedName, image: image, state: state)
        }
    }

    public static func parseContainerInspect(from jsonOutput: String) throws -> ContainerInspectInfo {
        let trimmed = jsonOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = trimmed.data(using: .utf8),
              let rawArray = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
              let item = rawArray.first else {
            throw IPCErrorPayload(
                code: .internal,
                message: "Failed to parse podman inspect JSON output"
            )
        }

        let containerId = (item["Id"] as? String) ?? ""

        let configImage = (item["Config"] as? [String: Any])?["Image"] as? String
        let imageCandidates = [item["ImageName"] as? String, configImage, item["Image"] as? String]
        let image = imageCandidates.compactMap { candidate -> String? in
            guard let candidate, !candidate.isEmpty else { return nil }
            return candidate
        }.first ?? ""

        let state = ((item["State"] as? [String: Any])?["Status"] as? String) ?? "unknown"

        var ports: [ContainerPortMapping] = []
        if let networkSettings = item["NetworkSettings"] as? [String: Any],
           let portsDict = networkSettings["Ports"] as? [String: Any] {
            for (key, value) in portsDict {
                let containerPort: String
                let proto: String
                if let slashIndex = key.lastIndex(of: "/") {
                    containerPort = String(key[..<slashIndex])
                    proto = String(key[key.index(after: slashIndex)...])
                } else {
                    containerPort = key
                    proto = ""
                }

                if let bindings = value as? [[String: Any]], !bindings.isEmpty {
                    for binding in bindings {
                        let rawHostIp = binding["HostIp"] as? String
                        let rawHostPort = binding["HostPort"] as? String
                        let hostIp = (rawHostIp?.isEmpty == false) ? rawHostIp : nil
                        let hostPort = (rawHostPort?.isEmpty == false) ? rawHostPort : nil
                        ports.append(ContainerPortMapping(
                            containerPort: containerPort,
                            proto: proto,
                            hostIp: hostIp,
                            hostPort: hostPort
                        ))
                    }
                } else {
                    ports.append(ContainerPortMapping(
                        containerPort: containerPort,
                        proto: proto,
                        hostIp: nil,
                        hostPort: nil
                    ))
                }
            }
        }
        ports.sort { lhs, rhs in
            if lhs.containerPort != rhs.containerPort {
                return lhs.containerPort < rhs.containerPort
            }
            if lhs.proto != rhs.proto {
                return lhs.proto < rhs.proto
            }
            return (lhs.hostPort ?? "") < (rhs.hostPort ?? "")
        }

        var mounts: [ContainerMount] = []
        if let rawMounts = item["Mounts"] as? [[String: Any]] {
            mounts = rawMounts.map { mount in
                ContainerMount(
                    type: (mount["Type"] as? String) ?? "",
                    source: (mount["Source"] as? String) ?? "",
                    destination: (mount["Destination"] as? String) ?? "",
                    rw: (mount["RW"] as? Bool) ?? true
                )
            }
        }

        return ContainerInspectInfo(
            containerId: containerId,
            image: image,
            state: state,
            ports: ports,
            mounts: mounts
        )
    }

    // MARK: - Default System Log Stream Spawner

    private static func spawnSystemLogStream(
        executable: String,
        arguments: [String],
        environment: [String: String],
        buffer: LogRingBuffer
    ) -> LogStreamHandle {
        guard let spawned = try? ProcessHelpers.spawn(
            executable: executable,
            args: arguments,
            cwd: nil,
            environment: environment
        ) else {
            return LogStreamHandle(onStop: {})
        }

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
                let r = Darwin.waitpid(spawned.pid, &status, 0)
                if r == spawned.pid || (r == -1 && errno != EINTR) {
                    break
                }
            }
        }

        return LogStreamHandle {
            Task {
                await ProcessHelpers.terminateProcessGroup(pgid: spawned.pgid, gracePeriod: 1.0)
            }
        }
    }
}
