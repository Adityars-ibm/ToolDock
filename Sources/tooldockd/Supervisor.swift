import Foundation
import ToolDockCore

// MARK: - Async Concurrency Semaphore

public actor AsyncSemaphore {
    private let limit: Int
    private var available: Int
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init(limit: Int) {
        self.limit = max(1, limit)
        self.available = max(1, limit)
    }

    public func acquire() async {
        if available > 0 {
            available -= 1
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    public func release() {
        if let next = waiters.first {
            waiters.removeFirst()
            next.resume()
        } else {
            available = min(limit, available + 1)
        }
    }

    public func withPermit<T: Sendable>(_ operation: @Sendable () async throws -> T) async rethrows -> T {
        await acquire()
        defer { release() }
        return try await operation()
    }
}

// MARK: - Supervisor Actor

public actor Supervisor {
    public struct RemoveTimeouts: Sendable {
        public var command: TimeInterval
        public var ollama: TimeInterval
        public var podman: TimeInterval

        public static let `default` = RemoveTimeouts(
            command: 10.0,
            ollama: 10.0,
            podman: 35.0
        )

        public init(command: TimeInterval = 10.0, ollama: TimeInterval = 10.0, podman: TimeInterval = 35.0) {
            self.command = command
            self.ollama = ollama
            self.podman = podman
        }

        public func timeout(for type: ServiceType) -> TimeInterval {
            switch type {
            case .command: return command
            case .ollama: return ollama
            case .podman: return podman
            }
        }
    }

    private enum TimeoutError: Error {
        case exceeded(TimeInterval)
    }

    private let paths: ToolDockPaths
    private let configStore: ConfigStore
    private let commandAdapter: any CommandAdapterProtocol
    private let podmanAdapter: any PodmanAdapterProtocol
    private let ollamaAdapter: any OllamaAdapterProtocol
    private let homeDirectory: String
    private let checkWorkingDirectoryExists: Bool
    private let removeTimeouts: RemoveTimeouts
    private let reconcileInterval: TimeInterval
    private let daemonStartupTvSec: UInt64
    private let commandLaunchSemaphore: AsyncSemaphore
    private let configMutationSemaphore = AsyncSemaphore(limit: 1)

    private let bootTimeProvider: @Sendable () -> UInt64?
    private let pidsInGroupProvider: @Sendable (Int32) -> [Int32]
    private let processStartTimeProvider: @Sendable (Int32) -> UInt64?
    private let terminateGroupHandler: @Sendable (Int32, TimeInterval) async -> Void
    private let logRotationHandler: @Sendable (ToolDockPaths) -> Void

    private var onBroadcastEvent: @Sendable (IPCEnvelope) async -> Void
    private var onClientLogEvent: @Sendable (UUID, LogEntry) async -> Void

    private var config: ConfigFile
    private var states: [String: ServiceState] = [:]
    private var podmanMachineState: PodmanMachineState = .stopped
    private var logBuffers: [String: LogRingBuffer] = [:]
    private var runtimeRecords: [String: RuntimeStateRecord] = [:]
    private var activeOperations: Set<String> = []

    // Log subscription tracking: serviceId -> (clientId -> forwarding Task)
    private var serviceLogSubscribers: [String: [UUID: Task<Void, Never>]] = [:]
    private var clientLogServices: [UUID: Set<String>] = [:]

    private var reconcileTask: Task<Void, Never>?
    private var podmanMachineOperationActive = false
    private var isShuttingDown = false

    public init(
        paths: ToolDockPaths,
        configStore: ConfigStore,
        initialConfig: ConfigFile,
        commandAdapter: any CommandAdapterProtocol,
        podmanAdapter: any PodmanAdapterProtocol,
        ollamaAdapter: any OllamaAdapterProtocol,
        homeDirectory: String = NSHomeDirectory(),
        checkWorkingDirectoryExists: Bool = true,
        maxConcurrentCommandStarts: Int = ToolDockDefaults.maxConcurrentCommandStarts,
        removeTimeouts: RemoveTimeouts = .default,
        reconcileInterval: TimeInterval = ToolDockDefaults.reconcileIntervalSeconds,
        daemonStartupTvSec: UInt64 = UInt64(Date().timeIntervalSince1970),
        bootTimeProvider: @escaping @Sendable () -> UInt64? = { ProcessHelpers.currentBootTimeTvSec() },
        pidsInGroupProvider: @escaping @Sendable (Int32) -> [Int32] = { ProcessHelpers.pidsInProcessGroup(pgid: $0) },
        processStartTimeProvider: @escaping @Sendable (Int32) -> UInt64? = { ProcessHelpers.processStartTimeTvSec(pid: $0) },
        terminateGroupHandler: @escaping @Sendable (Int32, TimeInterval) async -> Void = { pgid, grace in
            await ProcessHelpers.terminateProcessGroup(pgid: pgid, gracePeriod: grace)
        },
        logRotationHandler: @escaping @Sendable (ToolDockPaths) -> Void = { paths in
            _ = DaemonLogManager.rotateIfNeeded(paths: paths, reopenStdio: true)
        },
        onBroadcastEvent: @escaping @Sendable (IPCEnvelope) async -> Void = { _ in },
        onClientLogEvent: @escaping @Sendable (UUID, LogEntry) async -> Void = { _, _ in }
    ) {
        self.paths = paths
        self.configStore = configStore
        self.config = initialConfig
        self.commandAdapter = commandAdapter
        self.podmanAdapter = podmanAdapter
        self.ollamaAdapter = ollamaAdapter
        self.homeDirectory = homeDirectory
        self.checkWorkingDirectoryExists = checkWorkingDirectoryExists
        self.commandLaunchSemaphore = AsyncSemaphore(limit: maxConcurrentCommandStarts)
        self.removeTimeouts = removeTimeouts
        self.reconcileInterval = reconcileInterval
        self.daemonStartupTvSec = daemonStartupTvSec
        self.bootTimeProvider = bootTimeProvider
        self.pidsInGroupProvider = pidsInGroupProvider
        self.processStartTimeProvider = processStartTimeProvider
        self.terminateGroupHandler = terminateGroupHandler
        self.logRotationHandler = logRotationHandler
        self.onBroadcastEvent = onBroadcastEvent
        self.onClientLogEvent = onClientLogEvent

        for service in initialConfig.services {
            self.states[service.id] = .stopped(serviceId: service.id)
            self.logBuffers[service.id] = LogRingBuffer(serviceId: service.id)
        }
    }

    public func setEventHandlers(
        onBroadcastEvent: @escaping @Sendable (IPCEnvelope) async -> Void,
        onClientLogEvent: @escaping @Sendable (UUID, LogEntry) async -> Void
    ) {
        self.onBroadcastEvent = onBroadcastEvent
        self.onClientLogEvent = onClientLogEvent
    }

    // MARK: - Adapter Hooks (Called by Adapters)

    public func logBuffer(for serviceId: String) -> LogRingBuffer {
        if let existing = logBuffers[serviceId] {
            return existing
        }
        let created = LogRingBuffer(serviceId: serviceId)
        logBuffers[serviceId] = created
        return created
    }

    public func currentSettings() -> AppSettings {
        config.settings
    }

    public func handleAdapterStateChange(_ newState: ServiceState) async {
        guard config.services.contains(where: { $0.id == newState.serviceId }) else { return }
        var merged = newState
        if let existing = states[newState.serviceId], existing.restartRequired, newState.status == .running {
            merged.restartRequired = true
        }
        states[newState.serviceId] = merged
        await writeWidgetSnapshot()
        await emitServiceStateChanged(merged)
    }

    public func handlePodmanMachineStateChange(_ newState: PodmanMachineState) async {
        guard podmanMachineState != newState else { return }
        podmanMachineState = newState
        await writeWidgetSnapshot()
        await emitPodmanMachineStateChanged(newState)
    }

    public func handleOllamaPullProgress(_ event: OllamaPullProgressEvent) async {
        guard let envelope = try? IPCEnvelope.event(name: .ollamaPullProgress, payload: event) else { return }
        await onBroadcastEvent(envelope)
    }

    public func handleRuntimeRecordChange(serviceId: String, record: RuntimeStateRecord?) {
        if let record {
            runtimeRecords[serviceId] = record
        } else {
            runtimeRecords.removeValue(forKey: serviceId)
        }
        persistRuntimeState()
    }

    private func persistRuntimeState() {
        let bootTime = bootTimeProvider() ?? 0
        let file = RuntimeStateFile(
            bootTimeTvSec: bootTime,
            records: Array(runtimeRecords.values).sorted { $0.serviceId < $1.serviceId }
        )
        Task {
            try? await configStore.saveRuntimeState(file)
        }
    }

    // MARK: - Crash-Orphan Recovery

    /// Reads `runtime_state.json`, discards records from a prior boot, and terminates
    /// same-boot orphan PGIDs only when at least one member PID has `pbi_start_tvsec`
    /// within `[startTimeTvSec - 2, daemonStartupTvSec]`.
    public func cleanupOrphans() async {
        let saved: RuntimeStateFile
        do {
            saved = try await configStore.loadRuntimeState()
        } catch {
            return
        }

        let currentBoot = bootTimeProvider()
        guard let currentBoot,
              saved.bootTimeTvSec != 0,
              saved.bootTimeTvSec == currentBoot else {
            // Different boot (or unknown boot time): discard without signaling any PGIDs.
            runtimeRecords.removeAll()
            try? await configStore.saveRuntimeState(
                RuntimeStateFile(bootTimeTvSec: currentBoot ?? 0, records: [])
            )
            return
        }

        for record in saved.records {
            let pids = pidsInGroupProvider(record.pgid)
            let lowerBound = record.startTimeTvSec >= 2 ? (record.startTimeTvSec - 2) : 0
            let upperBound = daemonStartupTvSec

            let matches = pids.contains { pid in
                guard let startTime = processStartTimeProvider(pid) else { return false }
                return startTime >= lowerBound && startTime <= upperBound
            }

            if matches {
                await terminateGroupHandler(record.pgid, 5.0)
            }
        }

        runtimeRecords.removeAll()
        try? await configStore.saveRuntimeState(
            RuntimeStateFile(bootTimeTvSec: currentBoot, records: [])
        )
    }

    // MARK: - Login Auto-Start & Reconciliation

    public func startAutoStartServices() async {
        let autoStartServices = config.services.filter(\.autoStart)
        await writeWidgetSnapshot()

        for service in autoStartServices {
            _ = try? startService(serviceId: service.id)
        }
    }

    public func startReconciliationLoop() {
        reconcileTask?.cancel()
        let interval = max(0.5, reconcileInterval)
        reconcileTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                if Task.isCancelled { break }
                await self?.reconcileOnce()
            }
        }
    }

    public func reconcileOnce() async {
        guard !isShuttingDown else { return }

        logRotationHandler(paths)

        let podmanServices = config.services.filter { $0.type == .podman }
        if !podmanServices.isEmpty {
            let reconciledPodman = await podmanAdapter.reconcile(services: podmanServices)
            let vmState = await podmanAdapter.machineState()
            if vmState != podmanMachineState {
                podmanMachineState = vmState
                await emitPodmanMachineStateChanged(vmState)
            }
            for newState in reconciledPodman {
                guard !activeOperations.contains(newState.serviceId) else { continue }
                await applyReconciledState(newState)
            }
        }

        let ollamaServices = config.services.filter { $0.type == .ollama }
        for service in ollamaServices {
            guard !activeOperations.contains(service.id) else { continue }
            let inspected = await ollamaAdapter.inspect(service: service)
            await applyReconciledState(inspected)
        }

        await writeWidgetSnapshot()
    }

    private func applyReconciledState(_ newState: ServiceState) async {
        let previous = states[newState.serviceId]
        var merged = newState
        if let previous, previous.restartRequired, newState.status == .running {
            merged.restartRequired = true
        }
        if previous == merged {
            return
        }
        states[newState.serviceId] = merged
        await emitServiceStateChanged(merged)
    }

    // MARK: - 21 IPC RPC Implementations

    // 1. list_services
    public func listServices() -> ListServicesResponse {
        let orderedStates = config.services.map { service in
            states[service.id] ?? .stopped(serviceId: service.id)
        }
        return ListServicesResponse(
            services: config.services,
            states: orderedStates,
            podmanMachineState: podmanMachineState
        )
    }

    // 2. add_service
    public func addService(_ request: AddServiceRequest) async throws -> AddServiceResponse {
        try await configMutationSemaphore.withPermit {
            try await self.addServiceUnlocked(request)
        }
    }

    private func addServiceUnlocked(_ request: AddServiceRequest) async throws -> AddServiceResponse {
        let existingIDs = Set(config.services.map(\.id))
        let definition: ServiceDefinition
        do {
            definition = try ToolDockValidator.prepareNewService(
                request.service,
                existingIDs: existingIDs,
                checkWorkingDirectoryExists: checkWorkingDirectoryExists,
                homeDirectory: homeDirectory
            )
        } catch let error as ValidationError {
            throw IPCErrorPayload(code: .validation, message: error.localizedDescription)
        }
        try validateCommandEnvFileIfNeeded(for: definition)

        var updatedConfig = config
        updatedConfig.services.append(definition)
        try await configStore.saveConfig(updatedConfig)
        config = updatedConfig

        let initialState = ServiceState.stopped(serviceId: definition.id)
        states[definition.id] = initialState
        logBuffers[definition.id] = LogRingBuffer(serviceId: definition.id)

        await writeWidgetSnapshot()
        await emitServiceStateChanged(initialState)
        return AddServiceResponse(service: definition, state: initialState)
    }

    private func validateCommandEnvFileIfNeeded(for service: ServiceDefinition) throws {
        guard checkWorkingDirectoryExists,
              case .command(let spec) = service.spec,
              let envFile = spec.trimmedEnvFile else {
            return
        }
        let path = ToolDockPaths.resolveEnvFilePath(
            envFile,
            cwd: spec.cwd,
            homeDirectory: homeDirectory
        )
        do {
            _ = try DotEnvLoader.loadAndParse(path: path, displayPath: envFile)
        } catch let error as DotEnvError {
            throw IPCErrorPayload(code: .validation, message: error.localizedDescription)
        }
    }

    // 3. update_service
    public func updateService(_ request: UpdateServiceRequest) async throws -> UpdateServiceResponse {
        try await configMutationSemaphore.withPermit {
            try await self.updateServiceUnlocked(request)
        }
    }

    private func updateServiceUnlocked(_ request: UpdateServiceRequest) async throws -> UpdateServiceResponse {
        guard let index = config.services.firstIndex(where: { $0.id == request.service.id }) else {
            throw IPCErrorPayload(code: .notFound, message: "Service '\(request.service.id)' not found")
        }

        let normalized = ToolDockValidator.applyingDefaults(to: request.service)
        do {
            try ToolDockValidator.assertValidService(
                normalized,
                checkWorkingDirectoryExists: checkWorkingDirectoryExists,
                homeDirectory: homeDirectory
            )
        } catch let error as ValidationError {
            throw IPCErrorPayload(code: .validation, message: error.localizedDescription)
        }
        try validateCommandEnvFileIfNeeded(for: normalized)

        var updatedConfig = config
        updatedConfig.services[index] = normalized
        try await configStore.saveConfig(updatedConfig)
        config = updatedConfig

        var state = states[normalized.id] ?? .stopped(serviceId: normalized.id)
        let shouldFlagRestart = (state.status == .running || state.status == .starting)
        if shouldFlagRestart {
            state.restartRequired = true
        }
        states[normalized.id] = state

        await writeWidgetSnapshot()
        await emitServiceStateChanged(state)
        return UpdateServiceResponse(
            service: normalized,
            state: state,
            restartRequired: state.restartRequired
        )
    }

    // 4. remove_service
    public func removeService(serviceId: String) async throws -> RemoveServiceResponse {
        guard let service = service(withId: serviceId) else {
            throw IPCErrorPayload(code: .notFound, message: "Service '\(serviceId)' not found")
        }
        guard !activeOperations.contains(serviceId) else {
            throw IPCErrorPayload(
                code: .operationInProgress,
                message: "Operation already in progress for '\(serviceId)'"
            )
        }

        let currentState = states[serviceId] ?? .stopped(serviceId: serviceId)

        activeOperations.insert(serviceId)
        defer { activeOperations.remove(serviceId) }

        let shouldStopManaged = !(service.type == .ollama && currentState.external)
            && (currentState.status == .running || currentState.status == .starting || currentState.status == .stopping)

        if shouldStopManaged {
            let timeout = removeTimeouts.timeout(for: service.type)
            let adapter = self.adapter(for: service.type)
            do {
                _ = try await runWithTimeout(seconds: timeout) {
                    try await adapter.stop(service: service)
                }
            } catch {
                // Preserve config on stop failure or timeout.
                throw IPCErrorPayload(
                    code: .internal,
                    message: "Failed to stop '\(serviceId)' within \(Int(timeout))s before removal: \(error.localizedDescription)"
                )
            }
        }

        await adapter(for: service.type).stopLogStream(service: service)
        if let subscribers = serviceLogSubscribers.removeValue(forKey: serviceId) {
            for (clientID, task) in subscribers {
                task.cancel()
                clientLogServices[clientID]?.remove(serviceId)
            }
        }
        if let buffer = logBuffers.removeValue(forKey: serviceId) {
            await buffer.removeAllSubscribers()
        }

        try await configMutationSemaphore.withPermit {
            try await self.removeServiceConfigUnlocked(serviceId: serviceId)
        }

        await writeWidgetSnapshot()
        return RemoveServiceResponse(removed: true)
    }

    private func removeServiceConfigUnlocked(serviceId: String) async throws {
        guard let currentIndex = config.services.firstIndex(where: { $0.id == serviceId }) else {
            throw IPCErrorPayload(code: .notFound, message: "Service '\(serviceId)' not found")
        }
        var updatedConfig = config
        updatedConfig.services.remove(at: currentIndex)
        try await configStore.saveConfig(updatedConfig)
        config = updatedConfig
        states.removeValue(forKey: serviceId)
        runtimeRecords.removeValue(forKey: serviceId)
        persistRuntimeState()
    }

    // 5. start_service (non-blocking)
    public func startService(serviceId: String) throws -> ServiceStateResponse {
        guard !isShuttingDown else {
            throw IPCErrorPayload(code: .internal, message: "tooldockd is shutting down")
        }
        guard let service = service(withId: serviceId) else {
            throw IPCErrorPayload(code: .notFound, message: "Service '\(serviceId)' not found")
        }
        guard !activeOperations.contains(serviceId) else {
            throw IPCErrorPayload(
                code: .operationInProgress,
                message: "Operation already in progress for '\(serviceId)'"
            )
        }

        activeOperations.insert(serviceId)
        let previous = states[serviceId]
        let startingState = ServiceState(
            serviceId: serviceId,
            status: .starting,
            statusDetail: previous?.statusDetail,
            external: false,
            restartRequired: false
        )
        states[serviceId] = startingState

        Task {
            await self.writeWidgetSnapshot()
            await self.emitServiceStateChanged(startingState)
            await self.executeStart(service: service)
        }

        return ServiceStateResponse(state: startingState)
    }

    private func executeStart(service: ServiceDefinition) async {
        defer { activeOperations.remove(service.id) }
        guard !isShuttingDown else {
            let stopped = ServiceState.stopped(serviceId: service.id)
            states[service.id] = stopped
            return
        }

        var resultState: ServiceState
        do {
            switch service.type {
            case .command:
                // Shared 5-launch concurrency semaphore gates ALL command starts (auto-start + start_service).
                resultState = try await commandLaunchSemaphore.withPermit {
                    try await self.startCommandIfActive(service: service)
                }
                // Guard against an immediate crash completing while unwinding the semaphore permit.
                if resultState.status == .running {
                    let latest = await commandAdapter.inspect(service: service)
                    if latest.status == .error || latest.status == .stopped {
                        resultState = latest
                    }
                }
            case .podman:
                resultState = try await podmanAdapter.start(service: service)
            case .ollama:
                resultState = try await ollamaAdapter.start(service: service)
            }
        } catch {
            resultState = ServiceState(
                serviceId: service.id,
                status: .error,
                errorMessage: error.localizedDescription
            )
        }

        states[service.id] = resultState
        await writeWidgetSnapshot()
        await emitServiceStateChanged(resultState)
    }

    // 6. stop_service (non-blocking)
    public func stopService(serviceId: String) throws -> ServiceStateResponse {
        guard let service = service(withId: serviceId) else {
            throw IPCErrorPayload(code: .notFound, message: "Service '\(serviceId)' not found")
        }
        let current = states[serviceId] ?? .stopped(serviceId: serviceId)
        if service.type == .ollama && current.external {
            throw IPCErrorPayload(
                code: .externalManaged,
                message: "Managed externally — stop via Ollama.app or brew services"
            )
        }
        guard !activeOperations.contains(serviceId) else {
            throw IPCErrorPayload(
                code: .operationInProgress,
                message: "Operation already in progress for '\(serviceId)'"
            )
        }

        activeOperations.insert(serviceId)
        let stoppingState = ServiceState(
            serviceId: serviceId,
            status: .stopping,
            pid: current.pid,
            startedAt: current.startedAt,
            external: current.external,
            restartRequired: current.restartRequired
        )
        states[serviceId] = stoppingState

        Task {
            await self.writeWidgetSnapshot()
            await self.emitServiceStateChanged(stoppingState)
            await self.executeStop(service: service, previous: current)
        }

        return ServiceStateResponse(state: stoppingState)
    }

    private func executeStop(service: ServiceDefinition, previous: ServiceState) async {
        defer { activeOperations.remove(service.id) }

        let resultState: ServiceState
        do {
            resultState = try await adapter(for: service.type).stop(service: service)
        } catch let ipcError as IPCErrorPayload where ipcError.code == .externalManaged {
            resultState = ServiceState(
                serviceId: service.id,
                status: .running,
                statusDetail: "Managed externally",
                external: true
            )
        } catch {
            resultState = ServiceState(
                serviceId: service.id,
                status: .error,
                errorMessage: error.localizedDescription
            )
        }

        states[service.id] = resultState
        await writeWidgetSnapshot()
        await emitServiceStateChanged(resultState)
    }

    // 7. restart_service (non-blocking)
    public func restartService(serviceId: String) throws -> ServiceStateResponse {
        guard !isShuttingDown else {
            throw IPCErrorPayload(code: .internal, message: "tooldockd is shutting down")
        }
        guard let service = service(withId: serviceId) else {
            throw IPCErrorPayload(code: .notFound, message: "Service '\(serviceId)' not found")
        }
        let current = states[serviceId] ?? .stopped(serviceId: serviceId)
        if service.type == .ollama && current.external {
            throw IPCErrorPayload(
                code: .externalManaged,
                message: "Managed externally — restart via Ollama.app or brew services"
            )
        }
        guard !activeOperations.contains(serviceId) else {
            throw IPCErrorPayload(
                code: .operationInProgress,
                message: "Operation already in progress for '\(serviceId)'"
            )
        }

        activeOperations.insert(serviceId)
        let startingState = ServiceState(
            serviceId: serviceId,
            status: .starting,
            statusDetail: "Restarting",
            external: false,
            restartRequired: false
        )
        states[serviceId] = startingState

        Task {
            await self.writeWidgetSnapshot()
            await self.emitServiceStateChanged(startingState)
            await self.executeRestart(service: service)
        }

        return ServiceStateResponse(state: startingState)
    }

    private func executeRestart(service: ServiceDefinition) async {
        defer { activeOperations.remove(service.id) }
        guard !isShuttingDown else {
            states[service.id] = .stopped(serviceId: service.id)
            return
        }

        var resultState: ServiceState
        do {
            switch service.type {
            case .command:
                resultState = try await commandLaunchSemaphore.withPermit {
                    try await self.restartCommandIfActive(service: service)
                }
                if resultState.status == .running {
                    let latest = await commandAdapter.inspect(service: service)
                    if latest.status == .error || latest.status == .stopped {
                        resultState = latest
                    }
                }
            case .podman:
                resultState = try await podmanAdapter.restart(service: service)
            case .ollama:
                resultState = try await ollamaAdapter.restart(service: service)
            }
        } catch let ipcError as IPCErrorPayload where ipcError.code == .externalManaged {
            resultState = ServiceState(
                serviceId: service.id,
                status: .running,
                statusDetail: "Managed externally",
                external: true
            )
        } catch {
            resultState = ServiceState(
                serviceId: service.id,
                status: .error,
                errorMessage: error.localizedDescription
            )
        }

        states[service.id] = resultState
        await writeWidgetSnapshot()
        await emitServiceStateChanged(resultState)
    }

    // 8. subscribe_logs
    public func subscribeLogs(clientID: UUID, serviceId: String) async throws -> SubscribeLogsResponse {
        guard let service = service(withId: serviceId) else {
            throw IPCErrorPayload(code: .notFound, message: "Service '\(serviceId)' not found")
        }

        let buffer = logBuffer(for: serviceId)
        let wasEmpty = (serviceLogSubscribers[serviceId]?.isEmpty ?? true)

        // Replace existing subscription for the same client/service if any.
        if let existingTask = serviceLogSubscribers[serviceId]?[clientID] {
            existingTask.cancel()
        }

        let (snapshot, stream) = await buffer.subscribe(id: clientID)
        let sendLog = onClientLogEvent
        let forwardTask = Task {
            for await entry in stream {
                if Task.isCancelled { break }
                await sendLog(clientID, entry)
            }
        }

        serviceLogSubscribers[serviceId, default: [:]][clientID] = forwardTask
        clientLogServices[clientID, default: []].insert(serviceId)

        if wasEmpty {
            await adapter(for: service.type).startLogStream(service: service)
        }

        return SubscribeLogsResponse(entries: snapshot)
    }

    // 9. unsubscribe_logs
    public func unsubscribeLogs(clientID: UUID, serviceId: String) async throws -> UnsubscribeLogsResponse {
        guard let service = service(withId: serviceId) else {
            throw IPCErrorPayload(code: .notFound, message: "Service '\(serviceId)' not found")
        }
        await removeSubscription(clientID: clientID, service: service)
        return UnsubscribeLogsResponse(unsubscribed: true)
    }

    /// Auto-unsubscribes a disconnected client from all log streams so idle `podman logs -f` / file tails stop.
    public func clientDisconnected(clientID: UUID) async {
        guard let subscribedIDs = clientLogServices.removeValue(forKey: clientID) else { return }
        for serviceId in subscribedIDs {
            if let service = service(withId: serviceId) {
                await removeSubscription(clientID: clientID, service: service)
            } else {
                serviceLogSubscribers[serviceId]?.removeValue(forKey: clientID)?.cancel()
                if let buffer = logBuffers[serviceId] {
                    _ = await buffer.unsubscribe(id: clientID)
                }
            }
        }
    }

    private func removeSubscription(clientID: UUID, service: ServiceDefinition) async {
        clientLogServices[clientID]?.remove(service.id)
        if clientLogServices[clientID]?.isEmpty == true {
            clientLogServices.removeValue(forKey: clientID)
        }

        serviceLogSubscribers[service.id]?.removeValue(forKey: clientID)?.cancel()
        if let buffer = logBuffers[service.id] {
            _ = await buffer.unsubscribe(id: clientID)
        }

        let remaining = serviceLogSubscribers[service.id]?.count ?? 0
        if remaining == 0 {
            serviceLogSubscribers.removeValue(forKey: service.id)
            await adapter(for: service.type).stopLogStream(service: service)
        }
    }

    // 10. discover_podman_containers
    public func discoverPodmanContainers() async throws -> DiscoverPodmanContainersResponse {
        try await podmanAdapter.discoverContainers()
    }

    // inspect_container
    public func inspectContainer(serviceId: String) async throws -> ContainerInspectResponse {
        guard let service = service(withId: serviceId) else {
            throw IPCErrorPayload(code: .notFound, message: "Service '\(serviceId)' not found")
        }
        guard service.type == .podman else {
            throw IPCErrorPayload(code: .validation, message: "Service '\(serviceId)' is not a podman service")
        }
        return try await podmanAdapter.inspectContainer(service: service)
    }

    // 11. start_podman_machine (non-blocking)
    public func startPodmanMachine() -> StartPodmanMachineResponse {
        if podmanMachineOperationActive {
            return StartPodmanMachineResponse(state: podmanMachineState)
        }
        podmanMachineOperationActive = true
        podmanMachineState = .starting

        Task {
            await self.writeWidgetSnapshot()
            await self.emitPodmanMachineStateChanged(.starting)
            await self.executeStartPodmanMachine()
        }
        return StartPodmanMachineResponse(state: .starting)
    }

    private func executeStartPodmanMachine() async {
        defer { podmanMachineOperationActive = false }
        do {
            let finalState = try await podmanAdapter.startMachine()
            podmanMachineState = finalState
        } catch {
            podmanMachineState = .error
        }
        await writeWidgetSnapshot()
        await emitPodmanMachineStateChanged(podmanMachineState)
    }

    // stop_podman_machine (non-blocking)
    public func stopPodmanMachine() -> StartPodmanMachineResponse {
        if podmanMachineOperationActive {
            return StartPodmanMachineResponse(state: podmanMachineState)
        }
        podmanMachineOperationActive = true
        podmanMachineState = .stopping

        Task {
            await self.writeWidgetSnapshot()
            await self.emitPodmanMachineStateChanged(.stopping)
            await self.executeStopPodmanMachine()
        }
        return StartPodmanMachineResponse(state: .stopping)
    }

    private func executeStopPodmanMachine() async {
        defer { podmanMachineOperationActive = false }
        do {
            let finalState = try await podmanAdapter.stopMachine()
            podmanMachineState = finalState
        } catch {
            podmanMachineState = .error
        }
        if podmanMachineState == .stopped {
            let podmanServices = config.services.filter { $0.type == .podman }
            for service in podmanServices {
                guard !activeOperations.contains(service.id) else { continue }
                await applyReconciledState(.stopped(serviceId: service.id))
            }
        }
        await writeWidgetSnapshot()
        await emitPodmanMachineStateChanged(podmanMachineState)
    }

    // 12. ollama_loaded_models
    public func ollamaLoadedModels(serviceId: String) async throws -> OllamaLoadedModelsResponse {
        guard let service = service(withId: serviceId) else {
            throw IPCErrorPayload(code: .notFound, message: "Service '\(serviceId)' not found")
        }
        guard service.type == .ollama else {
            throw IPCErrorPayload(code: .validation, message: "Service '\(serviceId)' is not an ollama service")
        }
        let models = try await ollamaAdapter.loadedModels(service: service)
        return OllamaLoadedModelsResponse(models: models)
    }

    // 13. ollama_unload_model
    public func ollamaUnloadModel(serviceId: String, model: String) async throws -> OllamaUnloadModelResponse {
        guard let service = service(withId: serviceId) else {
            throw IPCErrorPayload(code: .notFound, message: "Service '\(serviceId)' not found")
        }
        guard service.type == .ollama else {
            throw IPCErrorPayload(code: .validation, message: "Service '\(serviceId)' is not an ollama service")
        }
        try await ollamaAdapter.unloadModel(service: service, model: model)
        return OllamaUnloadModelResponse(unloaded: true)
    }

    // 16. ollama_installed_models
    public func ollamaInstalledModels(serviceId: String) async throws -> OllamaInstalledModelsResponse {
        guard let service = service(withId: serviceId) else {
            throw IPCErrorPayload(code: .notFound, message: "Service '\(serviceId)' not found")
        }
        guard service.type == .ollama else {
            throw IPCErrorPayload(code: .validation, message: "Service '\(serviceId)' is not an ollama service")
        }
        let models = try await ollamaAdapter.installedModels(service: service)
        return OllamaInstalledModelsResponse(models: models)
    }

    // 17. ollama_pull_model (non-blocking)
    public func ollamaPullModel(serviceId: String, model: String) async throws -> OllamaPullModelResponse {
        guard let service = service(withId: serviceId) else {
            throw IPCErrorPayload(code: .notFound, message: "Service '\(serviceId)' not found")
        }
        guard service.type == .ollama else {
            throw IPCErrorPayload(code: .validation, message: "Service '\(serviceId)' is not an ollama service")
        }
        return try await ollamaAdapter.pullModel(service: service, model: model)
    }

    // 18. ollama_load_model
    public func ollamaLoadModel(serviceId: String, model: String) async throws -> OllamaLoadModelResponse {
        guard let service = service(withId: serviceId) else {
            throw IPCErrorPayload(code: .notFound, message: "Service '\(serviceId)' not found")
        }
        guard service.type == .ollama else {
            throw IPCErrorPayload(code: .validation, message: "Service '\(serviceId)' is not an ollama service")
        }
        try await ollamaAdapter.loadModel(service: service, model: model)
        return OllamaLoadModelResponse(loaded: true)
    }

    // 19. ollama_delete_model
    public func ollamaDeleteModel(serviceId: String, model: String) async throws -> OllamaDeleteModelResponse {
        guard let service = service(withId: serviceId) else {
            throw IPCErrorPayload(code: .notFound, message: "Service '\(serviceId)' not found")
        }
        guard service.type == .ollama else {
            throw IPCErrorPayload(code: .validation, message: "Service '\(serviceId)' is not an ollama service")
        }
        try await ollamaAdapter.deleteModel(service: service, model: model)
        return OllamaDeleteModelResponse(deleted: true)
    }

    // 14. get_settings
    public func getSettings() -> SettingsResponse {
        SettingsResponse(settings: config.settings)
    }

    // 15. update_settings
    public func updateSettings(_ request: UpdateSettingsRequest) async throws -> SettingsResponse {
        try await configMutationSemaphore.withPermit {
            try await self.updateSettingsUnlocked(request)
        }
    }

    private func updateSettingsUnlocked(_ request: UpdateSettingsRequest) async throws -> SettingsResponse {
        let trimmedMachine = request.settings.podmanMachineName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedMachine.isEmpty else {
            throw IPCErrorPayload(code: .validation, message: "podmanMachineName must not be empty")
        }
        var cleanSettings = request.settings
        cleanSettings.podmanMachineName = trimmedMachine

        var updatedConfig = config
        updatedConfig.settings = cleanSettings
        try await configStore.saveConfig(updatedConfig)
        config = updatedConfig
        return SettingsResponse(settings: cleanSettings)
    }

    // MARK: - Snapshot & Event Helpers

    public func writeWidgetSnapshot() async {
        let entries = config.services.map { service -> WidgetServiceEntry in
            let state = states[service.id] ?? .stopped(serviceId: service.id)
            return WidgetServiceEntry(
                id: service.id,
                name: service.name,
                type: service.type,
                status: state.status,
                autoStart: service.autoStart,
                external: state.external,
                port: service.port
            )
        }
        let snapshot = WidgetSnapshot(
            updatedAt: ISO8601Timestamp.now(),
            podmanMachineState: podmanMachineState,
            services: entries
        )
        try? await configStore.saveWidgetSnapshot(snapshot)
    }

    private func emitServiceStateChanged(_ state: ServiceState) async {
        guard let envelope = try? IPCEnvelope.event(name: .serviceStateChanged, payload: state) else { return }
        await onBroadcastEvent(envelope)
    }

    private func emitPodmanMachineStateChanged(_ state: PodmanMachineState) async {
        guard let envelope = try? IPCEnvelope.event(
            name: .podmanMachineStateChanged,
            payload: PodmanMachineStatePayload(state: state)
        ) else { return }
        await onBroadcastEvent(envelope)
    }

    // MARK: - Graceful Daemon Shutdown

    /// Stops all managed `command` and `ollama` process groups (5s grace -> SIGKILL),
    /// stops lazy log streams, and clears `runtime_state.json`. Podman containers remain running.
    public func shutdown() async {
        guard !isShuttingDown else { return }
        isShuttingDown = true

        reconcileTask?.cancel()
        reconcileTask = nil

        // Cancel log forwarding tasks and stop lazy adapter streams.
        for (serviceId, subs) in serviceLogSubscribers {
            for task in subs.values {
                task.cancel()
            }
            if let service = service(withId: serviceId) {
                await adapter(for: service.type).stopLogStream(service: service)
            }
        }
        serviceLogSubscribers.removeAll()
        clientLogServices.removeAll()
        for buffer in logBuffers.values {
            await buffer.removeAllSubscribers()
        }

        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                await self.commandAdapter.stopAllManaged(gracePeriod: 5.0)
            }
            group.addTask {
                await self.ollamaAdapter.stopAllManaged(gracePeriod: 5.0)
            }
        }

        for service in config.services where service.type == .command || (service.type == .ollama && !(states[service.id]?.external ?? false)) {
            states[service.id] = .stopped(serviceId: service.id)
        }
        await writeWidgetSnapshot()

        runtimeRecords.removeAll()
        let bootTime = bootTimeProvider() ?? 0
        try? await configStore.saveRuntimeState(RuntimeStateFile(bootTimeTvSec: bootTime, records: []))
    }

    // MARK: - Utility

    private func service(withId id: String) -> ServiceDefinition? {
        config.services.first(where: { $0.id == id })
    }

    private func startCommandIfActive(service: ServiceDefinition) async throws -> ServiceState {
        guard !isShuttingDown else {
            return .stopped(serviceId: service.id)
        }
        return try await commandAdapter.start(service: service)
    }

    private func restartCommandIfActive(service: ServiceDefinition) async throws -> ServiceState {
        guard !isShuttingDown else {
            return .stopped(serviceId: service.id)
        }
        return try await commandAdapter.restart(service: service)
    }

    private func adapter(for type: ServiceType) -> any ServiceAdapter {
        switch type {
        case .command: return commandAdapter
        case .podman: return podmanAdapter
        case .ollama: return ollamaAdapter
        }
    }

    private func runWithTimeout<T: Sendable>(
        seconds: TimeInterval,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask {
                try await operation()
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(max(0.05, seconds) * 1_000_000_000))
                throw TimeoutError.exceeded(seconds)
            }
            guard let result = try await group.next() else {
                throw TimeoutError.exceeded(seconds)
            }
            group.cancelAll()
            return result
        }
    }
}
