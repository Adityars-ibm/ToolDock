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
}
