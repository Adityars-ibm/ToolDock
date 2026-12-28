import Foundation

// MARK: - Constants

public enum IPCConstants {
    public static let maxFrameBytes = 1_048_576 // 1 MB
    public static let maxUnixSocketPathBytes = 104 // macOS sockaddr_un.sun_path size (incl. NUL)
}

// MARK: - Error Codes & Payloads

public enum IPCErrorCode: String, Codable, Sendable, CaseIterable, Equatable {
    case invalidRequest = "ERR_INVALID_REQUEST"
    case notFound = "ERR_NOT_FOUND"
    case validation = "ERR_VALIDATION"
    case operationInProgress = "ERR_OPERATION_IN_PROGRESS"
    case externalManaged = "ERR_EXTERNAL_MANAGED"
    case frameTooLarge = "ERR_FRAME_TOO_LARGE"
    case adapterUnavailable = "ERR_ADAPTER_UNAVAILABLE"
    case `internal` = "ERR_INTERNAL"
}

public struct IPCErrorPayload: Codable, Sendable, Equatable, Error, LocalizedError {
    public let code: IPCErrorCode
    public let message: String

    public init(code: IPCErrorCode, message: String) {
        self.code = code
        self.message = message
    }

    public var errorDescription: String? {
        "\(code.rawValue): \(message)"
    }
}

public enum IPCEncodingError: Error, Sendable, Equatable, LocalizedError {
    case frameTooLarge(actualBytes: Int, maxBytes: Int)
    case emptyFrame
    case decodingFailed(String)
    case encodingFailed(String)

    public var errorDescription: String? {
        switch self {
        case .frameTooLarge(let actual, let max):
            return "\(IPCErrorCode.frameTooLarge.rawValue): frame size \(actual) bytes exceeds limit of \(max) bytes"
        case .emptyFrame:
            return "\(IPCErrorCode.invalidRequest.rawValue): empty IPC frame"
        case .decodingFailed(let detail):
            return "\(IPCErrorCode.invalidRequest.rawValue): \(detail)"
        case .encodingFailed(let detail):
            return "\(IPCErrorCode.internal.rawValue): \(detail)"
        }
    }
}

// MARK: - Envelope Kinds & RPC / Event Names

public enum IPCMessageType: String, Codable, Sendable, Equatable {
    case request
    case response
    case event
}

public enum IPCRequestName: String, Codable, Sendable, CaseIterable, Hashable {
    case listServices = "list_services"
    case addService = "add_service"
    case updateService = "update_service"
    case removeService = "remove_service"
    case startService = "start_service"
    case stopService = "stop_service"
    case restartService = "restart_service"
    case subscribeLogs = "subscribe_logs"
    case unsubscribeLogs = "unsubscribe_logs"
    case discoverPodmanContainers = "discover_podman_containers"
    case inspectContainer = "inspect_container"
    case startPodmanMachine = "start_podman_machine"
    case stopPodmanMachine = "stop_podman_machine"
    case ollamaLoadedModels = "ollama_loaded_models"
    case ollamaUnloadModel = "ollama_unload_model"
    case ollamaInstalledModels = "ollama_installed_models"
    case ollamaPullModel = "ollama_pull_model"
    case ollamaLoadModel = "ollama_load_model"
    case ollamaDeleteModel = "ollama_delete_model"
    case getSettings = "get_settings"
    case updateSettings = "update_settings"
}

public enum IPCEventName: String, Codable, Sendable, CaseIterable, Hashable {
    case serviceStateChanged = "service_state_changed"
    case logLine = "log_line"
    case podmanMachineStateChanged = "podman_machine_state_changed"
    case ollamaPullProgress = "ollama_pull_progress"
}

// MARK: - Sendable JSON Value

public enum JSONValue: Codable, Sendable, Equatable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let bool = try? container.decode(Bool.self) {
            self = .bool(bool)
        } else if let int = try? container.decode(Int64.self) {
            self = .int(int)
        } else if let double = try? container.decode(Double.self) {
            self = .double(double)
        } else if let string = try? container.decode(String.self) {
            self = .string(string)
        } else if let array = try? container.decode([JSONValue].self) {
            self = .array(array)
        } else if let object = try? container.decode([String: JSONValue].self) {
            self = .object(object)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported JSON value"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let value):
            try container.encode(value)
        case .int(let value):
            try container.encode(value)
        case .double(let value):
            try container.encode(value)
        case .string(let value):
            try container.encode(value)
        case .array(let value):
            try container.encode(value)
        case .object(let value):
            try container.encode(value)
        }
    }

    public static func from<T: Encodable>(_ value: T) throws -> JSONValue {
        let data = try JSONEncoder().encode(value)
        return try JSONDecoder().decode(JSONValue.self, from: data)
    }

    public func decode<T: Decodable>(_ type: T.Type = T.self) throws -> T {
        let data = try JSONEncoder().encode(self)
        return try JSONDecoder().decode(T.self, from: data)
    }
}

// MARK: - Envelope

public struct IPCEnvelope: Codable, Sendable, Equatable {
    public let id: String?
    public let type: IPCMessageType
    public let name: String?
    public let payload: JSONValue?
    public let ok: Bool?
    public let result: JSONValue?
    public let error: IPCErrorPayload?

    public init(
        id: String?,
        type: IPCMessageType,
        name: String? = nil,
        payload: JSONValue? = nil,
        ok: Bool? = nil,
        result: JSONValue? = nil,
        error: IPCErrorPayload? = nil
    ) {
        self.id = id
        self.type = type
        self.name = name
        self.payload = payload
        self.ok = ok
        self.result = result
        self.error = error
    }

    public var requestName: IPCRequestName? {
        guard type == .request, let name else { return nil }
        return IPCRequestName(rawValue: name)
    }

    public var eventName: IPCEventName? {
        guard type == .event, let name else { return nil }
        return IPCEventName(rawValue: name)
    }

    public static func request<P: Encodable>(
        id: String = UUID().uuidString,
        name: IPCRequestName,
        payload: P
    ) throws -> IPCEnvelope {
        IPCEnvelope(
            id: id,
            type: .request,
            name: name.rawValue,
            payload: try JSONValue.from(payload)
        )
    }

    public static func request(
        id: String = UUID().uuidString,
        name: IPCRequestName
    ) -> IPCEnvelope {
        IPCEnvelope(
            id: id,
            type: .request,
            name: name.rawValue,
            payload: .object([:])
        )
    }

    public static func successResponse<R: Encodable>(
        id: String,
        result: R
    ) throws -> IPCEnvelope {
        IPCEnvelope(
            id: id,
            type: .response,
            ok: true,
            result: try JSONValue.from(result),
            error: nil
        )
    }

    public static func errorResponse(
        id: String?,
        code: IPCErrorCode,
        message: String
    ) -> IPCEnvelope {
        IPCEnvelope(
            id: id,
            type: .response,
            ok: false,
            result: nil,
            error: IPCErrorPayload(code: code, message: message)
        )
    }

    public static func event<P: Encodable>(
        name: IPCEventName,
        payload: P
    ) throws -> IPCEnvelope {
        IPCEnvelope(
            id: nil,
            type: .event,
            name: name.rawValue,
            payload: try JSONValue.from(payload)
        )
    }

    public func decodePayload<T: Decodable>(_ type: T.Type = T.self) throws -> T {
        let value = payload ?? .object([:])
        return try value.decode(T.self)
    }

    public func decodeResult<T: Decodable>(_ type: T.Type = T.self) throws -> T {
        guard let result else {
            throw IPCEncodingError.decodingFailed("Response missing result payload")
        }
        return try result.decode(T.self)
    }

    enum CodingKeys: String, CodingKey {
        case id
        case type
        case name
        case payload
        case ok
        case result
        case error
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decodeIfPresent(String.self, forKey: .id)
        self.type = try container.decode(IPCMessageType.self, forKey: .type)
        self.name = try container.decodeIfPresent(String.self, forKey: .name)
        self.payload = try container.decodeIfPresent(JSONValue.self, forKey: .payload)
        self.ok = try container.decodeIfPresent(Bool.self, forKey: .ok)
        self.result = try container.decodeIfPresent(JSONValue.self, forKey: .result)
        self.error = try container.decodeIfPresent(IPCErrorPayload.self, forKey: .error)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch type {
        case .request:
            try container.encode(id, forKey: .id)
            try container.encode(type, forKey: .type)
            try container.encode(name, forKey: .name)
            try container.encode(payload ?? .object([:]), forKey: .payload)
        case .response:
            try container.encode(id, forKey: .id)
            try container.encode(type, forKey: .type)
            try container.encode(ok ?? false, forKey: .ok)
            if let result {
                try container.encode(result, forKey: .result)
            } else {
                try container.encodeNil(forKey: .result)
            }
            if let error {
                try container.encode(error, forKey: .error)
            } else {
                try container.encodeNil(forKey: .error)
            }
        case .event:
            try container.encodeNil(forKey: .id)
            try container.encode(type, forKey: .type)
            try container.encode(name, forKey: .name)
            try container.encode(payload ?? .object([:]), forKey: .payload)
        }
    }
}

// MARK: - NDJSON Framing Codec

public enum IPCFraming {
    /// Encodes an envelope (or any Encodable) as a single newline-terminated JSON line.
    /// Fails with `frameTooLarge` if the serialized JSON line exceeds `maxBytes`.
    public static func encodeLine<T: Encodable>(
        _ value: T,
        maxBytes: Int = IPCConstants.maxFrameBytes
    ) throws -> Data {
        var data: Data
        do {
            let encoder = JSONEncoder()
            data = try encoder.encode(value)
        } catch {
            throw IPCEncodingError.encodingFailed(error.localizedDescription)
        }
        if data.count > maxBytes {
            throw IPCEncodingError.frameTooLarge(actualBytes: data.count, maxBytes: maxBytes)
        }
        data.append(0x0A) // '\n'
        return data
    }

    /// Decodes a single JSON line (with optional trailing `\n` or `\r\n`).
    public static func decodeLine<T: Decodable>(
        _ type: T.Type,
        from rawData: Data,
        maxBytes: Int = IPCConstants.maxFrameBytes
    ) throws -> T {
        var data = rawData
        while let last = data.last, last == 0x0A || last == 0x0D {
            data.removeLast()
        }
        guard !data.isEmpty else {
            throw IPCEncodingError.emptyFrame
        }
        if data.count > maxBytes {
            throw IPCEncodingError.frameTooLarge(actualBytes: data.count, maxBytes: maxBytes)
        }
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw IPCEncodingError.decodingFailed(error.localizedDescription)
        }
    }

    public static func decodeEnvelope(
        from rawData: Data,
        maxBytes: Int = IPCConstants.maxFrameBytes
    ) throws -> IPCEnvelope {
        try decodeLine(IPCEnvelope.self, from: rawData, maxBytes: maxBytes)
    }
}

// MARK: - Typed Request & Response Payloads (21 RPCs)

public struct EmptyPayload: Codable, Sendable, Equatable {
    public init() {}
}

// 1. list_services
public struct ListServicesResponse: Codable, Sendable, Equatable {
    public var services: [ServiceDefinition]
    public var states: [ServiceState]
    public var podmanMachineState: PodmanMachineState

    public init(
        services: [ServiceDefinition],
        states: [ServiceState],
        podmanMachineState: PodmanMachineState
    ) {
        self.services = services
        self.states = states
        self.podmanMachineState = podmanMachineState
    }
}

// 2. add_service
public struct AddServiceRequest: Codable, Sendable, Equatable {
    public var service: ServiceInput

    public init(service: ServiceInput) {
        self.service = service
    }

    public init(service: ServiceDefinition) {
        self.service = ServiceInput(service)
    }
}

public struct AddServiceResponse: Codable, Sendable, Equatable {
    public var service: ServiceDefinition
    public var state: ServiceState

    public init(service: ServiceDefinition, state: ServiceState) {
        self.service = service
        self.state = state
    }
}

// 3. update_service
public struct UpdateServiceRequest: Codable, Sendable, Equatable {
    public var service: ServiceDefinition

    public init(service: ServiceDefinition) {
        self.service = service
    }
}

public struct UpdateServiceResponse: Codable, Sendable, Equatable {
    public var service: ServiceDefinition
    public var state: ServiceState
    public var restartRequired: Bool

    public init(service: ServiceDefinition, state: ServiceState, restartRequired: Bool) {
        self.service = service
        self.state = state
        self.restartRequired = restartRequired
    }
}

// 4. remove_service / 5. start_service / 6. stop_service / 7. restart_service / 8. subscribe_logs / 9. unsubscribe_logs / 12. ollama_loaded_models
public struct ServiceIDRequest: Codable, Sendable, Equatable {
    public var serviceId: String

    public init(serviceId: String) {
        self.serviceId = serviceId
    }
}

public struct RemoveServiceResponse: Codable, Sendable, Equatable {
    public var removed: Bool

    public init(removed: Bool = true) {
        self.removed = removed
    }
}

public struct ServiceStateResponse: Codable, Sendable, Equatable {
    public var state: ServiceState

    public init(state: ServiceState) {
        self.state = state
    }
}

public struct SubscribeLogsResponse: Codable, Sendable, Equatable {
    public var entries: [LogEntry]

    public init(entries: [LogEntry]) {
        self.entries = entries
    }
}

public struct UnsubscribeLogsResponse: Codable, Sendable, Equatable {
    public var unsubscribed: Bool

    public init(unsubscribed: Bool = true) {
        self.unsubscribed = unsubscribed
    }
}

// 10. discover_podman_containers
public struct DiscoverPodmanContainersResponse: Codable, Sendable, Equatable {
    public var machineRunning: Bool
    public var containers: [DiscoveredPodmanContainer]

    public init(machineRunning: Bool, containers: [DiscoveredPodmanContainer]) {
        self.machineRunning = machineRunning
        self.containers = containers
    }
}

// inspect_container
public struct ContainerInspectResponse: Codable, Sendable, Equatable {
    public var machineRunning: Bool
    public var inspect: ContainerInspectInfo?

    public init(machineRunning: Bool, inspect: ContainerInspectInfo?) {
        self.machineRunning = machineRunning
        self.inspect = inspect
    }
}

// 11. start_podman_machine / stop_podman_machine
public struct StartPodmanMachineResponse: Codable, Sendable, Equatable {
    public var state: PodmanMachineState

    public init(state: PodmanMachineState) {
        self.state = state
    }
}

// 12. ollama_loaded_models
public struct OllamaLoadedModelsResponse: Codable, Sendable, Equatable {
    public var models: [LoadedOllamaModel]

    public init(models: [LoadedOllamaModel]) {
        self.models = models
    }
}

// 13. ollama_unload_model
public struct OllamaUnloadModelRequest: Codable, Sendable, Equatable {
    public var serviceId: String
    public var model: String

    public init(serviceId: String, model: String) {
        self.serviceId = serviceId
        self.model = model
    }
}

public struct OllamaUnloadModelResponse: Codable, Sendable, Equatable {
    public var unloaded: Bool

    public init(unloaded: Bool = true) {
        self.unloaded = unloaded
    }
}

// ollama_installed_models / ollama_pull_model / ollama_load_model / ollama_delete_model
public struct OllamaInstalledModelsResponse: Codable, Sendable, Equatable {
    public var models: [InstalledOllamaModel]

    public init(models: [InstalledOllamaModel]) {
        self.models = models
    }
}

public struct OllamaModelActionRequest: Codable, Sendable, Equatable {
    public var serviceId: String
    public var model: String

    public init(serviceId: String, model: String) {
        self.serviceId = serviceId
        self.model = model
    }
}

public struct OllamaPullModelResponse: Codable, Sendable, Equatable {
    public var accepted: Bool
    public var model: String

    public init(accepted: Bool = true, model: String) {
        self.accepted = accepted
        self.model = model
    }
}

public struct OllamaLoadModelResponse: Codable, Sendable, Equatable {
    public var loaded: Bool

    public init(loaded: Bool = true) {
        self.loaded = loaded
    }
}

public struct OllamaDeleteModelResponse: Codable, Sendable, Equatable {
    public var deleted: Bool

    public init(deleted: Bool = true) {
        self.deleted = deleted
    }
}

// 14. get_settings / 15. update_settings
public struct UpdateSettingsRequest: Codable, Sendable, Equatable {
    public var settings: AppSettings

    public init(settings: AppSettings) {
        self.settings = settings
    }
}

public struct SettingsResponse: Codable, Sendable, Equatable {
    public var settings: AppSettings

    public init(settings: AppSettings) {
        self.settings = settings
    }
}

// MARK: - Event Payloads

public struct PodmanMachineStatePayload: Codable, Sendable, Equatable {
    public var state: PodmanMachineState

    public init(state: PodmanMachineState) {
        self.state = state
    }
}

public struct OllamaPullProgressEvent: Codable, Sendable, Equatable {
    public var serviceId: String
    public var model: String
    public var status: String
    public var completedBytes: Int64?
    public var totalBytes: Int64?
    public var done: Bool
    public var error: String?

    public init(
        serviceId: String,
        model: String,
        status: String,
        completedBytes: Int64? = nil,
        totalBytes: Int64? = nil,
        done: Bool = false,
        error: String? = nil
    ) {
        self.serviceId = serviceId
        self.model = model
        self.status = status
        self.completedBytes = completedBytes
        self.totalBytes = totalBytes
        self.done = done
        self.error = error
    }
}
