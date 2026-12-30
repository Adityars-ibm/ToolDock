import Darwin
import Foundation
import Testing
import ToolDockCore
@testable import tooldockd

private actor CommandEventRecorder {
    var states: [ServiceState] = []
    var runtimeRecords: [RuntimeStateRecord?] = []

    func recordState(_ state: ServiceState) { states.append(state) }
    func recordRuntime(_ record: RuntimeStateRecord?) { runtimeRecords.append(record) }
}

@Suite("CommandAdapterTests")
struct CommandAdapterTests {
    private func makeTempDir() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("tooldock-cmd-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test("Captures stdout/stderr and preserves quotes and $ in shellCommand mode")
    func stdoutStderrAndShellArgv() async throws {
        let cwd = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: cwd) }

        let buffer = LogRingBuffer(serviceId: "echo-svc")
        let recorder = CommandEventRecorder()
        let adapter = CommandAdapter(
            shellEnv: ShellEnv(path: "/usr/bin:/bin:/usr/sbin:/sbin"),
            logBufferProvider: { _ in buffer },
            onStateChange: { await recorder.recordState($0) },
            onRuntimeRecordChange: { _, rec in await recorder.recordRuntime(rec) }
        )

        let service = ServiceDefinition(
            id: "echo-svc",
            name: "Echo",
            type: .command,
            spec: .command(CommandSpec(
                shellCommand: #"VAL="hello 'world'"; echo "$VAL"; echo "err-line" >&2"#,
                cwd: cwd.path
            ))
        )

        let started = try await adapter.start(service: service)
        #expect(started.status == .running)
        #expect(started.pid != nil)

        try? await Task.sleep(nanoseconds: 500_000_000)

        let entries = await buffer.snapshot()
        let stdoutLines = entries.filter { $0.stream == .stdout }.map(\.text)
        let stderrLines = entries.filter { $0.stream == .stderr }.map(\.text)
        #expect(stdoutLines.contains("hello 'world'"))
        #expect(stderrLines.contains("err-line"))
        // Unexpected exit (even code 0) sets error status per design spec.
        let states = await recorder.states
        #expect(states.last?.status == .error)
        #expect(states.last?.exitCode == 0)
    }

    @Test("Returns ERR_ADAPTER_UNAVAILABLE when executable is missing")
    func missingBinaryError() async throws {
        let cwd = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: cwd) }

        let adapter = CommandAdapter(
            shellEnv: ShellEnv(path: "/usr/bin:/bin"),
            logBufferProvider: { LogRingBuffer(serviceId: $0) },
            onStateChange: { _ in },
            onRuntimeRecordChange: { _, _ in }
        )
        let service = ServiceDefinition(
            id: "missing",
            name: "Missing",
            type: .command,
            spec: .command(CommandSpec(executable: "nonexistent-binary-99999", cwd: cwd.path))
        )

        do {
            _ = try await adapter.start(service: service)
            Issue.record("Expected ERR_ADAPTER_UNAVAILABLE")
        } catch let error as IPCErrorPayload {
            #expect(error.code == .adapterUnavailable)
        }
    }

    @Test("Maps non-zero exit to error status and preserves buffered log lines")
    func nonZeroExitMapsToError() async throws {
        let cwd = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: cwd) }

        let buffer = LogRingBuffer(serviceId: "fail-svc")
        let recorder = CommandEventRecorder()
        let adapter = CommandAdapter(
            shellEnv: ShellEnv(path: "/usr/bin:/bin"),
            logBufferProvider: { _ in buffer },
            onStateChange: { await recorder.recordState($0) },
            onRuntimeRecordChange: { _, _ in }
        )
        let service = ServiceDefinition(
            id: "fail-svc",
            name: "Fail",
            type: .command,
            spec: .command(CommandSpec(
                shellCommand: "echo 'fatal detail' >&2; exit 42",
                cwd: cwd.path
            ))
        )

        _ = try await adapter.start(service: service)
        try? await Task.sleep(nanoseconds: 500_000_000)

        let states = await recorder.states
        let last = try #require(states.last)
        #expect(last.status == .error)
        #expect(last.exitCode == 42)
        let stderr = await buffer.snapshot().filter { $0.stream == .stderr }.map(\.text)
        #expect(stderr.contains("fatal detail"))
    }

    @Test("Kills SIGTERM-ignoring process tree with SIGKILL after grace period")
    func sigkillEscalationAfterGracePeriod() async throws {
        let cwd = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: cwd) }

        let childPidFile = cwd.appendingPathComponent("child.pid")
        // Parent ignores SIGTERM and spawns a sleeping child in the same process group.
        let script = """
        trap '' TERM
        /bin/sh -c "trap '' TERM; sleep 30" &
        echo $! > "\(childPidFile.path)"
        echo "READY"
        while true; do sleep 1; done
        """

        let buffer = LogRingBuffer(serviceId: "stubborn")
        let adapterWithBuf = CommandAdapter(
            shellEnv: ShellEnv(path: "/usr/bin:/bin"),
            stopGracePeriod: 0.4,
            logBufferProvider: { _ in buffer },
            onStateChange: { _ in },
            onRuntimeRecordChange: { _, _ in }
        )

        let service = ServiceDefinition(
            id: "stubborn",
            name: "Stubborn",
            type: .command,
            spec: .command(CommandSpec(shellCommand: script, cwd: cwd.path))
        )

        let started = try await adapterWithBuf.start(service: service)
        let parentPID = try #require(started.pid)

        // Wait until the child has written its PID file.
        var ready = false
        for _ in 0..<40 {
            if let snap = await buffer.snapshot().map(\.text).first, snap.contains("READY"),
               FileManager.default.fileExists(atPath: childPidFile.path) {
                ready = true
                break
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(ready)

        let childPIDString = try String(contentsOf: childPidFile).trimmingCharacters(in: .whitespacesAndNewlines)
        let childPID = try #require(Int32(childPIDString))

        let stopStart = Date()
        let stoppedState = try await adapterWithBuf.stop(service: service)
        let elapsed = Date().timeIntervalSince(stopStart)

        #expect(elapsed >= 0.35)
        #expect(stoppedState.status == .stopped)
        // Both parent and grandchild in the process group must be gone.
        #expect(Darwin.kill(parentPID, 0) != 0)
        #expect(Darwin.kill(childPID, 0) != 0)
    }

    @Test("Loads linked .env file fresh on every start")
    func linkedEnvFileReloadedEachStart() async throws {
        let cwd = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: cwd) }

        let envURL = cwd.appendingPathComponent(".env")
        try Data("GREETING=first-run\n".utf8).write(to: envURL)

        let buffer = LogRingBuffer(serviceId: "dotenv-fresh")
        let adapter = CommandAdapter(
            shellEnv: ShellEnv(path: "/usr/bin:/bin"),
            logBufferProvider: { _ in buffer },
            onStateChange: { _ in },
            onRuntimeRecordChange: { _, _ in }
        )

        let service = ServiceDefinition(
            id: "dotenv-fresh",
            name: "DotEnvFresh",
            type: .command,
            spec: .command(CommandSpec(
                shellCommand: #"echo "VAL=$GREETING""#,
                cwd: cwd.path,
                envFile: ".env"
            ))
        )

        _ = try await adapter.start(service: service)
        try? await Task.sleep(nanoseconds: 400_000_000)

        let firstLines = await buffer.snapshot().filter { $0.stream == .stdout }.map(\.text)
        #expect(firstLines.contains("VAL=first-run"))

        try Data("GREETING=second-run\n".utf8).write(to: envURL)
        _ = try await adapter.start(service: service)
        try? await Task.sleep(nanoseconds: 400_000_000)

        let secondLines = await buffer.snapshot().filter { $0.stream == .stdout }.map(\.text)
        #expect(secondLines.contains("VAL=second-run"))
    }

    @Test("Missing or malformed linked .env aborts start with secret-safe error state")
    func missingOrMalformedEnvFileAbortsStart() async throws {
        let cwd = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: cwd) }

        let adapter = CommandAdapter(
            shellEnv: ShellEnv(path: "/usr/bin:/bin"),
            logBufferProvider: { LogRingBuffer(serviceId: $0) },
            onStateChange: { _ in },
            onRuntimeRecordChange: { _, _ in }
        )

        // Missing file
        let missingSvc = ServiceDefinition(
            id: "missing-env",
            name: "MissingEnv",
            type: .command,
            spec: .command(CommandSpec(shellCommand: "echo hi", cwd: cwd.path, envFile: ".env.missing"))
        )
        do {
            _ = try await adapter.start(service: missingSvc)
            Issue.record("Expected ERR_VALIDATION for missing .env")
        } catch let error as IPCErrorPayload {
            #expect(error.code == .validation)
        }
        let missingState = await adapter.inspect(service: missingSvc)
        #expect(missingState.status == .error)
        #expect(missingState.errorMessage?.contains(".env.missing") == true)

        // Malformed file with synthetic dummy secret (not a real credential).
        let dummySecret = ["tok", "fake", "cmd", "0002"].joined(separator: "-") // ggignore
        let badURL = cwd.appendingPathComponent(".env.bad")
        try Data("SECRET=\"\(dummySecret)\n".utf8).write(to: badURL)

        let badSvc = ServiceDefinition(
            id: "bad-env",
            name: "BadEnv",
            type: .command,
            spec: .command(CommandSpec(shellCommand: "echo hi", cwd: cwd.path, envFile: ".env.bad"))
        )
        do {
            _ = try await adapter.start(service: badSvc)
            Issue.record("Expected ERR_VALIDATION for malformed .env")
        } catch let error as IPCErrorPayload {
            #expect(error.code == .validation)
            #expect(!error.message.contains(dummySecret))
        }
        let badState = await adapter.inspect(service: badSvc)
        #expect(badState.status == .error)
        #expect(badState.errorMessage?.contains(dummySecret) == false)
    }

    @Test("Rejects hand-edited mutual exclusion and whitespace-only envFile on start")
    func rejectsMutualExclusionAndWhitespaceEnvFile() async throws {
        let cwd = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: cwd) }

        let envURL = cwd.appendingPathComponent(".env")
        try Data("A=1\n".utf8).write(to: envURL)

        let adapter = CommandAdapter(
            shellEnv: ShellEnv(path: "/usr/bin:/bin"),
            logBufferProvider: { LogRingBuffer(serviceId: $0) },
            onStateChange: { _ in },
            onRuntimeRecordChange: { _, _ in }
        )

        let bothSvc = ServiceDefinition(
            id: "both-env",
            name: "BothEnv",
            type: .command,
            spec: .command(CommandSpec(
                shellCommand: "echo hi",
                cwd: cwd.path,
                env: ["INLINE": "1"],
                envFile: ".env"
            ))
        )
        do {
            _ = try await adapter.start(service: bothSvc)
            Issue.record("Expected ERR_VALIDATION for env + envFile")
        } catch let error as IPCErrorPayload {
            #expect(error.code == .validation)
        }
        #expect(await adapter.inspect(service: bothSvc).status == .error)

        let wsSvc = ServiceDefinition(
            id: "ws-env",
            name: "WsEnv",
            type: .command,
            spec: .command(CommandSpec(
                shellCommand: "echo hi",
                cwd: cwd.path,
                envFile: "   \t  "
            ))
        )
        do {
            _ = try await adapter.start(service: wsSvc)
            Issue.record("Expected ERR_VALIDATION for whitespace envFile")
        } catch let error as IPCErrorPayload {
            #expect(error.code == .validation)
        }
        #expect(await adapter.inspect(service: wsSvc).status == .error)
    }

    @Test("Structured mode resolves executable against custom PATH override and fails bare lookup on empty PATH")
    func structuredModePathOverride() async throws {
        let cwd = try makeTempDir()
        let customBin = cwd.appendingPathComponent("custom-bin", isDirectory: true)
        try FileManager.default.createDirectory(at: customBin, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: cwd) }

        let toolURL = customBin.appendingPathComponent("custom-hello")
        try Data("#!/bin/sh\necho \"hello-from-override\"\n".utf8).write(to: toolURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: toolURL.path)

        let buffer = LogRingBuffer(serviceId: "path-ovr")
        let adapter = CommandAdapter(
            shellEnv: ShellEnv(path: "/usr/bin:/bin"),
            logBufferProvider: { _ in buffer },
            onStateChange: { _ in },
            onRuntimeRecordChange: { _, _ in }
        )

        // Custom PATH via inline env resolves bare executable not in shellEnv.path.
        let inlinePathSvc = ServiceDefinition(
            id: "path-ovr",
            name: "PathOvr",
            type: .command,
            spec: .command(CommandSpec(
                executable: "custom-hello",
                cwd: cwd.path,
                env: ["PATH": customBin.path]
            ))
        )
        _ = try await adapter.start(service: inlinePathSvc)
        try? await Task.sleep(nanoseconds: 400_000_000)
        let lines = await buffer.snapshot().filter { $0.stream == .stdout }.map(\.text)
        #expect(lines.contains("hello-from-override"))

        // Explicit empty PATH fails bare executable lookup even for /bin/echo.
        let emptyPathSvc = ServiceDefinition(
            id: "empty-path",
            name: "EmptyPath",
            type: .command,
            spec: .command(CommandSpec(
                executable: "echo",
                args: ["nope"],
                cwd: cwd.path,
                env: ["PATH": ""]
            ))
        )
        do {
            _ = try await adapter.start(service: emptyPathSvc)
            Issue.record("Expected ERR_ADAPTER_UNAVAILABLE for empty PATH")
        } catch let error as IPCErrorPayload {
            #expect(error.code == .adapterUnavailable)
            #expect(error.message.contains("Executable not found in PATH: echo"))
            #expect(error.message.contains("PATH"))
        }
        #expect(await adapter.inspect(service: emptyPathSvc).status == .error)
    }
}
