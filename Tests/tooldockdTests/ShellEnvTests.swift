import Foundation
import Testing
@testable import tooldockd

@Suite("ShellEnvTests")
struct ShellEnvTests {
    @Test("Parses PATH from printenv output ignoring leading rc noise")
    func parsePATH() {
        let output = "Welcome back!\n/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin\n"
        #expect(ShellEnv.parsePATH(from: output) == "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin")
        #expect(ShellEnv.parsePATH(from: "   \n\n  ") == nil)
    }

    @Test("Falls back to standard PATH when shell init hangs past timeout")
    func timeoutFallback() {
        let start = Date()
        let captured = ShellEnv.captureLoginShellPATH(
            shell: "/bin/sh",
            arguments: ["-c", "sleep 5; echo /should/not/be/used"],
            timeout: 0.25,
            fallback: ShellEnv.fallbackPATH
        )
        let elapsed = Date().timeIntervalSince(start)
        #expect(captured == ShellEnv.fallbackPATH)
        #expect(elapsed < 2.0)
    }

    @Test("Falls back on non-zero exit code and captures valid stdout on exit 0")
    func exitCodeHandling() {
        let failed = ShellEnv.captureLoginShellPATH(
            shell: "/bin/sh",
            arguments: ["-c", "echo /bad/path; exit 1"],
            timeout: 1.0,
            fallback: ShellEnv.fallbackPATH
        )
        #expect(failed == ShellEnv.fallbackPATH)

        let ok = ShellEnv.captureLoginShellPATH(
            shell: "/bin/sh",
            arguments: ["-c", "echo /custom/bin:/usr/bin"],
            timeout: 1.0,
            fallback: ShellEnv.fallbackPATH
        )
        #expect(ok == "/custom/bin:/usr/bin")
    }

    @Test("Resolves bare executables against captured PATH and rejects non-executables")
    func resolveExecutable() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tooldock-shellenv-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let toolURL = tempDir.appendingPathComponent("my-tool")
        try Data("#!/bin/sh\necho ok\n".utf8).write(to: toolURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: toolURL.path)

        let nonExecURL = tempDir.appendingPathComponent("plain-file")
        try Data("hi".utf8).write(to: nonExecURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: nonExecURL.path)

        let subDirURL = tempDir.appendingPathComponent("a-dir")
        try FileManager.default.createDirectory(at: subDirURL, withIntermediateDirectories: true)

        let env = ShellEnv(path: "\(tempDir.path):/usr/bin:/bin")
        #expect(env.resolveExecutable("my-tool") == toolURL.path)
        #expect(env.resolveExecutable("plain-file") == nil)
        #expect(env.resolveExecutable("a-dir") == nil)
        #expect(env.resolveExecutable("does-not-exist-xyz") == nil)
        #expect(env.resolveExecutable(toolURL.path) == toolURL.path)

        let merged = env.mergedEnvironment(overrides: ["FOO": "BAR"])
        #expect(merged["PATH"] == env.path)
        #expect(merged["FOO"] == "BAR")
    }

    @Test("resolveExecutable honors pathOverride strictly including empty string without mutating self.path")
    func resolveExecutableWithPathOverride() throws {
        let defaultDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tooldock-shellenv-def-\(UUID().uuidString)", isDirectory: true)
        let overrideDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tooldock-shellenv-ovr-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: defaultDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: overrideDir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: defaultDir)
            try? FileManager.default.removeItem(at: overrideDir)
        }

        let defaultTool = defaultDir.appendingPathComponent("default-only-tool")
        try Data("#!/bin/sh\necho default\n".utf8).write(to: defaultTool)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: defaultTool.path)

        let overrideTool = overrideDir.appendingPathComponent("override-only-tool")
        try Data("#!/bin/sh\necho override\n".utf8).write(to: overrideTool)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: overrideTool.path)

        let env = ShellEnv(path: defaultDir.path)
        #expect(env.resolveExecutable("default-only-tool") == defaultTool.path)
        #expect(env.resolveExecutable("override-only-tool") == nil)

        // Non-nil override strictly replaces search path.
        #expect(env.resolveExecutable("override-only-tool", pathOverride: overrideDir.path) == overrideTool.path)
        #expect(env.resolveExecutable("default-only-tool", pathOverride: overrideDir.path) == nil)

        // Explicit empty PATH fails bare executable lookup instead of falling back to self.path.
        #expect(env.resolveExecutable("default-only-tool", pathOverride: "") == nil)
        // Explicit path still resolves regardless of pathOverride.
        #expect(env.resolveExecutable(defaultTool.path, pathOverride: "") == defaultTool.path)

        // Self.path remains unchanged after overrides.
        #expect(env.path == defaultDir.path)

        // mergedEnvironment honors explicit empty PATH override.
        let emptyMerged = env.mergedEnvironment(overrides: ["PATH": ""])
        #expect(emptyMerged["PATH"] == "")
    }
}
