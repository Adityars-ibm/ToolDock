import Foundation
import ServiceManagement
import SwiftUI
import ToolDockCore
import WidgetKit

struct IdentifiedLogLine: Identifiable, Sendable, Equatable {
    let id: Int
    let entry: LogEntry
    let formattedLocalTime: String
    let displayText: String
}

private enum LogTextFormatter {
    private static let ansiRegex = try? NSRegularExpression(pattern: "\\u{001B}\\[[0-9;?]*[A-Za-z]")

    @MainActor
    private static let localClockFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        formatter.timeZone = .current
        return formatter
    }()

    @MainActor
    static func localTime(from iso: String) -> String {
        if let date = ISO8601Timestamp.date(from: iso) {
            return localClockFormatter.string(from: date)
        }
        if let tRange = iso.range(of: "T") {
            return String(iso[tRange.upperBound...].prefix(8))
        }
        return iso
    }

    static func stripANSI(_ text: String) -> String {
        guard text.contains("\u{001B}"), let regex = ansiRegex else { return text }
        let range = NSRange(text.startIndex..., in: text)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: "")
    }
}

enum ServiceFilterMode: String, CaseIterable, Identifiable {
    case all = "All"
    case running = "Running"
    case autoStart = "Auto-start"
    case stoppedOrError = "Stopped / Error"

    var id: String { rawValue }
}

@MainActor
final class AppState: ObservableObject {
    @Published var services: [ServiceDefinition] = []
    @Published var states: [String: ServiceState] = [:]
    @Published var podmanMachineState: PodmanMachineState = .stopped
    @Published var settings = AppSettings.default

    @Published var isConnectedToDaemon = false
    @Published var daemonStatusMessage: String?
    @Published var errorBanner: String?
    @Published var toastMessage: String?

    @Published var searchQuery = ""
    @Published var filterMode: ServiceFilterMode = .all
    @Published var selectedServiceId: String?

    @Published var logsByService: [String: [IdentifiedLogLine]] = [:]
    @Published var logRevisionByService: [String: Int] = [:]
    private var nextLogLineId = 0
    /// Maps each active view instance token to the serviceId whose logs it displays,
    /// so `MainDashboardView` and `InspectorWindowView` never collide on subscribe/unsubscribe.
    private var logSubscriptionOwners: [UUID: String] = [:]
    private var subscribedLogServiceIds: Set<String> = []

    @Published var loadedModelsByService: [String: [LoadedOllamaModel]] = [:]
    @Published var loadingOllamaModels: Set<String> = []
    @Published var installedOllamaModelsByService: [String: [InstalledOllamaModel]] = [:]
    @Published var loadingInstalledOllamaModels: Set<String> = []
    @Published var ollamaModelsUpdatedAt: [String: Date] = [:]
    @Published var ollamaModelsErrorByService: [String: String] = [:]
    @Published var activePullsByService: [String: [String: OllamaPullProgressEvent]] = [:]
    @Published var ollamaBusyModelActions: Set<String> = []

    @Published var containerInspectByService: [String: ContainerInspectInfo] = [:]
    @Published var containerInspectUpdatedAt: [String: Date] = [:]
    @Published var containerInspectError: [String: String] = [:]
    @Published var inspectingContainers: Set<String> = []

    @Published var discoveredContainers: [DiscoveredPodmanContainer] = []
    @Published var isPodmanMachineRunningForDiscovery = false
    @Published var isDiscoveringPodman = false

    @Published var mainOnboardingSheetPresented = false
    @Published var inspectorOnboardingSheetPresented = false
    @Published var editingService: ServiceDefinition?
    @Published var inspectorTargetServiceId: String?
    @Published var pendingOpenMainWindowForAdd = false
    @Published var pendingReopenMainWindow = false

    @Published var mainAppLoginStatus: SMAppService.Status = .notRegistered
    @Published var daemonAgentStatus: SMAppService.Status = .notRegistered

    private var daemonClient: DaemonClient?
    private var hasStarted = false
    private var toastClearTask: Task<Void, Never>?
    private var pullClearTasks: [String: Task<Void, Never>] = [:]

    static let daemonPlistName = "com.tooldock.daemon.plist"

    // MARK: - Computed Properties

    var totalCount: Int { services.count }

    var runningCount: Int {
        services.filter { state(for: $0.id).status == .running }.count
    }

    var autoStartCount: Int {
        services.filter(\.autoStart).count
    }

    var hasError: Bool {
        services.contains { state(for: $0.id).status == .error }
    }

    var hasPodmanServices: Bool {
        services.contains { $0.type == .podman }
    }

    var canStartAny: Bool {
        services.contains {
            let status = state(for: $0.id).status
            return status == .stopped || status == .error
        }
    }

    var canStopAny: Bool {
        services.contains {
            let svcState = state(for: $0.id)
            return svcState.status == .running && !svcState.external
        }
    }

    var filteredServices: [ServiceDefinition] {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return services.filter { service in
            let svcState = state(for: service.id)
            switch filterMode {
            case .all:
                break
            case .running:
                if svcState.status != .running { return false }
            case .autoStart:
                if !service.autoStart { return false }
            case .stoppedOrError:
                if svcState.status == .running { return false }
            }

            guard !query.isEmpty else { return true }
            if service.name.lowercased().contains(query) { return true }
            if service.id.lowercased().contains(query) { return true }
            if let port = service.port, String(port).contains(query) { return true }
            if summaryText(for: service).lowercased().contains(query) { return true }
            return false
        }
    }

    var selectedService: ServiceDefinition? {
        guard let selectedServiceId else { return services.first }
        return services.first { $0.id == selectedServiceId }
    }

    var selectedState: ServiceState? {
        guard let service = selectedService else { return nil }
        return state(for: service.id)
    }

    var selectedLogs: [IdentifiedLogLine] {
        guard let service = selectedService else { return [] }
        return logsByService[service.id] ?? []
    }

    private func makeIdentifiedLogLine(_ entry: LogEntry) -> IdentifiedLogLine {
        nextLogLineId += 1
        return IdentifiedLogLine(
            id: nextLogLineId,
            entry: entry,
            formattedLocalTime: LogTextFormatter.localTime(from: entry.timestamp),
            displayText: LogTextFormatter.stripANSI(entry.text)
        )
    }

    func state(for serviceId: String) -> ServiceState {
        states[serviceId] ?? ServiceState.stopped(serviceId: serviceId)
    }

    func summaryText(for service: ServiceDefinition) -> String {
        switch service.spec {
        case let .command(spec):
            if let shell = spec.shellCommand, !shell.isEmpty {
                return shell
            }
            let exec = spec.executable ?? ""
            if spec.args.isEmpty { return exec }
            return ([exec] + spec.args).joined(separator: " ")
        case let .podman(spec):
            return spec.containerName
        case let .ollama(spec):
            let port = service.port ?? OllamaSpec.defaultPort
            return "\(spec.host):\(port)"
        }
    }

    // MARK: - Lifecycle

    func start() {
        guard !hasStarted else { return }
        hasStarted = true

        registerLoginItemsIfNeeded()
        refreshLoginItemStatuses()

        do {
            let client = try DaemonClient()
            self.daemonClient = client
            Task { [weak self] in
                await client.start(
                    onEvent: { [weak self] event in
                        await self?.handleEvent(event)
                    },
                    onConnectionStateChanged: { [weak self] connected, message in
                        await self?.handleConnectionChange(connected: connected, message: message)
                    }
                )
            }
        } catch {
            daemonStatusMessage = "App Group / socket error: \(error.localizedDescription)"
            isConnectedToDaemon = false
        }
    }

    func registerLoginItemsIfNeeded() {
        let defaultsKey = "ToolDockDidAttemptSMAppServiceRegistration"
        let didAttempt = UserDefaults.standard.bool(forKey: defaultsKey)
        if !didAttempt {
            UserDefaults.standard.set(true, forKey: defaultsKey)
            registerLoginItems()
        } else {
            refreshLoginItemStatuses()
        }
    }

    func registerLoginItems() {
        do {
            if SMAppService.mainApp.status != .enabled {
                try SMAppService.mainApp.register()
            }
        } catch {
            errorBanner = "Could not register ToolDock login item: \(error.localizedDescription)"
        }

        let agentService = SMAppService.agent(plistName: Self.daemonPlistName)
        do {
            if agentService.status != .enabled {
                try agentService.register()
            }
        } catch {
            errorBanner = "Could not register tooldockd agent: \(error.localizedDescription)"
        }

        refreshLoginItemStatuses()
    }

    func refreshLoginItemStatuses() {
        mainAppLoginStatus = SMAppService.mainApp.status
        daemonAgentStatus = SMAppService.agent(plistName: Self.daemonPlistName).status
    }

    private func handleConnectionChange(connected: Bool, message: String?) async {
        isConnectedToDaemon = connected
        daemonStatusMessage = message
        if connected {
            await refreshServices()
            await loadSettings()
            let activeIds = Set(logSubscriptionOwners.values)
            subscribedLogServiceIds.removeAll()
            for svcId in activeIds {
                await subscribeLogs(serviceId: svcId)
            }
        } else {
            // Clear unfinished pull progress bars so they never spin indefinitely after disconnect.
            for (svcId, pulls) in activePullsByService {
                let remaining = pulls.filter { $0.value.done || !($0.value.error ?? "").isEmpty }
                if remaining.isEmpty {
                    activePullsByService.removeValue(forKey: svcId)
                } else {
                    activePullsByService[svcId] = remaining
                }
            }
        }
    }

    private func handleEvent(_ event: IPCEnvelope) async {
        guard let eventName = event.eventName else { return }
        switch eventName {
        case .serviceStateChanged:
            if let updated = try? event.decodePayload(ServiceState.self) {
                states[updated.serviceId] = updated
                WidgetCenter.shared.reloadAllTimelines()
                let serviceType = services.first(where: { $0.id == updated.serviceId })?.type
                if serviceType == .ollama {
                    if updated.status == .running,
                       updated.serviceId == selectedService?.id || updated.serviceId == inspectorTargetServiceId {
                        let svcId = updated.serviceId
                        Task { [weak self] in
                            await self?.refreshAllOllamaModels(serviceId: svcId)
                        }
                    } else if updated.status == .stopped || updated.status == .error {
                        loadedModelsByService[updated.serviceId] = []
                        ollamaModelsUpdatedAt.removeValue(forKey: updated.serviceId)
                    }
                } else if serviceType == .podman {
                    containerInspectByService.removeValue(forKey: updated.serviceId)
                    containerInspectUpdatedAt.removeValue(forKey: updated.serviceId)
                    containerInspectError.removeValue(forKey: updated.serviceId)
                }
            }
        case .logLine:
            if let line = try? event.decodePayload(LogEntry.self) {
                var lines = logsByService[line.serviceId] ?? []
                lines.append(makeIdentifiedLogLine(line))
                if lines.count > ToolDockDefaults.logBufferLines {
                    lines.removeFirst(lines.count - ToolDockDefaults.logBufferLines)
                }
                logsByService[line.serviceId] = lines
                logRevisionByService[line.serviceId, default: 0] += 1
            }
        case .podmanMachineStateChanged:
            if let payload = try? event.decodePayload(PodmanMachineStatePayload.self) {
                podmanMachineState = payload.state
                isPodmanMachineRunningForDiscovery = payload.state == .running
                containerInspectByService.removeAll()
                containerInspectUpdatedAt.removeAll()
                containerInspectError.removeAll()
                if payload.state == .running && (mainOnboardingSheetPresented || inspectorOnboardingSheetPresented) {
                    Task { [weak self] in
                        await self?.discoverPodmanContainers()
                    }
                }
            }
        case .ollamaPullProgress:
            if let progress = try? event.decodePayload(OllamaPullProgressEvent.self) {
                let key = ollamaBusyKey(serviceId: progress.serviceId, model: progress.model)
                // Cancel any pending auto-clear from a prior completed pull of the same model.
                pullClearTasks.removeValue(forKey: key)?.cancel()

                var pulls = activePullsByService[progress.serviceId] ?? [:]
                pulls[progress.model] = progress
                activePullsByService[progress.serviceId] = pulls

                if progress.done {
                    if let error = progress.error, !error.isEmpty {
                        errorBanner = "Failed to pull \(progress.model): \(error)"
                    } else {
                        showToast("Pulled \(progress.model)")
                        let svcId = progress.serviceId
                        let modelName = progress.model
                        Task { [weak self] in
                            await self?.refreshAllOllamaModels(serviceId: svcId)
                        }
                        pullClearTasks[key] = Task { [weak self] in
                            try? await Task.sleep(nanoseconds: 2_000_000_000)
                            guard !Task.isCancelled, let self else { return }
                            self.pullClearTasks.removeValue(forKey: key)
                            if let current = self.activePullsByService[svcId]?[modelName],
                               current.done && (current.error == nil || current.error?.isEmpty == true) {
                                self.activePullsByService[svcId]?.removeValue(forKey: modelName)
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - RPC Actions

    func refreshServices() async {
        guard let daemonClient else { return }
        do {
            let response: ListServicesResponse = try await daemonClient.send(.listServices)
            services = response.services
            var stateMap: [String: ServiceState] = [:]
            for state in response.states {
                stateMap[state.serviceId] = state
            }
            states = stateMap
            podmanMachineState = response.podmanMachineState
            if selectedServiceId == nil || !services.contains(where: { $0.id == selectedServiceId }) {
                selectedServiceId = services.first?.id
            }
            daemonStatusMessage = nil
            isConnectedToDaemon = true
        } catch {
            daemonStatusMessage = "Unable to refresh services: \(error.localizedDescription)"
        }
    }

    func toggleService(id: String) async {
        let current = state(for: id)
        guard !current.external else { return }
        if current.status == .running {
            await stopService(id: id)
        } else {
            await startService(id: id)
        }
    }

    @discardableResult
    func startService(id: String, clearErrorOnSuccess: Bool = true) async -> String? {
        guard let daemonClient else { return "Daemon unavailable" }
        let before = states[id]
        do {
            let response: ServiceStateResponse = try await daemonClient.send(
                .startService,
                payload: ServiceIDRequest(serviceId: id)
            )
            let current = states[id]
            // Guard against a fast push event (.running/.error) already superseding a transitional RPC reply.
            if current == before || (!response.state.status.isTransitional) || (current?.status.isTransitional == true) {
                states[id] = response.state
            }
            if clearErrorOnSuccess {
                errorBanner = nil
            }
            return nil
        } catch {
            let msg = "Failed to start \(nameForService(id)): \(error.localizedDescription)"
            if clearErrorOnSuccess {
                errorBanner = msg
            }
            return msg
        }
    }

    @discardableResult
    func stopService(id: String, clearErrorOnSuccess: Bool = true) async -> String? {
        guard let daemonClient else { return "Daemon unavailable" }
        let current = state(for: id)
        if current.external {
            showToast("Managed externally — stop via Ollama.app or brew services")
            return nil
        }
        let before = states[id]
        do {
            let response: ServiceStateResponse = try await daemonClient.send(
                .stopService,
                payload: ServiceIDRequest(serviceId: id)
            )
            let latest = states[id]
            if latest == before || (!response.state.status.isTransitional) || (latest?.status.isTransitional == true) {
                states[id] = response.state
            }
            if clearErrorOnSuccess {
                errorBanner = nil
            }
            return nil
        } catch {
            let msg = "Failed to stop \(nameForService(id)): \(error.localizedDescription)"
            if clearErrorOnSuccess {
                errorBanner = msg
            }
            return msg
        }
    }

    func restartService(id: String) async {
        guard let daemonClient else { return }
        let current = state(for: id)
        if current.external {
            showToast("Managed externally — stop via Ollama.app or brew services")
            return
        }
        let before = states[id]
        do {
            let response: ServiceStateResponse = try await daemonClient.send(
                .restartService,
                payload: ServiceIDRequest(serviceId: id)
            )
            let latest = states[id]
            if latest == before || (!response.state.status.isTransitional) || (latest?.status.isTransitional == true) {
                states[id] = response.state
            }
            errorBanner = nil
            showToast("Restarting \(nameForService(id))")
        } catch {
            errorBanner = "Failed to restart \(nameForService(id)): \(error.localizedDescription)"
        }
    }

    /// Fans out `start_service` for every `stopped` and `error` service.
    /// Daemon-side semaphore caps concurrent `command` spawns at 5.
    func startAll() async {
        let targets = services.filter {
            let status = state(for: $0.id).status
            return status == .stopped || status == .error
        }
        let failures = await withTaskGroup(of: String?.self, returning: [String].self) { group in
            for service in targets {
                group.addTask { await self.startService(id: service.id, clearErrorOnSuccess: false) }
            }
            var collected: [String] = []
            for await err in group {
                if let err { collected.append(err) }
            }
            return collected
        }
        if failures.isEmpty {
            errorBanner = nil
        } else if failures.count == 1 {
            errorBanner = failures[0]
        } else {
            errorBanner = "\(failures.count) services failed to start: \(failures.joined(separator: " · "))"
        }
    }

    /// Fans out `stop_service` for every `running` non-external service,
    /// explicitly skipping externally managed Ollama instances.
    func stopAll() async {
        let targets = services.filter {
            let svcState = state(for: $0.id)
            return svcState.status == .running && !svcState.external
        }
        let failures = await withTaskGroup(of: String?.self, returning: [String].self) { group in
            for service in targets {
                group.addTask { await self.stopService(id: service.id, clearErrorOnSuccess: false) }
            }
            var collected: [String] = []
            for await err in group {
                if let err { collected.append(err) }
            }
            return collected
        }
        if failures.isEmpty {
            errorBanner = nil
        } else if failures.count == 1 {
            errorBanner = failures[0]
        } else {
            errorBanner = "\(failures.count) services failed to stop: \(failures.joined(separator: " · "))"
        }
    }

    func addService(_ input: ServiceInput) async -> Bool {
        guard let daemonClient else {
            errorBanner = "Daemon unavailable"
            return false
        }
        do {
            let response: AddServiceResponse = try await daemonClient.send(
                .addService,
                payload: AddServiceRequest(service: input)
            )
            services.append(response.service)
            states[response.service.id] = response.state
            selectedServiceId = response.service.id
            errorBanner = nil
            showToast("Added \(response.service.name)")
            WidgetCenter.shared.reloadAllTimelines()
            return true
        } catch {
            errorBanner = error.localizedDescription
            return false
        }
    }

    func updateService(_ service: ServiceDefinition) async -> Bool {
        guard let daemonClient else {
            errorBanner = "Daemon unavailable"
            return false
        }
        do {
            let response: UpdateServiceResponse = try await daemonClient.send(
                .updateService,
                payload: UpdateServiceRequest(service: service)
            )
            if let index = services.firstIndex(where: { $0.id == response.service.id }) {
                services[index] = response.service
            }
            states[response.service.id] = response.state
            errorBanner = nil
            if response.restartRequired {
                showToast("Saved \(response.service.name) — restart required")
            } else {
                showToast("Saved \(response.service.name)")
            }
            WidgetCenter.shared.reloadAllTimelines()
            return true
        } catch {
            errorBanner = error.localizedDescription
            return false
        }
    }

    func toggleAutoStart(for service: ServiceDefinition) async {
        var updated = service
        updated.autoStart.toggle()
        _ = await updateService(updated)
    }

    func removeService(id: String) async {
        guard let daemonClient else { return }
        let name = nameForService(id)
        let serviceType = services.first(where: { $0.id == id })?.type
        // Match daemon stop timeouts (35s for Podman, 10s for command/Ollama) with client headroom.
        let removeTimeout: TimeInterval = serviceType == .podman ? 40.0 : 15.0
        do {
            let _: RemoveServiceResponse = try await daemonClient.send(
                .removeService,
                payload: ServiceIDRequest(serviceId: id),
                timeout: removeTimeout
            )
            services.removeAll { $0.id == id }
            states.removeValue(forKey: id)
            logsByService.removeValue(forKey: id)
            logRevisionByService.removeValue(forKey: id)
            loadedModelsByService.removeValue(forKey: id)
            loadingOllamaModels.remove(id)
            installedOllamaModelsByService.removeValue(forKey: id)
            loadingInstalledOllamaModels.remove(id)
            ollamaModelsUpdatedAt.removeValue(forKey: id)
            ollamaModelsErrorByService.removeValue(forKey: id)
            containerInspectByService.removeValue(forKey: id)
            containerInspectUpdatedAt.removeValue(forKey: id)
            containerInspectError.removeValue(forKey: id)
            inspectingContainers.remove(id)
            activePullsByService.removeValue(forKey: id)
            let prefix = "\(id)::"
            ollamaBusyModelActions = ollamaBusyModelActions.filter { !$0.hasPrefix(prefix) }
            for (key, task) in pullClearTasks where key.hasPrefix(prefix) {
                task.cancel()
                pullClearTasks.removeValue(forKey: key)
            }
            subscribedLogServiceIds.remove(id)
            logSubscriptionOwners = logSubscriptionOwners.filter { $0.value != id }
            if selectedServiceId == id {
                selectedServiceId = services.first?.id
            }
            errorBanner = nil
            showToast("Removed \(name)")
            WidgetCenter.shared.reloadAllTimelines()
        } catch {
            errorBanner = "Failed to remove \(name): \(error.localizedDescription)"
        }
    }

    // MARK: - Logs (reference-counted over persistent event stream connection)

    func acquireLogSubscription(serviceId: String, owner: UUID) async {
        if let previous = logSubscriptionOwners[owner] {
            if previous == serviceId {
                if !subscribedLogServiceIds.contains(serviceId) {
                    await subscribeLogs(serviceId: serviceId)
                }
                return
            }
            await releaseLogSubscription(owner: owner)
        }
        logSubscriptionOwners[owner] = serviceId
        if !subscribedLogServiceIds.contains(serviceId) {
            await subscribeLogs(serviceId: serviceId)
        }
    }

    func releaseLogSubscription(owner: UUID) async {
        guard let serviceId = logSubscriptionOwners.removeValue(forKey: owner) else { return }
        if !logSubscriptionOwners.values.contains(serviceId) {
            await unsubscribeLogs(serviceId: serviceId)
        }
    }

    func subscribeLogs(serviceId: String) async {
        guard let daemonClient, isConnectedToDaemon else { return }
        subscribedLogServiceIds.insert(serviceId)
        do {
            let response: SubscribeLogsResponse = try await daemonClient.sendOnStream(
                .subscribeLogs,
                payload: ServiceIDRequest(serviceId: serviceId)
            )
            // If all owners unsubscribed while the RPC was in flight, clean up immediately.
            guard logSubscriptionOwners.values.contains(serviceId) else {
                await unsubscribeLogs(serviceId: serviceId)
                return
            }
            logsByService[serviceId] = response.entries.map { makeIdentifiedLogLine($0) }
            logRevisionByService[serviceId, default: 0] += 1
        } catch is CancellationError {
            subscribedLogServiceIds.remove(serviceId)
        } catch {
            subscribedLogServiceIds.remove(serviceId)
            if isConnectedToDaemon {
                errorBanner = "Log stream error: \(error.localizedDescription)"
            }
        }
    }

    func unsubscribeLogs(serviceId: String) async {
        guard let daemonClient else { return }
        subscribedLogServiceIds.remove(serviceId)
        if !logSubscriptionOwners.values.contains(serviceId) {
            logsByService.removeValue(forKey: serviceId)
            logRevisionByService.removeValue(forKey: serviceId)
        }
        let _: UnsubscribeLogsResponse? = try? await daemonClient.sendOnStream(
            .unsubscribeLogs,
            payload: ServiceIDRequest(serviceId: serviceId)
        )
    }

    func unsubscribeActiveLogs() async {
        let activeIds = subscribedLogServiceIds
        logSubscriptionOwners.removeAll()
        for id in activeIds {
            await unsubscribeLogs(serviceId: id)
        }
    }

    /// Clears only the local UI log mirror; daemon ring buffer remains intact.
    func clearLocalLogs(serviceId: String) {
        logsByService[serviceId] = []
        logRevisionByService[serviceId, default: 0] += 1
    }

    // MARK: - Podman

    func discoverPodmanContainers() async {
        guard let daemonClient else { return }
        isDiscoveringPodman = true
        defer { isDiscoveringPodman = false }
        do {
            let response: DiscoverPodmanContainersResponse = try await daemonClient.send(
                .discoverPodmanContainers
            )
            isPodmanMachineRunningForDiscovery = response.machineRunning
            discoveredContainers = response.containers
            podmanMachineState = response.machineRunning ? .running : .stopped
        } catch {
            errorBanner = "Podman discovery failed: \(error.localizedDescription)"
            isPodmanMachineRunningForDiscovery = false
            discoveredContainers = []
        }
    }

    func startPodmanMachine() async {
        guard let daemonClient else { return }
        do {
            let response: StartPodmanMachineResponse = try await daemonClient.send(
                .startPodmanMachine
            )
            podmanMachineState = response.state
            showToast("Starting Podman machine…")
        } catch {
            errorBanner = "Failed to start Podman machine: \(error.localizedDescription)"
        }
    }

    func stopPodmanMachine() async {
        guard let daemonClient else { return }
        do {
            let response: StartPodmanMachineResponse = try await daemonClient.send(
                .stopPodmanMachine
            )
            podmanMachineState = response.state
            if response.state == .stopping {
                showToast("Stopping Podman machine…")
            }
        } catch {
            errorBanner = "Failed to stop Podman machine: \(error.localizedDescription)"
        }
    }

    func inspectContainer(serviceId: String) async {
        guard let daemonClient else { return }
        guard inspectingContainers.insert(serviceId).inserted else { return }
        defer { inspectingContainers.remove(serviceId) }
        do {
            let response: ContainerInspectResponse = try await daemonClient.send(
                .inspectContainer,
                payload: ServiceIDRequest(serviceId: serviceId),
                timeout: 20.0
            )
            if !response.machineRunning {
                containerInspectByService.removeValue(forKey: serviceId)
                containerInspectUpdatedAt.removeValue(forKey: serviceId)
                containerInspectError.removeValue(forKey: serviceId)
                if !podmanMachineState.isTransitional && podmanMachineState != .unavailable {
                    podmanMachineState = .stopped
                }
                return
            }
            if let inspect = response.inspect {
                containerInspectByService[serviceId] = inspect
            } else {
                containerInspectByService.removeValue(forKey: serviceId)
            }
            containerInspectUpdatedAt[serviceId] = Date()
            containerInspectError.removeValue(forKey: serviceId)
        } catch {
            // Preserve last-known-good cached inspect snapshot on transient errors.
            containerInspectError[serviceId] = "Failed to inspect container: \(error.localizedDescription)"
        }
    }

    // MARK: - Ollama

    func isOllamaModelBusy(serviceId: String, model: String) -> Bool {
        ollamaBusyModelActions.contains(ollamaBusyKey(serviceId: serviceId, model: model))
    }

    private func ollamaBusyKey(serviceId: String, model: String) -> String {
        "\(serviceId)::\(model)"
    }

    func refreshAllOllamaModels(serviceId: String) async {
        async let loadedErr = loadOllamaModels(serviceId: serviceId, updateErrorBanner: false)
        async let installedErr = refreshInstalledOllamaModels(serviceId: serviceId, updateErrorBanner: false)
        let errors = await [loadedErr, installedErr].compactMap { $0 }
        if errors.isEmpty {
            ollamaModelsErrorByService.removeValue(forKey: serviceId)
        } else {
            ollamaModelsErrorByService[serviceId] = errors.joined(separator: " · ")
        }
    }

    @discardableResult
    func loadOllamaModels(serviceId: String, updateErrorBanner: Bool = true) async -> String? {
        guard let daemonClient else { return nil }
        guard loadingOllamaModels.insert(serviceId).inserted else { return nil }
        defer { loadingOllamaModels.remove(serviceId) }
        do {
            let response: OllamaLoadedModelsResponse = try await daemonClient.send(
                .ollamaLoadedModels,
                payload: ServiceIDRequest(serviceId: serviceId)
            )
            loadedModelsByService[serviceId] = response.models
            ollamaModelsUpdatedAt[serviceId] = Date()
            if updateErrorBanner {
                ollamaModelsErrorByService.removeValue(forKey: serviceId)
            }
            return nil
        } catch {
            let message = "Failed to load Ollama models: \(error.localizedDescription)"
            if updateErrorBanner {
                ollamaModelsErrorByService[serviceId] = message
            }
            return message
        }
    }

    @discardableResult
    func refreshInstalledOllamaModels(serviceId: String, updateErrorBanner: Bool = true) async -> String? {
        guard let daemonClient else { return nil }
        guard loadingInstalledOllamaModels.insert(serviceId).inserted else { return nil }
        defer { loadingInstalledOllamaModels.remove(serviceId) }
        do {
            let response: OllamaInstalledModelsResponse = try await daemonClient.send(
                .ollamaInstalledModels,
                payload: ServiceIDRequest(serviceId: serviceId)
            )
            installedOllamaModelsByService[serviceId] = response.models
            ollamaModelsUpdatedAt[serviceId] = Date()
            if updateErrorBanner {
                ollamaModelsErrorByService.removeValue(forKey: serviceId)
            }
            return nil
        } catch {
            let message = "Failed to list installed Ollama models: \(error.localizedDescription)"
            if updateErrorBanner {
                ollamaModelsErrorByService[serviceId] = message
            }
            return message
        }
    }

    func pullOllamaModel(serviceId: String, model: String) async {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let daemonClient else { return }

        // Insert optimistic placeholder BEFORE sending the RPC so a fast daemon
        // `ollama_pull_progress` (`done: true`) event can never be overwritten.
        let placeholderKey = ollamaBusyKey(serviceId: serviceId, model: trimmed)
        pullClearTasks.removeValue(forKey: placeholderKey)?.cancel()
        let placeholder = OllamaPullProgressEvent(
            serviceId: serviceId,
            model: trimmed,
            status: "Starting pull…",
            done: false
        )
        let insertedPlaceholder: Bool
        if let existing = activePullsByService[serviceId]?[trimmed], !existing.done {
            insertedPlaceholder = false
        } else {
            var pulls = activePullsByService[serviceId] ?? [:]
            pulls[trimmed] = placeholder
            activePullsByService[serviceId] = pulls
            insertedPlaceholder = true
        }

        do {
            let response: OllamaPullModelResponse = try await daemonClient.send(
                .ollamaPullModel,
                payload: OllamaModelActionRequest(serviceId: serviceId, model: trimmed)
            )
            if response.accepted {
                // Migrate placeholder only if daemon normalized the model name AND no event arrived yet.
                if response.model != trimmed {
                    let responseKey = ollamaBusyKey(serviceId: serviceId, model: response.model)
                    pullClearTasks.removeValue(forKey: responseKey)?.cancel()
                    if insertedPlaceholder, activePullsByService[serviceId]?[trimmed] == placeholder {
                        activePullsByService[serviceId]?.removeValue(forKey: trimmed)
                    }
                    if activePullsByService[serviceId]?[response.model] == nil {
                        var pulls = activePullsByService[serviceId] ?? [:]
                        pulls[response.model] = OllamaPullProgressEvent(
                            serviceId: serviceId,
                            model: response.model,
                            status: "Starting pull…",
                            done: false
                        )
                        activePullsByService[serviceId] = pulls
                    }
                }
                errorBanner = nil
                showToast("Pulling \(response.model)…")
            } else {
                if insertedPlaceholder, activePullsByService[serviceId]?[trimmed] == placeholder {
                    activePullsByService[serviceId]?.removeValue(forKey: trimmed)
                }
                showToast("Pull already in progress for \(response.model)")
            }
        } catch {
            if insertedPlaceholder, activePullsByService[serviceId]?[trimmed] == placeholder {
                activePullsByService[serviceId]?.removeValue(forKey: trimmed)
            }
            errorBanner = "Failed to pull \(trimmed): \(error.localizedDescription)"
        }
    }

    func dismissPullStatus(serviceId: String, model: String) {
        let key = ollamaBusyKey(serviceId: serviceId, model: model)
        pullClearTasks.removeValue(forKey: key)?.cancel()
        activePullsByService[serviceId]?.removeValue(forKey: model)
    }

    func loadOllamaModel(serviceId: String, model: String) async {
        guard let daemonClient else { return }
        let key = ollamaBusyKey(serviceId: serviceId, model: model)
        ollamaBusyModelActions.insert(key)
        defer { ollamaBusyModelActions.remove(key) }
        do {
            let _: OllamaLoadModelResponse = try await daemonClient.send(
                .ollamaLoadModel,
                payload: OllamaModelActionRequest(serviceId: serviceId, model: model),
                timeout: 65.0 // Covers daemon's 60s load timeout + headroom.
            )
            errorBanner = nil
            showToast("Loaded \(model)")
            await loadOllamaModels(serviceId: serviceId)
        } catch {
            errorBanner = "Failed to load \(model): \(error.localizedDescription)"
        }
    }

    func unloadOllamaModel(serviceId: String, model: String) async {
        guard let daemonClient else { return }
        let key = ollamaBusyKey(serviceId: serviceId, model: model)
        ollamaBusyModelActions.insert(key)
        defer { ollamaBusyModelActions.remove(key) }
        do {
            let _: OllamaUnloadModelResponse = try await daemonClient.send(
                .ollamaUnloadModel,
                payload: OllamaUnloadModelRequest(serviceId: serviceId, model: model)
            )
            loadedModelsByService[serviceId]?.removeAll { $0.name == model }
            errorBanner = nil
            showToast("Unloaded \(model)")
            await loadOllamaModels(serviceId: serviceId)
        } catch {
            errorBanner = "Failed to unload \(model): \(error.localizedDescription)"
        }
    }

    func deleteOllamaModel(serviceId: String, model: String) async {
        guard let daemonClient else { return }
        let key = ollamaBusyKey(serviceId: serviceId, model: model)
        ollamaBusyModelActions.insert(key)
        defer { ollamaBusyModelActions.remove(key) }
        do {
            let _: OllamaDeleteModelResponse = try await daemonClient.send(
                .ollamaDeleteModel,
                payload: OllamaModelActionRequest(serviceId: serviceId, model: model)
            )
            installedOllamaModelsByService[serviceId]?.removeAll { $0.name == model }
            loadedModelsByService[serviceId]?.removeAll { $0.name == model }
            errorBanner = nil
            showToast("Deleted \(model)")
            await refreshInstalledOllamaModels(serviceId: serviceId)
            await loadOllamaModels(serviceId: serviceId)
        } catch {
            errorBanner = "Failed to delete \(model): \(error.localizedDescription)"
        }
    }

    // MARK: - Settings

    func loadSettings() async {
        guard let daemonClient else { return }
        do {
            let response: SettingsResponse = try await daemonClient.send(.getSettings)
            settings = response.settings
        } catch {
            errorBanner = "Could not load settings: \(error.localizedDescription)"
        }
    }

    func saveSettings(_ newSettings: AppSettings) async -> Bool {
        guard let daemonClient else { return false }
        do {
            let response: SettingsResponse = try await daemonClient.send(
                .updateSettings,
                payload: UpdateSettingsRequest(settings: newSettings)
            )
            settings = response.settings
            showToast("Settings saved")
            return true
        } catch {
            errorBanner = "Failed to save settings: \(error.localizedDescription)"
            return false
        }
    }

    // MARK: - Helpers

    func openAddSheet(inInspector: Bool = false) {
        editingService = nil
        if inInspector {
            inspectorOnboardingSheetPresented = true
        } else {
            mainOnboardingSheetPresented = true
        }
    }

    func openEditSheet(for service: ServiceDefinition, inInspector: Bool = false) {
        editingService = service
        if inInspector {
            inspectorOnboardingSheetPresented = true
        } else {
            mainOnboardingSheetPresented = true
        }
    }

    func requestAddServiceInMainWindow() {
        editingService = nil
        pendingOpenMainWindowForAdd = true
        mainOnboardingSheetPresented = true
    }

    func showToast(_ message: String) {
        toastMessage = message
        toastClearTask?.cancel()
        toastClearTask = Task {
            try? await Task.sleep(nanoseconds: 2_600_000_000)
            if !Task.isCancelled {
                toastMessage = nil
            }
        }
    }

    private func nameForService(_ id: String) -> String {
        services.first { $0.id == id }?.name ?? id
    }
}
