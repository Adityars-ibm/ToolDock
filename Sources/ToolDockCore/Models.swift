import Foundation

// MARK: - Runtime Defaults

public enum ToolDockDefaults {
    public static let logBufferLines = 500
    public static let maxLogLineBytes = 16_384
    public static let maxLogBufferBytes = 4_194_304
    public static let defaultLogTail = 100
    public static let reconcileIntervalSeconds: TimeInterval = 30
    public static let maxConcurrentCommandStarts = 5
    public static let daemonLogMaxBytes: UInt64 = 5 * 1024 * 1024
    public static let maxConfiguredServices = 25
    public static let maxWidgetTiles = 6
}

// MARK: - ISO8601 Helpers

public enum ISO8601Timestamp {
    public static func now() -> String {
        string(from: Date())
    }

    public static func string(from date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    public static func date(from string: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let parsed = fractional.date(from: string) {
            return parsed
        }
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        return standard.date(from: string)
    }
}

// MARK: - Enums

public enum ServiceType: String, Codable, Sendable, CaseIterable, Hashable {
    case command
    case podman
    case ollama
}

public enum ServiceStatus: String, Codable, Sendable, CaseIterable, Hashable {
    case stopped
    case starting
    case running
    case stopping
    case error

    public var isTransitional: Bool {
        self == .starting || self == .stopping
    }
}

public enum PodmanMachineState: String, Codable, Sendable, CaseIterable, Hashable {
    case stopped
    case starting
    case running
    case stopping
    case error
    case unavailable

    public var isTransitional: Bool {
        self == .starting || self == .stopping
    }
}

public enum LogStream: String, Codable, Sendable, CaseIterable, Hashable {
    case stdout
    case stderr
}

// MARK: - Configuration Models

public struct AppSettings: Codable, Sendable, Equatable {
    public static let defaultPodmanMachineName = "podman-machine-default"
    public static let `default` = AppSettings()

    public var autoStopPodmanMachineWhenIdle: Bool
    public var podmanMachineName: String

    public init(
        autoStopPodmanMachineWhenIdle: Bool = false,
        podmanMachineName: String = AppSettings.defaultPodmanMachineName
    ) {
        self.autoStopPodmanMachineWhenIdle = autoStopPodmanMachineWhenIdle
        self.podmanMachineName = podmanMachineName
    }
}

public struct CommandSpec: Codable, Sendable, Equatable {
    public var shellCommand: String?
    public var executable: String?
    public var args: [String]
    public var cwd: String
    public var env: [String: String]
    public var envFile: String?

    public var isShellMode: Bool {
        shellCommand != nil
    }

    public var isStructuredMode: Bool {
        executable != nil
    }

    public var trimmedEnvFile: String? {
        guard let envFile else { return nil }
        let trimmed = envFile.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    public var hasEnvFile: Bool {
        trimmedEnvFile != nil
    }

    public init(
        shellCommand: String? = nil,
        executable: String? = nil,
        args: [String] = [],
        cwd: String = "",
        env: [String: String] = [:],
        envFile: String? = nil
    ) {
        self.shellCommand = shellCommand
        self.executable = executable
        self.args = args
        self.cwd = cwd
        self.env = env
        self.envFile = envFile
    }

    enum CodingKeys: String, CodingKey {
        case shellCommand
        case executable
        case args
        case cwd
        case env
        case envFile
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.shellCommand = try container.decodeIfPresent(String.self, forKey: .shellCommand)
        self.executable = try container.decodeIfPresent(String.self, forKey: .executable)
        self.args = try container.decodeIfPresent([String].self, forKey: .args) ?? []
        self.cwd = try container.decodeIfPresent(String.self, forKey: .cwd) ?? ""
        self.env = try container.decodeIfPresent([String: String].self, forKey: .env) ?? [:]
        self.envFile = try container.decodeIfPresent(String.self, forKey: .envFile)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(shellCommand, forKey: .shellCommand)
        try container.encode(executable, forKey: .executable)
        try container.encode(args, forKey: .args)
        try container.encode(cwd, forKey: .cwd)
        try container.encode(env, forKey: .env)
        try container.encodeIfPresent(envFile, forKey: .envFile)
    }
}

public struct PodmanSpec: Codable, Sendable, Equatable {
    public var containerName: String

    public init(containerName: String) {
        self.containerName = containerName
    }
}

public struct OllamaSpec: Codable, Sendable, Equatable {
    public static let defaultHost = "127.0.0.1"
    public static let defaultPort = 11434
    public static let defaultExecutablePath = "ollama"

    public var host: String
    public var executablePath: String

    public init(
        host: String = OllamaSpec.defaultHost,
        executablePath: String = OllamaSpec.defaultExecutablePath
    ) {
        self.host = host
        self.executablePath = executablePath
    }
}

public enum ServiceSpec: Sendable, Equatable {
    case command(CommandSpec)
    case podman(PodmanSpec)
    case ollama(OllamaSpec)

    public var type: ServiceType {
        switch self {
        case .command: return .command
        case .podman: return .podman
        case .ollama: return .ollama
        }
    }

    public var commandSpec: CommandSpec? {
        if case .command(let spec) = self { return spec }
        return nil
    }

    public var podmanSpec: PodmanSpec? {
        if case .podman(let spec) = self { return spec }
        return nil
    }

    public var ollamaSpec: OllamaSpec? {
        if case .ollama(let spec) = self { return spec }
        return nil
    }
}

public struct ServiceDefinition: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var type: ServiceType
    public var autoStart: Bool
    public var port: Int?
    public var spec: ServiceSpec

    public var hasMatchingSpecType: Bool {
        type == spec.type
    }

    public init(
        id: String,
        name: String,
        type: ServiceType,
        autoStart: Bool = false,
        port: Int? = nil,
        spec: ServiceSpec
    ) {
        self.id = id
        self.name = name
        self.type = type
        self.autoStart = autoStart
        self.port = port
        self.spec = spec
    }

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case type
        case autoStart
        case port
        case spec
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.name = try container.decode(String.self, forKey: .name)
        let type = try container.decode(ServiceType.self, forKey: .type)
        self.type = type
        self.autoStart = try container.decodeIfPresent(Bool.self, forKey: .autoStart) ?? false
        self.port = try container.decodeIfPresent(Int.self, forKey: .port)
        switch type {
        case .command:
            self.spec = .command(try container.decode(CommandSpec.self, forKey: .spec))
        case .podman:
            self.spec = .podman(try container.decode(PodmanSpec.self, forKey: .spec))
        case .ollama:
            self.spec = .ollama(try container.decode(OllamaSpec.self, forKey: .spec))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(type, forKey: .type)
        try container.encode(autoStart, forKey: .autoStart)
        try container.encode(port, forKey: .port)
        switch spec {
        case .command(let spec):
            try container.encode(spec, forKey: .spec)
        case .podman(let spec):
            try container.encode(spec, forKey: .spec)
        case .ollama(let spec):
            try container.encode(spec, forKey: .spec)
        }
    }
}

/// Service definition payload for `add_service` where `id` is optional.
public struct ServiceInput: Codable, Sendable, Equatable {
    public var id: String?
    public var name: String
    public var type: ServiceType
    public var autoStart: Bool
    public var port: Int?
    public var spec: ServiceSpec

    public init(
        id: String? = nil,
        name: String,
        type: ServiceType,
        autoStart: Bool = false,
        port: Int? = nil,
        spec: ServiceSpec
    ) {
        self.id = id
        self.name = name
        self.type = type
        self.autoStart = autoStart
        self.port = port
        self.spec = spec
    }

    public init(_ definition: ServiceDefinition) {
        self.id = definition.id
        self.name = definition.name
        self.type = definition.type
        self.autoStart = definition.autoStart
        self.port = definition.port
        self.spec = definition.spec
    }

    public func materialized(id: String) -> ServiceDefinition {
        ServiceDefinition(
            id: id,
            name: name,
            type: type,
            autoStart: autoStart,
            port: port,
            spec: spec
        )
    }

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case type
        case autoStart
        case port
        case spec
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decodeIfPresent(String.self, forKey: .id)
        self.name = try container.decode(String.self, forKey: .name)
        let type = try container.decode(ServiceType.self, forKey: .type)
        self.type = type
        self.autoStart = try container.decodeIfPresent(Bool.self, forKey: .autoStart) ?? false
        self.port = try container.decodeIfPresent(Int.self, forKey: .port)
        switch type {
        case .command:
            self.spec = .command(try container.decode(CommandSpec.self, forKey: .spec))
        case .podman:
            self.spec = .podman(try container.decode(PodmanSpec.self, forKey: .spec))
        case .ollama:
            self.spec = .ollama(try container.decode(OllamaSpec.self, forKey: .spec))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(type, forKey: .type)
        try container.encode(autoStart, forKey: .autoStart)
        try container.encode(port, forKey: .port)
        switch spec {
        case .command(let spec):
            try container.encode(spec, forKey: .spec)
        case .podman(let spec):
            try container.encode(spec, forKey: .spec)
        case .ollama(let spec):
            try container.encode(spec, forKey: .spec)
        }
    }
}

public struct ConfigFile: Codable, Sendable, Equatable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var settings: AppSettings
    public var services: [ServiceDefinition]

    public init(
        schemaVersion: Int = ConfigFile.currentSchemaVersion,
        settings: AppSettings = .default,
        services: [ServiceDefinition] = []
    ) {
        self.schemaVersion = schemaVersion
        self.settings = settings
        self.services = services
    }
}

// MARK: - Runtime Crash-Recovery Models

public struct RuntimeStateRecord: Codable, Sendable, Equatable {
    public var serviceId: String
    public var pgid: Int32
    public var startTimeTvSec: UInt64

    public init(serviceId: String, pgid: Int32, startTimeTvSec: UInt64) {
        self.serviceId = serviceId
        self.pgid = pgid
        self.startTimeTvSec = startTimeTvSec
    }
}

public struct RuntimeStateFile: Codable, Sendable, Equatable {
    public var bootTimeTvSec: UInt64
    public var records: [RuntimeStateRecord]

    public init(bootTimeTvSec: UInt64 = 0, records: [RuntimeStateRecord] = []) {
        self.bootTimeTvSec = bootTimeTvSec
        self.records = records
    }
}

// MARK: - Runtime State & Telemetry Models

public struct ServiceState: Codable, Sendable, Equatable {
    public var serviceId: String
    public var status: ServiceStatus
    public var statusDetail: String?
    public var pid: Int32?
    public var startedAt: String?
    public var exitCode: Int32?
    public var external: Bool
    public var restartRequired: Bool
    public var errorMessage: String?

    public init(
        serviceId: String,
        status: ServiceStatus = .stopped,
        statusDetail: String? = nil,
        pid: Int32? = nil,
        startedAt: String? = nil,
        exitCode: Int32? = nil,
        external: Bool = false,
        restartRequired: Bool = false,
        errorMessage: String? = nil
    ) {
        self.serviceId = serviceId
        self.status = status
        self.statusDetail = statusDetail
        self.pid = pid
        self.startedAt = startedAt
        self.exitCode = exitCode
        self.external = external
        self.restartRequired = restartRequired
        self.errorMessage = errorMessage
    }

    public static func stopped(serviceId: String, exitCode: Int32? = nil) -> ServiceState {
        ServiceState(serviceId: serviceId, status: .stopped, exitCode: exitCode)
    }

    enum CodingKeys: String, CodingKey {
        case serviceId
        case status
        case statusDetail
        case pid
        case startedAt
        case exitCode
        case external
        case restartRequired
        case errorMessage
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.serviceId = try container.decode(String.self, forKey: .serviceId)
        self.status = try container.decode(ServiceStatus.self, forKey: .status)
        self.statusDetail = try container.decodeIfPresent(String.self, forKey: .statusDetail)
        self.pid = try container.decodeIfPresent(Int32.self, forKey: .pid)
        self.startedAt = try container.decodeIfPresent(String.self, forKey: .startedAt)
        self.exitCode = try container.decodeIfPresent(Int32.self, forKey: .exitCode)
        self.external = try container.decodeIfPresent(Bool.self, forKey: .external) ?? false
        self.restartRequired = try container.decodeIfPresent(Bool.self, forKey: .restartRequired) ?? false
        self.errorMessage = try container.decodeIfPresent(String.self, forKey: .errorMessage)
    }
}

public struct LogEntry: Codable, Sendable, Equatable {
    public var serviceId: String
    public var timestamp: String
    public var stream: LogStream
    public var text: String

    public init(
        serviceId: String,
        timestamp: String = ISO8601Timestamp.now(),
        stream: LogStream,
        text: String
    ) {
        self.serviceId = serviceId
        self.timestamp = timestamp
        self.stream = stream
        self.text = text
    }
}

public struct LoadedOllamaModel: Codable, Sendable, Equatable, Identifiable {
    public var name: String
    public var sizeBytes: Int64
    public var sizeVramBytes: Int64
    public var expiresAt: String?

    public var id: String { name }

    public init(
        name: String,
        sizeBytes: Int64,
        sizeVramBytes: Int64,
        expiresAt: String? = nil
    ) {
        self.name = name
        self.sizeBytes = sizeBytes
        self.sizeVramBytes = sizeVramBytes
        self.expiresAt = expiresAt
    }
}

public struct InstalledOllamaModel: Codable, Equatable, Sendable, Identifiable {
    public var name: String
    public var sizeBytes: Int64
    public var modifiedAt: String?
    public var digest: String?
    public var parameterSize: String?
    public var quantizationLevel: String?

    public var id: String { name }

    public init(
        name: String,
        sizeBytes: Int64,
        modifiedAt: String? = nil,
        digest: String? = nil,
        parameterSize: String? = nil,
        quantizationLevel: String? = nil
    ) {
        self.name = name
        self.sizeBytes = sizeBytes
        self.modifiedAt = modifiedAt
        self.digest = digest
        self.parameterSize = parameterSize
        self.quantizationLevel = quantizationLevel
    }
}

public struct DiscoveredPodmanContainer: Codable, Sendable, Equatable, Identifiable {
    public var name: String
    public var image: String
    public var state: String

    public var id: String { name }

    public init(name: String, image: String, state: String) {
        self.name = name
        self.image = image
        self.state = state
    }
}

public struct ContainerPortMapping: Codable, Sendable, Equatable {
    public var containerPort: String
    public var proto: String
    public var hostIp: String?
    public var hostPort: String?

    public init(
        containerPort: String,
        proto: String,
        hostIp: String? = nil,
        hostPort: String? = nil
    ) {
        self.containerPort = containerPort
        self.proto = proto
        self.hostIp = hostIp
        self.hostPort = hostPort
    }
}

public struct ContainerMount: Codable, Sendable, Equatable {
    public var type: String
    public var source: String
    public var destination: String
    public var rw: Bool

    public init(
        type: String,
        source: String,
        destination: String,
        rw: Bool
    ) {
        self.type = type
        self.source = source
        self.destination = destination
        self.rw = rw
    }
}

public struct ContainerInspectInfo: Codable, Sendable, Equatable {
    public var containerId: String
    public var image: String
    public var state: String
    public var ports: [ContainerPortMapping]
    public var mounts: [ContainerMount]

    public init(
        containerId: String,
        image: String,
        state: String,
        ports: [ContainerPortMapping] = [],
        mounts: [ContainerMount] = []
    ) {
        self.containerId = containerId
        self.image = image
        self.state = state
        self.ports = ports
        self.mounts = mounts
    }
}

// MARK: - Widget Snapshot Models

public struct WidgetServiceEntry: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var type: ServiceType
    public var status: ServiceStatus
    public var autoStart: Bool
    public var external: Bool
    public var port: Int?

    public init(
        id: String,
        name: String,
        type: ServiceType,
        status: ServiceStatus,
        autoStart: Bool,
        external: Bool = false,
        port: Int? = nil
    ) {
        self.id = id
        self.name = name
        self.type = type
        self.status = status
        self.autoStart = autoStart
        self.external = external
        self.port = port
    }
}

public struct WidgetSnapshot: Codable, Sendable, Equatable {
    public var updatedAt: String
    public var podmanMachineState: PodmanMachineState
    public var services: [WidgetServiceEntry]

    public init(
        updatedAt: String = ISO8601Timestamp.now(),
        podmanMachineState: PodmanMachineState = .stopped,
        services: [WidgetServiceEntry] = []
    ) {
        self.updatedAt = updatedAt
        self.podmanMachineState = podmanMachineState
        self.services = services
    }

    public var hasTransitionalService: Bool {
        podmanMachineState.isTransitional || services.contains { $0.status.isTransitional }
    }

    /// Orders services for the Desktop Widget:
    /// active/in-flight first, then error, then autoStart stopped, then manual stopped,
    /// tie-broken alphabetically by name then id.
    public func sortedServicesForWidget() -> [WidgetServiceEntry] {
        func priorityTier(for entry: WidgetServiceEntry) -> Int {
            switch entry.status {
            case .running, .starting, .stopping:
                return 0
            case .error:
                return 1
            case .stopped:
                return entry.autoStart ? 2 : 3
            }
        }

        return services.sorted { lhs, rhs in
            let lhsTier = priorityTier(for: lhs)
            let rhsTier = priorityTier(for: rhs)
            if lhsTier != rhsTier {
                return lhsTier < rhsTier
            }
            let cmp = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
            if cmp != .orderedSame {
                return cmp == .orderedAscending
            }
            return lhs.id < rhs.id
        }
    }
}
