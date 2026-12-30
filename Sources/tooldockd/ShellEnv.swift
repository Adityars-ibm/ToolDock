import Darwin
import Foundation
import ToolDockCore

public struct ShellEnv: Sendable, Equatable {
    public static let fallbackPATH = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
    public static let defaultTimeoutSeconds: TimeInterval = 3.0

    public let path: String
    public let baseEnvironment: [String: String]

    public init(
        path: String = ShellEnv.fallbackPATH,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        self.path = trimmed.isEmpty ? Self.fallbackPATH : trimmed
        var env = environment
        env["PATH"] = self.path
        self.baseEnvironment = env
    }

    /// Captures the user's login shell `PATH` once via non-interactive `/bin/zsh -l -c 'printenv PATH'`
    /// with stdin redirected from `/dev/null` and a 3-second timeout.
    public static func load(
        shell: String = "/bin/zsh",
        arguments: [String] = ["-l", "-c", "printenv PATH"],
        timeout: TimeInterval = ShellEnv.defaultTimeoutSeconds,
        fallback: String = ShellEnv.fallbackPATH
    ) -> ShellEnv {
        let captured = captureLoginShellPATH(
            shell: shell,
            arguments: arguments,
            timeout: timeout,
            fallback: fallback
        )
        return ShellEnv(path: captured)
    }

    public static func captureLoginShellPATH(
        shell: String = "/bin/zsh",
        arguments: [String] = ["-l", "-c", "printenv PATH"],
        timeout: TimeInterval = ShellEnv.defaultTimeoutSeconds,
        fallback: String = ShellEnv.fallbackPATH
    ) -> String {
        guard FileManager.default.isExecutableFile(atPath: shell) else {
            return fallback
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: shell)
        process.arguments = arguments

        let stdoutPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice

        final class OutputAccumulator: @unchecked Sendable {
            private let lock = NSLock()
            private var data = Data()
            private var finished = false
            private let doneSemaphore = DispatchSemaphore(value: 0)

            func append(_ chunk: Data) {
                lock.lock()
                data.append(chunk)
                lock.unlock()
            }

            func markDone() {
                lock.lock()
                let shouldSignal = !finished
                finished = true
                lock.unlock()
                if shouldSignal {
                    doneSemaphore.signal()
                }
            }

            func wait(timeout: TimeInterval) -> Bool {
                doneSemaphore.wait(timeout: .now() + max(0.05, timeout)) == .success
            }

            func snapshot() -> Data {
                lock.lock()
                defer { lock.unlock() }
                return data
            }
        }

        let accumulator = OutputAccumulator()
        let readQueue = DispatchQueue(label: "com.tooldock.shellenv.reader")
        let readHandle = stdoutPipe.fileHandleForReading

        process.terminationHandler = { _ in
            accumulator.markDone()
        }

        do {
            try process.run()
        } catch {
            return fallback
        }

        readQueue.async {
            while true {
                let chunk = readHandle.availableData
                if chunk.isEmpty { break }
                accumulator.append(chunk)
            }
        }

        let exitedInTime = accumulator.wait(timeout: timeout)
        if !exitedInTime {
            if process.isRunning {
                process.terminate()
                let pid = process.processIdentifier
                if !accumulator.wait(timeout: 0.3), pid > 0 {
                    _ = Darwin.kill(pid, SIGKILL)
                }
            }
            try? readHandle.close()
            return fallback
        }

        // Give the pipe reader a brief window to finish draining.
        readQueue.sync {}
        try? readHandle.close()

        guard process.terminationStatus == 0 else {
            return fallback
        }

        let rawOutput = String(decoding: accumulator.snapshot(), as: UTF8.self)
        return parsePATH(from: rawOutput) ?? fallback
    }

    /// Parses the PATH string from `printenv PATH` output (using the last non-empty line in case shell rc emits text).
    public static func parsePATH(from output: String) -> String? {
        let lines = output
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard let candidate = lines.last else { return nil }
        guard !candidate.contains("\0"), !candidate.isEmpty else { return nil }
        return candidate
    }

    /// Resolves a bare executable name against `pathOverride` (strictly, even when `""`) or `self.path`,
    /// or validates an explicit absolute/relative path.
    public func resolveExecutable(_ name: String, pathOverride: String? = nil) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let expanded = ToolDockPaths.expandTilde(in: trimmed)
        let fm = FileManager.default

        if expanded.contains("/") {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: expanded, isDirectory: &isDir),
                  !isDir.boolValue,
                  fm.isExecutableFile(atPath: expanded) else {
                return nil
            }
            return expanded
        }

        let searchPath = pathOverride ?? path
        for component in searchPath.split(separator: ":", omittingEmptySubsequences: true) {
            let dir = String(component)
            let candidate: String
            if dir.hasSuffix("/") {
                candidate = dir + expanded
            } else {
                candidate = dir + "/" + expanded
            }
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: candidate, isDirectory: &isDir),
               !isDir.boolValue,
               fm.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }

    /// Builds a child environment combining `baseEnvironment`, captured `PATH`, and per-service overrides.
    public func mergedEnvironment(overrides: [String: String] = [:]) -> [String: String] {
        var env = baseEnvironment
        env["PATH"] = path
        for (key, value) in overrides {
            env[key] = value
        }
        return env
    }
}
