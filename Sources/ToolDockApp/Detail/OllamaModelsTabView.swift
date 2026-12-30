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
    @Environment(\.desktopTypography) private var typo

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

    private var isDefaultOllamaEndpoint: Bool {
        let host = service.spec.ollamaSpec?.host ?? OllamaSpec.defaultHost
        let port = service.port ?? OllamaSpec.defaultPort
        return (host == "127.0.0.1" || host == "localhost") && port == OllamaSpec.defaultPort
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
        VStack(alignment: .leading, spacing: 12) {
            summaryAndFreshnessStrip
            baseURLRow

            if let errorMessage = appState.ollamaModelsErrorByService[service.id], !errorMessage.isEmpty {
                inlineErrorBanner(errorMessage)
            }

            if !isRunning {
                Spacer()
                VStack(spacing: 12) {
                    Image(systemName: "cube.transparent")
                        .font(typo.emptyIcon)
                        .foregroundStyle(.secondary)
                    Text("Start Ollama to pull, load, unload, or delete models.")
                        .font(typo.body)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                Spacer()
            } else {
                pullBar

                if !activePulls.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(activePulls, id: \.model) { pull in
                            ollamaPullRow(pull)
                        }
                    }
                }

                searchAndFilterBar
                modelList
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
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

        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(count == 1 ? "1 model" : "\(count) models")
                        .font(typo.bodySemibold)
                    Text("·")
                        .foregroundStyle(.secondary)
                    Text("Disk \(diskPrefix)\(Self.formatBytes(disk.bytes))")
                        .font(typo.secondary)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .help(disk.isApproximate ? "Approximate (some installed models lack digest metadata)" : "Deduplicated by model digest")
                }

                if mem.loadedTotal > 0 {
                    HStack(spacing: 6) {
                        Text("Loaded \(Self.formatBytes(mem.loadedTotal))")
                            .font(typo.secondaryMedium)
                            .foregroundStyle(.green)
                        Text("(\(Self.formatBytes(mem.vramTotal)) VRAM\(mem.ramTotal > 0 ? " · \(Self.formatBytes(mem.ramTotal)) RAM" : ""))")
                            .font(typo.secondary)
                            .foregroundStyle(.secondary)
                    }
                    .monospacedDigit()
                } else {
                    Text("No models loaded in memory")
                        .font(typo.secondary)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()

            if let updatedAt = appState.ollamaModelsUpdatedAt[service.id] {
                Text("Updated \(Self.formatClock(updatedAt))")
                    .font(typo.monoSecondary)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }

            Button {
                Task { await appState.refreshAllOllamaModels(serviceId: service.id) }
            } label: {
                if isRefreshing {
                    ProgressView().controlSize(.small)
                } else {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
            }
            .controlSize(typo.secondaryControlSize)
            .keyboardShortcut("r", modifiers: .command)
            .disabled(isRefreshing || !isRunning)
            .help("Refresh loaded and installed Ollama models (⌘R)")
        }
    }

    private var baseURLRow: some View {
        HStack(spacing: 8) {
            Text("Base URL")
                .font(typo.secondaryMedium)
                .foregroundStyle(.secondary)
            Text(serverBaseURL)
                .font(typo.monoSecondary)
                .textSelection(.enabled)
            Button {
                copyToPasteboard(serverBaseURL, toast: "Copied \(serverBaseURL)")
            } label: {
                Image(systemName: "doc.on.doc")
                    .font(typo.secondary)
                    .frame(minWidth: 24, minHeight: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .help("Copy Ollama server base URL")
            .accessibilityLabel("Copy Ollama server base URL")
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 7).fill(Color.secondary.opacity(0.06)))
    }

    private func inlineErrorBanner(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .font(typo.body)
            Text(message)
                .font(typo.secondary)
                .foregroundStyle(.primary)
                .lineLimit(3)
                .textSelection(.enabled)
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 7).fill(Color.orange.opacity(0.12)))
    }

    private var pullBar: some View {
        let trimmedPull = pullModelName.trimmingCharacters(in: .whitespacesAndNewlines)
        return HStack(spacing: 8) {
            TextField("Pull model (e.g. llama3.2:3b)", text: $pullModelName)
                .textFieldStyle(.roundedBorder)
                .font(typo.monoBody)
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
            .controlSize(typo.primaryControlSize)
            .disabled(trimmedPull.isEmpty)
        }
    }

    private var searchAndFilterBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .font(typo.secondary)
                TextField("Search models, params, quant…", text: $searchQuery)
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
                    .accessibilityLabel("Clear model search")
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 7).fill(Color(nsColor: .textBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.secondary.opacity(0.25)))
            .frame(maxWidth: 340)

            HStack(spacing: 6) {
                ForEach(OllamaModelFilter.allCases) { option in
                    let isActive = filter == option
                    Button {
                        filter = option
                    } label: {
                        Text(option.rawValue)
                            .font(typo.badge)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(
                                Capsule().fill(isActive ? Color.accentColor : Color.secondary.opacity(0.14))
                            )
                            .foregroundStyle(isActive ? Color.white : Color.primary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isActive ? .isSelected : [])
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
                        .font(typo.body)
                        .foregroundStyle(.secondary)
                        .padding(16)
                } else if rows.isEmpty {
                    Text("No models match the current search or filter.")
                        .font(typo.body)
                        .foregroundStyle(.secondary)
                        .padding(16)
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

        return HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(row.name)
                        .font(typo.monoRowTitle)
                        .lineLimit(1)
                        .textSelection(.enabled)

                    if row.isLoaded {
                        Text("Loaded")
                            .font(typo.badge)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2.5)
                            .background(Capsule().fill(Color.green.opacity(0.18)))
                            .foregroundStyle(.green)
                    } else {
                        Text("Unloaded")
                            .font(typo.badge)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2.5)
                            .background(Capsule().fill(Color.secondary.opacity(0.14)))
                            .foregroundStyle(.secondary)
                    }

                    if let params = row.installed?.parameterSize, !params.isEmpty {
                        Text(params)
                            .font(typo.monoBadge)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(RoundedRectangle(cornerRadius: 4).fill(Color.secondary.opacity(0.14)))
                            .foregroundStyle(.secondary)
                    }

                    if let quant = row.installed?.quantizationLevel, !quant.isEmpty {
                        Text(quant)
                            .font(typo.monoBadge)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(RoundedRectangle(cornerRadius: 4).strokeBorder(Color.secondary.opacity(0.28)))
                            .foregroundStyle(.secondary)
                    }
                }

                HStack(spacing: 10) {
                    if let installed = row.installed {
                        Text("Disk \(Self.formatBytes(installed.sizeBytes))")
                            .font(typo.secondary)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    if let loaded = row.loaded {
                        let ramBytes = max(0, loaded.sizeBytes - loaded.sizeVramBytes)
                        Text("\(Self.formatBytes(loaded.sizeBytes)) loaded · \(Self.formatBytes(loaded.sizeVramBytes)) VRAM\(ramBytes > 0 ? " · \(Self.formatBytes(ramBytes)) RAM" : "")")
                            .font(typo.secondary)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                        if let expiresAt = loaded.expiresAt, !expiresAt.isEmpty {
                            Text("evicts \(Self.formatModified(expiresAt))")
                                .font(typo.secondary)
                                .foregroundStyle(.secondary)
                        }
                    }
                    if let modifiedAt = row.installed?.modifiedAt, !modifiedAt.isEmpty {
                        Text(Self.formatModified(modifiedAt))
                            .font(typo.secondary)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Spacer()

            if isBusy {
                ProgressView().controlSize(.small)
            }

            Button {
                let executable = service.spec.ollamaSpec?.executablePath ?? "ollama"
                let hostPrefix = isDefaultOllamaEndpoint ? "" : "OLLAMA_HOST=\(serverBaseURL) "
                let command = "\(hostPrefix)\(executable) run \(row.name)"
                copyToPasteboard(command, toast: "Copied \(command)")
            } label: {
                Image(systemName: "doc.on.doc")
                    .font(typo.secondary)
                    .frame(minWidth: 24, minHeight: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .help("Copy ollama run command for \(row.name)")
            .accessibilityLabel("Copy run command for \(row.name)")

            if let loaded = row.loaded {
                Button("Unload") {
                    Task { await appState.unloadOllamaModel(serviceId: service.id, model: loaded.name) }
                }
                .controlSize(typo.secondaryControlSize)
                .disabled(isBusy)
            } else if let installed = row.installed {
                Button("Load") {
                    Task { await appState.loadOllamaModel(serviceId: service.id, model: installed.name) }
                }
                .controlSize(typo.secondaryControlSize)
                .disabled(isBusy)
            }

            if let installed = row.installed {
                Button("Delete", role: .destructive) {
                    modelPendingDeletion = installed.name
                }
                .controlSize(typo.secondaryControlSize)
                .foregroundStyle(.red)
                .disabled(isBusy)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func ollamaPullRow(_ pull: OllamaPullProgressEvent) -> some View {
        let hasError = !(pull.error ?? "").isEmpty
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                if hasError {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .font(typo.secondary)
                } else if pull.done {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .font(typo.secondary)
                } else {
                    ProgressView().controlSize(.small)
                }

                Text(pull.model)
                    .font(typo.monoBodyMedium)
                Text(hasError ? (pull.error ?? "Pull failed") : pull.status)
                    .font(typo.secondary)
                    .foregroundStyle(hasError ? Color.red : Color.secondary)
                    .lineLimit(1)

                Spacer()

                if let total = pull.totalBytes, total > 0 {
                    let completed = min(max(0, pull.completedBytes ?? 0), total)
                    let percent = Int((Double(completed) / Double(total) * 100.0).rounded())
                    Text("\(percent)% · \(Self.formatBytes(completed)) / \(Self.formatBytes(total))")
                        .font(typo.monoSecondary)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }

                if pull.done || hasError {
                    Button {
                        appState.dismissPullStatus(serviceId: service.id, model: pull.model)
                    } label: {
                        Image(systemName: "xmark")
                            .font(typo.secondary)
                            .frame(minWidth: 24, minHeight: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Dismiss pull status")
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
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(hasError ? Color.red.opacity(0.08) : Color.secondary.opacity(0.08))
        )
    }

    private func fetchIfUncached() {
        guard isRunning else { return }
        guard appState.ollamaModelsUpdatedAt[service.id] == nil, !isRefreshing else { return }
        Task { await appState.refreshAllOllamaModels(serviceId: service.id) }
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
