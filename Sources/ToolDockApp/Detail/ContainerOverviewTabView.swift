import AppKit
import SwiftUI
import ToolDockCore

struct ContainerOverviewTabView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.desktopTypography) private var typo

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
        VStack(alignment: .leading, spacing: 14) {
            freshnessBar

            if vmState != .running {
                vmStoppedCard
            } else {
                if let inspectError, !inspectError.isEmpty {
                    inlineErrorBanner(inspectError)
                }

                if isInspecting && inspect == nil && inspectError == nil {
                    Spacer()
                    VStack(spacing: 10) {
                        ProgressView().controlSize(.regular)
                        Text("Inspecting container…")
                            .font(typo.body)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    Spacer()
                } else if let inspect {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            metadataCard(inspect)
                            portsCard(inspect.ports)
                            mountsCard(inspect.mounts)
                        }
                        .frame(maxWidth: 1080, alignment: .leading)
                        .padding(.bottom, 8)
                    }
                } else if !isInspecting && inspectError == nil {
                    containerMissingCard
                } else {
                    Spacer()
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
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
        HStack(spacing: 12) {
            Text("Container Overview")
                .font(typo.bodySemibold)

            Spacer()

            if let updatedAt {
                Text("Updated \(OllamaModelsTabView.formatClock(updatedAt))")
                    .font(typo.monoSecondary)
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
            .controlSize(typo.secondaryControlSize)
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
                    ProgressView().controlSize(.small)
                } else {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
            }
            .controlSize(typo.secondaryControlSize)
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

        return VStack(spacing: 14) {
            Spacer()
            VStack(spacing: 12) {
                Image(systemName: vmState.isTransitional ? "hourglass" : "shippingbox")
                    .font(typo.emptyIcon)
                    .foregroundStyle(color)

                Text(title)
                    .font(typo.title)

                Text(description)
                    .font(typo.body)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 460)

                Button {
                    Task { await appState.startPodmanMachine() }
                } label: {
                    if vmState.isTransitional {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text(vmState == .starting ? "Starting…" : "Stopping…")
                        }
                    } else {
                        Label("Start Podman Machine", systemImage: "play.fill")
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(typo.primaryControlSize)
                .disabled(vmState.isTransitional || vmState == .unavailable)
            }
            .padding(28)
            .frame(maxWidth: 760)
            .background(RoundedRectangle(cornerRadius: 12).fill(Color.secondary.opacity(0.06)))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.secondary.opacity(0.18)))
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    private var containerMissingCard: some View {
        VStack(spacing: 14) {
            Spacer()
            VStack(spacing: 12) {
                Image(systemName: "questionmark.square.dashed")
                    .font(typo.emptyIcon)
                    .foregroundStyle(.secondary)

                Text("Container Not Found in VM")
                    .font(typo.title)

                Text("The Podman machine is running, but container '\(containerName)' was not found. It may have been removed outside ToolDock.")
                    .font(typo.body)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 460)

                Button("Refresh") {
                    Task { await appState.inspectContainer(serviceId: service.id) }
                }
                .controlSize(typo.primaryControlSize)
            }
            .padding(28)
            .frame(maxWidth: 760)
            .background(RoundedRectangle(cornerRadius: 12).fill(Color.secondary.opacity(0.06)))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.secondary.opacity(0.18)))
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    private func inlineErrorBanner(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .font(typo.body)
            Text(message)
                .font(typo.secondary)
                .lineLimit(3)
                .textSelection(.enabled)
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 7).fill(Color.orange.opacity(0.12)))
    }

    private func metadataCard(_ inspect: ContainerInspectInfo) -> some View {
        let truncatedId = String(inspect.containerId.prefix(12))
        let stateColor = containerStateColor(inspect.state)

        return cardContainer(title: "Metadata") {
            VStack(alignment: .leading, spacing: 10) {
                labeledRow("Image") {
                    Text(inspect.image.isEmpty ? "—" : inspect.image)
                        .font(typo.monoBody)
                        .textSelection(.enabled)
                        .lineLimit(2)
                }

                Divider()

                labeledRow("Container ID") {
                    HStack(spacing: 8) {
                        Text(truncatedId.isEmpty ? "—" : truncatedId)
                            .font(typo.monoBody)
                            .textSelection(.enabled)
                        if !inspect.containerId.isEmpty {
                            Button {
                                copyToPasteboard(inspect.containerId, toast: "Copied full container ID")
                            } label: {
                                Label("Copy Full ID", systemImage: "doc.on.doc")
                                    .font(typo.secondaryMedium)
                            }
                            .buttonStyle(.borderless)
                            .frame(minHeight: 24)
                        }
                    }
                }

                Divider()

                labeledRow("State") {
                    HStack(spacing: 7) {
                        Circle()
                            .fill(stateColor)
                            .frame(width: 8, height: 8)
                        Text(inspect.state.isEmpty ? "unknown" : inspect.state)
                            .font(typo.monoBodyMedium)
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
                    .font(typo.secondary)
                    .foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 8) {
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
                    let formattedHost = hostIp.contains(":") && !hostIp.hasPrefix("[") ? "[\(hostIp)]" : hostIp
                    return "\(formattedHost):\(hostPort)"
                }
                return hostPort
            }
            return "not published"
        }()

        return HStack(spacing: 10) {
            if let url, let hostPort = mapping.hostPort {
                Link(destination: url) {
                    HStack(spacing: 5) {
                        Text("http://localhost:\(hostPort)")
                            .font(typo.monoBody)
                        Image(systemName: "arrow.up.right.square")
                            .font(typo.secondary)
                    }
                }
                .help("Open \(url.absoluteString)")
                Text("→")
                    .font(typo.secondary)
                    .foregroundStyle(.secondary)
                Text(target)
                    .font(typo.monoBody)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            } else {
                Text("\(hostDescription) → \(target)")
                    .font(typo.monoBody)
                    .foregroundStyle(mapping.hostPort?.isEmpty == false ? Color.primary : Color.secondary)
                    .textSelection(.enabled)
            }

            Spacer()

            let copyText = url?.absoluteString ?? "\(hostDescription) -> \(target)"
            Button {
                copyToPasteboard(copyText, toast: "Copied \(copyText)")
            } label: {
                Image(systemName: "doc.on.doc")
                    .font(typo.secondary)
                    .frame(minWidth: 24, minHeight: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .help("Copy port mapping")
            .accessibilityLabel("Copy port mapping")
        }
    }

    private func mountsCard(_ mounts: [ContainerMount]) -> some View {
        cardContainer(title: "Mounts (\(mounts.count))") {
            if mounts.isEmpty {
                Text("No bind mounts or volumes.")
                    .font(typo.secondary)
                    .foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(mounts.enumerated()), id: \.offset) { index, mount in
                        if index > 0 {
                            Divider()
                        }
                        HStack(alignment: .center, spacing: 10) {
                            Text("\(mount.source) → \(mount.destination)")
                                .font(typo.monoBody)
                                .textSelection(.enabled)
                                .lineLimit(3)
                            Spacer()
                            if mount.type.lowercased() == "bind",
                               TerminalLauncher.directoryExists(cwd: mount.source) {
                                Button {
                                    _ = TerminalLauncher.openInFinder(cwd: mount.source)
                                } label: {
                                    Image(systemName: "folder")
                                        .font(typo.secondary)
                                        .frame(minWidth: 24, minHeight: 24)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.borderless)
                                .help("Reveal \(mount.source) in Finder")
                                .accessibilityLabel("Reveal mount source in Finder")
                            }
                            if !mount.type.isEmpty {
                                Text(mount.type)
                                    .font(typo.monoBadge)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(RoundedRectangle(cornerRadius: 4).fill(Color.secondary.opacity(0.14)))
                                    .foregroundStyle(.secondary)
                            }
                            Text(mount.rw ? "RW" : "RO")
                                .font(typo.monoBadge)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(
                                    RoundedRectangle(cornerRadius: 4)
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
                .font(typo.sectionHeader)
                .foregroundStyle(.secondary)
                .textCase(.uppercase)

            VStack(alignment: .leading, spacing: 0) {
                content()
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .textBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.secondary.opacity(0.2)))
        }
    }

    private func labeledRow<Content: View>(_ label: String, @ViewBuilder value: () -> Content) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Text(label)
                .font(typo.secondaryMedium)
                .foregroundStyle(.secondary)
                .frame(width: round(124 * CGFloat(typo.effectiveScale)), alignment: .leading)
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
