import AppKit
import SwiftUI
import ToolDockCore

struct ContainerOverviewTabView: View {
    @EnvironmentObject private var appState: AppState

    let service: ServiceDefinition
    let state: ServiceState

    private var containerName: String {
        service.spec.podmanSpec?.containerName ?? ""
    }

    private var vmState: PodmanMachineState {
        appState.podmanMachineState
    }

    private var isInspecting: Bool {
        appState.inspectingContainers.contains(service.id)
    }

    private var inspect: ContainerInspectInfo? {
        appState.containerInspectByService[service.id]
    }

    private var inspectError: String? {
        appState.containerInspectError[service.id]
    }

    private var updatedAt: Date? {
        appState.containerInspectUpdatedAt[service.id]
    }

    private var isContainerRunning: Bool {
        state.status == .running
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            freshnessBar

            if vmState != .running {
                vmStoppedCard
            } else {
                if let inspectError, !inspectError.isEmpty {
                    inlineErrorBanner(inspectError)
                }

                if isInspecting && inspect == nil && inspectError == nil {
                    Spacer()
                    VStack(spacing: 8) {
                        ProgressView().controlSize(.regular)
                        Text("Inspecting container…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    Spacer()
                } else if let inspect {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            metadataCard(inspect)
                            portsCard(inspect.ports)
                            mountsCard(inspect.mounts)
                        }
                        .padding(.bottom, 4)
                    }
                } else if !isInspecting && inspectError == nil {
                    containerMissingCard
                } else {
                    Spacer()
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear {
            fetchIfUncached()
        }
        .onChange(of: service.id) { _, _ in
            fetchIfUncached()
        }
        .onChange(of: vmState) { _, newState in
            if newState == .running {
                Task { await appState.inspectContainer(serviceId: service.id) }
            }
        }
        .onChange(of: state.status) { oldStatus, newStatus in
            guard oldStatus != newStatus, !newStatus.isTransitional, vmState == .running else { return }
            Task { await appState.inspectContainer(serviceId: service.id) }
        }
    }

    private var freshnessBar: some View {
        HStack(spacing: 10) {
            Text("Container Overview")
                .font(.caption.weight(.semibold))

            Spacer()

            if let updatedAt {
                Text("Updated \(OllamaModelsTabView.formatClock(updatedAt))")
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }

            Button {
                if !TerminalLauncher.openContainerShell(
                    containerName: containerName,
                    machineName: appState.settings.podmanMachineName
                ) {
                    appState.errorBanner = "Unable to open container shell in Terminal.app"
                }
            } label: {
                Label("Open Shell in Terminal", systemImage: "terminal")
            }
            .controlSize(.small)
            .disabled(!isContainerRunning || vmState != .running || containerName.isEmpty)
            .help(
                isContainerRunning && vmState == .running
                    ? "Open an interactive shell inside \(containerName)"
                    : "Start the container to open a shell"
            )

            Button {
                Task { await appState.inspectContainer(serviceId: service.id) }
            } label: {
                if isInspecting {
                    ProgressView().controlSize(.mini)
                } else {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
            }
            .controlSize(.small)
            .keyboardShortcut("r", modifiers: .command)
            .disabled(isInspecting || vmState != .running)
            .help("Refresh container metadata (⌘R)")
        }
    }

    private var vmStoppedCard: some View {
        let color = ServiceStatusStyle.podmanMachineColor(vmState)
        let title: String
        let description: String
        switch vmState {
        case .starting:
            title = "Podman Machine Starting…"
            description = "Container metadata will load automatically once the VM is running."
        case .stopping:
            title = "Podman Machine Stopping…"
            description = "The shared Podman VM is shutting down."
        case .unavailable:
            title = "Podman Unavailable"
            description = "Ensure Podman is installed and accessible to ToolDock."
        case .error:
            title = "Podman Machine Error"
            description = "The Podman machine reported an error. Try starting it again."
        case .stopped:
            title = "Podman Machine Is Stopped"
            description = "ToolDock does not automatically boot the VM during inspection. Start the machine to inspect this container."
        case .running:
            title = ""
            description = ""
        }

        return VStack(spacing: 12) {
            Spacer()
            VStack(spacing: 10) {
                Image(systemName: vmState.isTransitional ? "hourglass" : "shippingbox")
                    .font(.system(size: 30))
                    .foregroundStyle(color)

                Text(title)
                    .font(.subheadline.weight(.semibold))

                Text(description)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 360)

                Button {
                    Task { await appState.startPodmanMachine() }
                } label: {
                    if vmState.isTransitional {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text(vmState == .starting ? "Starting…" : "Stopping…")
                        }
                    } else {
                        Label("Start Podman Machine", systemImage: "play.fill")
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(vmState.isTransitional || vmState == .unavailable)
            }
            .padding(24)
            .frame(maxWidth: .infinity)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.secondary.opacity(0.06)))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.secondary.opacity(0.18)))
            Spacer()
        }
    }

    private var containerMissingCard: some View {
        VStack(spacing: 12) {
            Spacer()
            VStack(spacing: 10) {
                Image(systemName: "questionmark.square.dashed")
                    .font(.system(size: 30))
                    .foregroundStyle(.secondary)

                Text("Container Not Found in VM")
                    .font(.subheadline.weight(.semibold))

                Text("The Podman machine is running, but container '\(containerName)' was not found. It may have been removed outside ToolDock.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 380)

                Button("Refresh") {
                    Task { await appState.inspectContainer(serviceId: service.id) }
                }
                .controlSize(.small)
            }
            .padding(24)
            .frame(maxWidth: .infinity)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.secondary.opacity(0.06)))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.secondary.opacity(0.18)))
            Spacer()
        }
    }

    private func inlineErrorBanner(_ message: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .font(.caption2)
            Text(message)
                .font(.caption2)
                .lineLimit(2)
            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.orange.opacity(0.12)))
    }

    private func metadataCard(_ inspect: ContainerInspectInfo) -> some View {
        let truncatedId = String(inspect.containerId.prefix(12))
        let stateColor = containerStateColor(inspect.state)

        return cardContainer(title: "Metadata") {
            VStack(alignment: .leading, spacing: 8) {
                labeledRow("Image") {
                    Text(inspect.image.isEmpty ? "—" : inspect.image)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .lineLimit(2)
                }

                Divider()

                labeledRow("Container ID") {
                    HStack(spacing: 6) {
                        Text(truncatedId.isEmpty ? "—" : truncatedId)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                        if !inspect.containerId.isEmpty {
                            Button {
                                copyToPasteboard(inspect.containerId, toast: "Copied full container ID")
                            } label: {
                                Label("Copy Full ID", systemImage: "doc.on.doc")
                                    .font(.caption2)
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }

                Divider()

                labeledRow("State") {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(stateColor)
                            .frame(width: 7, height: 7)
                        Text(inspect.state.isEmpty ? "unknown" : inspect.state)
                            .font(.system(.caption, design: .monospaced).weight(.medium))
                            .foregroundStyle(stateColor)
                    }
                }
            }
        }
    }

    private func portsCard(_ ports: [ContainerPortMapping]) -> some View {
        cardContainer(title: "Port Mappings (\(ports.count))") {
            if ports.isEmpty {
                Text("No exposed or published ports.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(ports.enumerated()), id: \.offset) { index, mapping in
                        if index > 0 {
                            Divider()
                        }
                        portRow(mapping)
                    }
                }
            }
        }
    }

    private func portRow(_ mapping: ContainerPortMapping) -> some View {
        let target = "\(mapping.containerPort)/\(mapping.proto)"
        let url = Self.clickableLocalhostURL(for: mapping)
        let hostDescription: String = {
            if let hostPort = mapping.hostPort, !hostPort.isEmpty {
                if let hostIp = mapping.hostIp, !hostIp.isEmpty {
                    return "\(hostIp):\(hostPort)"
                }
                return hostPort
            }
            return "not published"
        }()

        return HStack(spacing: 8) {
            if let url, let hostPort = mapping.hostPort {
                Link(destination: url) {
                    HStack(spacing: 4) {
                        Text("http://localhost:\(hostPort)")
                            .font(.system(.caption, design: .monospaced))
                        Image(systemName: "arrow.up.right.square")
                            .font(.caption2)
                    }
                }
                .help("Open \(url.absoluteString)")
                Text("→")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text(target)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            } else {
                Text("\(hostDescription) → \(target)")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(mapping.hostPort?.isEmpty == false ? Color.primary : Color.secondary)
                    .textSelection(.enabled)
            }

            Spacer()

            let copyText = url?.absoluteString ?? "\(hostDescription) -> \(target)"
            Button {
                copyToPasteboard(copyText, toast: "Copied \(copyText)")
            } label: {
                Image(systemName: "doc.on.doc")
                    .font(.caption2)
            }
            .buttonStyle(.borderless)
            .help("Copy port mapping")
        }
    }

    private func mountsCard(_ mounts: [ContainerMount]) -> some View {
        cardContainer(title: "Mounts (\(mounts.count))") {
            if mounts.isEmpty {
                Text("No bind mounts or volumes.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(mounts.enumerated()), id: \.offset) { index, mount in
                        if index > 0 {
                            Divider()
                        }
                        HStack(alignment: .top, spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(mount.source) → \(mount.destination)")
                                    .font(.system(.caption, design: .monospaced))
                                    .textSelection(.enabled)
                                    .lineLimit(3)
                            }
                            Spacer()
                            if !mount.type.isEmpty {
                                Text(mount.type)
                                    .font(.system(size: 9, weight: .medium, design: .monospaced))
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(RoundedRectangle(cornerRadius: 3).fill(Color.secondary.opacity(0.14)))
                                    .foregroundStyle(.secondary)
                            }
                            Text(mount.rw ? "RW" : "RO")
                                .font(.system(size: 9, weight: .semibold, design: .monospaced))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(
                                    RoundedRectangle(cornerRadius: 3)
                                        .fill(mount.rw ? Color.blue.opacity(0.14) : Color.orange.opacity(0.14))
                                )
                                .foregroundStyle(mount.rw ? .blue : .orange)
                        }
                    }
                }
            }
        }
    }

    private func cardContainer<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)

            VStack(alignment: .leading, spacing: 0) {
                content()
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .textBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.secondary.opacity(0.2)))
        }
    }

    private func labeledRow<Content: View>(_ label: String, @ViewBuilder value: () -> Content) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label)
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
                .frame(width: 96, alignment: .leading)
            value()
            Spacer(minLength: 0)
        }
    }

    private func containerStateColor(_ rawState: String) -> Color {
        switch rawState.lowercased() {
        case "running":
            return .green
        case "paused", "restarting", "created", "removing":
            return .orange
        case "dead":
            return .red
        default:
            return .secondary
        }
    }

    private func fetchIfUncached() {
        guard vmState == .running, updatedAt == nil, !isInspecting else { return }
        Task { await appState.inspectContainer(serviceId: service.id) }
    }

    private func copyToPasteboard(_ text: String, toast: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        appState.showToast(toast)
    }

    /// Returns a clickable `http://localhost:<hostPort>` URL only for single-port `tcp` host bindings.
    static func clickableLocalhostURL(for mapping: ContainerPortMapping) -> URL? {
        guard mapping.proto.lowercased() == "tcp",
              let hostPort = mapping.hostPort?.trimmingCharacters(in: .whitespacesAndNewlines),
              !hostPort.isEmpty,
              hostPort.allSatisfy(\.isASCII),
              hostPort.allSatisfy(\.isNumber),
              let portNumber = Int(hostPort),
              (1...65535).contains(portNumber) else {
            return nil
        }
        return URL(string: "http://localhost:\(portNumber)")
    }
}
