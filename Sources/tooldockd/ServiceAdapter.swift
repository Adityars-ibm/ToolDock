import Darwin
import Foundation
import ToolDockCore

// MARK: - Service Adapter Protocols

public protocol ServiceAdapter: Sendable {
    func start(service: ServiceDefinition) async throws -> ServiceState
    func stop(service: ServiceDefinition) async throws -> ServiceState
    func restart(service: ServiceDefinition) async throws -> ServiceState
    func inspect(service: ServiceDefinition) async -> ServiceState
    func startLogStream(service: ServiceDefinition) async
    func stopLogStream(service: ServiceDefinition) async
}

public extension ServiceAdapter {
    func startLogStream(service: ServiceDefinition) async {}
    func stopLogStream(service: ServiceDefinition) async {}
}

public protocol PodmanAdapterProtocol: ServiceAdapter {
    func machineState() async -> PodmanMachineState
    func discoverContainers() async throws -> DiscoverPodmanContainersResponse
    func inspectContainer(service: ServiceDefinition) async throws -> ContainerInspectResponse
    func startMachine() async throws -> PodmanMachineState
    func stopMachine() async throws -> PodmanMachineState
    func reconcile(services: [ServiceDefinition]) async -> [ServiceState]
}

public protocol OllamaAdapterProtocol: ServiceAdapter {
    func loadedModels(service: ServiceDefinition) async throws -> [LoadedOllamaModel]
    func installedModels(service: ServiceDefinition) async throws -> [InstalledOllamaModel]
    func pullModel(service: ServiceDefinition, model: String) async throws -> OllamaPullModelResponse
    func loadModel(service: ServiceDefinition, model: String) async throws
    func unloadModel(service: ServiceDefinition, model: String) async throws
    func deleteModel(service: ServiceDefinition, model: String) async throws
    func stopAllManaged(gracePeriod: TimeInterval) async
}

public protocol CommandAdapterProtocol: ServiceAdapter {
    func stopAllManaged(gracePeriod: TimeInterval) async
}

// MARK: - Spawn Types & Errors

public struct SpawnedProcess: Sendable {
    public let pid: pid_t
    public let pgid: pid_t
    public let startTimeTvSec: UInt64
    public let stdoutFD: Int32
    public let stderrFD: Int32

    public init(pid: pid_t, pgid: pid_t, startTimeTvSec: UInt64, stdoutFD: Int32, stderrFD: Int32) {
        self.pid = pid
        self.pgid = pgid
        self.startTimeTvSec = startTimeTvSec
        self.stdoutFD = stdoutFD
        self.stderrFD = stderrFD
    }
}

public enum SpawnError: Error, Sendable, Equatable, LocalizedError {
    case executableNotFound(String)
    case workingDirectoryInvalid(String)
    case pipeFailed(errno: Int32)
    case spawnFailed(executable: String, errno: Int32, message: String)

    public var errorDescription: String? {
        switch self {
        case .executableNotFound(let name):
            return "Executable not found in PATH: \(name)"
        case .workingDirectoryInvalid(let path):
            return "Working directory is invalid or does not exist: \(path)"
        case .pipeFailed(let code):
            return "Failed to create stdio pipes (errno \(code): \(String(cString: strerror(code))))"
        case .spawnFailed(let executable, let code, let message):
            return "posix_spawn failed for '\(executable)' (errno \(code): \(message))"
        }
    }
}

// MARK: - Process & Darwin Helpers

public enum ProcessHelpers {
    /// Returns the kernel boot time `tv_sec` from `sysctlbyname("kern.boottime")`.
    public static func currentBootTimeTvSec() -> UInt64? {
        var boottime = timeval()
        var size = MemoryLayout<timeval>.size
        let result = sysctlbyname("kern.boottime", &boottime, &size, nil, 0)
        guard result == 0, boottime.tv_sec > 0 else {
            return nil
        }
        return UInt64(boottime.tv_sec)
    }

    /// Returns `pbi_start_tvsec` for `pid` via `proc_pidinfo(..., PROC_PIDTBSDINFO, ...)`.
    public static func processStartTimeTvSec(pid: Int32) -> UInt64? {
        guard pid > 0 else { return nil }
        var info = proc_bsdinfo()
        let expectedSize = Int32(MemoryLayout<proc_bsdinfo>.size)
        let bytes = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, expectedSize)
        guard bytes == expectedSize else { return nil }
        return info.pbi_start_tvsec
    }

    /// Enumerates live PIDs belonging to process group `pgid` via `proc_listpids(PROC_PGRP_ONLY, ...)`.
    public static func pidsInProcessGroup(pgid: Int32) -> [Int32] {
        guard pgid > 0 else { return [] }
        let estimatedBytes = proc_listpids(UInt32(PROC_PGRP_ONLY), UInt32(pgid), nil, 0)
        guard estimatedBytes > 0 else { return [] }

        // Allocate slightly extra headroom for concurrent forks.
        let pidSize = MemoryLayout<Int32>.size
        let capacity = max(16, (Int(estimatedBytes) / pidSize) + 16)
        var pids = [Int32](repeating: 0, count: capacity)
        let actualBytes = pids.withUnsafeMutableBytes { rawBuffer -> Int32 in
            proc_listpids(
                UInt32(PROC_PGRP_ONLY),
                UInt32(pgid),
                rawBuffer.baseAddress,
                Int32(rawBuffer.count)
            )
        }
        guard actualBytes > 0 else { return [] }
        let count = Int(actualBytes) / pidSize
        var seen = Set<Int32>()
        var result: [Int32] = []
        for index in 0..<min(count, pids.count) {
            let pid = pids[index]
            if pid > 0 && seen.insert(pid).inserted {
                result.append(pid)
            }
        }
        return result
    }

    /// Returns true if the process group `pgid` still has live processes reachable by signal 0.
    public static func isProcessGroupAlive(pgid: Int32) -> Bool {
        guard pgid > 0 else { return false }
        if Darwin.kill(-pgid, 0) == 0 {
            return true
        }
        return errno == EPERM
    }

    /// Terminates a process group cleanly: `SIGTERM` -> wait up to `gracePeriod` -> `SIGKILL`.
    public static func terminateProcessGroup(pgid: Int32, gracePeriod: TimeInterval = 5.0) async {
        guard pgid > 0 else { return }

        let termResult = Darwin.kill(-pgid, SIGTERM)
        if termResult != 0 && errno == ESRCH {
            return
        }

        let deadline = Date().addingTimeInterval(max(0, gracePeriod))
        while Date() < deadline {
            if !isProcessGroupAlive(pgid: pgid) {
                return
            }
            try? await Task.sleep(nanoseconds: 50_000_000) // 50ms
        }

        if isProcessGroupAlive(pgid: pgid) {
            _ = Darwin.kill(-pgid, SIGKILL)
            let killDeadline = Date().addingTimeInterval(1.0)
            while Date() < killDeadline {
                if !isProcessGroupAlive(pgid: pgid) {
                    return
                }
                try? await Task.sleep(nanoseconds: 25_000_000)
            }
        }
    }

    /// Spawns a child process atomically in its own process group (`POSIX_SPAWN_SETPGROUP`),
    /// using `posix_spawn_file_actions_addchdir_np` for thread-safe `cwd`, stdin from `/dev/null`,
    /// and dedicated stdout/stderr pipes.
    public static func spawn(
        executable: String,
        args: [String],
        cwd: String?,
        environment: [String: String]
    ) throws -> SpawnedProcess {
        if let cwd {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: cwd, isDirectory: &isDir), isDir.boolValue else {
                throw SpawnError.workingDirectoryInvalid(cwd)
            }
        }

        var stdoutPipe: [Int32] = [-1, -1]
        var stderrPipe: [Int32] = [-1, -1]

        guard Darwin.pipe(&stdoutPipe) == 0 else {
            throw SpawnError.pipeFailed(errno: errno)
        }
        guard Darwin.pipe(&stderrPipe) == 0 else {
            let err = errno
            _ = Darwin.close(stdoutPipe[0])
            _ = Darwin.close(stdoutPipe[1])
            throw SpawnError.pipeFailed(errno: err)
        }

        // Prevent child from inheriting unrelated daemon FDs (such as td.sock).
        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }

        var spawnAttr: posix_spawnattr_t?
        posix_spawnattr_init(&spawnAttr)
        defer { posix_spawnattr_destroy(&spawnAttr) }

        let flags = Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)
        posix_spawnattr_setflags(&spawnAttr, flags)
        posix_spawnattr_setpgroup(&spawnAttr, 0)

        posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&fileActions, stdoutPipe[1], STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&fileActions, stderrPipe[1], STDERR_FILENO)
        posix_spawn_file_actions_addclose(&fileActions, stdoutPipe[0])
        posix_spawn_file_actions_addclose(&fileActions, stdoutPipe[1])
        posix_spawn_file_actions_addclose(&fileActions, stderrPipe[0])
        posix_spawn_file_actions_addclose(&fileActions, stderrPipe[1])

        if let cwd {
            _ = cwd.withCString { cwdPtr in
                posix_spawn_file_actions_addchdir_np(&fileActions, cwdPtr)
            }
        }

        let argvStrings = [executable] + args
        let envStrings = environment.map { "\($0.key)=\($0.value)" }

        var pid: pid_t = 0
        let spawnStatus: Int32 = withCStringArray(argvStrings) { argvPtr in
            withCStringArray(envStrings) { envpPtr in
                executable.withCString { execPtr in
                    posix_spawn(&pid, execPtr, &fileActions, &spawnAttr, argvPtr, envpPtr)
                }
            }
        }

        // Close parent write ends immediately regardless of outcome.
        _ = Darwin.close(stdoutPipe[1])
        _ = Darwin.close(stderrPipe[1])

        guard spawnStatus == 0 else {
            _ = Darwin.close(stdoutPipe[0])
            _ = Darwin.close(stderrPipe[0])
            throw SpawnError.spawnFailed(
                executable: executable,
                errno: spawnStatus,
                message: String(cString: strerror(spawnStatus))
            )
        }

        let startTime = processStartTimeTvSec(pid: pid) ?? UInt64(Date().timeIntervalSince1970)
        return SpawnedProcess(
            pid: pid,
            pgid: pid,
            startTimeTvSec: startTime,
            stdoutFD: stdoutPipe[0],
            stderrFD: stderrPipe[0]
        )
    }

    /// Decodes a POSIX `waitpid` status word without relying on C macros.
    public static func decodeWaitStatus(_ status: Int32) -> (exitCode: Int32, signal: Int32?) {
        let low7 = status & 0x7F
        if low7 == 0 {
            let code = (status >> 8) & 0xFF
            return (code, nil)
        } else if low7 != 0x7F {
            return (128 + low7, low7)
        }
        return (-1, nil)
    }

    private static func withCStringArray<R>(
        _ strings: [String],
        _ body: (UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> R
    ) -> R {
        var cStrings: [UnsafeMutablePointer<CChar>?] = strings.map { strdup($0) }
        cStrings.append(nil)
        defer {
            for ptr in cStrings {
                if let ptr { free(ptr) }
            }
        }
        return cStrings.withUnsafeMutableBufferPointer { buffer in
            body(buffer.baseAddress!)
        }
    }
}

// MARK: - Short-Lived CLI Probe Runner (Foundation.Process)

public struct CLIResult: Sendable, Equatable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String
    public let timedOut: Bool

    public init(exitCode: Int32, stdout: String, stderr: String, timedOut: Bool = false) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
        self.timedOut = timedOut
    }
}

public protocol CLIRunner: Sendable {
    func run(
        executable: String,
        arguments: [String],
        timeout: TimeInterval
    ) async throws -> CLIResult
}

public struct SystemCLIRunner: CLIRunner {
    public init() {}

    public func run(
        executable: String,
        arguments: [String],
        timeout: TimeInterval
    ) async throws -> CLIResult {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: executable)
                process.arguments = arguments
                process.standardInput = FileHandle.nullDevice

                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                process.standardOutput = stdoutPipe
                process.standardError = stderrPipe

                final class Box: @unchecked Sendable {
                    private let lock = NSLock()
                    private var stdoutData = Data()
                    private var stderrData = Data()
                    private var completed = false
                    let done = DispatchSemaphore(value: 0)

                    func appendStdout(_ data: Data) {
                        lock.lock(); stdoutData.append(data); lock.unlock()
                    }
                    func appendStderr(_ data: Data) {
                        lock.lock(); stderrData.append(data); lock.unlock()
                    }
                    func markDone() {
                        lock.lock()
                        let signal = !completed
                        completed = true
                        lock.unlock()
                        if signal { done.signal() }
                    }
                    func snapshot() -> (Data, Data) {
                        lock.lock(); defer { lock.unlock() }
                        return (stdoutData, stderrData)
                    }
                }

                let box = Box()
                process.terminationHandler = { _ in box.markDone() }

                do {
                    try process.run()
                } catch {
                    continuation.resume(throwing: error)
                    return
                }

                let outQueue = DispatchQueue(label: "com.tooldock.cli.stdout")
                let errQueue = DispatchQueue(label: "com.tooldock.cli.stderr")
                let outHandle = stdoutPipe.fileHandleForReading
                let errHandle = stderrPipe.fileHandleForReading

                outQueue.async {
                    while true {
                        let chunk = outHandle.availableData
                        if chunk.isEmpty { break }
                        box.appendStdout(chunk)
                    }
                }
                errQueue.async {
                    while true {
                        let chunk = errHandle.availableData
                        if chunk.isEmpty { break }
                        box.appendStderr(chunk)
                    }
                }

                let waitResult = box.done.wait(timeout: .now() + max(0.05, timeout))
                if waitResult == .timedOut {
                    if process.isRunning {
                        process.terminate()
                        let pid = process.processIdentifier
                        if box.done.wait(timeout: .now() + 0.5) == .timedOut, pid > 0 {
                            _ = Darwin.kill(pid, SIGKILL)
                        }
                    }
                    try? outHandle.close()
                    try? errHandle.close()
                    let (outData, errData) = box.snapshot()
                    continuation.resume(returning: CLIResult(
                        exitCode: -1,
                        stdout: String(decoding: outData, as: UTF8.self),
                        stderr: String(decoding: errData, as: UTF8.self),
                        timedOut: true
                    ))
                    return
                }

                outQueue.sync {}
                errQueue.sync {}
                try? outHandle.close()
                try? errHandle.close()

                let (outData, errData) = box.snapshot()
                continuation.resume(returning: CLIResult(
                    exitCode: process.terminationStatus,
                    stdout: String(decoding: outData, as: UTF8.self),
                    stderr: String(decoding: errData, as: UTF8.self),
                    timedOut: false
                ))
            }
        }
    }
}
