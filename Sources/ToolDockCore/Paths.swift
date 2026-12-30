import Darwin
import Foundation
import Security

public enum ToolDockPathError: Error, Sendable, Equatable, LocalizedError {
    case appGroupIDMissing
    case appGroupContainerUnavailable(appGroupID: String)
    case socketPathTooLong(path: String, byteCount: Int, maxBytes: Int)

    public var errorDescription: String? {
        switch self {
        case .appGroupIDMissing:
            return "Unable to determine APP_GROUP_ID from Info.plist or code-signing entitlements"
        case .appGroupContainerUnavailable(let groupID):
            return "App Group container unavailable for '\(groupID)'"
        case .socketPathTooLong(let path, let byteCount, let maxBytes):
            return "ENAMETOOLONG: socket path '\(path)' is \(byteCount) bytes (must be < \(maxBytes) bytes)"
        }
    }
}

/// Centralized file and socket paths for ToolDockCore, tooldockd, ToolDock.app, and ToolDockWidget.
public struct ToolDockPaths: Sendable, Equatable {
    public static let appGroupInfoPlistKey = "APP_GROUP_ID"
    public static let applicationGroupsEntitlementKey = "com.apple.security.application-groups"

    public let appGroupID: String?
    public let appSupportDirectory: URL
    public let logsDirectory: URL
    public let ollamaServerLogFile: URL
    public let appGroupContainer: URL

    public var configFile: URL {
        appSupportDirectory.appendingPathComponent("services.json", isDirectory: false)
    }

    public var runtimeStateFile: URL {
        appSupportDirectory.appendingPathComponent("runtime_state.json", isDirectory: false)
    }

    public var daemonLogFile: URL {
        logsDirectory.appendingPathComponent("tooldockd.log", isDirectory: false)
    }

    public var daemonLogRotatedFile: URL {
        logsDirectory.appendingPathComponent("tooldockd.log.1", isDirectory: false)
    }

    public var widgetSnapshotFile: URL {
        appGroupContainer.appendingPathComponent("status.json", isDirectory: false)
    }

    public var socketFile: URL {
        appGroupContainer.appendingPathComponent("td.sock", isDirectory: false)
    }

    public var socketPath: String {
        socketFile.path
    }

    /// Initializes paths backed by a custom base directory (for unentitled `swift test` runs).
    public init(baseDirectory: URL, appGroupContainer: URL? = nil, appGroupID: String? = nil) {
        self.appGroupID = appGroupID
        self.appSupportDirectory = baseDirectory
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Application Support", isDirectory: true)
            .appendingPathComponent("ToolDock", isDirectory: true)
        self.logsDirectory = baseDirectory
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Logs", isDirectory: true)
            .appendingPathComponent("ToolDock", isDirectory: true)
        self.ollamaServerLogFile = baseDirectory
            .appendingPathComponent(".ollama", isDirectory: true)
            .appendingPathComponent("logs", isDirectory: true)
            .appendingPathComponent("server.log", isDirectory: false)
        self.appGroupContainer = appGroupContainer
            ?? baseDirectory.appendingPathComponent("GroupContainer", isDirectory: true)
    }

    /// Initializes paths with explicit container and home directories.
    public init(
        appGroupID: String?,
        homeDirectory: URL,
        appGroupContainer: URL
    ) {
        self.appGroupID = appGroupID
        self.appSupportDirectory = homeDirectory
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Application Support", isDirectory: true)
            .appendingPathComponent("ToolDock", isDirectory: true)
        self.logsDirectory = homeDirectory
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Logs", isDirectory: true)
            .appendingPathComponent("ToolDock", isDirectory: true)
        self.ollamaServerLogFile = homeDirectory
            .appendingPathComponent(".ollama", isDirectory: true)
            .appendingPathComponent("logs", isDirectory: true)
            .appendingPathComponent("server.log", isDirectory: false)
        self.appGroupContainer = appGroupContainer
    }

    /// Resolves live paths using `APP_GROUP_ID` from `Info.plist`, falling back to code-signing entitlements.
    public static func live(bundle: Bundle = .main) throws -> ToolDockPaths {
        guard let groupID = resolveAppGroupID(bundle: bundle) else {
            throw ToolDockPathError.appGroupIDMissing
        }
        guard let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: groupID
        ) else {
            throw ToolDockPathError.appGroupContainerUnavailable(appGroupID: groupID)
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        return ToolDockPaths(
            appGroupID: groupID,
            homeDirectory: home,
            appGroupContainer: container
        )
    }

    /// Reads `APP_GROUP_ID` from `bundle`'s `Info.plist`, falling back to `com.apple.security.application-groups[0]`
    /// from the running binary's code-signing entitlements via `SecCodeCopySelf` + `SecCodeCopySigningInformation`.
    public static func resolveAppGroupID(bundle: Bundle = .main) -> String? {
        if let plistValue = bundle.object(forInfoDictionaryKey: appGroupInfoPlistKey) as? String {
            let trimmed = plistValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && !trimmed.contains("$(") {
                return trimmed
            }
        }
        return entitlementsAppGroupID()
    }

    /// Reads `com.apple.security.application-groups[0]` from the current executable's signing entitlements.
    public static func entitlementsAppGroupID() -> String? {
        var code: SecCode?
        guard SecCodeCopySelf(SecCSFlags(), &code) == errSecSuccess, let selfCode = code else {
            return nil
        }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(selfCode, SecCSFlags(), &staticCode) == errSecSuccess,
              let resolvedStaticCode = staticCode else {
            return nil
        }
        var infoRef: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSSigningInformation)
        guard SecCodeCopySigningInformation(resolvedStaticCode, flags, &infoRef) == errSecSuccess,
              let info = infoRef as? [String: Any],
              let entitlements = info[kSecCodeInfoEntitlementsDict as String] as? [String: Any],
              let groups = entitlements[applicationGroupsEntitlementKey] as? [String],
              let first = groups.first else {
            return nil
        }
        let trimmed = first.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty && !trimmed.contains("$(") else {
            return nil
        }
        return trimmed
    }

    /// Validates that a Unix domain socket path fits within macOS's 104-byte `sockaddr_un.sun_path` buffer.
    public static func validateSocketPath(_ path: String) throws {
        let byteCount = path.utf8.count
        if byteCount >= IPCConstants.maxUnixSocketPathBytes {
            throw ToolDockPathError.socketPathTooLong(
                path: path,
                byteCount: byteCount,
                maxBytes: IPCConstants.maxUnixSocketPathBytes
            )
        }
    }

    public func validatedSocketPath() throws -> String {
        let path = socketPath
        try Self.validateSocketPath(path)
        return path
    }

    /// Expands a leading `~` or `~/` using `homeDirectory`.
    public static func expandTilde(
        in path: String,
        homeDirectory: String = NSHomeDirectory()
    ) -> String {
        if path == "~" {
            return homeDirectory
        }
        if path.hasPrefix("~/") {
            let suffix = String(path.dropFirst(2))
            if homeDirectory.hasSuffix("/") {
                return homeDirectory + suffix
            }
            return homeDirectory + "/" + suffix
        }
        return path
    }

    /// Standardizes both paths and contracts a leading `homeDirectory` to `~` only on a `/` directory boundary.
    public static func contractTilde(
        in path: String,
        homeDirectory: String = NSHomeDirectory()
    ) -> String {
        let standardizedPath = (path as NSString).standardizingPath
        let standardizedHome = (homeDirectory as NSString).standardizingPath
        guard !standardizedHome.isEmpty, standardizedHome != "/" else {
            return standardizedPath
        }
        if standardizedPath == standardizedHome {
            return "~"
        }
        let homePrefix = standardizedHome + "/"
        if standardizedPath.hasPrefix(homePrefix) {
            return "~/" + String(standardizedPath.dropFirst(homePrefix.count))
        }
        return standardizedPath
    }

    /// Resolves a linked `.env` file path against `cwd` and `homeDirectory`.
    /// Relative paths with an empty/whitespace-only `cwd` are returned trimmed to avoid bogus `/.env` joins.
    public static func resolveEnvFilePath(
        _ envFile: String,
        cwd: String,
        homeDirectory: String = NSHomeDirectory()
    ) -> String {
        let trimmedEnvFile = envFile.trimmingCharacters(in: .whitespacesAndNewlines)
        let expandedEnvFile = expandTilde(in: trimmedEnvFile, homeDirectory: homeDirectory)
        if expandedEnvFile.hasPrefix("/") {
            return (expandedEnvFile as NSString).standardizingPath
        }
        let trimmedCwd = cwd.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedCwd.isEmpty {
            return trimmedEnvFile
        }
        let expandedCwd = expandTilde(in: trimmedCwd, homeDirectory: homeDirectory)
        let joined = (expandedCwd as NSString).appendingPathComponent(trimmedEnvFile)
        return (joined as NSString).standardizingPath
    }

    /// Formats an absolute `.env` path for display: relative to `cwd` when inside `cwd`,
    /// otherwise contracted with `~` when inside `homeDirectory`, enforcing `/` directory boundaries.
    public static func displayEnvFilePath(
        _ absolutePath: String,
        cwd: String,
        homeDirectory: String = NSHomeDirectory()
    ) -> String {
        let standardizedPath = (absolutePath as NSString).standardizingPath
        let trimmedCwd = cwd.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedCwd.isEmpty {
            let expandedCwd = expandTilde(in: trimmedCwd, homeDirectory: homeDirectory)
            let standardizedCwd = (expandedCwd as NSString).standardizingPath
            if !standardizedCwd.isEmpty, standardizedCwd != "/" {
                let cwdPrefix = standardizedCwd + "/"
                if standardizedPath.hasPrefix(cwdPrefix) {
                    let relative = String(standardizedPath.dropFirst(cwdPrefix.count))
                    if !relative.isEmpty {
                        return relative
                    }
                }
            }
        }
        return contractTilde(in: standardizedPath, homeDirectory: homeDirectory)
    }
}
