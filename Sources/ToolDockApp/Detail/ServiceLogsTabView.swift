import AppKit
import SwiftUI
import ToolDockCore

enum LogStreamFilter: String, CaseIterable, Identifiable {
    case all = "All"
    case stdout = "stdout"
    case stderr = "stderr"

    var id: String { rawValue }
}

/// Shared Logs tab used by Command, Ollama, and Podman container detail views.
/// Keeps search, stream filter, and `pauseAutoScroll` view-local so `MainDashboardView`
/// and `InspectorWindowView` remain independent.
struct ServiceLogsTabView: View {
    @EnvironmentObject private var appState: AppState

    let serviceId: String

    @State private var searchQuery = ""
    @State private var streamFilter: LogStreamFilter = .all
    @State private var pauseAutoScroll = false
    @State private var cachedFilteredLines: [IdentifiedLogLine] = []

    private var allLogs: [IdentifiedLogLine] {
        appState.logsByService[serviceId] ?? []
    }

    private var logRevision: Int {
        appState.logRevisionByService[serviceId] ?? 0
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            toolbar

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        if allLogs.isEmpty {
                            Text("No log lines captured yet.")
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .padding(8)
                        } else if cachedFilteredLines.isEmpty {
                            Text("No log lines match the current filter.")
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .padding(8)
                        } else {
                            ForEach(cachedFilteredLines) { line in
                                HStack(alignment: .top, spacing: 8) {
                                    Text(shortTime(line.entry.timestamp))
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .monospacedDigit()
                                    Text(line.entry.text)
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(line.entry.stream == .stderr ? Color.red : Color.primary)
                                        .textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .id(line.id)
                            }
                        }
                    }
                    .padding(10)
                }
                .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .textBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.secondary.opacity(0.2)))
                .onAppear {
                    recomputeFilteredLines()
                    scrollToBottomIfNeeded(proxy: proxy, animated: false)
                }
                .onChange(of: serviceId) { _, _ in
                    recomputeFilteredLines()
                    scrollToBottomIfNeeded(proxy: proxy, animated: false)
                }
                .onChange(of: logRevision) { _, _ in
                    recomputeFilteredLines()
                    scrollToBottomIfNeeded(proxy: proxy, animated: true)
                }
                .onChange(of: searchQuery) { _, _ in
                    recomputeFilteredLines()
                }
                .onChange(of: streamFilter) { _, _ in
                    recomputeFilteredLines()
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var toolbar: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                HStack(spacing: 5) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                        .font(.caption2)
                    TextField("Search logs…", text: $searchQuery)
                        .textFieldStyle(.plain)
                        .font(.caption)
                    if !searchQuery.isEmpty {
                        Button {
                            searchQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                                .font(.caption2)
                        }
                        .buttonStyle(.borderless)
                    }
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.secondary.opacity(0.25)))
                .frame(maxWidth: 260)

                Picker("Stream", selection: $streamFilter) {
                    ForEach(LogStreamFilter.allCases) { filter in
                        Text(filter.rawValue).tag(filter)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)
                .frame(maxWidth: 190)

                Text("\(cachedFilteredLines.count) / \(allLogs.count) lines")
                    .font(.system(.caption2, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)

                Spacer()
            }

            HStack(spacing: 8) {
                Toggle("Pause auto-scroll", isOn: $pauseAutoScroll)
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    .font(.caption2)

                Spacer()

                Button("Copy Filtered") {
                    copyLines(cachedFilteredLines, label: "filtered log lines")
                }
                .controlSize(.mini)
                .disabled(cachedFilteredLines.isEmpty)

                Button("Copy All") {
                    copyLines(allLogs, label: "log lines")
                }
                .controlSize(.mini)
                .disabled(allLogs.isEmpty)

                Button("Clear") {
                    appState.clearLocalLogs(serviceId: serviceId)
                }
                .controlSize(.mini)
                .disabled(allLogs.isEmpty)
                .help("Clears all locally buffered log lines for this service")
            }
        }
    }

    private func recomputeFilteredLines() {
        let lines = allLogs
        let trimmedQuery = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)

        if streamFilter == .all && trimmedQuery.isEmpty {
            cachedFilteredLines = lines
            return
        }

        let needle = trimmedQuery.lowercased()
        cachedFilteredLines = lines.filter { line in
            switch streamFilter {
            case .all:
                break
            case .stdout:
                if line.entry.stream != .stdout { return false }
            case .stderr:
                if line.entry.stream != .stderr { return false }
            }
            if !needle.isEmpty {
                return line.entry.text.lowercased().contains(needle)
            }
            return true
        }
    }

    private func scrollToBottomIfNeeded(proxy: ScrollViewProxy, animated: Bool) {
        guard !pauseAutoScroll, let lastId = cachedFilteredLines.last?.id else { return }
        if animated {
            withAnimation(.easeOut(duration: 0.12)) {
                proxy.scrollTo(lastId, anchor: .bottom)
            }
        } else {
            proxy.scrollTo(lastId, anchor: .bottom)
        }
    }

    private func copyLines(_ lines: [IdentifiedLogLine], label: String) {
        let text = lines.map(\.entry.text).joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        appState.showToast("Copied \(lines.count) \(label)")
    }

    private func shortTime(_ iso: String) -> String {
        if let tRange = iso.range(of: "T") {
            let afterT = iso[tRange.upperBound...]
            return String(afterT.prefix(8))
        }
        return iso
    }
}
