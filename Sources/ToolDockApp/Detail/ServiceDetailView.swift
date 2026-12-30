import AppKit
import SwiftUI
import ToolDockCore

enum ServiceDetailTab: String, Identifiable {
    case models = "Models"
    case overview = "Overview"
    case logs = "Logs"

    var id: String { rawValue }
}

/// Reusable detail panel shared by `MainDashboardView` and `InspectorWindowView`.
/// Uses a per-instance `logSubscriptionOwner` token so both windows can stay open
/// simultaneously without colliding on `subscribe_logs` / `unsubscribe_logs`.
struct ServiceDetailView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.desktopTypography) private var typo

    let service: ServiceDefinition
    let state: ServiceState
    var inInspector: Bool = false

    @State private var showRemoveConfirmation = false
    @State private var logSubscriptionOwner = UUID()
    @State private var selectedTabByService: [String: ServiceDetailTab] = [:]

    private var availableTabs: [ServiceDetailTab] {
        switch service.type {
        case .ollama:
            return [.models, .logs]
        case .podman:
            return [.overview, .logs]
        case .command:
            return [.logs]
        }
    }

    private var primaryTab: ServiceDetailTab {
        switch service.type {
        case .ollama:
            return .models
        case .podman:
            return .overview
        case .command:
            return .logs
        }
    }

    private var activeTab: ServiceDetailTab {
        if let saved = selectedTabByService[service.id], availableTabs.contains(saved) {
            return saved
        }
        return primaryTab
    }

    private var selectedTabBinding: Binding<ServiceDetailTab> {
        Binding(
            get: { activeTab },
            set: { newTab in
                selectedTabByService[service.id] = newTab
            }
        )
    }

    private var shouldStreamLogs: Bool {
        service.type == .command || activeTab == .logs
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header

            if state.external && service.type == .ollama {
                HStack(spacing: 8) {
                    Image(systemName: "info.circle.fill")
                        .foregroundStyle(.blue)
                        .font(typo.body)
                    Text("Managed externally — stop via Ollama.app or brew services")
                        .font(typo.body)
                    Spacer()
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 10)
                .background(Color.blue.opacity(0.10))
            }

            Divider()

            // Consolidated bar: tab switcher (when applicable) + auto-start toggle + status detail
            HStack(spacing: 16) {
                if availableTabs.count > 1 {
                    Picker("Detail Tab", selection: selectedTabBinding) {
                        ForEach(availableTabs) { tab in
                            Text(tab.rawValue).tag(tab)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .controlSize(typo.secondaryControlSize)
                    .frame(maxWidth: 260)
                }

                Toggle("Auto-start on login", isOn: Binding(
                    get: { service.autoStart },
                    set: { _ in Task { await appState.toggleAutoStart(for: service) } }
                ))
                .font(typo.body)
                .controlSize(typo.secondaryControlSize)

                Spacer()

                if let detail = state.statusDetail, !detail.isEmpty {
                    Text(detail)
                        .font(typo.secondary)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
            .background(Color.secondary.opacity(0.04))

            Divider()

            tabContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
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
        .onAppear {
            syncLogSubscription()
        }
        .onChange(of: service.id) { _, _ in
            syncLogSubscription()
        }
        .onChange(of: activeTab) { _, _ in
            syncLogSubscription()
        }
        .onDisappear {
            let owner = logSubscriptionOwner
            Task { await appState.releaseLogSubscription(owner: owner) }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 10) {
                        Circle()
                            .fill(ServiceStatusStyle.color(state.status))
                            .frame(width: 11, height: 11)
                            .accessibilityLabel(state.status.rawValue.capitalized)
                        Text(service.name)
                            .font(typo.pageTitle)
                        Text(state.status.rawValue.capitalized)
                            .font(typo.bodyMedium)
                            .foregroundStyle(ServiceStatusStyle.color(state.status))

                        if state.restartRequired {
                            Button {
                                Task { await appState.restartService(id: service.id) }
                            } label: {
                                Label("Restart Now", systemImage: "arrow.clockwise")
                                    .font(typo.badge)
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 3)
                                    .background(Capsule().fill(Color.orange.opacity(0.22)))
                                    .foregroundStyle(.orange)
                            }
                            .buttonStyle(.plain)
                            .disabled(state.external || state.status.isTransitional)
                            .help("Configuration changed — click to restart and apply changes")
                        }
                    }

                    Text(appState.summaryText(for: service))
                        .font(typo.monoBody)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)

                    HStack(spacing: 14) {
                        if case let .command(spec) = service.spec {
                            Text("cwd: \(spec.cwd)")
                                .font(typo.monoSecondary)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                        if let pid = state.pid {
                            TimelineView(.periodic(from: .now, by: 15)) { _ in
                                Text("PID \(pid) · up \(UptimeFormatter.format(startedAtISO: state.startedAt))")
                                    .font(typo.monoSecondary)
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                        }
                        if let exitCode = state.exitCode {
                            Text("exit \(exitCode)")
                                .font(typo.monoSecondary)
                                .foregroundStyle(exitCode == 0 ? Color.secondary : Color.red)
                                .textSelection(.enabled)
                        }
                    }

                    if let errorMessage = state.errorMessage, !errorMessage.isEmpty {
                        Text(errorMessage)
                            .font(typo.body)
                            .foregroundStyle(.red)
                            .textSelection(.enabled)
                    }
                }

                Spacer(minLength: 12)

                actionButtons
            }

            if case let .command(spec) = service.spec {
                commandQuickActionBar(spec: spec)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
    }

    private func commandQuickActionBar(spec: CommandSpec) -> some View {
        let dirExists = TerminalLauncher.directoryExists(cwd: spec.cwd)
        let commandString = appState.summaryText(for: service)

        return HStack(spacing: 8) {
            Button {
                if !TerminalLauncher.openInFinder(cwd: spec.cwd) {
                    appState.errorBanner = "Directory does not exist: \(ToolDockPaths.expandTilde(in: spec.cwd))"
                }
            } label: {
                Label("Open in Finder", systemImage: "folder")
            }
            .controlSize(typo.secondaryControlSize)
            .disabled(!dirExists)
            .help(dirExists ? "Reveal working directory in Finder" : "Working directory does not exist on disk")

            Button {
                if !TerminalLauncher.openInTerminal(cwd: spec.cwd) {
                    appState.errorBanner = "Unable to open working directory in Terminal"
                }
            } label: {
                Label("Open in Terminal", systemImage: "terminal")
            }
            .controlSize(typo.secondaryControlSize)
            .disabled(!dirExists)
            .help(dirExists ? "Open working directory in Terminal.app" : "Working directory does not exist on disk")

            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(commandString, forType: .string)
                appState.showToast("Copied command")
            } label: {
                Label("Copy Command", systemImage: "doc.on.doc")
            }
            .controlSize(typo.secondaryControlSize)
            .disabled(commandString.isEmpty)
            .help("Copy command string to clipboard")

            Spacer()
        }
    }

    private var actionButtons: some View {
        HStack(spacing: 8) {
            if let port = service.port {
                Button("Open :\(port)") {
                    if let url = URL(string: "http://localhost:\(port)") {
                        NSWorkspace.shared.open(url)
                    }
                }
                .controlSize(typo.primaryControlSize)
            }

            if state.status == .running {
                Button("Stop") {
                    Task { await appState.stopService(id: service.id) }
                }
                .controlSize(typo.primaryControlSize)
                .disabled(state.external)
            } else {
                Button("Start") {
                    Task { await appState.startService(id: service.id) }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(typo.primaryControlSize)
                .disabled(state.external || state.status.isTransitional)
            }

            Button("Restart") {
                Task { await appState.restartService(id: service.id) }
            }
            .controlSize(typo.primaryControlSize)
            .disabled(state.external || state.status.isTransitional)

            Button("Edit") {
                appState.openEditSheet(for: service, inInspector: inInspector)
            }
            .controlSize(typo.primaryControlSize)

            Button("Remove", role: .destructive) {
                showRemoveConfirmation = true
            }
            .controlSize(typo.primaryControlSize)
            .foregroundStyle(.red)
        }
    }

    @ViewBuilder
    private var tabContent: some View {
        switch activeTab {
        case .models:
            OllamaModelsTabView(service: service, state: state)
        case .overview:
            ContainerOverviewTabView(service: service, state: state)
        case .logs:
            ServiceLogsTabView(serviceId: service.id)
        }
    }

    private func syncLogSubscription() {
        let owner = logSubscriptionOwner
        let svcId = service.id
        let stream = shouldStreamLogs
        Task {
            if stream {
                await appState.acquireLogSubscription(serviceId: svcId, owner: owner)
            } else {
                await appState.releaseLogSubscription(owner: owner)
            }
        }
    }
}
