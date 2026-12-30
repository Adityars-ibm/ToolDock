import AppKit
import SwiftUI
import ToolDockCore

struct MainDashboardView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.desktopTypography) private var typo
    @State private var showStopPodmanConfirmation = false
    @State private var servicePendingRemoval: ServiceDefinition?

    var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 300, ideal: 340, max: 460)
        } detail: {
            VStack(spacing: 0) {
                if let errorBanner = appState.errorBanner {
                    DesktopErrorBanner(message: errorBanner) {
                        appState.errorBanner = nil
                    }
                    Divider()
                }

                if let service = appState.selectedService {
                    ServiceDetailView(service: service, state: appState.state(for: service.id), inInspector: false)
                } else {
                    ServiceDetailEmptyStateView(hasServices: !appState.services.isEmpty) {
                        appState.openAddSheet(inInspector: false)
                    }
                }
            }
            .overlay(alignment: .bottomTrailing) {
                DesktopToastOverlay(message: appState.toastMessage)
            }
        }
        .desktopTypographyRoot()
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    appState.openAddSheet(inInspector: false)
                } label: {
                    Label("Add Tool", systemImage: "plus")
                }
                .help("Onboard a new local service (⌘N)")

                Button {
                    Task { await appState.startAll() }
                } label: {
                    Label("Start All", systemImage: "play.fill")
                }
                .disabled(!appState.isConnectedToDaemon || !appState.canStartAny)
                .help("Start all stopped or errored services")

                Button {
                    Task { await appState.stopAll() }
                } label: {
                    Label("Stop All", systemImage: "stop.fill")
                }
                .disabled(!appState.isConnectedToDaemon || !appState.canStopAny)
                .help("Stop all running managed services (skips external Ollama)")

                Button {
                    Task { await appState.refreshServices() }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .help("Refresh service status from tooldockd")

                TextSizeToolbarMenu()

                SettingsLink {
                    Label("Settings", systemImage: "gearshape")
                }
                .help("Open ToolDock Settings (⌘,)")
            }
        }
        .sheet(isPresented: $appState.mainOnboardingSheetPresented) {
            OnboardingSheetView(editingService: appState.editingService)
                .environmentObject(appState)
        }
        .confirmationDialog(
            "Stop Podman Machine?",
            isPresented: $showStopPodmanConfirmation,
            titleVisibility: .visible
        ) {
            Button("Stop Podman Machine", role: .destructive) {
                Task { await appState.stopPodmanMachine() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Stopping the Podman machine stops all running containers inside the VM, including any not managed by ToolDock.")
        }
        .confirmationDialog(
            "Remove \(servicePendingRemoval?.name ?? "service")?",
            isPresented: Binding(
                get: { servicePendingRemoval != nil },
                set: { if !$0 { servicePendingRemoval = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Remove Service", role: .destructive) {
                if let svc = servicePendingRemoval {
                    servicePendingRemoval = nil
                    Task { await appState.removeService(id: svc.id) }
                }
            }
            Button("Cancel", role: .cancel) {
                servicePendingRemoval = nil
            }
        } message: {
            Text("If running, ToolDock will stop the service before removing it from services.json.")
        }
        .onAppear {
            appState.start()
            Task { await appState.refreshServices() }
        }
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            if !appState.isConnectedToDaemon || appState.daemonStatusMessage != nil {
                DesktopDaemonBanner(message: appState.daemonStatusMessage ?? "Connecting to tooldockd…") {
                    Task { await appState.refreshServices() }
                }
                Divider()
            }

            sidebarHeader
            Divider()
            searchAndFilters
            Divider()
            serviceList
            Divider()
            sidebarFooter
        }
    }

    private var sidebarHeader: some View {
        HStack(spacing: 8) {
            Text("ToolDock")
                .font(typo.title)

            Text("\(appState.runningCount)/\(appState.totalCount) running")
                .font(typo.monoBadge)
                .monospacedDigit()
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Capsule().fill(Color.secondary.opacity(0.16)))

            Spacer(minLength: 4)

            if appState.hasPodmanServices {
                let vmState = appState.podmanMachineState
                let color = ServiceStatusStyle.podmanMachineColor(vmState)
                Menu {
                    if vmState == .running {
                        Button("Stop Podman Machine", role: .destructive) {
                            showStopPodmanConfirmation = true
                        }
                    } else if vmState == .stopped || vmState == .error {
                        Button("Start Podman Machine") {
                            Task { await appState.startPodmanMachine() }
                        }
                    } else {
                        Text("VM is \(vmState.rawValue)…")
                    }
                } label: {
                    HStack(spacing: 5) {
                        Circle().fill(color).frame(width: 7, height: 7)
                        Text("VM: \(vmState.rawValue)")
                            .font(typo.monoBadge)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().strokeBorder(color.opacity(0.45)))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(vmState.isTransitional || vmState == .unavailable)
                .help("Podman Machine controls")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private var searchAndFilters: some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .font(typo.secondary)
                TextField("Filter services or commands…", text: $appState.searchQuery)
                    .textFieldStyle(.plain)
                    .font(typo.body)
                if !appState.searchQuery.isEmpty {
                    Button {
                        appState.searchQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                            .font(typo.secondary)
                            .frame(minWidth: 24, minHeight: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Clear search")
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 7).fill(Color(nsColor: .textBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.secondary.opacity(0.25)))

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(ServiceFilterMode.allCases) { mode in
                        let isActive = appState.filterMode == mode
                        Button {
                            appState.filterMode = mode
                        } label: {
                            Text(mode.rawValue)
                                .font(typo.badge)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(
                                    Capsule().fill(isActive ? Color.accentColor : Color.secondary.opacity(0.14))
                                )
                                .foregroundStyle(isActive ? Color.white : Color.primary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(isActive ? .isSelected : [])
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color.secondary.opacity(0.04))
    }

    private var serviceList: some View {
        Group {
            if appState.filteredServices.isEmpty {
                VStack(spacing: 12) {
                    Spacer()
                    Text(appState.services.isEmpty ? "No services configured yet." : "No services match the current filter.")
                        .font(typo.body)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    if appState.services.isEmpty {
                        Button("+ Add Tool") {
                            appState.openAddSheet(inInspector: false)
                        }
                        .controlSize(typo.primaryControlSize)
                    } else if !appState.searchQuery.isEmpty || appState.filterMode != .all {
                        Button("Clear Filter") {
                            appState.searchQuery = ""
                            appState.filterMode = .all
                        }
                        .controlSize(typo.secondaryControlSize)
                    }
                    Spacer()
                }
                .padding(20)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(selection: $appState.selectedServiceId) {
                    ForEach(appState.filteredServices, id: \.id) { service in
                        let st = appState.state(for: service.id)
                        DashboardServiceRowView(
                            service: service,
                            state: st,
                            summary: appState.summaryText(for: service),
                            onToggle: { _ in
                                Task { await appState.toggleService(id: service.id) }
                            }
                        )
                        .tag(service.id)
                        .listRowInsets(EdgeInsets(top: 4, leading: 6, bottom: 4, trailing: 6))
                        .contextMenu {
                            serviceContextMenu(for: service, state: st)
                        }
                    }
                }
                .listStyle(.inset)
            }
        }
    }

    @ViewBuilder
    private func serviceContextMenu(for service: ServiceDefinition, state: ServiceState) -> some View {
        if state.status == .running {
            Button("Stop") {
                Task { await appState.stopService(id: service.id) }
            }
            .disabled(state.external)
        } else {
            Button("Start") {
                Task { await appState.startService(id: service.id) }
            }
            .disabled(state.external || state.status.isTransitional)
        }

        Button("Restart") {
            Task { await appState.restartService(id: service.id) }
        }
        .disabled(state.external || state.status.isTransitional)

        if let port = service.port {
            Button("Open :\(port)") {
                if let url = URL(string: "http://localhost:\(port)") {
                    NSWorkspace.shared.open(url)
                }
            }
        }

        if case let .command(spec) = service.spec {
            Divider()
            Button("Open in Finder") {
                if !TerminalLauncher.openInFinder(cwd: spec.cwd) {
                    appState.errorBanner = "Directory does not exist: \(ToolDockPaths.expandTilde(in: spec.cwd))"
                }
            }
            .disabled(!TerminalLauncher.directoryExists(cwd: spec.cwd))

            Button("Open in Terminal") {
                if !TerminalLauncher.openInTerminal(cwd: spec.cwd) {
                    appState.errorBanner = "Unable to open working directory in Terminal"
                }
            }
            .disabled(!TerminalLauncher.directoryExists(cwd: spec.cwd))

            Button("Copy Command") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(appState.summaryText(for: service), forType: .string)
                appState.showToast("Copied command")
            }
        }

        Divider()

        Button("Edit…") {
            appState.openEditSheet(for: service, inInspector: false)
        }

        Button("Remove…", role: .destructive) {
            servicePendingRemoval = service
        }
    }

    private var sidebarFooter: some View {
        HStack {
            Text(appState.toastMessage ?? "\(appState.autoStartCount) auto-start on login")
                .font(typo.secondary)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color.secondary.opacity(0.05))
    }
}

private struct DashboardServiceRowView: View {
    @Environment(\.desktopTypography) private var typo
    let service: ServiceDefinition
    let state: ServiceState
    let summary: String
    let onToggle: (Bool) -> Void

    private var isRunning: Bool { state.status == .running }

    private var typeLabel: String {
        switch service.type {
        case .command: return "CMD"
        case .podman: return "POD"
        case .ollama: return "LLM"
        }
    }

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            HStack(alignment: .top, spacing: 9) {
                Circle()
                    .fill(ServiceStatusStyle.color(state.status))
                    .frame(width: 9, height: 9)
                    .padding(.top, 5)
                    .accessibilityLabel(state.status.rawValue.capitalized)

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(service.name)
                            .font(typo.rowTitle)
                            .lineLimit(1)

                        Text(typeLabel)
                            .font(typo.monoBadge)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(RoundedRectangle(cornerRadius: 4).fill(Color.secondary.opacity(0.14)))
                            .foregroundStyle(.secondary)

                        if service.autoStart {
                            Text("Auto")
                                .font(typo.badge)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(RoundedRectangle(cornerRadius: 4).strokeBorder(Color.secondary.opacity(0.3)))
                                .foregroundStyle(.secondary)
                        }

                        if state.external {
                            Text("External")
                                .font(typo.badge)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(RoundedRectangle(cornerRadius: 4).fill(Color.blue.opacity(0.16)))
                                .foregroundStyle(.blue)
                        }

                        if state.restartRequired {
                            Text("Restart")
                                .font(typo.badge)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(RoundedRectangle(cornerRadius: 4).fill(Color.orange.opacity(0.18)))
                                .foregroundStyle(.orange)
                        }

                        if state.status == .error {
                            Text("Error")
                                .font(typo.badge)
                                .foregroundStyle(.red)
                        }
                    }

                    HStack(spacing: 6) {
                        Text(summary)
                            .font(typo.monoSecondary)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        if let port = service.port {
                            Text(":\(port)")
                                .font(typo.monoSecondaryMedium)
                                .foregroundStyle(Color.accentColor)
                        }
                    }

                    if isRunning, let pid = state.pid {
                        TimelineView(.periodic(from: .now, by: 15)) { _ in
                            Text("PID \(pid) · up \(UptimeFormatter.format(startedAtISO: state.startedAt))")
                                .font(typo.monoSecondary)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                    } else if let detail = state.statusDetail, !detail.isEmpty {
                        Text(detail)
                            .font(typo.secondary)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Toggle("", isOn: Binding(
                get: { isRunning },
                set: { onToggle($0) }
            ))
            .toggleStyle(.switch)
            .labelsHidden()
            .controlSize(typo.secondaryControlSize)
            .disabled(state.external || state.status.isTransitional)
            .help(state.external ? "Managed externally — stop via Ollama.app or brew services" : "Toggle \(service.name)")
            .accessibilityLabel("Toggle \(service.name)")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
    }
}
