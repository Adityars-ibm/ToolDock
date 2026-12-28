import AppKit
import SwiftUI
import ToolDockCore

struct MainDashboardView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.openWindow) private var openWindow
    @State private var showStopPodmanConfirmation = false

    var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 280, ideal: 310, max: 380)
        } detail: {
            VStack(spacing: 0) {
                if let errorBanner = appState.errorBanner {
                    errorNotice(errorBanner)
                }

                if let service = appState.selectedService {
                    ServiceDetailView(service: service, state: appState.state(for: service.id))
                } else {
                    ServiceDetailEmptyStateView(hasServices: !appState.services.isEmpty) {
                        appState.openAddSheet()
                    }
                }
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    appState.openAddSheet()
                } label: {
                    Label("Add Tool", systemImage: "plus")
                }
                .help("Onboard a new local service")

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

                Button {
                    openWindow(id: "settings")
                    NSApp.activate(ignoringOtherApps: true)
                } label: {
                    Label("Settings", systemImage: "gearshape")
                }
                .help("Open ToolDock Settings")
            }
        }
        .sheet(isPresented: $appState.showOnboardingSheet) {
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
        .onAppear {
            appState.start()
            Task { await appState.refreshServices() }
        }
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            if !appState.isConnectedToDaemon || appState.daemonStatusMessage != nil {
                daemonBanner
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

    private var daemonBanner: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(Color.orange)
                .frame(width: 7, height: 7)
            Text(appState.daemonStatusMessage ?? "Connecting to tooldockd…")
                .font(.caption2)
                .foregroundStyle(.primary)
                .lineLimit(2)
            Spacer()
            Button("Retry") {
                Task { await appState.refreshServices() }
            }
            .buttonStyle(.borderless)
            .font(.caption2.weight(.semibold))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.14))
    }

    private func errorNotice(_ message: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.circle.fill")
                .foregroundStyle(.red)
                .font(.caption)
            Text(message)
                .font(.caption)
                .lineLimit(2)
            Spacer()
            Button {
                appState.errorBanner = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2)
            }
            .buttonStyle(.borderless)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Color.red.opacity(0.12))
    }

    private var sidebarHeader: some View {
        HStack(spacing: 8) {
            Text("ToolDock")
                .font(.headline)

            Text("\(appState.runningCount)/\(appState.totalCount) running")
                .font(.system(.caption2, design: .monospaced))
                .monospacedDigit()
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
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
                    HStack(spacing: 4) {
                        Circle().fill(color).frame(width: 6, height: 6)
                        Text("VM: \(vmState.rawValue)")
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().strokeBorder(color.opacity(0.45)))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(vmState.isTransitional || vmState == .unavailable)
                .help("Podman Machine controls")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private var searchAndFilters: some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .font(.caption)
                TextField("Filter services or commands…", text: $appState.searchQuery)
                    .textFieldStyle(.plain)
                    .font(.caption)
                if !appState.searchQuery.isEmpty {
                    Button {
                        appState.searchQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.secondary.opacity(0.25)))

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(ServiceFilterMode.allCases) { mode in
                        let isActive = appState.filterMode == mode
                        Button {
                            appState.filterMode = mode
                        } label: {
                            Text(mode.rawValue)
                                .font(.caption2.weight(.medium))
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .background(
                                    Capsule().fill(isActive ? Color.accentColor : Color.secondary.opacity(0.14))
                                )
                                .foregroundStyle(isActive ? Color.white : Color.primary)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.secondary.opacity(0.04))
    }

    private var serviceList: some View {
        Group {
            if appState.filteredServices.isEmpty {
                VStack(spacing: 8) {
                    Spacer()
                    Text(appState.services.isEmpty ? "No services configured yet." : "No services match the current filter.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    if appState.services.isEmpty {
                        Button("+ Add Tool") {
                            appState.openAddSheet()
                        }
                        .controlSize(.small)
                    }
                    Spacer()
                }
                .padding(16)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(appState.filteredServices, id: \.id) { service in
                            DashboardServiceRowView(
                                service: service,
                                state: appState.state(for: service.id),
                                summary: appState.summaryText(for: service),
                                isSelected: appState.selectedService?.id == service.id,
                                onSelect: {
                                    appState.selectedServiceId = service.id
                                },
                                onToggle: { _ in
                                    Task { await appState.toggleService(id: service.id) }
                                }
                            )
                            Divider()
                        }
                    }
                }
            }
        }
    }

    private var sidebarFooter: some View {
        HStack {
            Text(appState.toastMessage ?? "\(appState.autoStartCount) auto-start on login")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.secondary.opacity(0.05))
    }
}

private struct DashboardServiceRowView: View {
    let service: ServiceDefinition
    let state: ServiceState
    let summary: String
    let isSelected: Bool
    let onSelect: () -> Void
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
            HStack(alignment: .top, spacing: 8) {
                Circle()
                    .fill(ServiceStatusStyle.color(state.status))
                    .frame(width: 8, height: 8)
                    .padding(.top, 4)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        Text(service.name)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)

                        Text(typeLabel)
                            .font(.system(size: 9, weight: .semibold, design: .monospaced))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(RoundedRectangle(cornerRadius: 3).fill(Color.secondary.opacity(0.14)))
                            .foregroundStyle(.secondary)

                        if service.autoStart {
                            Text("Auto")
                                .font(.system(size: 9, weight: .medium))
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(RoundedRectangle(cornerRadius: 3).strokeBorder(Color.secondary.opacity(0.3)))
                                .foregroundStyle(.secondary)
                        }

                        if state.external {
                            Text("External")
                                .font(.system(size: 9, weight: .medium))
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(RoundedRectangle(cornerRadius: 3).fill(Color.blue.opacity(0.16)))
                                .foregroundStyle(.blue)
                        }

                        if state.restartRequired {
                            Text("Restart")
                                .font(.system(size: 9, weight: .medium))
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(RoundedRectangle(cornerRadius: 3).fill(Color.orange.opacity(0.18)))
                                .foregroundStyle(.orange)
                        }

                        if state.status == .error {
                            Text("Error")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(.red)
                        }
                    }

                    HStack(spacing: 6) {
                        Text(summary)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        if let port = service.port {
                            Text(":\(port)")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(Color.accentColor)
                        }
                    }

                    if isRunning, let pid = state.pid {
                        Text("PID \(pid) · up \(UptimeFormatter.format(startedAtISO: state.startedAt))")
                            .font(.system(size: 10, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    } else if let detail = state.statusDetail, !detail.isEmpty {
                        Text(detail)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .onTapGesture(perform: onSelect)

            Toggle("", isOn: Binding(
                get: { isRunning },
                set: { onToggle($0) }
            ))
            .toggleStyle(.switch)
            .labelsHidden()
            .controlSize(.small)
            .disabled(state.external || state.status.isTransitional)
            .help(state.external ? "Managed externally — stop via Ollama.app or brew services" : "Toggle \(service.name)")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(isSelected ? Color.accentColor.opacity(0.12) : Color.clear)
    }
}
