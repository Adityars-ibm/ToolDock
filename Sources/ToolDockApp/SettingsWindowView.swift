import AppKit
import ServiceManagement
import SwiftUI
import ToolDockCore

struct SettingsWindowView: View {
    @EnvironmentObject private var appState: AppState

    @State private var autoStopPodmanMachineWhenIdle = false
    @State private var podmanMachineName = "podman-machine-default"
    @State private var isSaving = false

    var body: some View {
        Form {
            Section("Podman Machine") {
                Toggle("Stop Podman machine automatically when idle", isOn: $autoStopPodmanMachineWhenIdle)
                TextField("Machine Name", text: $podmanMachineName)
                    .font(.system(.body, design: .monospaced))
                Text("Uses --connection <name> when set to a non-default machine.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)

                HStack {
                    Spacer()
                    Button("Save Podman Settings") {
                        Task {
                            isSaving = true
                            defer { isSaving = false }
                            let trimmed = podmanMachineName.trimmingCharacters(in: .whitespacesAndNewlines)
                            let updated = AppSettings(
                                autoStopPodmanMachineWhenIdle: autoStopPodmanMachineWhenIdle,
                                podmanMachineName: trimmed.isEmpty ? "podman-machine-default" : trimmed
                            )
                            _ = await appState.saveSettings(updated)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isSaving)
                }
            }

            Section("Login Items (SMAppService)") {
                LabeledContent("ToolDock.app (mainApp)") {
                    statusBadge(appState.mainAppLoginStatus)
                }
                LabeledContent("tooldockd (agent)") {
                    statusBadge(appState.daemonAgentStatus)
                }
                HStack(spacing: 8) {
                    Button("Re-register Login Items") {
                        appState.registerLoginItems()
                    }
                    Button("Refresh Status") {
                        appState.refreshLoginItemStatuses()
                    }
                    Button("Open System Settings…") {
                        SMAppService.openSystemSettingsLoginItems()
                    }
                }
                .controlSize(.small)
            }

            Section("Configuration & Logs") {
                HStack(spacing: 8) {
                    Button("Reveal services.json") {
                        revealServicesConfig()
                    }
                    Button("Open Logs Folder") {
                        openLogsFolder()
                    }
                }
                .controlSize(.small)
                Text("Manual edits to services.json take effect after reloading tooldockd.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 480, height: 420)
        .onAppear {
            appState.refreshLoginItemStatuses()
            autoStopPodmanMachineWhenIdle = appState.settings.autoStopPodmanMachineWhenIdle
            podmanMachineName = appState.settings.podmanMachineName
            Task {
                await appState.loadSettings()
                autoStopPodmanMachineWhenIdle = appState.settings.autoStopPodmanMachineWhenIdle
                podmanMachineName = appState.settings.podmanMachineName
            }
        }
    }

    private func statusBadge(_ status: SMAppService.Status) -> some View {
        let label: String
        let color: Color
        switch status {
        case .enabled:
            label = "Enabled"
            color = .green
        case .requiresApproval:
            label = "Requires Approval"
            color = .orange
        case .notRegistered:
            label = "Not Registered"
            color = .secondary
        case .notFound:
            label = "Not Found"
            color = .red
        @unknown default:
            label = "Unknown"
            color = .secondary
        }
        return Text(label)
            .font(.caption.weight(.medium))
            .foregroundStyle(color)
    }

    private func revealServicesConfig() {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/ToolDock/services.json")
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            NSWorkspace.shared.open(url.deletingLastPathComponent())
        }
    }

    private func openLogsFolder() {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/ToolDock")
        NSWorkspace.shared.open(url)
    }
}
