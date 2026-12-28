import AppKit
import SwiftUI
import ToolDockCore

struct InspectorWindowView: View {
    @EnvironmentObject private var appState: AppState

    var body: some View {
        NavigationSplitView {
            List(appState.services, id: \.id, selection: $appState.selectedServiceId) { service in
                let st = appState.state(for: service.id)
                HStack(spacing: 8) {
                    Circle()
                        .fill(ServiceStatusStyle.color(st.status))
                        .frame(width: 8, height: 8)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(service.name)
                            .font(.subheadline.weight(.medium))
                            .lineLimit(1)
                        Text(service.type.rawValue)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .tag(service.id)
            }
            .navigationSplitViewColumnWidth(min: 180, ideal: 200, max: 240)
            .safeAreaInset(edge: .bottom) {
                HStack {
                    Button {
                        appState.openAddSheet()
                    } label: {
                        Label("Add Tool", systemImage: "plus")
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)
                    Spacer()
                }
                .padding(10)
            }
        } detail: {
            if let service = appState.selectedService {
                ServiceDetailView(service: service, state: appState.state(for: service.id))
            } else {
                ServiceDetailEmptyStateView(hasServices: !appState.services.isEmpty) {
                    appState.openAddSheet()
                }
            }
        }
        .sheet(isPresented: $appState.showOnboardingSheet) {
            OnboardingSheetView(editingService: appState.editingService)
                .environmentObject(appState)
        }
        .onAppear {
            appState.start()
        }
    }
}

struct ServiceDetailEmptyStateView: View {
    let hasServices: Bool
    let onAddTool: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "server.rack")
                .font(.system(size: 36))
                .foregroundStyle(.secondary)
            Text(hasServices ? "Select a service to inspect" : "No local services configured yet")
                .font(.headline)
            Text(hasServices
                 ? "Choose a service from the sidebar to view live logs, loaded Ollama models, or edit its configuration."
                 : "Add a local command, Podman container, or Ollama server to manage it from ToolDock.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 340)
            if !hasServices {
                Button {
                    onAddTool()
                } label: {
                    Label("Add Tool", systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Reusable detail panel shared by `MainDashboardView` and `InspectorWindowView`.
/// Uses a per-instance `logSubscriptionOwner` token so both windows can stay open
/// simultaneously without colliding on `subscribe_logs` / `unsubscribe_logs`.
struct ServiceDetailView: View {
    @EnvironmentObject private var appState: AppState

    let service: ServiceDefinition
    let state: ServiceState

    @State private var showRemoveConfirmation = false
    @State private var logSubscriptionOwner = UUID()
    @State private var pullModelName = ""
    @State private var modelPendingDeletion: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Header
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Circle()
                            .fill(ServiceStatusStyle.color(state.status))
                            .frame(width: 10, height: 10)
                        Text(service.name)
                            .font(.title3.weight(.semibold))
                        Text(state.status.rawValue.capitalized)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(ServiceStatusStyle.color(state.status))

                        if state.restartRequired {
                            Text("Restart Required")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(Color.orange.opacity(0.2)))
                                .foregroundStyle(.orange)
                        }
                    }

                    Text(appState.summaryText(for: service))
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)

                    HStack(spacing: 12) {
                        if case let .command(spec) = service.spec {
                            Text("cwd: \(spec.cwd)")
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                        if let pid = state.pid {
                            Text("PID \(pid) · up \(UptimeFormatter.format(startedAtISO: state.startedAt))")
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                        if let exitCode = state.exitCode {
                            Text("exit \(exitCode)")
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(exitCode == 0 ? Color.secondary : Color.red)
                        }
                    }

                    if let errorMessage = state.errorMessage, !errorMessage.isEmpty {
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }

                Spacer()

                actionButtons
            }
            .padding(16)

            if state.external && service.type == .ollama {
                HStack(spacing: 8) {
                    Image(systemName: "info.circle.fill")
                        .foregroundStyle(.blue)
                    Text("Managed externally — stop via Ollama.app or brew services")
                        .font(.caption)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(Color.blue.opacity(0.10))
            }

            Divider()

            // Secondary Controls
            HStack {
                Toggle("Auto-start on login", isOn: Binding(
                    get: { service.autoStart },
                    set: { _ in Task { await appState.toggleAutoStart(for: service) } }
                ))
                .controlSize(.small)

                Spacer()

                if let detail = state.statusDetail, !detail.isEmpty {
                    Text(detail)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(Color.secondary.opacity(0.04))

            if service.type == .ollama {
                Divider()
                ollamaModelsSection
            }

            Divider()
            logsSection
        }
        .confirmationDialog(
            "Remove \(service.name)?",
            isPresented: $showRemoveConfirmation,
            titleVisibility: .visible
        ) {
            Button("Remove Service", role: .destructive) {
                Task { await appState.removeService(id: service.id) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("If running, ToolDock will stop the service before removing it from services.json.")
        }
        .alert(
            "Delete model \(modelPendingDeletion ?? "")?",
            isPresented: Binding(
                get: { modelPendingDeletion != nil },
                set: { if !$0 { modelPendingDeletion = nil } }
            )
        ) {
            Button("Delete", role: .destructive) {
                if let model = modelPendingDeletion {
                    modelPendingDeletion = nil
                    Task { await appState.deleteOllamaModel(serviceId: service.id, model: model) }
                }
            }
            Button("Cancel", role: .cancel) {
                modelPendingDeletion = nil
            }
        } message: {
            Text("This removes the model weights from Ollama's local storage.")
        }
        .onAppear {
            Task {
                await appState.acquireLogSubscription(serviceId: service.id, owner: logSubscriptionOwner)
                if service.type == .ollama && state.status == .running {
                    await appState.loadOllamaModels(serviceId: service.id)
                    await appState.refreshInstalledOllamaModels(serviceId: service.id)
                }
            }
        }
        .onChange(of: service.id) { _, newId in
            Task {
                await appState.acquireLogSubscription(serviceId: newId, owner: logSubscriptionOwner)
                if service.type == .ollama && state.status == .running {
                    await appState.loadOllamaModels(serviceId: newId)
                    await appState.refreshInstalledOllamaModels(serviceId: newId)
                }
            }
        }
        .onChange(of: state.status) { _, newStatus in
            guard service.type == .ollama, newStatus == .running else { return }
            Task {
                await appState.loadOllamaModels(serviceId: service.id)
                await appState.refreshInstalledOllamaModels(serviceId: service.id)
            }
        }
        .onDisappear {
            let owner = logSubscriptionOwner
            Task { await appState.releaseLogSubscription(owner: owner) }
        }
    }

    private var actionButtons: some View {
        HStack(spacing: 6) {
            if let port = service.port {
                Button("Open :\(port)") {
                    if let url = URL(string: "http://localhost:\(port)") {
                        NSWorkspace.shared.open(url)
                    }
                }
                .controlSize(.small)
            }

            if state.status == .running {
                Button("Stop") {
                    Task { await appState.stopService(id: service.id) }
                }
                .controlSize(.small)
                .disabled(state.external)
            } else {
                Button("Start") {
                    Task { await appState.startService(id: service.id) }
                }
                .controlSize(.small)
                .disabled(state.external || state.status.isTransitional)
            }

            Button("Restart") {
                Task { await appState.restartService(id: service.id) }
            }
            .controlSize(.small)
            .disabled(state.external || state.status.isTransitional)

            Button("Edit") {
                appState.openEditSheet(for: service)
            }
            .controlSize(.small)

            Button("Remove", role: .destructive) {
                showRemoveConfirmation = true
            }
            .controlSize(.small)
            .foregroundStyle(.red)
        }
    }

    private var ollamaModelsSection: some View {
        let loadedModels = appState.loadedModelsByService[service.id] ?? []
        let loadedNames = Set(loadedModels.map(\.name))
        let installedModels = appState.installedOllamaModelsByService[service.id] ?? []
        let activePulls = (appState.activePullsByService[service.id] ?? [:])
            .values
            .sorted { $0.model.localizedCaseInsensitiveCompare($1.model) == .orderedAscending }
        let isRunning = state.status == .running
        let trimmedPull = pullModelName.trimmingCharacters(in: .whitespacesAndNewlines)

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Ollama Models")
                    .font(.caption.weight(.semibold))
                Spacer()
                Button("Refresh") {
                    Task {
                        await appState.loadOllamaModels(serviceId: service.id)
                        await appState.refreshInstalledOllamaModels(serviceId: service.id)
                    }
                }
                .controlSize(.mini)
                .disabled(appState.isLoadingModels || appState.isLoadingInstalledModels || !isRunning)
            }

            if !isRunning {
                Text("Start Ollama to pull, load, unload, or delete models.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else {
                // Pull Model Bar
                HStack(spacing: 6) {
                    TextField("llama3.2:3b", text: $pullModelName)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.caption, design: .monospaced))
                        .onSubmit {
                            guard !trimmedPull.isEmpty else { return }
                            let target = trimmedPull
                            pullModelName = ""
                            Task { await appState.pullOllamaModel(serviceId: service.id, model: target) }
                        }
                    Button("Pull") {
                        let target = trimmedPull
                        pullModelName = ""
                        Task { await appState.pullOllamaModel(serviceId: service.id, model: target) }
                    }
                    .controlSize(.small)
                    .disabled(trimmedPull.isEmpty)
                }

                // Active Pull Progress Rows
                if !activePulls.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(activePulls, id: \.model) { pull in
                            ollamaPullRow(pull)
                        }
                    }
                }

                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        // Loaded in Memory (/api/ps)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Loaded in Memory")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .textCase(.uppercase)

                            if loadedModels.isEmpty {
                                Text("No models currently loaded in memory.")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            } else {
                                ForEach(loadedModels, id: \.name) { model in
                                    let isBusy = appState.isOllamaModelBusy(serviceId: service.id, model: model.name)
                                    HStack {
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(model.name)
                                                .font(.system(.caption, design: .monospaced).weight(.medium))
                                            Text("\(formatBytes(model.sizeBytes)) RAM · \(formatBytes(model.sizeVramBytes)) VRAM")
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                        if isBusy {
                                            ProgressView().controlSize(.small)
                                        }
                                        Button("Unload") {
                                            Task { await appState.unloadOllamaModel(serviceId: service.id, model: model.name) }
                                        }
                                        .controlSize(.mini)
                                        .disabled(isBusy)
                                    }
                                    .padding(.vertical, 2)
                                }
                            }
                        }

                        Divider()

                        // Installed Models (/api/tags)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Installed Models (\(installedModels.count))")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .textCase(.uppercase)

                            if installedModels.isEmpty {
                                Text(appState.isLoadingInstalledModels ? "Loading installed models…" : "No models installed yet.")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            } else {
                                ForEach(installedModels, id: \.name) { model in
                                    let isLoaded = loadedNames.contains(model.name)
                                    let isBusy = appState.isOllamaModelBusy(serviceId: service.id, model: model.name)
                                    HStack(spacing: 8) {
                                        VStack(alignment: .leading, spacing: 2) {
                                            HStack(spacing: 5) {
                                                Text(model.name)
                                                    .font(.system(.caption, design: .monospaced).weight(.medium))
                                                    .lineLimit(1)
                                                if let params = model.parameterSize, !params.isEmpty {
                                                    Text(params)
                                                        .font(.system(size: 9, weight: .medium, design: .monospaced))
                                                        .padding(.horizontal, 4)
                                                        .padding(.vertical, 1)
                                                        .background(RoundedRectangle(cornerRadius: 3).fill(Color.secondary.opacity(0.14)))
                                                        .foregroundStyle(.secondary)
                                                }
                                                if let quant = model.quantizationLevel, !quant.isEmpty {
                                                    Text(quant)
                                                        .font(.system(size: 9, weight: .medium, design: .monospaced))
                                                        .padding(.horizontal, 4)
                                                        .padding(.vertical, 1)
                                                        .background(RoundedRectangle(cornerRadius: 3).strokeBorder(Color.secondary.opacity(0.28)))
                                                        .foregroundStyle(.secondary)
                                                }
                                            }
                                            Text(formatBytes(model.sizeBytes))
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }

                                        Spacer()

                                        if isBusy {
                                            ProgressView().controlSize(.small)
                                        }

                                        if isLoaded {
                                            Text("Loaded")
                                                .font(.system(size: 10, weight: .semibold))
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(Capsule().fill(Color.green.opacity(0.18)))
                                                .foregroundStyle(.green)
                                        } else {
                                            Button("Load") {
                                                Task { await appState.loadOllamaModel(serviceId: service.id, model: model.name) }
                                            }
                                            .controlSize(.mini)
                                            .disabled(isBusy)
                                        }

                                        Button("Delete", role: .destructive) {
                                            modelPendingDeletion = model.name
                                        }
                                        .controlSize(.mini)
                                        .foregroundStyle(.red)
                                        .disabled(isBusy)
                                    }
                                    .padding(.vertical, 2)
                                }
                            }
                        }
                    }
                }
                .frame(maxHeight: 220)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private func ollamaPullRow(_ pull: OllamaPullProgressEvent) -> some View {
        let hasError = !(pull.error ?? "").isEmpty
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                if hasError {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .font(.caption2)
                } else if pull.done {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .font(.caption2)
                } else {
                    ProgressView().controlSize(.mini)
                }

                Text(pull.model)
                    .font(.system(.caption2, design: .monospaced).weight(.semibold))
                Text(hasError ? (pull.error ?? "Pull failed") : pull.status)
                    .font(.caption2)
                    .foregroundStyle(hasError ? Color.red : Color.secondary)
                    .lineLimit(1)

                Spacer()

                if let total = pull.totalBytes, total > 0 {
                    let completed = pull.completedBytes ?? 0
                    Text("\(formatBytes(completed)) / \(formatBytes(total))")
                        .font(.system(size: 10, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }

                if pull.done || hasError {
                    Button {
                        appState.dismissPullStatus(serviceId: service.id, model: pull.model)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption2)
                    }
                    .buttonStyle(.borderless)
                }
            }

            if !hasError && !pull.done {
                if let total = pull.totalBytes, total > 0 {
                    let completed = min(max(0, pull.completedBytes ?? 0), total)
                    ProgressView(value: Double(completed), total: Double(total))
                        .progressViewStyle(.linear)
                } else {
                    ProgressView()
                        .progressViewStyle(.linear)
                }
            }
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(hasError ? Color.red.opacity(0.08) : Color.secondary.opacity(0.08))
        )
    }

    private var logsSection: some View {
        let logs = appState.logsByService[service.id] ?? []
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Live Output")
                    .font(.caption.weight(.semibold))
                Text("\(logs.count) lines")
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(.secondary)
                Spacer()
                Toggle("Pause auto-scroll", isOn: $appState.pauseAutoScroll)
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    .font(.caption2)
                Button("Clear") {
                    appState.clearLocalLogs(serviceId: service.id)
                }
                .controlSize(.mini)
                .help("Clears the local UI log view only")
            }

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        if logs.isEmpty {
                            Text("No log lines captured yet.")
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .padding(8)
                        } else {
                            ForEach(Array(logs.enumerated()), id: \.offset) { index, line in
                                HStack(alignment: .top, spacing: 8) {
                                    Text(shortTime(line.timestamp))
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .monospacedDigit()
                                    Text(line.text)
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(line.stream == .stderr ? Color.red : Color.primary)
                                        .textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .id(index)
                            }
                        }
                    }
                    .padding(10)
                }
                .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .textBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.secondary.opacity(0.2)))
                .onChange(of: appState.logRevisionByService[service.id] ?? 0) { _, _ in
                    guard !appState.pauseAutoScroll, !logs.isEmpty else { return }
                    withAnimation(.easeOut(duration: 0.12)) {
                        proxy.scrollTo(logs.count - 1, anchor: .bottom)
                    }
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func shortTime(_ iso: String) -> String {
        if let tRange = iso.range(of: "T") {
            let afterT = iso[tRange.upperBound...]
            return String(afterT.prefix(8))
        }
        return iso
    }

    private func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .memory)
    }
}

enum ServiceStatusStyle {
    static func color(_ status: ServiceStatus) -> Color {
        switch status {
        case .running: return .green
        case .starting, .stopping: return .orange
        case .error: return .red
        case .stopped: return .secondary
        }
    }

    static func podmanMachineColor(_ state: PodmanMachineState) -> Color {
        switch state {
        case .running: return .green
        case .starting, .stopping: return .orange
        case .error, .unavailable: return .red
        case .stopped: return .secondary
        }
    }
}
