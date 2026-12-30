import AppKit
import SwiftUI
import ToolDockCore

struct OnboardingSheetView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.desktopTypography) private var typo

    let editingService: ServiceDefinition?

    @State private var name = ""
    @State private var serviceType: ServiceType = .command
    @State private var autoStart = true
    @State private var portText = ""

    // Command fields
    @State private var useStructuredMode = false
    @State private var shellCommand = ""
    @State private var executable = ""
    @State private var argsText = ""
    @State private var cwd = "~/"
    @State private var envVars: [String: String] = [:]
    @State private var envFilePath = ""
    @State private var showEnvEditor = false

    // Podman fields
    @State private var containerName = ""
    @State private var useManualContainerName = false

    // Ollama fields
    @State private var ollamaHost = "127.0.0.1"
    @State private var ollamaExecutablePath = "ollama"

    @State private var validationError: String?
    @State private var isSaving = false

    private var isEditing: Bool { editingService != nil }

    private var canSaveAndRestart: Bool {
        guard let existing = editingService else { return false }
        let st = appState.state(for: existing.id)
        return st.status == .running && !st.external
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(isEditing ? "Edit Service" : "Onboard New Service")
                        .font(typo.title)
                    Text("Saved to services.json and synced with the Menu Bar and Desktop Widget.")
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

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Picker("Service Type", selection: $serviceType) {
                        Text("Command").tag(ServiceType.command)
                        Text("Podman").tag(ServiceType.podman)
                        Text("Ollama").tag(ServiceType.ollama)
                    }
                    .pickerStyle(.segmented)
                    .controlSize(typo.secondaryControlSize)
                    .disabled(isEditing)

                    labeledField("Service Name *") {
                        TextField("e.g., Local Notes API", text: $name)
                            .textFieldStyle(.roundedBorder)
                            .font(typo.body)
                    }

                    switch serviceType {
                    case .command:
                        commandFields
                    case .podman:
                        podmanFields
                    case .ollama:
                        ollamaFields
                    }

                    Toggle("Auto-start on macOS login", isOn: $autoStart)
                        .font(typo.body)
                        .padding(.top, 4)

                    if let validationError {
                        Text(validationError)
                            .font(typo.secondary)
                            .foregroundStyle(.red)
                            .textSelection(.enabled)
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(RoundedRectangle(cornerRadius: 7).fill(Color.red.opacity(0.1)))
                    }
                }
                .padding(18)
            }

            Divider()

            HStack(spacing: 10) {
                Spacer()
                Button("Cancel") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                .controlSize(typo.primaryControlSize)

                if canSaveAndRestart {
                    Button("Save & Restart") {
                        Task { await save(restartAfterSave: true) }
                    }
                    .controlSize(typo.primaryControlSize)
                    .disabled(isSaving)
                }

                Button(isEditing ? "Save Changes" : "Add & Save") {
                    Task { await save(restartAfterSave: false) }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .controlSize(typo.primaryControlSize)
                .disabled(isSaving)
            }
            .padding(14)
        }
        .desktopTypographyRoot()
        .frame(minWidth: 540, idealWidth: 560, minHeight: 580)
        .onAppear {
            populateFromEditingService()
            if serviceType == .podman {
                Task { await appState.discoverPodmanContainers() }
            }
        }
        .onChange(of: serviceType) { _, newType in
            validationError = nil
            if newType == .ollama && portText.isEmpty {
                portText = "11434"
            }
            if newType == .podman {
                Task { await appState.discoverPodmanContainers() }
            }
        }
        .sheet(isPresented: $showEnvEditor) {
            let trimmedEnvFile = envFilePath.trimmingCharacters(in: .whitespacesAndNewlines)
            EnvironmentVariablesEditorSheet(
                cwd: cwd,
                initialEnv: envVars,
                initialEnvFile: trimmedEnvFile.isEmpty ? nil : trimmedEnvFile
            ) { updatedEnv, updatedEnvFile in
                envVars = updatedEnv
                envFilePath = updatedEnvFile ?? ""
            }
        }
    }

    private var commandFields: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !useStructuredMode {
                labeledField("Start Command *") {
                    TextField("e.g., npm run dev", text: $shellCommand)
                        .textFieldStyle(.roundedBorder)
                        .font(typo.monoBody)
                }
            }

            DisclosureGroup("Structured executable mode (optional)", isExpanded: $useStructuredMode) {
                VStack(alignment: .leading, spacing: 10) {
                    labeledField("Executable *") {
                        TextField("e.g., /usr/bin/env or python3", text: $executable)
                            .textFieldStyle(.roundedBorder)
                            .font(typo.monoBody)
                    }
                    labeledField("Arguments (space-separated)") {
                        TextField("e.g., python3 app.py", text: $argsText)
                            .textFieldStyle(.roundedBorder)
                            .font(typo.monoBody)
                    }
                }
                .padding(.top, 8)
            }
            .font(typo.secondaryMedium)

            HStack(alignment: .bottom, spacing: 10) {
                labeledField("Working Directory *") {
                    HStack(spacing: 8) {
                        TextField("~/tools/my-service", text: $cwd)
                            .textFieldStyle(.roundedBorder)
                            .font(typo.monoBody)
                        Button("Choose…") {
                            pickDirectory()
                        }
                        .controlSize(typo.secondaryControlSize)
                    }
                }

                labeledField("Port (optional)") {
                    TextField("4040", text: $portText)
                        .textFieldStyle(.roundedBorder)
                        .font(typo.monoBody)
                        .frame(width: 100)
                }
            }

            labeledField("Environment Variables") {
                HStack(spacing: 8) {
                    Text(environmentSummaryText)
                        .font(envFilePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? typo.secondary : typo.monoSecondary)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button("Edit…") {
                        showEnvEditor = true
                    }
                    .controlSize(typo.secondaryControlSize)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 7).fill(Color.secondary.opacity(0.08)))
            }
        }
    }

    private var podmanFields: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Podman Machine: \(appState.podmanMachineState.rawValue)")
                    .font(typo.secondaryMedium)
                    .foregroundStyle(appState.isPodmanMachineRunningForDiscovery ? .green : .secondary)
                Spacer()
                Button("Refresh") {
                    Task { await appState.discoverPodmanContainers() }
                }
                .controlSize(typo.secondaryControlSize)
                .disabled(appState.isDiscoveringPodman)
            }

            if !appState.isPodmanMachineRunningForDiscovery {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Podman machine is not currently running. Start it to discover existing containers, or enter a container name manually.")
                        .font(typo.secondary)
                        .foregroundStyle(.secondary)
                    Button("Start Podman Machine") {
                        Task {
                            await appState.startPodmanMachine()
                        }
                    }
                    .controlSize(typo.secondaryControlSize)
                    .disabled(appState.podmanMachineState == .starting)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.10)))
            }

            if appState.isPodmanMachineRunningForDiscovery && !appState.discoveredContainers.isEmpty && !useManualContainerName {
                labeledField("Container *") {
                    Picker("Container", selection: $containerName) {
                        Text("Select a container…").tag("")
                        ForEach(appState.discoveredContainers, id: \.name) { container in
                            Text("\(container.name) (\(container.state))").tag(container.name)
                        }
                    }
                    .labelsHidden()
                    .onChange(of: containerName) { _, picked in
                        if !picked.isEmpty && name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            name = picked
                        }
                    }
                }
                Button("Enter container name manually") {
                    useManualContainerName = true
                }
                .buttonStyle(.borderless)
                .font(typo.secondary)
            } else {
                labeledField("Container Name *") {
                    TextField("e.g., postgres-dev", text: $containerName)
                        .textFieldStyle(.roundedBorder)
                        .font(typo.monoBody)
                }
                if appState.isPodmanMachineRunningForDiscovery && !appState.discoveredContainers.isEmpty {
                    Button("Pick from discovered containers") {
                        useManualContainerName = false
                    }
                    .buttonStyle(.borderless)
                    .font(typo.secondary)
                }
            }

            labeledField("Port (optional)") {
                TextField("5432", text: $portText)
                    .textFieldStyle(.roundedBorder)
                    .font(typo.monoBody)
                    .frame(width: 120)
            }
        }
    }

    private var ollamaFields: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                labeledField("Host *") {
                    TextField("127.0.0.1", text: $ollamaHost)
                        .textFieldStyle(.roundedBorder)
                        .font(typo.monoBody)
                }
                labeledField("Port") {
                    TextField("11434", text: $portText)
                        .textFieldStyle(.roundedBorder)
                        .font(typo.monoBody)
                        .frame(width: 110)
                }
            }

            labeledField("Executable Path *") {
                TextField("ollama", text: $ollamaExecutablePath)
                    .textFieldStyle(.roundedBorder)
                    .font(typo.monoBody)
            }
        }
    }

    private func labeledField<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label)
                .font(typo.secondaryMedium)
            content()
        }
    }

    private var environmentSummaryText: String {
        let trimmedPath = envFilePath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedPath.isEmpty {
            return "Linked: \(trimmedPath)"
        }
        if envVars.isEmpty {
            return "None"
        }
        return envVars.count == 1 ? "1 inline var" : "\(envVars.count) inline vars"
    }

    private func pickDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            cwd = ToolDockPaths.contractTilde(in: url.path)
        }
    }

    private func populateFromEditingService() {
        guard let svc = editingService else {
            if serviceType == .ollama && portText.isEmpty { portText = "11434" }
            return
        }
        name = svc.name
        serviceType = svc.type
        autoStart = svc.autoStart
        portText = svc.port.map(String.init) ?? ""

        switch svc.spec {
        case let .command(spec):
            cwd = spec.cwd
            envVars = spec.env
            envFilePath = spec.trimmedEnvFile ?? ""
            if let shell = spec.shellCommand, !shell.isEmpty {
                useStructuredMode = false
                shellCommand = shell
            } else {
                useStructuredMode = true
                executable = spec.executable ?? ""
                argsText = spec.args.joined(separator: " ")
            }
        case let .podman(spec):
            containerName = spec.containerName
            useManualContainerName = true
        case let .ollama(spec):
            ollamaHost = spec.host
            ollamaExecutablePath = spec.executablePath
            if portText.isEmpty { portText = "11434" }
        }
    }

    private func save(restartAfterSave: Bool = false) async {
        validationError = nil
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            validationError = "Service name is required."
            return
        }

        let port: Int?
        let trimmedPort = portText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedPort.isEmpty {
            port = serviceType == .ollama ? OllamaSpec.defaultPort : nil
        } else if let parsed = Int(trimmedPort), (1...65535).contains(parsed) {
            port = parsed
        } else {
            validationError = "Port must be an integer between 1 and 65535."
            return
        }

        let spec: ServiceSpec
        switch serviceType {
        case .command:
            let trimmedCwd = cwd.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedCwd.isEmpty else {
                validationError = "Working directory is required."
                return
            }
            let trimmedEnvFile = envFilePath.trimmingCharacters(in: .whitespacesAndNewlines)
            let specEnv: [String: String]
            let specEnvFile: String?
            if !trimmedEnvFile.isEmpty {
                specEnv = [:]
                specEnvFile = trimmedEnvFile
            } else {
                specEnv = envVars
                specEnvFile = nil
            }
            if useStructuredMode {
                let trimmedExec = executable.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmedExec.isEmpty else {
                    validationError = "Executable is required in structured mode."
                    return
                }
                let args = argsText.split(separator: " ").map(String.init)
                spec = .command(
                    CommandSpec(
                        shellCommand: nil,
                        executable: trimmedExec,
                        args: args,
                        cwd: trimmedCwd,
                        env: specEnv,
                        envFile: specEnvFile
                    )
                )
            } else {
                let trimmedCmd = shellCommand.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmedCmd.isEmpty else {
                    validationError = "Start command is required."
                    return
                }
                spec = .command(
                    CommandSpec(
                        shellCommand: trimmedCmd,
                        executable: nil,
                        args: [],
                        cwd: trimmedCwd,
                        env: specEnv,
                        envFile: specEnvFile
                    )
                )
            }
        case .podman:
            let trimmedContainer = containerName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedContainer.isEmpty else {
                validationError = "Container name is required."
                return
            }
            spec = .podman(PodmanSpec(containerName: trimmedContainer))
        case .ollama:
            let trimmedHost = ollamaHost.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedExec = ollamaExecutablePath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedHost.isEmpty else {
                validationError = "Ollama host is required."
                return
            }
            guard !trimmedExec.isEmpty else {
                validationError = "Ollama executable path is required."
                return
            }
            spec = .ollama(OllamaSpec(host: trimmedHost, executablePath: trimmedExec))
        }

        isSaving = true
        defer { isSaving = false }

        let ok: Bool
        if let existing = editingService {
            let definition = ServiceDefinition(
                id: existing.id,
                name: trimmedName,
                type: serviceType,
                autoStart: autoStart,
                port: port,
                spec: spec
            )
            ok = await appState.updateService(definition)
        } else {
            let input = ServiceInput(
                id: nil,
                name: trimmedName,
                type: serviceType,
                autoStart: autoStart,
                port: port,
                spec: spec
            )
            ok = await appState.addService(input)
        }

        if ok {
            if restartAfterSave, let existing = editingService {
                await appState.restartService(id: existing.id)
            }
            dismiss()
        } else {
            validationError = appState.errorBanner ?? "Failed to save service."
        }
    }
}
