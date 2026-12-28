import Foundation

public enum ShellCommandBuilder {
    public static let defaultPATH = "/opt/homebrew/bin:/usr/local/bin:/opt/podman/bin:$PATH"
    public static let containerShellProbe = "command -v bash >/dev/null 2>&1 && exec bash || exec sh"

    /// Wraps `value` in POSIX single quotes, escaping embedded single quotes as `'\''`.
    public static func singleQuote(_ value: String) -> String {
        let escaped = value.replacingOccurrences(of: "'", with: "'\\''")
        return "'\(escaped)'"
    }

    /// Builds a self-deleting `.command` script that opens an interactive shell
    /// inside a Podman container without triggering macOS Automation prompts.
    public static func buildContainerShellScript(
        containerName: String,
        machineName: String? = nil
    ) -> String {
        var args: [String] = ["podman"]
        if let machine = machineName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !machine.isEmpty,
           machine != AppSettings.defaultPodmanMachineName {
            args.append("--connection")
            args.append(singleQuote(machine))
        }
        args.append("exec")
        args.append("-it")
        args.append(singleQuote(containerName))
        args.append("sh")
        args.append("-c")
        args.append(singleQuote(containerShellProbe))

        return [
            "#!/bin/zsh -l",
            "export PATH=\"\(defaultPATH)\"",
            "rm -f -- \"$0\"",
            args.joined(separator: " "),
            "",
        ].joined(separator: "\n")
    }
}
