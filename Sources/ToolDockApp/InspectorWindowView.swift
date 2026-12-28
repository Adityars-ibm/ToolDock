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
