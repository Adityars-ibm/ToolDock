import AppIntents
import Foundation
import SwiftUI
import ToolDockCore
import WidgetKit

struct ToolDockWidgetEntry: TimelineEntry {
    let date: Date
    let snapshot: WidgetSnapshot?
    let loadError: String?

    var sortedServices: [WidgetServiceEntry] {
        snapshot?.sortedServicesForWidget() ?? []
    }

    var displayedServices: [WidgetServiceEntry] {
        Array(sortedServices.prefix(ToolDockDefaults.maxWidgetTiles))
    }

    var overflowCount: Int {
        max(0, (snapshot?.services.count ?? 0) - ToolDockDefaults.maxWidgetTiles)
    }

    var runningCount: Int {
        snapshot?.services.filter { $0.status == .running }.count ?? 0
    }

    var totalCount: Int {
        snapshot?.services.count ?? 0
    }

    var hasTransitionalService: Bool {
        snapshot?.hasTransitionalService ?? false
    }

    var hasPodmanServices: Bool {
        snapshot?.services.contains { $0.type == .podman } ?? false
    }
}

struct ToolDockTimelineProvider: TimelineProvider {
    private static let transitionalRefreshSeconds: TimeInterval = 5
    private static let idleRefreshSeconds: TimeInterval = 900

    func placeholder(in context: Context) -> ToolDockWidgetEntry {
        ToolDockWidgetEntry(
            date: Date(),
            snapshot: WidgetSnapshot(
                updatedAt: ISO8601Timestamp.now(),
                podmanMachineState: .running,
                services: [
                    WidgetServiceEntry(id: "notes-api", name: "Local Notes API", type: .command, status: .running, autoStart: true, external: false, port: 5050),
                    WidgetServiceEntry(id: "dev-docs", name: "Dev Docs", type: .command, status: .running, autoStart: true, external: false, port: 3000),
                    WidgetServiceEntry(id: "postgres-dev", name: "Dev Postgres", type: .podman, status: .stopped, autoStart: false, external: false, port: 5432)
                ]
            ),
            loadError: nil
        )
    }

    func getSnapshot(in context: Context, completion: @escaping (ToolDockWidgetEntry) -> Void) {
        completion(loadEntry())
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<ToolDockWidgetEntry>) -> Void) {
        let entry = loadEntry()
        let interval = entry.hasTransitionalService
            ? Self.transitionalRefreshSeconds
            : Self.idleRefreshSeconds
        let nextRefresh = Date().addingTimeInterval(interval)
        let timeline = Timeline(entries: [entry], policy: .after(nextRefresh))
        completion(timeline)
    }

    private func loadEntry() -> ToolDockWidgetEntry {
        do {
            let paths = try ToolDockPaths.live()
            guard FileManager.default.fileExists(atPath: paths.widgetSnapshotFile.path) else {
                return ToolDockWidgetEntry(date: Date(), snapshot: nil, loadError: nil)
            }
            let data = try Data(contentsOf: paths.widgetSnapshotFile)
            let snapshot = try JSONDecoder().decode(WidgetSnapshot.self, from: data)
            return ToolDockWidgetEntry(date: Date(), snapshot: snapshot, loadError: nil)
        } catch {
            return ToolDockWidgetEntry(date: Date(), snapshot: nil, loadError: error.localizedDescription)
        }
    }
}

struct ToolDockWidgetView: View {
    var entry: ToolDockWidgetEntry

    private let columns = [
        GridItem(.flexible(), spacing: 8),
        GridItem(.flexible(), spacing: 8),
        GridItem(.flexible(), spacing: 8)
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header

            if let error = entry.loadError {
                Spacer()
                Text("Snapshot unavailable: \(error)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                Spacer()
            } else if entry.displayedServices.isEmpty {
                Spacer()
                Text("No services configured yet.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                Spacer()
            } else {
                LazyVGrid(columns: columns, spacing: 8) {
                    ForEach(entry.displayedServices, id: \.id) { service in
                        ServiceTileView(service: service)
                    }
                }
            }
        }
        .padding(12)
        .containerBackground(for: .widget) {
            Color(nsColor: .windowBackgroundColor)
        }
    }

    private var header: some View {
        HStack(spacing: 6) {
            ZStack {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.accentColor)
                    .frame(width: 22, height: 22)
                Image(systemName: "server.rack")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
            }

            VStack(alignment: .leading, spacing: 0) {
                Text("Local Tools")
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                Text("\(entry.runningCount) of \(entry.totalCount) active")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }

            Spacer(minLength: 4)

            if entry.hasPodmanServices, let vmState = entry.snapshot?.podmanMachineState {
                Text("VM: \(vmState.rawValue)")
                    .font(.system(size: 9, weight: .medium, design: .monospaced))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.secondary.opacity(0.14)))
                    .foregroundStyle(.secondary)
            }

            if entry.overflowCount > 0 {
                Text("+\(entry.overflowCount) more")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().strokeBorder(Color.secondary.opacity(0.3)))
            }
        }
    }
}

private struct ServiceTileView: View {
    let service: WidgetServiceEntry

    private var isRunning: Bool { service.status == .running }
    private var isTransitional: Bool { service.status.isTransitional }
    private var isError: Bool { service.status == .error }
    private var isDisabled: Bool { service.external || isTransitional }

    private var dotColor: Color {
        switch service.status {
        case .running: return .green
        case .starting, .stopping: return .orange
        case .error: return .red
        case .stopped: return .secondary
        }
    }

    private var statusText: String {
        switch service.status {
        case .running: return service.external ? "Ext · On" : "On"
        case .starting: return "Starting"
        case .stopping: return "Stopping"
        case .error: return "Failed"
        case .stopped: return "Off"
        }
    }

    private var borderColor: Color {
        if isRunning { return .accentColor.opacity(0.6) }
        if isError { return .red.opacity(0.6) }
        return Color.secondary.opacity(0.22)
    }

    var body: some View {
        Button(intent: ToggleServiceIntent(serviceId: service.id, shouldStart: !isRunning)) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 4) {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 7, height: 7)
                    Spacer(minLength: 2)
                    Text(service.port.map { ":\($0)" } ?? "bg")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                VStack(alignment: .leading, spacing: 1) {
                    Text(service.name)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(statusText)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(isRunning ? .green : (isError ? .red : .secondary))
                        .lineLimit(1)
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(isRunning ? Color.accentColor.opacity(0.10) : Color.secondary.opacity(0.06))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(borderColor, lineWidth: 1)
            )
            .opacity(service.external ? 0.8 : 1.0)
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
    }
}

struct ToolDockWidget: Widget {
    let kind: String = "ToolDockWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: ToolDockTimelineProvider()) { entry in
            ToolDockWidgetView(entry: entry)
        }
        .configurationDisplayName("ToolDock")
        .description("Toggle your local services, Podman containers, and Ollama directly from the desktop.")
        .supportedFamilies([.systemMedium])
    }
}
