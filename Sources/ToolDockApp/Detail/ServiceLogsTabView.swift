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
    @Environment(\.desktopTypography) private var typo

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
        VStack(alignment: .leading, spacing: 10) {
            toolbar

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        if allLogs.isEmpty {
                            Text("No log lines captured yet.")
                                .font(typo.logFont)
                                .foregroundStyle(.secondary)
                                .padding(12)
                        } else if cachedFilteredLines.isEmpty {
                            Text("No log lines match the current filter.")
                                .font(typo.logFont)
                                .foregroundStyle(.secondary)
                                .padding(12)
                        } else {
                            ForEach(cachedFilteredLines) { line in
                                logRow(line)
                                    .id(line.id)
                            }
                        }
                    }
                    .padding(14)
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
                .onChange(of: pauseAutoScroll) { _, isPaused in
                    if !isPaused {
                        scrollToBottomIfNeeded(proxy: proxy, animated: true)
                    }
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func logRow(_ line: IdentifiedLogLine) -> some View {
        let isStderr = line.entry.stream == .stderr
        return HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(line.formattedLocalTime)
                .font(typo.logFont)
                .foregroundStyle(.secondary)
                .monospacedDigit()

            if isStderr {
                Text("ERR")
                    .font(typo.monoBadge)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(RoundedRectangle(cornerRadius: 3).fill(Color.red.opacity(0.16)))
                    .foregroundStyle(.red)
            }

            Text(line.displayText)
                .font(typo.logFont)
                .foregroundStyle(isStderr ? Color.red : Color.primary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 1)
        .contextMenu {
            Button("Copy Line") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(line.displayText, forType: .string)
                appState.showToast("Copied log line")
            }
            Button("Copy Line with Timestamp") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString("\(line.formattedLocalTime)  \(line.displayText)", forType: .string)
                appState.showToast("Copied timestamped line")
            }
        }
    }

    private var toolbar: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                HStack(spacing: 7) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                        .font(typo.secondary)
                    TextField("Search logs…", text: $searchQuery)
                        .textFieldStyle(.plain)
                        .font(typo.body)
                    if !searchQuery.isEmpty {
                        Button {
                            searchQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                                .font(typo.secondary)
                                .frame(minWidth: 24, minHeight: 24)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Clear log search")
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 7).fill(Color(nsColor: .textBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.secondary.opacity(0.25)))
                .frame(maxWidth: 340)

                Picker("Stream", selection: $streamFilter) {
                    ForEach(LogStreamFilter.allCases) { filter in
                        Text(filter.rawValue).tag(filter)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(typo.secondaryControlSize)
                .frame(maxWidth: 220)

                Text("\(cachedFilteredLines.count) / \(allLogs.count) lines")
                    .font(typo.monoSecondary)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)

                Spacer()

                HStack(spacing: 4) {
                    Button {
                        TypographyPreferences.decreaseLogFont()
                    } label: {
                        Text("A-")
                            .font(typo.secondaryMedium)
                            .frame(minWidth: 24, minHeight: 22)
                    }
                    .controlSize(typo.secondaryControlSize)
                    .help("Decrease log font size (⌥⌘-)")
                    .accessibilityLabel("Decrease log font size")

                    Text("\(Int(round(typo.effectiveLogFontSize)))pt")
                        .font(typo.monoSecondary)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 36, alignment: .center)

                    Button {
                        TypographyPreferences.increaseLogFont()
                    } label: {
                        Text("A+")
                            .font(typo.secondaryMedium)
                            .frame(minWidth: 24, minHeight: 22)
                    }
                    .controlSize(typo.secondaryControlSize)
                    .help("Increase log font size (⌥⌘+)")
                    .accessibilityLabel("Increase log font size")
                }
            }

            HStack(spacing: 10) {
                Toggle("Pause auto-scroll", isOn: $pauseAutoScroll)
                    .toggleStyle(.checkbox)
                    .font(typo.secondary)
                    .controlSize(typo.secondaryControlSize)

                Spacer()

                Button("Copy Filtered") {
                    copyLines(cachedFilteredLines, label: "filtered log lines")
                }
                .controlSize(typo.secondaryControlSize)
                .disabled(cachedFilteredLines.isEmpty)

                Button("Copy All") {
                    copyLines(allLogs, label: "log lines")
                }
                .controlSize(typo.secondaryControlSize)
                .disabled(allLogs.isEmpty)

                Button("Clear") {
                    appState.clearLocalLogs(serviceId: serviceId)
                }
                .controlSize(typo.secondaryControlSize)
                .keyboardShortcut("k", modifiers: .command)
                .disabled(allLogs.isEmpty)
                .help("Clears all locally buffered log lines for this service (⌘K)")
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
                return line.displayText.lowercased().contains(needle)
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
        let text = lines.map(\.displayText).joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        appState.showToast("Copied \(lines.count) \(label)")
    }
}
