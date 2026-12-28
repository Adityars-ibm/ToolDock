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

    let service: ServiceDefinition
    let state: ServiceState

    @State private var showRemoveConfirmation = false
    @State private var logSubscriptionOwner = UUID()
    @State private var selectedTab: ServiceDetailTab = .logs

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
        availableTabs.contains(selectedTab) ? selectedTab : primaryTab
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
                    Text("Managed externally — stop via Ollama.app or brew services")
                        .font(.caption)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(Color.blue.opacity(0.10))
            }

            Divider()

            // Secondary Controls pinned above the tab switcher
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

            if availableTabs.count > 1 {
                Divider()
                HStack {
                    Picker("Detail Tab", selection: $selectedTab) {
                        ForEach(availableTabs) { tab in
                            Text(tab.rawValue).tag(tab)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(maxWidth: 220)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(Color.secondary.opacity(0.02))
            }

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
            selectedTab = primaryTab
            syncLogSubscription()
        }
        .onChange(of: service.id) { _, _ in
            if !availableTabs.contains(selectedTab) {
                selectedTab = primaryTab
            }
            syncLogSubscription()
        }
        .onChange(of: selectedTab) { _, _ in
            syncLogSubscription()
        }
        .onDisappear {
            let owner = logSubscriptionOwner
            Task { await appState.releaseLogSubscription(owner: owner) }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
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

            if case let .command(spec) = service.spec {
                commandQuickActionBar(spec: spec)
            }
        }
        .padding(16)
    }

    private func commandQuickActionBar(spec: CommandSpec) -> some View {
        let dirExists = TerminalLauncher.directoryExists(cwd: spec.cwd)
        let commandString = appState.summaryText(for: service)

        return HStack(spacing: 6) {
            Button {
                if !TerminalLauncher.openInFinder(cwd: spec.cwd) {
                    appState.errorBanner = "Directory does not exist: \(ToolDockPaths.expandTilde(in: spec.cwd))"
                }
            } label: {
                Label("Open in Finder", systemImage: "folder")
            }
            .controlSize(.small)
            .disabled(!dirExists)
            .help(dirExists ? "Reveal working directory in Finder" : "Working directory does not exist on disk")

            Button {
                if !TerminalLauncher.openInTerminal(cwd: spec.cwd) {
                    appState.errorBanner = "Unable to open working directory in Terminal"
                }
            } label: {
                Label("Open in Terminal", systemImage: "terminal")
            }
            .controlSize(.small)
            .disabled(!dirExists)
            .help(dirExists ? "Open working directory in Terminal.app" : "Working directory does not exist on disk")

            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(commandString, forType: .string)
                appState.showToast("Copied command")
            } label: {
                Label("Copy Command", systemImage: "doc.on.doc")
            }
            .controlSize(.small)
            .disabled(commandString.isEmpty)
            .help("Copy command string to clipboard")

            Spacer()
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
