import AppKit
import SwiftUI
import ToolDockCore

struct InspectorWindowView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.desktopTypography) private var typo
    @State private var selectedServiceId: String?

    private var activeService: ServiceDefinition? {
        if let selectedServiceId, let match = appState.services.first(where: { $0.id == selectedServiceId }) {
            return match
        }
        return appState.services.first
    }

    var body: some View {
        NavigationSplitView {
            List(appState.services, id: \.id, selection: $selectedServiceId) { service in
                let st = appState.state(for: service.id)
                HStack(spacing: 10) {
                    Circle()
                        .fill(ServiceStatusStyle.color(st.status))
                        .frame(width: 9, height: 9)
                        .accessibilityLabel(st.status.rawValue.capitalized)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(service.name)
                            .font(typo.rowTitle)
                            .lineLimit(1)
                        Text("\(service.type.rawValue) · \(st.status.rawValue.capitalized)")
                            .font(typo.secondary)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 3)
                .tag(service.id)
            }
            .navigationSplitViewColumnWidth(min: 230, ideal: 270, max: 360)
            .safeAreaInset(edge: .bottom) {
                HStack {
                    Button {
                        appState.openAddSheet(inInspector: true)
                    } label: {
                        Label("Add Tool", systemImage: "plus")
                            .font(typo.bodyMedium)
                    }
                    .buttonStyle(.borderless)
                    Spacer()
                }
                .padding(12)
            }
        } detail: {
            VStack(spacing: 0) {
                if !appState.isConnectedToDaemon || appState.daemonStatusMessage != nil {
                    DesktopDaemonBanner(message: appState.daemonStatusMessage ?? "Connecting to tooldockd…") {
                        Task { await appState.refreshServices() }
                    }
                    Divider()
                }

                if let errorBanner = appState.errorBanner {
                    DesktopErrorBanner(message: errorBanner) {
                        appState.errorBanner = nil
                    }
                    Divider()
                }

                if let service = activeService {
                    ServiceDetailView(service: service, state: appState.state(for: service.id), inInspector: true)
                } else {
                    ServiceDetailEmptyStateView(hasServices: !appState.services.isEmpty) {
                        appState.openAddSheet(inInspector: true)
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
                    appState.openAddSheet(inInspector: true)
                } label: {
                    Label("Add Tool", systemImage: "plus")
                }
                .help("Onboard a new local service")

                Button {
                    Task { await appState.refreshServices() }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .help("Refresh service status from tooldockd")

                TextSizeToolbarMenu()
            }
        }
        .sheet(isPresented: $appState.inspectorOnboardingSheetPresented) {
            OnboardingSheetView(editingService: appState.editingService)
                .environmentObject(appState)
        }
        .onAppear {
            appState.start()
            if selectedServiceId == nil {
                selectedServiceId = appState.inspectorTargetServiceId ?? appState.selectedServiceId ?? appState.services.first?.id
            }
        }
        .onChange(of: appState.inspectorTargetServiceId) { _, target in
            if let target {
                selectedServiceId = target
            }
        }
    }
}

struct ServiceDetailEmptyStateView: View {
    @Environment(\.desktopTypography) private var typo
    let hasServices: Bool
    let onAddTool: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "server.rack")
                .font(typo.emptyIcon)
                .foregroundStyle(.secondary)
            Text(hasServices ? "Select a service to inspect" : "No local services configured yet")
                .font(typo.title)
            Text(hasServices
                 ? "Choose a service from the sidebar to view live logs, loaded Ollama models, or edit its configuration."
                 : "Add a local command, Podman container, or Ollama server to manage it from ToolDock.")
                .font(typo.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 440)
            if !hasServices {
                Button {
                    onAddTool()
                } label: {
                    Label("Add Tool", systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(typo.primaryControlSize)
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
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
