import AppKit
import SwiftUI
import ToolDockCore

enum CommandEnvEditorMode: String, CaseIterable {
    case inline
    case envFile
}

struct EnvEditorRow: Identifiable, Equatable {
    let id: UUID
    var key: String
    var value: String

    init(id: UUID = UUID(), key: String = "", value: String = "") {
        self.id = id
        self.key = key
        self.value = value
    }
}

struct EnvironmentVariablesEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.desktopTypography) private var typo

    let cwd: String
    let onApply: (_ env: [String: String], _ envFile: String?) -> Void

    @State private var mode: CommandEnvEditorMode
    @State private var inlineRows: [EnvEditorRow]
    @State private var envFilePath: String
    @State private var isRevealed = false

    @State private var showBulkPastePopover = false
    @State private var bulkPasteText = ""
    @State private var bulkPasteError: String?

    @State private var previewTrigger: PreviewTrigger
    @State private var previewState: LinkedPreviewState = .idle
    @State private var editorError: String?

    private struct PreviewTrigger: Equatable {
        let path: String
        let immediate: Bool
        let token: Int
    }

    private enum LinkedPreviewState: Equatable {
        case idle
        case loading
        case loaded(keys: [String])
        case error(String)
    }

    init(
        cwd: String,
        initialEnv: [String: String],
        initialEnvFile: String?,
        onApply: @escaping (_ env: [String: String], _ envFile: String?) -> Void
    ) {
        self.cwd = cwd
        self.onApply = onApply

        let trimmedEnvFile = initialEnvFile?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        _mode = State(initialValue: trimmedEnvFile.isEmpty ? .inline : .envFile)
        _inlineRows = State(
            initialValue: initialEnv
                .sorted { $0.key < $1.key }
                .map { EnvEditorRow(key: $0.key, value: $0.value) }
        )
        _envFilePath = State(initialValue: trimmedEnvFile)
        _previewTrigger = State(
            initialValue: PreviewTrigger(path: trimmedEnvFile, immediate: true, token: 0)
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()

            VStack(alignment: .leading, spacing: 12) {
                Picker("Environment Source", selection: $mode) {
                    Text("Inline").tag(CommandEnvEditorMode.inline)
                    Text("Linked .env file").tag(CommandEnvEditorMode.envFile)
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                switch mode {
                case .inline:
                    inlineSection
                case .envFile:
                    envFileSection
                }

                if let editorError {
                    Text(editorError)
                        .font(typo.secondary)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 7).fill(Color.red.opacity(0.1)))
                }
            }
            .padding(18)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

            Divider()
            footer
        }
        .desktopTypographyRoot()
        .frame(minWidth: 640, idealWidth: 660, minHeight: 540)
        .onChange(of: mode) { _, _ in
            editorError = nil
        }
        .onChange(of: envFilePath) { _, newValue in
            if newValue != previewTrigger.path {
                previewTrigger = PreviewTrigger(
                    path: newValue,
                    immediate: false,
                    token: previewTrigger.token &+ 1
                )
            }
        }
        .task(id: previewTrigger) {
            await runLinkedPreview(for: previewTrigger)
        }
    }

    // MARK: - Header & Footer

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text("Environment Variables")
                    .font(typo.title)
                Text("Choose either inline key-value pairs or a linked .env file for this command service.")
                    .font(typo.secondary)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(typo.title)
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 24, minHeight: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Close")
        }
        .padding(18)
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Spacer()
            Button("Cancel") {
                dismiss()
            }
            .keyboardShortcut(.cancelAction)
            .controlSize(typo.primaryControlSize)

            Button("Done") {
                applyAndDismiss()
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .controlSize(typo.primaryControlSize)
        }
        .padding(14)
    }

    // MARK: - Inline Mode

    private var inlineSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .font(typo.body)
                    .padding(.top, 1)
                Text("Inline values are stored as plaintext in services.json (mode 0600). Use a Linked .env file for sensitive secrets.")
                    .font(typo.secondary)
                    .foregroundStyle(.secondary)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 7).fill(Color.orange.opacity(0.10)))

            HStack(spacing: 8) {
                Button {
                    inlineRows.append(EnvEditorRow())
                } label: {
                    Label("Add", systemImage: "plus")
                }
                .controlSize(typo.secondaryControlSize)

                Button("Bulk Paste…") {
                    bulkPasteError = nil
                    showBulkPastePopover = true
                }
                .controlSize(typo.secondaryControlSize)
                .popover(isPresented: $showBulkPastePopover, arrowEdge: .bottom) {
                    bulkPastePopover
                }

                Button("Import from .env…") {
                    importFromEnvFile()
                }
                .controlSize(typo.secondaryControlSize)

                Spacer()

                Button {
                    isRevealed.toggle()
                } label: {
                    Label(
                        isRevealed ? "Hide Values" : "Reveal Values",
                        systemImage: isRevealed ? "eye.slash" : "eye"
                    )
                }
                .controlSize(typo.secondaryControlSize)
            }

            GroupBox {
                if inlineRows.isEmpty {
                    VStack(spacing: 8) {
                        Text("No inline environment variables.")
                            .font(typo.body)
                            .foregroundStyle(.secondary)
                        Text("Click Add, Bulk Paste…, or Import from .env… to populate entries.")
                            .font(typo.secondary)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(16)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 8) {
                            ForEach($inlineRows) { $row in
                                HStack(spacing: 8) {
                                    TextField("KEY", text: $row.key)
                                        .textFieldStyle(.roundedBorder)
                                        .font(typo.monoBody)
                                        .frame(width: 210)

                                    Text("=")
                                        .font(typo.monoBody)
                                        .foregroundStyle(.secondary)

                                    Group {
                                        if isRevealed {
                                            TextField("value", text: $row.value)
                                        } else {
                                            SecureField("value", text: $row.value)
                                        }
                                    }
                                    .textFieldStyle(.roundedBorder)
                                    .font(typo.monoBody)

                                    Button {
                                        let rowID = row.id
                                        inlineRows.removeAll { $0.id == rowID }
                                    } label: {
                                        Image(systemName: "trash")
                                            .font(typo.secondary)
                                            .foregroundStyle(.secondary)
                                            .frame(minWidth: 24, minHeight: 24)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.borderless)
                                    .accessibilityLabel("Remove row")
                                }
                            }
                        }
                        .padding(8)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            shellPathCaveat
        }
    }

    private var bulkPastePopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Bulk Paste (.env format)")
                .font(typo.bodySemibold)
            Text("One KEY=VALUE per line. Comments (#), blank lines, and optional leading 'export' are supported.")
                .font(typo.secondary)
                .foregroundStyle(.secondary)

            TextEditor(text: $bulkPasteText)
                .font(typo.monoBody)
                .frame(width: 420, height: 180)
                .overlay(
                    RoundedRectangle(cornerRadius: 4)
                        .stroke(Color.secondary.opacity(0.25), lineWidth: 1)
                )

            if let bulkPasteError {
                Text(bulkPasteError)
                    .font(typo.secondary)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button("Cancel") {
                    bulkPasteError = nil
                    showBulkPastePopover = false
                }
                .controlSize(typo.secondaryControlSize)

                Button("Parse & Merge") {
                    parseAndMergeBulkPaste()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(typo.secondaryControlSize)
            }
        }
        .padding(14)
        .frame(width: 448)
    }

    // MARK: - Linked .env Mode

    private var envFileSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Text(".env File Path")
                    .font(typo.secondaryMedium)
                HStack(spacing: 8) {
                    TextField("e.g., .env or ~/projects/app/.env", text: $envFilePath)
                        .textFieldStyle(.roundedBorder)
                        .font(typo.monoBody)
                    Button("Choose…") {
                        chooseLinkedEnvFile()
                    }
                    .controlSize(typo.secondaryControlSize)
                }
                Text("Relative paths resolve against the service Working Directory. Only the path is saved in services.json; tooldockd reads values fresh on every start and restart.")
                    .font(typo.secondary)
                    .foregroundStyle(.secondary)
            }

            GroupBox("Parsed Keys Preview") {
                linkedPreviewContent
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .padding(8)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            shellPathCaveat
        }
    }

    @ViewBuilder
    private var linkedPreviewContent: some View {
        switch previewState {
        case .idle:
            Text("Enter or choose a .env file path to preview parsed key names. Values are never stored in UI state.")
                .font(typo.secondary)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)

        case .loading:
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("Parsing .env file…")
                    .font(typo.body)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)

        case .loaded(let keys):
            VStack(alignment: .leading, spacing: 6) {
                Text(keys.count == 1 ? "1 key found (values hidden):" : "\(keys.count) keys found (values hidden):")
                    .font(typo.secondaryMedium)
                    .foregroundStyle(.green)

                if keys.isEmpty {
                    Text("No entries defined in file.")
                        .font(typo.secondary)
                        .foregroundStyle(.secondary)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 4) {
                            ForEach(keys, id: \.self) { key in
                                Text(key)
                                    .font(typo.monoBody)
                                    .textSelection(.enabled)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }

        case .error(let message):
            VStack(alignment: .leading, spacing: 6) {
                Label("Preview error", systemImage: "exclamationmark.circle.fill")
                    .font(typo.secondaryMedium)
                    .foregroundStyle(.red)
                Text(message)
                    .font(typo.secondary)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                Text("Saving is validated by tooldockd after you click Done and save the service.")
                    .font(typo.secondary)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var shellPathCaveat: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "info.circle")
                .font(typo.secondary)
                .foregroundStyle(.secondary)
                .padding(.top, 1)
            Text("Shell mode runs /bin/zsh -lc, which sources ~/.zprofile and may override PATH or profile-exported variables. Use structured executable mode when overriding PATH.")
                .font(typo.secondary)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Actions

    private func parseAndMergeBulkPaste() {
        bulkPasteError = nil
        do {
            let entries = try DotEnvParser.parseEntries(bulkPasteText, sourceLabel: "Pasted text")
            mergeEntries(entries)
            bulkPasteText = ""
            showBulkPastePopover = false
            editorError = nil
        } catch {
            bulkPasteError = error.localizedDescription
        }
    }

    private func importFromEnvFile() {
        guard let url = presentOpenEnvPanel() else { return }
        let displayPath = ToolDockPaths.displayEnvFilePath(url.path, cwd: cwd)
        let absolutePath = url.path

        Task {
            let result = await Task.detached(priority: .userInitiated) { () -> Result<[DotEnvEntry], Error> in
                do {
                    let contents = try DotEnvLoader.load(path: absolutePath, displayPath: displayPath)
                    let entries = try DotEnvParser.parseEntries(contents, sourceLabel: displayPath)
                    return .success(entries)
                } catch {
                    return .failure(error)
                }
            }.value

            switch result {
            case .success(let entries):
                mergeEntries(entries)
                editorError = nil
            case .failure(let error):
                editorError = error.localizedDescription
            }
        }
    }

    private func chooseLinkedEnvFile() {
        guard let url = presentOpenEnvPanel() else { return }
        let normalized = ToolDockPaths.displayEnvFilePath(url.path, cwd: cwd)
        envFilePath = normalized
        previewTrigger = PreviewTrigger(
            path: normalized,
            immediate: true,
            token: previewTrigger.token &+ 1
        )
        editorError = nil
    }

    private func presentOpenEnvPanel() -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.title = "Select .env File"
        panel.prompt = "Select"

        let trimmedCwd = cwd.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedCwd.isEmpty {
            let expandedCwd = ToolDockPaths.expandTilde(in: trimmedCwd)
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: expandedCwd, isDirectory: &isDir), isDir.boolValue {
                panel.directoryURL = URL(fileURLWithPath: expandedCwd, isDirectory: true)
            }
        }

        return panel.runModal() == .OK ? panel.url : nil
    }

    private func mergeEntries(_ entries: [DotEnvEntry]) {
        for entry in entries {
            if let existingIdx = inlineRows.firstIndex(where: {
                $0.key.trimmingCharacters(in: .whitespacesAndNewlines) == entry.key
            }) {
                inlineRows[existingIdx].key = entry.key
                inlineRows[existingIdx].value = entry.value
            } else {
                inlineRows.append(EnvEditorRow(key: entry.key, value: entry.value))
            }
        }
    }

    private func runLinkedPreview(for trigger: PreviewTrigger) async {
        let trimmed = trigger.path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            previewState = .idle
            return
        }

        if trimmed.utf8.contains(0) {
            previewState = .error("Linked .env path must not contain NUL bytes.")
            return
        }

        if !trigger.immediate {
            do {
                try await Task.sleep(for: .milliseconds(180))
            } catch {
                return
            }
        }

        guard !Task.isCancelled else { return }
        previewState = .loading

        let currentCwd = cwd
        let state = await Task.detached(priority: .userInitiated) { () -> LinkedPreviewState in
            let resolvedPath = ToolDockPaths.resolveEnvFilePath(trimmed, cwd: currentCwd)
            do {
                let parsed = try DotEnvLoader.loadAndParse(path: resolvedPath, displayPath: trimmed)
                let sortedKeys = parsed.keys.sorted()
                return .loaded(keys: sortedKeys)
            } catch {
                return .error(error.localizedDescription)
            }
        }.value

        guard !Task.isCancelled else { return }
        previewState = state
    }

    private func applyAndDismiss() {
        editorError = nil

        switch mode {
        case .inline:
            var result: [String: String] = [:]
            var seenRowsByKey: [String: Int] = [:]

            for (index, row) in inlineRows.enumerated() {
                let rowNumber = index + 1
                let trimmedKey = row.key.trimmingCharacters(in: .whitespacesAndNewlines)
                let trimmedValue = row.value.trimmingCharacters(in: .whitespacesAndNewlines)

                if trimmedKey.isEmpty && trimmedValue.isEmpty {
                    continue
                }
                if trimmedKey.isEmpty {
                    editorError = "Row \(rowNumber): key is required when a value is set."
                    return
                }
                if trimmedKey.utf8.contains(0) {
                    editorError = "Row \(rowNumber): key must not contain NUL bytes."
                    return
                }
                if !DotEnvParser.isValidKey(trimmedKey) {
                    editorError = "Row \(rowNumber): invalid key name (must not contain '=', whitespace, or NUL)."
                    return
                }
                if row.value.utf8.contains(0) {
                    editorError = "Row \(rowNumber): value must not contain NUL bytes."
                    return
                }
                if let firstRow = seenRowsByKey[trimmedKey] {
                    editorError = "Row \(rowNumber): duplicate key (already defined in row \(firstRow))."
                    return
                }

                seenRowsByKey[trimmedKey] = rowNumber
                result[trimmedKey] = row.value
            }

            onApply(result, nil)
            dismiss()

        case .envFile:
            let trimmedPath = envFilePath.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedPath.isEmpty {
                onApply([:], nil)
                dismiss()
                return
            }
            if trimmedPath.utf8.contains(0) {
                editorError = "Linked .env path must not contain NUL bytes."
                return
            }

            onApply([:], trimmedPath)
            dismiss()
        }
    }
}
