import SwiftUI

@main
struct ToolDockApp: App {
    @StateObject private var appState = AppState()

    var body: some Scene {
        Window("ToolDock", id: "main") {
            MainDashboardView()
                .environmentObject(appState)
                .frame(minWidth: 820, minHeight: 540)
        }
        .defaultSize(width: 1020, height: 680)

        MenuBarExtra {
            MenuBarPopoverView()
                .environmentObject(appState)
        } label: {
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
        }
        .menuBarExtraStyle(.window)

        Window("ToolDock Inspector", id: "inspector") {
            InspectorWindowView()
                .environmentObject(appState)
                .frame(minWidth: 680, minHeight: 520)
        }
        .defaultSize(width: 780, height: 600)

        Window("ToolDock Settings", id: "settings") {
            SettingsWindowView()
                .environmentObject(appState)
                .frame(minWidth: 460, minHeight: 380)
        }
        .windowResizability(.contentSize)
    }
}
