import Darwin
import Foundation
import ToolDockCore

public actor CommandAdapter: CommandAdapterProtocol {
    private final class ManagedProcess: @unchecked Sendable {
        let serviceId: String
        let pid: pid_t
        let pgid: pid_t
        let startTimeTvSec: UInt64
        let startedAt: String

        private let lock = NSLock()
        private var _intentionalStop = false
        private var _finished = false
        private var _stdoutDone = false
        private var _stderrDone = false
        private var _exitState: ServiceState?
        private var _waiters: [CheckedContinuation<ServiceState, Never>] = []

        init(serviceId: String, spawned: SpawnedProcess, startedAt: String) {
            self.serviceId = serviceId
            self.pid = spawned.pid
            self.pgid = spawned.pgid
            self.startTimeTvSec = spawned.startTimeTvSec
            self.startedAt = startedAt
        }

        var isIntentionalStop: Bool {
            lock.lock(); defer { lock.unlock() }
            return _intentionalStop
        }

        var isFinished: Bool {
            lock.lock(); defer { lock.unlock() }
            return _finished
        }

        var exitState: ServiceState? {
            lock.lock(); defer { lock.unlock() }
            return _exitState
        }

        func markIntentionalStop() {
            lock.lock()
            _intentionalStop = true
            lock.unlock()
        }

        func markStreamDone(stdout: Bool) {
            lock.lock()
            if stdout { _stdoutDone = true } else { _stderrDone = true }
            lock.unlock()
        }

        func streamsDone() -> Bool {
            lock.lock(); defer { lock.unlock() }
            return _stdoutDone && _stderrDone
        }

        func complete(with state: ServiceState) {
            lock.lock()
            _finished = true
            _exitState = state
            let continuations = _waiters
            _waiters.removeAll()
            lock.unlock()
            for cont in continuations {
                cont.resume(returning: state)
            }
        }

        func waitForExit() async -> ServiceState {
            await withCheckedContinuation { continuation in
                lock.lock()
                if let state = _exitState {
                    lock.unlock()
                    continuation.resume(returning: state)
                    return
                }
                _waiters.append(continuation)
                lock.unlock()
            }
        }
    }

    private let shellEnv: ShellEnv
    private let homeDirectory: String
    private let stopGracePeriod: TimeInterval
    private let logBufferProvider: @Sendable (String) async -> LogRingBuffer
    private let onStateChange: @Sendable (ServiceState) async -> Void
    private let onRuntimeRecordChange: @Sendable (String, RuntimeStateRecord?) async -> Void

    private var processes: [String: ManagedProcess] = [:]
    private var lastStates: [String: ServiceState] = [:]

    public init(
        shellEnv: ShellEnv,
        homeDirectory: String = NSHomeDirectory(),
        stopGracePeriod: TimeInterval = 5.0,
        logBufferProvider: @escaping @Sendable (String) async -> LogRingBuffer,
        onStateChange: @escaping @Sendable (ServiceState) async -> Void,
        onRuntimeRecordChange: @escaping @Sendable (String, RuntimeStateRecord?) async -> Void
    ) {
        self.shellEnv = shellEnv
        self.homeDirectory = homeDirectory
        self.stopGracePeriod = stopGracePeriod
        self.logBufferProvider = logBufferProvider
        self.onStateChange = onStateChange
        self.onRuntimeRecordChange = onRuntimeRecordChange
    }

    public func start(service: ServiceDefinition) async throws -> ServiceState {
        guard case .command(let spec) = service.spec else {
            throw IPCErrorPayload(code: .validation, message: "Service '\(service.id)' is not a command service")
        }

        if let existing = processes[service.id], !existing.isFinished {
            return ServiceState(
                serviceId: service.id,
                status: .running,
                pid: existing.pid,
                startedAt: existing.startedAt
            )
        }

        if spec.envFile != nil && spec.trimmedEnvFile == nil {
            let message = "Command service '\(service.id)' envFile must not be empty when set"
            let errState = ServiceState(
                serviceId: service.id,
                status: .error,
                errorMessage: message
            )
            lastStates[service.id] = errState
            throw IPCErrorPayload(code: .validation, message: message)
        }

        if !spec.env.isEmpty && spec.hasEnvFile {
            let message = "Command service '\(service.id)' cannot set both inline env and envFile"
            let errState = ServiceState(
                serviceId: service.id,
                status: .error,
                errorMessage: message
            )
            lastStates[service.id] = errState
            throw IPCErrorPayload(code: .validation, message: message)
        }

        let overrides: [String: String]
        if let envFile = spec.trimmedEnvFile {
            let envFilePath = ToolDockPaths.resolveEnvFilePath(
                envFile,
                cwd: spec.cwd,
                homeDirectory: homeDirectory
            )
            do {
                overrides = try DotEnvLoader.loadAndParse(
                    path: envFilePath,
                    displayPath: envFile
                )
            } catch let error as DotEnvError {
                let errState = ServiceState(
                    serviceId: service.id,
                    status: .error,
                    errorMessage: error.localizedDescription
                )
                lastStates[service.id] = errState
                throw IPCErrorPayload(code: .validation, message: error.localizedDescription)
            }
        } else {
            overrides = spec.env
        }

        let env = shellEnv.mergedEnvironment(overrides: overrides)

        let executable: String
        let args: [String]
        if let shellCommand = spec.shellCommand {
            // Pass raw shell command directly via argv with zero quote interpolation.
            executable = "/bin/zsh"
            args = ["-lc", shellCommand]
        } else if let rawExecutable = spec.executable {
            let pathOverride = overrides["PATH"]
            guard let resolved = shellEnv.resolveExecutable(rawExecutable, pathOverride: pathOverride) else {
                let note = pathOverride != nil ? " (using overridden PATH)" : ""
                let message = "Executable not found in PATH: \(rawExecutable)\(note)"
                let errState = ServiceState(
                    serviceId: service.id,
                    status: .error,
                    errorMessage: message
                )
                lastStates[service.id] = errState
                throw IPCErrorPayload(
                    code: .adapterUnavailable,
                    message: message
                )
            }
            executable = resolved
            args = spec.args
        } else {
            throw IPCErrorPayload(
                code: .validation,
                message: "Command service '\(service.id)' must specify shellCommand or executable"
            )
        }

        let expandedCwd = ToolDockPaths.expandTilde(in: spec.cwd, homeDirectory: homeDirectory)

        let spawned: SpawnedProcess
        do {
            spawned = try ProcessHelpers.spawn(
                executable: executable,
                args: args,
                cwd: expandedCwd,
                environment: env
            )
        } catch let error as SpawnError {
            let code: IPCErrorCode
            switch error {
            case .executableNotFound:
                code = .adapterUnavailable
            case .workingDirectoryInvalid:
                code = .validation
            case .pipeFailed, .spawnFailed:
                code = .internal
            }
            let errState = ServiceState(
                serviceId: service.id,
                status: .error,
                errorMessage: error.localizedDescription
            )
            lastStates[service.id] = errState
            throw IPCErrorPayload(code: code, message: error.localizedDescription)
        }

        let startedAt = ISO8601Timestamp.now()
        let managed = ManagedProcess(serviceId: service.id, spawned: spawned, startedAt: startedAt)
        processes[service.id] = managed

        let runningState = ServiceState(
            serviceId: service.id,
            status: .running,
            pid: spawned.pid,
            startedAt: startedAt,
            external: false
        )
        lastStates[service.id] = runningState

        let record = RuntimeStateRecord(
            serviceId: service.id,
            pgid: spawned.pgid,
            startTimeTvSec: spawned.startTimeTvSec
        )
        await onRuntimeRecordChange(service.id, record)

        let buffer = await logBufferProvider(service.id)
        startPipeReader(fd: spawned.stdoutFD, stream: .stdout, managed: managed, buffer: buffer)
        startPipeReader(fd: spawned.stderrFD, stream: .stderr, managed: managed, buffer: buffer)
        startExitWaiter(managed: managed)

        if let exitState = managed.exitState {
            return exitState
        }
        return runningState
    }

    public func stop(service: ServiceDefinition) async throws -> ServiceState {
        guard let managed = processes[service.id], !managed.isFinished else {
            let state = ServiceState.stopped(serviceId: service.id, exitCode: lastStates[service.id]?.exitCode)
            lastStates[service.id] = state
            return state
        }

        managed.markIntentionalStop()
        await ProcessHelpers.terminateProcessGroup(pgid: managed.pgid, gracePeriod: stopGracePeriod)
        let finalState = await managed.waitForExit()
        lastStates[service.id] = finalState
        if processes[service.id] === managed {
            processes.removeValue(forKey: service.id)
        }
        return finalState
    }

    public func restart(service: ServiceDefinition) async throws -> ServiceState {
        if let managed = processes[service.id], !managed.isFinished {
            _ = try await stop(service: service)
        }
        return try await start(service: service)
    }

    public func inspect(service: ServiceDefinition) async -> ServiceState {
        if let managed = processes[service.id], !managed.isFinished {
            return ServiceState(
                serviceId: service.id,
                status: .running,
                pid: managed.pid,
                startedAt: managed.startedAt,
                external: false
            )
        }
        return lastStates[service.id] ?? .stopped(serviceId: service.id)
    }

    public func stopAllManaged(gracePeriod: TimeInterval = 5.0) async {
        let active = Array(processes.values).filter { !$0.isFinished }
        guard !active.isEmpty else { return }

        await withTaskGroup(of: Void.self) { group in
            for managed in active {
                group.addTask {
                    managed.markIntentionalStop()
                    await ProcessHelpers.terminateProcessGroup(pgid: managed.pgid, gracePeriod: gracePeriod)
                    let finalState = await managed.waitForExit()
                    await self.recordStoppedProcess(managed, state: finalState)
                }
            }
        }
    }

    private func recordStoppedProcess(_ managed: ManagedProcess, state: ServiceState) {
        lastStates[managed.serviceId] = state
        if processes[managed.serviceId] === managed {
            processes.removeValue(forKey: managed.serviceId)
        }
    }

    private func startPipeReader(
        fd: Int32,
        stream: LogStream,
        managed: ManagedProcess,
        buffer: LogRingBuffer
    ) {
        let isStdout = (stream == .stdout)
        DispatchQueue.global(qos: .utility).async {
            defer {
                _ = Darwin.close(fd)
                managed.markStreamDone(stdout: isStdout)
            }

            var splitter = StreamLineSplitter()
            var readBuf = [UInt8](repeating: 0, count: 8_192)
            let semaphore = DispatchSemaphore(value: 0)

            while true {
                let count = readBuf.withUnsafeMutableBytes { rawBuf -> Int in
                    guard let base = rawBuf.baseAddress else { return 0 }
                    return Darwin.read(fd, base, rawBuf.count)
                }

                if count > 0 {
                    let chunk = Data(bytes: readBuf, count: count)
                    let lines = splitter.consume(chunk)
                    if !lines.isEmpty {
                        // Preserve per-pipe ordering by awaiting each batch append.
                        Task {
                            for line in lines {
                                await buffer.append(stream: stream, text: line)
                            }
                            semaphore.signal()
                        }
                        semaphore.wait()
                    }
                } else if count == 0 {
                    if let tail = splitter.flush() {
                        Task {
                            await buffer.append(stream: stream, text: tail)
                            semaphore.signal()
                        }
                        semaphore.wait()
                    }
                    break
                } else {
                    let err = errno
                    if err == EINTR { continue }
                    break
                }
            }
        }
    }

    private func startExitWaiter(managed: ManagedProcess) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var status: Int32 = 0
            while true {
                let waited = Darwin.waitpid(managed.pid, &status, 0)
                if waited == managed.pid {
                    break
                }
                if waited == -1 && errno == EINTR {
                    continue
                }
                break
            }

            // Allow stdout/stderr pipe readers to flush tail lines before emitting terminal state.
            let drainDeadline = Date().addingTimeInterval(0.5)
            while !managed.streamsDone() && Date() < drainDeadline {
                Thread.sleep(forTimeInterval: 0.01)
            }

            let decoded = ProcessHelpers.decodeWaitStatus(status)
            let intentional = managed.isIntentionalStop

            let finalState: ServiceState
            if intentional && (decoded.exitCode == 0 || decoded.signal == SIGTERM || decoded.signal == SIGKILL) {
                finalState = ServiceState(
                    serviceId: managed.serviceId,
                    status: .stopped,
                    exitCode: decoded.signal != nil ? 0 : decoded.exitCode
                )
            } else {
                let message: String
                if let sig = decoded.signal {
                    message = intentional
                        ? "Process terminated with signal \(sig) during stop"
                        : "Process terminated unexpectedly by signal \(sig)"
                } else {
                    message = intentional
                        ? "Process exited with non-zero code \(decoded.exitCode) during stop"
                        : "Process exited unexpectedly with code \(decoded.exitCode)"
                }
                finalState = ServiceState(
                    serviceId: managed.serviceId,
                    status: .error,
                    exitCode: decoded.exitCode,
                    errorMessage: message
                )
            }

            let doneSemaphore = DispatchSemaphore(value: 0)
            Task {
                await self?.handleManagedExit(managed, state: finalState)
                doneSemaphore.signal()
            }
            doneSemaphore.wait()
            managed.complete(with: finalState)
        }
    }

    private func handleManagedExit(_ managed: ManagedProcess, state: ServiceState) async {
        let wasIntentional = managed.isIntentionalStop
        if processes[managed.serviceId] === managed {
            processes.removeValue(forKey: managed.serviceId)
        }
        lastStates[managed.serviceId] = state
        await onRuntimeRecordChange(managed.serviceId, nil)

        // When stop() was called explicitly, Supervisor emits the terminal state after stop() returns.
        if !wasIntentional {
            await onStateChange(state)
        }
    }
}
