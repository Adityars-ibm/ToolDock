import AppKit
import SwiftUI
import ToolDockCore

enum OllamaModelFilter: String, CaseIterable, Identifiable {
    case all = "All"
    case loaded = "Loaded"
    case installedOnly = "Installed Only"

    var id: String { rawValue }
}

private struct UnifiedOllamaModelRow: Identifiable, Equatable {
    let name: String
    let loaded: LoadedOllamaModel?
    let installed: InstalledOllamaModel?

    var id: String { name }
    var isLoaded: Bool { loaded != nil }
    var isInstalled: Bool { installed != nil }
    var actionModelName: String { installed?.name ?? loaded?.name ?? name }
}

struct OllamaModelsTabView: View {
    @EnvironmentObject private var appState: AppState

    let service: ServiceDefinition
    let state: ServiceState

    @State private var searchQuery = ""
    @State private var filter: OllamaModelFilter = .all
    @State private var pullModelName = ""
    @State private var modelPendingDeletion: String?

    private var isRunning: Bool {
        state.status == .running
    }

    private var isRefreshing: Bool {
        appState.loadingOllamaModels.contains(service.id)
            || appState.loadingInstalledOllamaModels.contains(service.id)
    }

    private var loadedModels: [LoadedOllamaModel] {
        appState.loadedModelsByService[service.id] ?? []
    }

    private var installedModels: [InstalledOllamaModel] {
        appState.installedOllamaModelsByService[service.id] ?? []
    }

    private var activePulls: [OllamaPullProgressEvent] {
        (appState.activePullsByService[service.id] ?? [:])
            .values
            .sorted { $0.model.localizedCaseInsensitiveCompare($1.model) == .orderedAscending }
    }

    private var serverBaseURL: String {
        let host = service.spec.ollamaSpec?.host ?? OllamaSpec.defaultHost
        let port = service.port ?? OllamaSpec.defaultPort
        let formattedHost = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        return "http://\(formattedHost):\(port)"
    }

    private var memorySummary: (loadedTotal: Int64, vramTotal: Int64, ramTotal: Int64) {
        var loadedTotal: Int64 = 0
        var vramTotal: Int64 = 0
        var ramTotal: Int64 = 0
        for model in loadedModels {
            loadedTotal += model.sizeBytes
            vramTotal += model.sizeVramBytes
            ramTotal += max(0, model.sizeBytes - model.sizeVramBytes)
        }
        return (loadedTotal, vramTotal, ramTotal)
    }

    private var diskSummary: (bytes: Int64, isApproximate: Bool) {
        var seenDigests: Set<String> = []
        var total: Int64 = 0
        var isApproximate = false

        for model in installedModels {
            if let digest = model.digest, !digest.isEmpty {
                if seenDigests.insert(digest).inserted {
                    total += model.sizeBytes
                }
            } else {
                isApproximate = true
                total += model.sizeBytes
            }
        }
        return (total, isApproximate)
    }

    private var unifiedModels: [UnifiedOllamaModelRow] {
        var matchedLoadedIndices: Set<Int> = []
        var rows: [UnifiedOllamaModelRow] = []

        // Build lookup indices for loaded models: exact name and :latest-normalized name.
        var exactLoadedIndex: [String: Int] = [:]
        var canonicalLoadedIndex: [String: Int] = [:]
        for (idx, loaded) in loadedModels.enumerated() {
            exactLoadedIndex[loaded.name] = idx
            let canonical = Self.canonicalModelName(loaded.name)
            if canonicalLoadedIndex[canonical] == nil {
                canonicalLoadedIndex[canonical] = idx
            }
        }

        for installed in installedModels {
            var matchedIndex: Int?
            if let exact = exactLoadedIndex[installed.name], !matchedLoadedIndices.contains(exact) {
                matchedIndex = exact
            } else {
                let canonical = Self.canonicalModelName(installed.name)
                if let fallback = canonicalLoadedIndex[canonical], !matchedLoadedIndices.contains(fallback) {
                    matchedIndex = fallback
                }
            }

            let matchedLoaded: LoadedOllamaModel?
            if let matchedIndex {
                matchedLoadedIndices.insert(matchedIndex)
                matchedLoaded = loadedModels[matchedIndex]
            } else {
                matchedLoaded = nil
            }

            rows.append(UnifiedOllamaModelRow(
                name: installed.name,
                loaded: matchedLoaded,
                installed: installed
            ))
        }

        // Preserve loaded-only models missing from /api/tags.
        for (idx, loaded) in loadedModels.enumerated() where !matchedLoadedIndices.contains(idx) {
            rows.append(UnifiedOllamaModelRow(
                name: loaded.name,
                loaded: loaded,
                installed: nil
            ))
        }

        return rows.sorted { lhs, rhs in
            if lhs.isLoaded != rhs.isLoaded {
                return lhs.isLoaded
            }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    private var filteredModels: [UnifiedOllamaModelRow] {
        let needle = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return unifiedModels.filter { row in
            switch filter {
            case .all:
                break
            case .loaded:
                if !row.isLoaded { return false }
            case .installedOnly:
                if !row.isInstalled || row.isLoaded { return false }
            }

            guard !needle.isEmpty else { return true }
            if row.name.lowercased().contains(needle) { return true }
            if let params = row.installed?.parameterSize, params.lowercased().contains(needle) { return true }
            if let quant = row.installed?.quantizationLevel, quant.lowercased().contains(needle) { return true }
            return false
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            summaryAndFreshnessStrip
            baseURLRow

            if let errorMessage = appState.ollamaModelsErrorByService[service.id], !errorMessage.isEmpty {
                inlineErrorBanner(errorMessage)
            }

            if !isRunning {
                Spacer()
                VStack(spacing: 8) {
                    Image(systemName: "cube.transparent")
                        .font(.system(size: 28))
                        .foregroundStyle(.secondary)
                    Text("Start Ollama to pull, load, unload, or delete models.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                Spacer()
            } else {
                pullBar

                if !activePulls.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(activePulls, id: \.model) { pull in
                            ollamaPullRow(pull)
                        }
                    }
                }

                searchAndFilterBar
                modelList
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .alert(
            "Delete model \(modelPendingDeletion ?? "")?",
            isPresented: Binding(
                get: { modelPendingDeletion != nil },
                set: { if !$0 { modelPendingDeletion = nil } }
            )
        ) {
            Button("Delete", role: .destructive) {
                if let model = modelPendingDeletion {
                    modelPendingDeletion = nil
                    Task { await appState.deleteOllamaModel(serviceId: service.id, model: model) }
                }
            }
            Button("Cancel", role: .cancel) {
                modelPendingDeletion = nil
            }
        } message: {
            Text("This removes the model weights from Ollama's local storage.")
        }
        .onAppear {
            fetchIfUncached()
        }
        .onChange(of: service.id) { _, _ in
            fetchIfUncached()
        }
        .onChange(of: state.status) { _, newStatus in
            if newStatus == .running {
                fetchIfUncached()
            }
        }
    }

    private var summaryAndFreshnessStrip: some View {
        let mem = memorySummary
        let disk = diskSummary
        let count = unifiedModels.count
        let diskPrefix = disk.isApproximate ? "~" : ""

        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(count == 1 ? "1 model" : "\(count) models")
                        .font(.caption.weight(.semibold))
                    Text("·")
                        .foregroundStyle(.secondary)
                    Text("Disk \(diskPrefix)\(Self.formatBytes(disk.bytes))")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .help(disk.isApproximate ? "Approximate (some installed models lack digest metadata)" : "Deduplicated by model digest")
                }

                if mem.loadedTotal > 0 {
                    HStack(spacing: 6) {
                        Text("Loaded \(Self.formatBytes(mem.loadedTotal))")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.green)
                        Text("(\(Self.formatBytes(mem.vramTotal)) VRAM\(mem.ramTotal > 0 ? " · \(Self.formatBytes(mem.ramTotal)) RAM" : ""))")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .monospacedDigit()
                } else {
                    Text("No models loaded in memory")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()

            if let updatedAt = appState.ollamaModelsUpdatedAt[service.id] {
                Text("Updated \(Self.formatClock(updatedAt))")
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }

            Button {
                Task {
                    await appState.loadOllamaModels(serviceId: service.id)
                    await appState.refreshInstalledOllamaModels(serviceId: service.id)
                }
            } label: {
                if isRefreshing {
                    ProgressView().controlSize(.mini)
                } else {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
            }
            .controlSize(.small)
            .keyboardShortcut("r", modifiers: .command)
            .disabled(isRefreshing || !isRunning)
            .help("Refresh loaded and installed Ollama models (⌘R)")
        }
    }

    private var baseURLRow: some View {
        HStack(spacing: 6) {
            Text("Base URL")
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
            Text(serverBaseURL)
                .font(.system(.caption2, design: .monospaced))
                .textSelection(.enabled)
            Button {
                copyToPasteboard(serverBaseURL, toast: "Copied \(serverBaseURL)")
            } label: {
                Image(systemName: "doc.on.doc")
                    .font(.caption2)
            }
            .buttonStyle(.borderless)
            .help("Copy Ollama server base URL")
            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.06)))
    }

    private func inlineErrorBanner(_ message: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .font(.caption2)
            Text(message)
                .font(.caption2)
                .foregroundStyle(.primary)
                .lineLimit(2)
            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.orange.opacity(0.12)))
    }

    private var pullBar: some View {
        let trimmedPull = pullModelName.trimmingCharacters(in: .whitespacesAndNewlines)
        return HStack(spacing: 6) {
            TextField("Pull model (e.g. llama3.2:3b)", text: $pullModelName)
                .textFieldStyle(.roundedBorder)
                .font(.system(.caption, design: .monospaced))
                .onSubmit {
                    guard !trimmedPull.isEmpty else { return }
                    let target = trimmedPull
                    pullModelName = ""
                    Task { await appState.pullOllamaModel(serviceId: service.id, model: target) }
                }
            Button("Pull") {
                let target = trimmedPull
                pullModelName = ""
                Task { await appState.pullOllamaModel(serviceId: service.id, model: target) }
            }
            .controlSize(.small)
            .disabled(trimmedPull.isEmpty)
        }
    }

    private var searchAndFilterBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 5) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .font(.caption2)
                TextField("Search models, params, quant…", text: $searchQuery)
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

            HStack(spacing: 4) {
                ForEach(OllamaModelFilter.allCases) { option in
                    let isActive = filter == option
                    Button {
                        filter = option
                    } label: {
                        Text(option.rawValue)
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(
                                Capsule().fill(isActive ? Color.accentColor : Color.secondary.opacity(0.14))
                            )
                            .foregroundStyle(isActive ? Color.white : Color.primary)
                    }
                    .buttonStyle(.plain)
                }
            }

            Spacer()
        }
    }

    private var modelList: some View {
        let rows = filteredModels
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if unifiedModels.isEmpty {
                    Text(isRefreshing ? "Loading models…" : "No models installed or loaded yet.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(12)
                } else if rows.isEmpty {
                    Text("No models match the current search or filter.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(12)
                } else {
                    ForEach(rows) { row in
                        modelRow(row)
                        Divider()
                    }
                }
            }
        }
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .textBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.secondary.opacity(0.2)))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func modelRow(_ row: UnifiedOllamaModelRow) -> some View {
        let actionName = row.actionModelName
        let isBusy = appState.isOllamaModelBusy(serviceId: service.id, model: actionName)
            || (row.loaded.map { appState.isOllamaModelBusy(serviceId: service.id, model: $0.name) } ?? false)

        return HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(row.name)
                        .font(.system(.caption, design: .monospaced).weight(.semibold))
                        .lineLimit(1)
                        .textSelection(.enabled)

                    if row.isLoaded {
                        Text("Loaded")
                            .font(.system(size: 10, weight: .semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.green.opacity(0.18)))
                            .foregroundStyle(.green)
                    } else {
                        Text("Unloaded")
                            .font(.system(size: 10, weight: .medium))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.secondary.opacity(0.14)))
                            .foregroundStyle(.secondary)
                    }

                    if let params = row.installed?.parameterSize, !params.isEmpty {
                        Text(params)
                            .font(.system(size: 9, weight: .medium, design: .monospaced))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(RoundedRectangle(cornerRadius: 3).fill(Color.secondary.opacity(0.14)))
                            .foregroundStyle(.secondary)
                    }

                    if let quant = row.installed?.quantizationLevel, !quant.isEmpty {
                        Text(quant)
                            .font(.system(size: 9, weight: .medium, design: .monospaced))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(RoundedRectangle(cornerRadius: 3).strokeBorder(Color.secondary.opacity(0.28)))
                            .foregroundStyle(.secondary)
                    }
                }

                HStack(spacing: 8) {
                    if let installed = row.installed {
                        Text("Disk \(Self.formatBytes(installed.sizeBytes))")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    if let loaded = row.loaded {
                        let ramBytes = max(0, loaded.sizeBytes - loaded.sizeVramBytes)
                        Text("\(Self.formatBytes(loaded.sizeBytes)) loaded · \(Self.formatBytes(loaded.sizeVramBytes)) VRAM\(ramBytes > 0 ? " · \(Self.formatBytes(ramBytes)) RAM" : "")")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    if let modifiedAt = row.installed?.modifiedAt, !modifiedAt.isEmpty {
                        Text(Self.formatModified(modifiedAt))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
            }

            Spacer()

            if isBusy {
                ProgressView().controlSize(.small)
            }

            Button {
                let command = "ollama run \(row.name)"
                copyToPasteboard(command, toast: "Copied \(command)")
            } label: {
                Image(systemName: "doc.on.doc")
                    .font(.caption2)
            }
            .buttonStyle(.borderless)
            .help("Copy `ollama run \(row.name)`")

            if let loaded = row.loaded {
                Button("Unload") {
                    Task { await appState.unloadOllamaModel(serviceId: service.id, model: loaded.name) }
                }
                .controlSize(.mini)
                .disabled(isBusy)
            } else if let installed = row.installed {
                Button("Load") {
                    Task { await appState.loadOllamaModel(serviceId: service.id, model: installed.name) }
                }
                .controlSize(.mini)
                .disabled(isBusy)
            }

            if let installed = row.installed {
                Button("Delete", role: .destructive) {
                    modelPendingDeletion = installed.name
                }
                .controlSize(.mini)
                .foregroundStyle(.red)
                .disabled(isBusy)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func ollamaPullRow(_ pull: OllamaPullProgressEvent) -> some View {
        let hasError = !(pull.error ?? "").isEmpty
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                if hasError {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .font(.caption2)
                } else if pull.done {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .font(.caption2)
                } else {
                    ProgressView().controlSize(.mini)
                }

                Text(pull.model)
                    .font(.system(.caption2, design: .monospaced).weight(.semibold))
                Text(hasError ? (pull.error ?? "Pull failed") : pull.status)
                    .font(.caption2)
                    .foregroundStyle(hasError ? Color.red : Color.secondary)
                    .lineLimit(1)

                Spacer()

                if let total = pull.totalBytes, total > 0 {
                    let completed = pull.completedBytes ?? 0
                    Text("\(Self.formatBytes(completed)) / \(Self.formatBytes(total))")
                        .font(.system(size: 10, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }

                if pull.done || hasError {
                    Button {
                        appState.dismissPullStatus(serviceId: service.id, model: pull.model)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption2)
                    }
                    .buttonStyle(.borderless)
                }
            }

            if !hasError && !pull.done {
                if let total = pull.totalBytes, total > 0 {
                    let completed = min(max(0, pull.completedBytes ?? 0), total)
                    ProgressView(value: Double(completed), total: Double(total))
                        .progressViewStyle(.linear)
                } else {
                    ProgressView()
                        .progressViewStyle(.linear)
                }
            }
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(hasError ? Color.red.opacity(0.08) : Color.secondary.opacity(0.08))
        )
    }

    private func fetchIfUncached() {
        guard isRunning else { return }
        guard appState.ollamaModelsUpdatedAt[service.id] == nil, !isRefreshing else { return }
        Task {
            await appState.loadOllamaModels(serviceId: service.id)
            await appState.refreshInstalledOllamaModels(serviceId: service.id)
        }
    }

    private func copyToPasteboard(_ text: String, toast: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        appState.showToast(toast)
    }

    /// Appends `:latest` only when no `:` appears after the last `/`,
    /// so registry-prefixed names such as `localhost:5000/model` are not misclassified.
    static func canonicalModelName(_ name: String) -> String {
        let lastSlash = name.lastIndex(of: "/")
        let afterSlash = lastSlash.map { name[name.index(after: $0)...] } ?? name[...]
        if afterSlash.contains(":") {
            return name
        }
        return "\(name):latest"
    }

    static func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .memory)
    }

    static func formatClock(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }

    private static func formatModified(_ iso: String) -> String {
        guard let date = ISO8601Timestamp.date(from: iso) else { return iso }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: date, relativeTo: Date())
    }
}
