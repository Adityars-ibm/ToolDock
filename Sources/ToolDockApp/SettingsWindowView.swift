import AppKit
import ServiceManagement
import SwiftUI
import ToolDockCore

struct SettingsWindowView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.desktopTypography) private var typo

    @AppStorage(TypographyPreferences.uiZoomScaleKey)
    private var uiZoomScale: Double = TypographyPreferences.defaultUIZoomScale

    @AppStorage(TypographyPreferences.logFontSizeKey)
    private var logFontSize: Double = TypographyPreferences.defaultLogFontSize

    @AppStorage(TypographyPreferences.fullScreenAutoBoostKey)
    private var fullScreenAutoBoost: Bool = true

    @State private var autoStopPodmanMachineWhenIdle = false
    @State private var podmanMachineName = "podman-machine-default"
    @State private var didEditPodmanSettings = false
    @State private var isSaving = false
    @State private var showStopPodmanConfirmation = false

    var body: some View {
        VStack(spacing: 0) {
            if let errorBanner = appState.errorBanner {
                DesktopErrorBanner(message: errorBanner) {
                    appState.errorBanner = nil
                }
                Divider()
            }

            Form {
                Section("Appearance & Typography") {
                    LabeledContent("Interface Zoom") {
                        HStack(spacing: 10) {
                            Slider(
                                value: $uiZoomScale,
                                in: TypographyPreferences.minUIZoomScale...TypographyPreferences.maxUIZoomScale,
                                step: 0.05
                            )
                            .frame(width: 180)
                            Text("\(Int(round(uiZoomScale * 100)))%")
                                .font(typo.monoSecondaryMedium)
                                .monospacedDigit()
                                .frame(width: 46, alignment: .trailing)
                            Button("Reset") {
                                TypographyPreferences.resetZoom()
                            }
                            .controlSize(typo.secondaryControlSize)
                            .disabled(abs(uiZoomScale - TypographyPreferences.defaultUIZoomScale) < 0.001)
                        }
                    }

                    Toggle("Automatically boost text size in Full Screen (+8%)", isOn: $fullScreenAutoBoost)

                    LabeledContent("Log Viewer Font Size") {
                        HStack(spacing: 10) {
                            Stepper(
                                value: $logFontSize,
                                in: TypographyPreferences.minLogFontSize...TypographyPreferences.maxLogFontSize,
                                step: TypographyPreferences.logFontStep
                            ) {
                                Text("\(Int(round(logFontSize))) pt")
                                    .font(typo.monoSecondaryMedium)
                                    .monospacedDigit()
                                    .frame(width: 48, alignment: .trailing)
                            }
                            Button("Reset") {
                                TypographyPreferences.resetLogFont()
                            }
                            .controlSize(typo.secondaryControlSize)
                            .disabled(abs(logFontSize - TypographyPreferences.defaultLogFontSize) < 0.001)
                        }
                    }

                    Text("Shortcuts: ⌘+ / ⌘- / ⌘0 for interface zoom · ⌥⌘+ / ⌥⌘- / ⌥⌘0 for log font size.")
                        .font(typo.secondary)
                        .foregroundStyle(.secondary)
                }

                Section("Podman Machine") {
                    Toggle("Stop Podman machine automatically when idle", isOn: $autoStopPodmanMachineWhenIdle)
                        .onChange(of: autoStopPodmanMachineWhenIdle) { _, _ in
                            didEditPodmanSettings = true
                        }
                    TextField("Machine Name", text: $podmanMachineName)
                        .font(typo.monoBody)
                        .onChange(of: podmanMachineName) { _, _ in
                            didEditPodmanSettings = true
                        }
                    Text("Uses --connection <name> when set to a non-default machine.")
                        .font(typo.secondary)
                        .foregroundStyle(.secondary)

                    LabeledContent("Machine State") {
                        let vmState = appState.podmanMachineState
                        let color = ServiceStatusStyle.podmanMachineColor(vmState)
                        HStack(spacing: 10) {
                            HStack(spacing: 6) {
                                Circle().fill(color).frame(width: 8, height: 8)
                                Text(vmState.rawValue.capitalized)
                                    .font(typo.bodyMedium)
                                    .foregroundStyle(color)
                            }

                            if vmState == .running {
                                Button("Stop Podman Machine", role: .destructive) {
                                    showStopPodmanConfirmation = true
                                }
                                .controlSize(typo.secondaryControlSize)
                            } else {
                                Button("Start Podman Machine") {
                                    Task { await appState.startPodmanMachine() }
                                }
                                .controlSize(typo.secondaryControlSize)
                                .disabled(vmState.isTransitional || vmState == .unavailable)
                            }
                        }
                    }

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
                                if await appState.saveSettings(updated) {
                                    didEditPodmanSettings = false
                                }
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(typo.primaryControlSize)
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
                    .controlSize(typo.secondaryControlSize)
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
                    .controlSize(typo.secondaryControlSize)
                    Text("Manual edits to services.json take effect after reloading tooldockd.")
                        .font(typo.secondary)
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
        }
        .desktopTypographyRoot()
        .frame(minWidth: 540, idealWidth: 580, minHeight: 560)
        .overlay(alignment: .bottomTrailing) {
            DesktopToastOverlay(message: appState.toastMessage)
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
            NSApp.activate()
            appState.refreshLoginItemStatuses()
            autoStopPodmanMachineWhenIdle = appState.settings.autoStopPodmanMachineWhenIdle
            podmanMachineName = appState.settings.podmanMachineName
            didEditPodmanSettings = false
            Task {
                await appState.loadSettings()
                if !didEditPodmanSettings {
                    autoStopPodmanMachineWhenIdle = appState.settings.autoStopPodmanMachineWhenIdle
                    podmanMachineName = appState.settings.podmanMachineName
                }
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
            .font(typo.bodyMedium)
            .foregroundStyle(color)
    }

    private func revealServicesConfig() {
        let url: URL
        if let paths = try? ToolDockPaths.live() {
            url = paths.configFile
        } else {
            url = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/ToolDock/services.json")
        }
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            NSWorkspace.shared.open(url.deletingLastPathComponent())
        }
    }

    private func openLogsFolder() {
        let url: URL
        if let paths = try? ToolDockPaths.live() {
            url = paths.logsDirectory
        } else {
            url = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Logs/ToolDock")
        }
        NSWorkspace.shared.open(url)
    }
}
