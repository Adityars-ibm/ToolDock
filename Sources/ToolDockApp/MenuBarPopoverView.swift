import AppKit
import SwiftUI
import ToolDockCore

struct MenuBarPopoverView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.openWindow) private var openWindow
    @State private var searchQuery = ""
    @State private var filterMode: ServiceFilterMode = .all

    private var popoverFilteredServices: [ServiceDefinition] {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return appState.services.filter { service in
            let svcState = appState.state(for: service.id)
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
            if appState.summaryText(for: service).lowercased().contains(query) { return true }
            return false
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if !appState.isConnectedToDaemon || appState.daemonStatusMessage != nil {
                daemonBanner
            }

            if let errorBanner = appState.errorBanner {
                errorNotice(errorBanner)
            }

            header
            Divider()
            searchAndFilters
            Divider()
            serviceList
            Divider()
            footer
        }
        .frame(width: 430, height: 480)
        .onAppear {
            appState.start()
            Task { await appState.refreshServices() }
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
                .font(.caption2)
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
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.red.opacity(0.12))
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text("ToolDock")
                        .font(.headline)
                    Text("\(appState.runningCount) running")
                        .font(.system(.caption2, design: .monospaced))
                        .monospacedDigit()
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.secondary.opacity(0.16)))

                    if appState.hasPodmanServices {
                        podmanMachinePill
                    }
                }
                Text("Click a service to inspect logs or edit")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 4)

            Button("Start All") {
                Task { await appState.startAll() }
            }
            .controlSize(.small)
            .disabled(!appState.isConnectedToDaemon || !appState.canStartAny)

            Button("Stop All") {
                Task { await appState.stopAll() }
            }
            .controlSize(.small)
            .disabled(!appState.isConnectedToDaemon || !appState.canStopAny)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private var podmanMachinePill: some View {
        let vmState = appState.podmanMachineState
        let color = ServiceStatusStyle.podmanMachineColor(vmState)

        return Menu {
            if vmState == .running {
                Button("Stop Podman Machine", role: .destructive) {
                    Task { await appState.stopPodmanMachine() }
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

    private var searchAndFilters: some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .font(.caption)
                TextField("Filter services or commands…", text: $searchQuery)
                    .textFieldStyle(.plain)
                    .font(.caption)
                if !searchQuery.isEmpty {
                    Button {
                        searchQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Clear search")
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.secondary.opacity(0.25)))

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(ServiceFilterMode.allCases) { mode in
                        let isActive = filterMode == mode
                        Button {
                            filterMode = mode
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
            if popoverFilteredServices.isEmpty {
                VStack(spacing: 8) {
                    Spacer()
                    Text(appState.services.isEmpty ? "No services configured yet." : "No services match the current filter.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if appState.services.isEmpty {
                        Button("+ Add Tool") {
                            openWindow(id: "main")
                            NSApp.activate()
                            appState.openAddSheet(inInspector: false)
                        }
                        .controlSize(.small)
                    }
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(popoverFilteredServices, id: \.id) { service in
                            ServiceRowView(
                                service: service,
                                state: appState.state(for: service.id),
                                summary: appState.summaryText(for: service),
                                isSelected: appState.selectedServiceId == service.id,
                                onSelect: {
                                    appState.inspectorTargetServiceId = service.id
                                    openWindow(id: "inspector")
                                    NSApp.activate()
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

    private var footer: some View {
        HStack(spacing: 8) {
            Button {
                openWindow(id: "main")
                NSApp.activate()
                appState.openAddSheet(inInspector: false)
            } label: {
                Label("Add Tool", systemImage: "plus")
                    .font(.caption.weight(.medium))
            }
            .buttonStyle(.borderless)
            .help("Onboard a new local service")

            Button("Open ToolDock") {
                openWindow(id: "main")
                NSApp.activate()
            }
            .controlSize(.small)
            .buttonStyle(.borderless)
            .help("Open the main ToolDock dashboard window")

            Spacer()

            Text("\(appState.autoStartCount) auto")
                .font(.caption2)
                .foregroundStyle(.secondary)

            SettingsLink {
                Image(systemName: "gearshape")
                    .font(.caption)
            }
            .buttonStyle(.borderless)
            .help("Settings (⌘,)")

            Button("Quit ToolDock") {
                NSApp.terminate(nil)
            }
            .controlSize(.small)
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.secondary.opacity(0.05))
    }
}

private struct ServiceRowView: View {
    let service: ServiceDefinition
    let state: ServiceState
    let summary: String
    let isSelected: Bool
    let onSelect: () -> Void
    let onToggle: (Bool) -> Void

    private var isRunning: Bool { state.status == .running }
    private var isTransitional: Bool { state.status.isTransitional }

    private var statusColor: Color {
        switch state.status {
        case .running: return .green
        case .starting, .stopping: return .orange
        case .error: return .red
        case .stopped: return .secondary
        }
    }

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
                    .fill(statusColor)
                    .frame(width: 8, height: 8)
                    .padding(.top, 4)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        Text(service.name)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)

                        Text(typeLabel)
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(RoundedRectangle(cornerRadius: 3).fill(Color.secondary.opacity(0.14)))
                            .foregroundStyle(.secondary)

                        if service.autoStart {
                            Text("Auto")
                                .font(.system(size: 10, weight: .medium))
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(RoundedRectangle(cornerRadius: 3).strokeBorder(Color.secondary.opacity(0.3)))
                                .foregroundStyle(.secondary)
                        }

                        if state.external {
                            Text("External")
                                .font(.system(size: 10, weight: .medium))
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(RoundedRectangle(cornerRadius: 3).fill(Color.blue.opacity(0.16)))
                                .foregroundStyle(.blue)
                        }

                        if state.restartRequired {
                            Text("Restart")
                                .font(.system(size: 10, weight: .medium))
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(RoundedRectangle(cornerRadius: 3).fill(Color.orange.opacity(0.18)))
                                .foregroundStyle(.orange)
                        }

                        if state.status == .error {
                            Text("Error")
                                .font(.system(size: 10, weight: .semibold))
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
            .disabled(state.external || isTransitional)
            .help(state.external ? "Managed externally — stop via Ollama.app or brew services" : "Toggle \(service.name)")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(isSelected ? Color.accentColor.opacity(0.08) : Color.clear)
    }
}

enum UptimeFormatter {
    static func format(startedAtISO: String?) -> String {
        guard let startedAtISO,
              let date = ISO8601Timestamp.date(from: startedAtISO) else {
            return "—"
        }
        let secs = max(0, Int(Date().timeIntervalSince(date)))
        if secs < 60 { return "\(secs)s" }
        let mins = secs / 60
        if mins < 60 { return "\(mins)m" }
        let hrs = mins / 60
        let remMins = mins % 60
        return "\(hrs)h \(remMins)m"
    }
}
