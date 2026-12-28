import AppKit
import Foundation
import ToolDockCore

/// macOS Finder and Terminal hand-off helpers that avoid AppleScript / Automation TCC prompts.
enum TerminalLauncher {
    static let terminalBundleIdentifier = "com.apple.Terminal"
    static let terminalFallbackPath = "/System/Applications/Utilities/Terminal.app"

    static func directoryExists(cwd: String) -> Bool {
        let trimmed = cwd.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let expanded = ToolDockPaths.expandTilde(in: trimmed)
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: expanded, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    static func terminalApplicationURL() -> URL {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: terminalBundleIdentifier)
            ?? URL(fileURLWithPath: terminalFallbackPath)
    }

    @discardableResult
    static func openInFinder(cwd: String) -> Bool {
        let trimmed = cwd.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let expanded = ToolDockPaths.expandTilde(in: trimmed)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: expanded, isDirectory: &isDirectory), isDirectory.boolValue else {
            return false
        }
        return NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: expanded)
    }

    @discardableResult
    static func openInTerminal(cwd: String) -> Bool {
        let trimmed = cwd.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let expanded = ToolDockPaths.expandTilde(in: trimmed)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: expanded, isDirectory: &isDirectory), isDirectory.boolValue else {
            return false
        }
        let dirURL = URL(fileURLWithPath: expanded, isDirectory: true)
        let terminalURL = terminalApplicationURL()
        guard FileManager.default.fileExists(atPath: terminalURL.path) else {
            return false
        }
        NSWorkspace.shared.open([dirURL], withApplicationAt: terminalURL, configuration: NSWorkspace.OpenConfiguration())
        return true
    }

    @discardableResult
    static func openContainerShell(containerName: String, machineName: String?) -> Bool {
        let trimmedName = containerName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return false }

        let terminalURL = terminalApplicationURL()
        guard FileManager.default.fileExists(atPath: terminalURL.path) else {
            return false
        }

        let script = ShellCommandBuilder.buildContainerShellScript(
            containerName: trimmedName,
            machineName: machineName
        )
        guard let scriptData = script.data(using: .utf8) else {
            return false
        }

        let filename = "tooldock-shell-\(UUID().uuidString).command"
        let scriptURL = FileManager.default.temporaryDirectory.appendingPathComponent(filename)
        let created = FileManager.default.createFile(
            atPath: scriptURL.path,
            contents: scriptData,
            attributes: [.posixPermissions: NSNumber(value: 0o700)]
        )
        guard created else { return false }

        NSWorkspace.shared.open([scriptURL], withApplicationAt: terminalURL, configuration: NSWorkspace.OpenConfiguration())
        return true
    }
}
