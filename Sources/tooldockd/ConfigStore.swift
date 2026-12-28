import Darwin
import Foundation
import ToolDockCore

// MARK: - File Permissions & Atomic Writes

public enum FileSystemHelpers {
    /// Creates `url` (including intermediates) if needed and enforces POSIX permissions (e.g. `0o700`).
    public static func ensureDirectory(at url: URL, permissions: mode_t = 0o700) throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            try fm.createDirectory(
                at: url,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: NSNumber(value: permissions)]
            )
        }
        if Darwin.chmod(url.path, permissions) != 0 {
            let err = errno
            throw ConfigStoreError.ioFailed(
                path: url.path,
                message: "chmod(0\(String(permissions, radix: 8))) failed: \(String(cString: strerror(err)))"
            )
        }
    }

    /// Atomically writes `data` to `targetURL` via temp sibling file + `fchmod` + `fsync` + `rename`.
    public static func atomicWrite(_ data: Data, to targetURL: URL, permissions: mode_t = 0o600) throws {
        let directory = targetURL.deletingLastPathComponent()
        let fm = FileManager.default
        if !fm.fileExists(atPath: directory.path) {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        let tempName = ".\(targetURL.lastPathComponent).tmp.\(UUID().uuidString)"
        let tempURL = directory.appendingPathComponent(tempName, isDirectory: false)
        let tempPath = tempURL.path

        let fd = Darwin.open(tempPath, O_WRONLY | O_CREAT | O_EXCL, permissions)
        guard fd >= 0 else {
            let err = errno
            throw ConfigStoreError.ioFailed(
                path: tempPath,
                message: "open failed: \(String(cString: strerror(err)))"
            )
        }

        var cleanupTemp = true
        defer {
            if cleanupTemp {
                _ = Darwin.unlink(tempPath)
            }
        }

        do {
            // Ensure exact mode regardless of process umask.
            if Darwin.fchmod(fd, permissions) != 0 {
                let err = errno
                throw ConfigStoreError.ioFailed(
                    path: tempPath,
                    message: "fchmod failed: \(String(cString: strerror(err)))"
                )
            }

            try data.withUnsafeBytes { rawBuffer in
                guard let base = rawBuffer.baseAddress else { return }
                var offset = 0
                while offset < rawBuffer.count {
                    let written = Darwin.write(fd, base.advanced(by: offset), rawBuffer.count - offset)
                    if written > 0 {
                        offset += written
                    } else if written == -1 {
                        let err = errno
                        if err == EINTR { continue }
                        throw ConfigStoreError.ioFailed(
                            path: tempPath,
                            message: "write failed: \(String(cString: strerror(err)))"
                        )
                    } else {
                        throw ConfigStoreError.ioFailed(path: tempPath, message: "short write returned 0")
                    }
                }
            }

            if Darwin.fsync(fd) != 0 {
                let err = errno
                throw ConfigStoreError.ioFailed(
                    path: tempPath,
                    message: "fsync failed: \(String(cString: strerror(err)))"
                )
            }

            if Darwin.close(fd) != 0 {
                let err = errno
                throw ConfigStoreError.ioFailed(
                    path: tempPath,
                    message: "close failed: \(String(cString: strerror(err)))"
                )
            }
        } catch {
            _ = Darwin.close(fd)
            throw error
        }

        if Darwin.rename(tempPath, targetURL.path) != 0 {
            let err = errno
            throw ConfigStoreError.ioFailed(
                path: targetURL.path,
                message: "rename failed: \(String(cString: strerror(err)))"
            )
        }
        cleanupTemp = false
    }
}

// MARK: - Daemon Log Setup & Rotation

public enum DaemonLogManager {
    /// Ensures `~/Library/Logs/ToolDock/` exists with `0700`.
    public static func ensureLogsDirectory(paths: ToolDockPaths) throws {
        try FileSystemHelpers.ensureDirectory(at: paths.logsDirectory, permissions: 0o700)
    }

    /// Rotates `tooldockd.log` to `tooldockd.log.1` (`0600`) when its size exceeds `maxBytes` (default 5 MB).
    /// Returns `true` if rotation occurred.
    @discardableResult
    public static func rotateIfNeeded(
        paths: ToolDockPaths,
        maxBytes: UInt64 = ToolDockDefaults.daemonLogMaxBytes,
        reopenStdio: Bool = false
    ) -> Bool {
        let fm = FileManager.default
        let logPath = paths.daemonLogFile.path
        let rotatedPath = paths.daemonLogRotatedFile.path

        guard let attrs = try? fm.attributesOfItem(atPath: logPath),
              let fileSize = (attrs[.size] as? NSNumber)?.uint64Value,
              fileSize > maxBytes else {
            return false
        }

        _ = Darwin.unlink(rotatedPath)
        guard Darwin.rename(logPath, rotatedPath) == 0 else {
            return false
        }
        _ = Darwin.chmod(rotatedPath, 0o600)

        if reopenStdio {
            try? openAndRedirectStdio(paths: paths)
        } else {
            let newFD = Darwin.open(logPath, O_WRONLY | O_CREAT | O_APPEND, 0o600)
            if newFD >= 0 {
                _ = Darwin.fchmod(newFD, 0o600)
                _ = Darwin.close(newFD)
            }
        }
        return true
    }

    /// Opens `tooldockd.log` (`0600`, append) and redirects `STDOUT_FILENO`/`STDERR_FILENO` via `dup2`.
    public static func openAndRedirectStdio(paths: ToolDockPaths) throws {
        try ensureLogsDirectory(paths: paths)
        let logPath = paths.daemonLogFile.path
        let fd = Darwin.open(logPath, O_WRONLY | O_CREAT | O_APPEND, 0o600)
        guard fd >= 0 else {
            let err = errno
            throw ConfigStoreError.ioFailed(
                path: logPath,
                message: "open log file failed: \(String(cString: strerror(err)))"
            )
        }
        defer { _ = Darwin.close(fd) }

        _ = Darwin.fchmod(fd, 0o600)
        fflush(stdout)
        fflush(stderr)
        _ = Darwin.dup2(fd, STDOUT_FILENO)
        _ = Darwin.dup2(fd, STDERR_FILENO)
    }
}

// MARK: - Errors

public enum ConfigStoreError: Error, Sendable, Equatable, LocalizedError {
    case ioFailed(path: String, message: String)
    case encodingFailed(String)

    public var errorDescription: String? {
        switch self {
        case .ioFailed(let path, let message):
            return "ConfigStore I/O error at '\(path)': \(message)"
        case .encodingFailed(let message):
            return "ConfigStore encoding error: \(message)"
        }
    }
}

// MARK: - ConfigStore Actor

public actor ConfigStore {
    public let paths: ToolDockPaths
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public init(paths: ToolDockPaths) {
        self.paths = paths
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        self.encoder = enc
        self.decoder = JSONDecoder()
    }

    /// Ensures `~/Library/Application Support/ToolDock/` exists with mode `0700`.
    public func ensureDirectories() throws {
        try FileSystemHelpers.ensureDirectory(at: paths.appSupportDirectory, permissions: 0o700)
    }

    /// Loads `services.json`. Initializes an empty v1 config if missing.
    /// Preserves malformed JSON (or unsupported schemaVersion) as `services.json.bak` and initializes a fresh v1 config.
    public func loadConfig() throws -> ConfigFile {
        try ensureDirectories()
        let configURL = paths.configFile
        let fm = FileManager.default

        if !fm.fileExists(atPath: configURL.path) {
            let fresh = ConfigFile()
            try saveConfig(fresh)
            return fresh
        }

        let data: Data
        do {
            data = try Data(contentsOf: configURL)
        } catch {
            throw ConfigStoreError.ioFailed(path: configURL.path, message: error.localizedDescription)
        }

        do {
            let config = try decoder.decode(ConfigFile.self, from: data)
            guard config.schemaVersion == ConfigFile.currentSchemaVersion else {
                try backupMalformedFile(at: configURL, reason: "unsupported schemaVersion \(config.schemaVersion)")
                let fresh = ConfigFile()
                try saveConfig(fresh)
                return fresh
            }
            return config
        } catch {
            try backupMalformedFile(at: configURL, reason: error.localizedDescription)
            let fresh = ConfigFile()
            try saveConfig(fresh)
            return fresh
        }
    }

    /// Atomically writes `services.json` with mode `0600`.
    public func saveConfig(_ config: ConfigFile) throws {
        try ensureDirectories()
        let data: Data
        do {
            data = try encoder.encode(config)
        } catch {
            throw ConfigStoreError.encodingFailed(error.localizedDescription)
        }
        try FileSystemHelpers.atomicWrite(data, to: paths.configFile, permissions: 0o600)
    }

    /// Loads `runtime_state.json`, returning an empty state if missing.
    /// Preserves malformed JSON as `runtime_state.json.bak`.
    public func loadRuntimeState() throws -> RuntimeStateFile {
        try ensureDirectories()
        let stateURL = paths.runtimeStateFile
        let fm = FileManager.default

        guard fm.fileExists(atPath: stateURL.path) else {
            return RuntimeStateFile()
        }

        let data: Data
        do {
            data = try Data(contentsOf: stateURL)
        } catch {
            throw ConfigStoreError.ioFailed(path: stateURL.path, message: error.localizedDescription)
        }

        do {
            return try decoder.decode(RuntimeStateFile.self, from: data)
        } catch {
            try backupMalformedFile(at: stateURL, reason: error.localizedDescription)
            let empty = RuntimeStateFile()
            try saveRuntimeState(empty)
            return empty
        }
    }

    /// Atomically writes `runtime_state.json` with mode `0600`.
    public func saveRuntimeState(_ state: RuntimeStateFile) throws {
        try ensureDirectories()
        let data: Data
        do {
            data = try encoder.encode(state)
        } catch {
            throw ConfigStoreError.encodingFailed(error.localizedDescription)
        }
        try FileSystemHelpers.atomicWrite(data, to: paths.runtimeStateFile, permissions: 0o600)
    }

    /// Atomically writes `<App Group Container>/status.json` with mode `0600`.
    public func saveWidgetSnapshot(_ snapshot: WidgetSnapshot) throws {
        let container = paths.appGroupContainer
        let fm = FileManager.default
        if !fm.fileExists(atPath: container.path) {
            try fm.createDirectory(at: container, withIntermediateDirectories: true)
        }
        let data: Data
        do {
            data = try encoder.encode(snapshot)
        } catch {
            throw ConfigStoreError.encodingFailed(error.localizedDescription)
        }
        try FileSystemHelpers.atomicWrite(data, to: paths.widgetSnapshotFile, permissions: 0o600)
    }

    private func backupMalformedFile(at fileURL: URL, reason: String) throws {
        let backupURL = fileURL.appendingPathExtension("bak")
        let fm = FileManager.default
        if fm.fileExists(atPath: backupURL.path) {
            _ = Darwin.unlink(backupURL.path)
        }
        if Darwin.rename(fileURL.path, backupURL.path) != 0 {
            let err = errno
            throw ConfigStoreError.ioFailed(
                path: backupURL.path,
                message: "failed to backup malformed file: \(String(cString: strerror(err)))"
            )
        }
        _ = Darwin.chmod(backupURL.path, 0o600)
        fputs("[tooldockd] Backed up malformed \(fileURL.lastPathComponent) to \(backupURL.lastPathComponent): \(reason)\n", stderr)
    }
}
