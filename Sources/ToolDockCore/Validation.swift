import Foundation

public struct ValidationIssue: Sendable, Equatable {
    public let field: String
    public let message: String

    public init(field: String, message: String) {
        self.field = field
        self.message = message
    }
}

public struct ValidationError: Error, Sendable, Equatable, LocalizedError {
    public let issues: [ValidationIssue]

    public init(issues: [ValidationIssue]) {
        self.issues = issues
    }

    public var errorDescription: String? {
        issues.map { "\($0.field): \($0.message)" }.joined(separator: "; ")
    }
}

public enum ToolDockValidator {
    private static let slugPattern = "^[a-z0-9-]+$"

    /// Returns true if `id` is non-empty and matches `^[a-z0-9-]+$`.
    public static func isValidSlug(_ id: String) -> Bool {
        guard !id.isEmpty else { return false }
        return id.range(of: slugPattern, options: .regularExpression) != nil
    }

    /// Generates a unique slug matching `^[a-z0-9-]+$`, appending `-2`, `-3`, ... on collision.
    public static func generateSlug(from name: String, existingIDs: Set<String>) -> String {
        let lowered = name.lowercased()
        let replaced = lowered.replacingOccurrences(
            of: "[^a-z0-9]+",
            with: "-",
            options: .regularExpression
        )
        let trimmed = replaced.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        let base = trimmed.isEmpty ? "service" : trimmed

        if !existingIDs.contains(base) {
            return base
        }
        var suffix = 2
        while existingIDs.contains("\(base)-\(suffix)") {
            suffix += 1
        }
        return "\(base)-\(suffix)"
    }

    /// Applies schema defaults (e.g., `port = 11434` for `ollama` services when nil).
    public static func applyingDefaults(to service: ServiceDefinition) -> ServiceDefinition {
        var copy = service
        if copy.type == .ollama && copy.port == nil {
            copy.port = OllamaSpec.defaultPort
        }
        return copy
    }

    /// Validates an entire `ConfigFile`, returning all issues found.
    public static func validateConfig(
        _ config: ConfigFile,
        checkWorkingDirectoryExists: Bool = true,
        homeDirectory: String = NSHomeDirectory(),
        fileManager: FileManager = .default
    ) -> [ValidationIssue] {
        var issues: [ValidationIssue] = []

        if config.schemaVersion != ConfigFile.currentSchemaVersion {
            issues.append(ValidationIssue(
                field: "schemaVersion",
                message: "Unsupported schemaVersion \(config.schemaVersion); expected \(ConfigFile.currentSchemaVersion)"
            ))
        }

        if config.settings.podmanMachineName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            issues.append(ValidationIssue(
                field: "settings.podmanMachineName",
                message: "Podman machine name must not be empty"
            ))
        }

        var seenIDs = Set<String>()
        for (index, service) in config.services.enumerated() {
            let prefix = "services[\(index)]"
            let serviceIssues = validateService(
                service,
                checkWorkingDirectoryExists: checkWorkingDirectoryExists,
                homeDirectory: homeDirectory,
                fileManager: fileManager
            )
            for issue in serviceIssues {
                issues.append(ValidationIssue(field: "\(prefix).\(issue.field)", message: issue.message))
            }
            if !service.id.isEmpty {
                if seenIDs.contains(service.id) {
                    issues.append(ValidationIssue(
                        field: "\(prefix).id",
                        message: "Duplicate service id '\(service.id)'"
                    ))
                } else {
                    seenIDs.insert(service.id)
                }
            }
        }

        return issues
    }

    /// Throws `ValidationError` if `config` has any validation issues.
    public static func assertValidConfig(
        _ config: ConfigFile,
        checkWorkingDirectoryExists: Bool = true,
        homeDirectory: String = NSHomeDirectory(),
        fileManager: FileManager = .default
    ) throws {
        let issues = validateConfig(
            config,
            checkWorkingDirectoryExists: checkWorkingDirectoryExists,
            homeDirectory: homeDirectory,
            fileManager: fileManager
        )
        if !issues.isEmpty {
            throw ValidationError(issues: issues)
        }
    }

    /// Validates a single `ServiceDefinition`, returning all issues found.
    public static func validateService(
        _ service: ServiceDefinition,
        checkWorkingDirectoryExists: Bool = true,
        homeDirectory: String = NSHomeDirectory(),
        fileManager: FileManager = .default
    ) -> [ValidationIssue] {
        var issues: [ValidationIssue] = []

        if !isValidSlug(service.id) {
            issues.append(ValidationIssue(
                field: "id",
                message: "Service id '\(service.id)' must match ^[a-z0-9-]+$"
            ))
        }

        if service.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            issues.append(ValidationIssue(
                field: "name",
                message: "Service name must not be empty"
            ))
        }

        if let port = service.port, !(1...65535).contains(port) {
            issues.append(ValidationIssue(
                field: "port",
                message: "Port \(port) must be in range 1...65535"
            ))
        }

        if !service.hasMatchingSpecType {
            issues.append(ValidationIssue(
                field: "spec",
                message: "Spec type '\(service.spec.type.rawValue)' does not match service type '\(service.type.rawValue)'"
            ))
            return issues
        }

        switch service.spec {
        case .command(let spec):
            let shellTrimmed = spec.shellCommand?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let execTrimmed = spec.executable?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let hasShell = spec.shellCommand != nil
            let hasExec = spec.executable != nil

            if hasShell && hasExec {
                issues.append(ValidationIssue(
                    field: "spec",
                    message: "shellCommand and executable are mutually exclusive"
                ))
            } else if !hasShell && !hasExec {
                issues.append(ValidationIssue(
                    field: "spec",
                    message: "Either shellCommand or executable must be provided"
                ))
            } else if hasShell {
                if shellTrimmed.isEmpty {
                    issues.append(ValidationIssue(
                        field: "spec.shellCommand",
                        message: "shellCommand must not be empty"
                    ))
                }
                if !spec.args.isEmpty {
                    issues.append(ValidationIssue(
                        field: "spec.args",
                        message: "args must be empty when shellCommand is set"
                    ))
                }
            } else if hasExec && execTrimmed.isEmpty {
                issues.append(ValidationIssue(
                    field: "spec.executable",
                    message: "executable must not be empty"
                ))
            }

            let rawCwd = spec.cwd.trimmingCharacters(in: .whitespacesAndNewlines)
            if rawCwd.isEmpty {
                issues.append(ValidationIssue(
                    field: "spec.cwd",
                    message: "Working directory (cwd) must not be empty"
                ))
            } else if checkWorkingDirectoryExists {
                let expanded = ToolDockPaths.expandTilde(in: rawCwd, homeDirectory: homeDirectory)
                var isDir: ObjCBool = false
                if !fileManager.fileExists(atPath: expanded, isDirectory: &isDir) {
                    issues.append(ValidationIssue(
                        field: "spec.cwd",
                        message: "Working directory does not exist: '\(expanded)'"
                    ))
                } else if !isDir.boolValue {
                    issues.append(ValidationIssue(
                        field: "spec.cwd",
                        message: "Working directory path is not a directory: '\(expanded)'"
                    ))
                }
            }

            if let envFile = spec.envFile {
                if envFile.utf8.contains(0) {
                    issues.append(ValidationIssue(
                        field: "spec.envFile",
                        message: "envFile must not contain NUL bytes"
                    ))
                } else if envFile.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    issues.append(ValidationIssue(
                        field: "spec.envFile",
                        message: "envFile must not be empty when set"
                    ))
                }
            }

            if !spec.env.isEmpty && spec.hasEnvFile {
                issues.append(ValidationIssue(
                    field: "spec",
                    message: "env and envFile are mutually exclusive"
                ))
            }

            for (offset, key) in spec.env.keys.sorted().enumerated() {
                let index = offset + 1
                if !DotEnvParser.isValidKey(key) {
                    issues.append(ValidationIssue(
                        field: "spec.env",
                        message: "Inline env key #\(index) is invalid (must not contain '=', whitespace, or NUL)"
                    ))
                }
                if let value = spec.env[key], value.utf8.contains(0) {
                    issues.append(ValidationIssue(
                        field: "spec.env",
                        message: "Inline env value for entry #\(index) must not contain NUL bytes"
                    ))
                }
            }

        case .podman(let spec):
            if spec.containerName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                issues.append(ValidationIssue(
                    field: "spec.containerName",
                    message: "containerName must not be empty"
                ))
            }

        case .ollama(let spec):
            if spec.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                issues.append(ValidationIssue(
                    field: "spec.host",
                    message: "host must not be empty"
                ))
            }
            if spec.executablePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                issues.append(ValidationIssue(
                    field: "spec.executablePath",
                    message: "executablePath must not be empty"
                ))
            }
        }

        return issues
    }

    /// Throws `ValidationError` if `service` has any validation issues.
    public static func assertValidService(
        _ service: ServiceDefinition,
        checkWorkingDirectoryExists: Bool = true,
        homeDirectory: String = NSHomeDirectory(),
        fileManager: FileManager = .default
    ) throws {
        let issues = validateService(
            service,
            checkWorkingDirectoryExists: checkWorkingDirectoryExists,
            homeDirectory: homeDirectory,
            fileManager: fileManager
        )
        if !issues.isEmpty {
            throw ValidationError(issues: issues)
        }
    }

    /// Materializes a `ServiceInput` into a validated `ServiceDefinition`:
    /// - generates a unique slug ID if omitted or empty
    /// - defaults `port = 11434` for `ollama` services
    /// - rejects duplicate IDs against `existingIDs`
    public static func prepareNewService(
        _ input: ServiceInput,
        existingIDs: Set<String>,
        checkWorkingDirectoryExists: Bool = true,
        homeDirectory: String = NSHomeDirectory(),
        fileManager: FileManager = .default
    ) throws -> ServiceDefinition {
        let resolvedID: String
        if let provided = input.id?.trimmingCharacters(in: .whitespacesAndNewlines), !provided.isEmpty {
            resolvedID = provided
        } else {
            resolvedID = generateSlug(from: input.name, existingIDs: existingIDs)
        }

        var definition = input.materialized(id: resolvedID)
        definition = applyingDefaults(to: definition)

        var issues = validateService(
            definition,
            checkWorkingDirectoryExists: checkWorkingDirectoryExists,
            homeDirectory: homeDirectory,
            fileManager: fileManager
        )
        if existingIDs.contains(definition.id) {
            issues.append(ValidationIssue(
                field: "id",
                message: "Duplicate service id '\(definition.id)'"
            ))
        }
        if !issues.isEmpty {
            throw ValidationError(issues: issues)
        }
        return definition
    }
}
