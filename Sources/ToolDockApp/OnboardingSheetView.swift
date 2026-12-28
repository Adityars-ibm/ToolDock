import AppKit
import SwiftUI
import ToolDockCore

struct OnboardingSheetView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss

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

    // Podman fields
    @State private var containerName = ""
    @State private var useManualContainerName = false

    // Ollama fields
    @State private var ollamaHost = "127.0.0.1"
    @State private var ollamaExecutablePath = "ollama"

    @State private var validationError: String?
    @State private var isSaving = false

    private var isEditing: Bool { editingService != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(isEditing ? "Edit Service" : "Onboard New Service")
                        .font(.headline)
                    Text("Saved to services.json and synced with the Menu Bar and Desktop Widget.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
            }
            .padding(16)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Picker("Service Type", selection: $serviceType) {
                        Text("Command").tag(ServiceType.command)
                        Text("Podman").tag(ServiceType.podman)
                        Text("Ollama").tag(ServiceType.ollama)
                    }
                    .pickerStyle(.segmented)
                    .disabled(isEditing)

                    labeledField("Service Name *") {
                        TextField("e.g., Local Notes API", text: $name)
                            .textFieldStyle(.roundedBorder)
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
                        .padding(.top, 4)

                    if let validationError {
                        Text(validationError)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(RoundedRectangle(cornerRadius: 6).fill(Color.red.opacity(0.1)))
                    }
                }
                .padding(16)
            }

            Divider()

            HStack {
                Spacer()
                Button("Cancel") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button(isEditing ? "Save Changes" : "Add & Save") {
                    Task { await save() }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(isSaving)
            }
            .padding(12)
        }
        .frame(width: 440, height: 500)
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
    }

    private var commandFields: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !useStructuredMode {
                labeledField("Start Command *") {
                    TextField("e.g., npm run dev", text: $shellCommand)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.body, design: .monospaced))
                }
            }

            DisclosureGroup("Structured executable mode (optional)", isExpanded: $useStructuredMode) {
                VStack(alignment: .leading, spacing: 8) {
                    labeledField("Executable *") {
                        TextField("e.g., /usr/bin/env or python3", text: $executable)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(.body, design: .monospaced))
                    }
                    labeledField("Arguments (space-separated)") {
                        TextField("e.g., python3 app.py", text: $argsText)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(.body, design: .monospaced))
                    }
                }
                .padding(.top, 6)
            }
            .font(.caption)

            HStack(alignment: .bottom, spacing: 8) {
                labeledField("Working Directory *") {
                    HStack(spacing: 6) {
                        TextField("~/tools/my-service", text: $cwd)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(.body, design: .monospaced))
                        Button("Choose…") {
                            pickDirectory()
                        }
                    }
                }

                labeledField("Port (optional)") {
                    TextField("4040", text: $portText)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.body, design: .monospaced))
                        .frame(width: 90)
                }
            }

            Text("Note: services.json is plaintext. Load secrets from a local .env file or wrapper script.")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    private var podmanFields: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Podman Machine: \(appState.podmanMachineState.rawValue)")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(appState.isPodmanMachineRunningForDiscovery ? .green : .secondary)
                Spacer()
                Button("Refresh") {
                    Task { await appState.discoverPodmanContainers() }
                }
                .controlSize(.small)
                .disabled(appState.isDiscoveringPodman)
            }

            if !appState.isPodmanMachineRunningForDiscovery {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Podman machine is not currently running. Start it to discover existing containers, or enter a container name manually.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Button("Start Podman Machine") {
                        Task {
                            await appState.startPodmanMachine()
                        }
                    }
                    .controlSize(.small)
                    .disabled(appState.podmanMachineState == .starting)
                }
                .padding(10)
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
                }
                Button("Enter container name manually") {
                    useManualContainerName = true
                }
                .buttonStyle(.borderless)
                .font(.caption2)
            } else {
                labeledField("Container Name *") {
                    TextField("e.g., postgres-dev", text: $containerName)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.body, design: .monospaced))
                }
                if appState.isPodmanMachineRunningForDiscovery && !appState.discoveredContainers.isEmpty {
                    Button("Pick from discovered containers") {
                        useManualContainerName = false
                    }
                    .buttonStyle(.borderless)
                    .font(.caption2)
                }
            }

            labeledField("Port (optional)") {
                TextField("5432", text: $portText)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
                    .frame(width: 110)
            }
        }
    }

    private var ollamaFields: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                labeledField("Host *") {
                    TextField("127.0.0.1", text: $ollamaHost)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.body, design: .monospaced))
                }
                labeledField("Port") {
                    TextField("11434", text: $portText)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.body, design: .monospaced))
                        .frame(width: 100)
                }
            }

            labeledField("Executable Path *") {
                TextField("ollama", text: $ollamaExecutablePath)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
            }
        }
    }

    private func labeledField<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.caption.weight(.medium))
            content()
        }
    }

    private func pickDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            let home = NSHomeDirectory()
            if url.path.hasPrefix(home) {
                cwd = "~" + url.path.dropFirst(home.count)
            } else {
                cwd = url.path
            }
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

    private func save() async {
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
            if useStructuredMode {
                let trimmedExec = executable.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmedExec.isEmpty else {
                    validationError = "Executable is required in structured mode."
                    return
                }
                let args = argsText.split(separator: " ").map(String.init)
                let existingEnv: [String: String]
                if case let .command(oldSpec) = editingService?.spec {
                    existingEnv = oldSpec.env
                } else {
                    existingEnv = [:]
                }
                spec = .command(CommandSpec(shellCommand: nil, executable: trimmedExec, args: args, cwd: trimmedCwd, env: existingEnv))
            } else {
                let trimmedCmd = shellCommand.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmedCmd.isEmpty else {
                    validationError = "Start command is required."
                    return
                }
                let existingEnv: [String: String]
                if case let .command(oldSpec) = editingService?.spec {
                    existingEnv = oldSpec.env
                } else {
                    existingEnv = [:]
                }
                spec = .command(CommandSpec(shellCommand: trimmedCmd, executable: nil, args: [], cwd: trimmedCwd, env: existingEnv))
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
            dismiss()
        } else {
            validationError = appState.errorBanner ?? "Failed to save service."
        }
    }
}
