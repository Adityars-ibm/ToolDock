import AppIntents
import Foundation
import ToolDockCore
import WidgetKit

/// Shared AppIntent compiled into both ToolDock.app and ToolDockWidget.appex.
/// Sends non-blocking start/stop commands directly to `tooldockd` over the
/// App Group Unix domain socket even when `ToolDock.app` is quit.
struct ToggleServiceIntent: AppIntent {
    static let title: LocalizedStringResource = "Toggle ToolDock Service"
    static let description = IntentDescription("Start or stop a local service managed by ToolDock.")
    static let openAppWhenRun: Bool = false

    @Parameter(title: "Service ID")
    var serviceId: String

    @Parameter(title: "Should Start")
    var shouldStart: Bool

    init() {}

    init(serviceId: String, shouldStart: Bool) {
        self.serviceId = serviceId
        self.shouldStart = shouldStart
    }

    func perform() async throws -> some IntentResult {
        let paths = try ToolDockPaths.live()
        let client = IPCSocketClient(socketPath: paths.socketPath)

        let requestName: IPCRequestName = shouldStart ? .startService : .stopService
        let payload = ServiceIDRequest(serviceId: serviceId)
        let _: ServiceStateResponse = try await client.sendRequest(name: requestName, payload: payload)

        // Poll status.json briefly (up to 2s) so fast command transitions settle
        // before asking WidgetKit to reload timelines.
        let deadline = Date().addingTimeInterval(2.0)
        let decoder = JSONDecoder()

        while Date() < deadline {
            if let data = try? Data(contentsOf: paths.widgetSnapshotFile),
               let snapshot = try? decoder.decode(WidgetSnapshot.self, from: data),
               let entry = snapshot.services.first(where: { $0.id == serviceId }) {
                if !entry.status.isTransitional {
                    break
                }
            }
            try await Task.sleep(nanoseconds: 150_000_000)
        }

        WidgetCenter.shared.reloadAllTimelines()
        return .result()
    }
}
