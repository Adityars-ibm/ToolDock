import AppKit
import SwiftUI

final class ToolDockAppDelegate: NSObject, NSApplicationDelegate {
    var onReopenWithoutWindows: (() -> Void)?

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            NSApp.activate()
            onReopenWithoutWindows?()
        }
        return true
    }
}

@main
struct ToolDockApp: App {
    @NSApplicationDelegateAdaptor(ToolDockAppDelegate.self) private var appDelegate
    @StateObject private var appState = AppState()

    var body: some Scene {
        Window("ToolDock", id: "main") {
            MainDashboardView()
                .environmentObject(appState)
                .frame(minWidth: 920, minHeight: 600)
                .onAppear {
                    appDelegate.onReopenWithoutWindows = {
                        appState.pendingReopenMainWindow = true
                    }
                }
        }
        .defaultSize(width: 1180, height: 760)
        .commands {
            CommandGroup(after: .newItem) {
                Button("Add Tool…") {
                    appState.requestAddServiceInMainWindow()
                }
                .keyboardShortcut("n", modifiers: .command)
            }

            CommandGroup(after: .toolbar) {
                Button("Zoom In") {
                    TypographyPreferences.zoomIn()
                }
                .keyboardShortcut("=", modifiers: .command)

                Button("Zoom Out") {
                    TypographyPreferences.zoomOut()
                }
                .keyboardShortcut("-", modifiers: .command)

                Button("Actual Size") {
                    TypographyPreferences.resetZoom()
                }
                .keyboardShortcut("0", modifiers: .command)

                Divider()

                Button("Larger Log Text") {
                    TypographyPreferences.increaseLogFont()
                }
                .keyboardShortcut("=", modifiers: [.command, .option])

                Button("Smaller Log Text") {
                    TypographyPreferences.decreaseLogFont()
                }
                .keyboardShortcut("-", modifiers: [.command, .option])

                Button("Reset Log Text") {
                    TypographyPreferences.resetLogFont()
                }
                .keyboardShortcut("0", modifiers: [.command, .option])
            }
        }

        MenuBarExtra {
            MenuBarPopoverView()
                .environmentObject(appState)
        } label: {
            MenuBarLabelView()
                .environmentObject(appState)
        }
        .menuBarExtraStyle(.window)

        Window("ToolDock Inspector", id: "inspector") {
            InspectorWindowView()
                .environmentObject(appState)
                .frame(minWidth: 760, minHeight: 560)
        }
        .defaultSize(width: 940, height: 680)

        Settings {
            SettingsWindowView()
                .environmentObject(appState)
        }
    }
}

private struct MenuBarLabelView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: appState.hasError ? "exclamationmark.triangle.fill" : "server.rack")
                .symbolRenderingMode(.hierarchical)
            Text("\(appState.runningCount)/\(appState.totalCount)")
                .font(.system(.caption, design: .monospaced))
                .monospacedDigit()
        }
        .onAppear {
            appState.start()
        }
        .onChange(of: appState.pendingReopenMainWindow) { _, pending in
            guard pending else { return }
            appState.pendingReopenMainWindow = false
            openWindow(id: "main")
            NSApp.activate()
        }
        .onChange(of: appState.pendingOpenMainWindowForAdd) { _, pending in
            guard pending else { return }
            appState.pendingOpenMainWindowForAdd = false
            openWindow(id: "main")
            NSApp.activate()
        }
    }
}
