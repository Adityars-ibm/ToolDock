import Darwin
import Foundation
import ToolDockCore

// Ignore SIGPIPE globally so broken client sockets or child pipes never crash the daemon.
signal(SIGPIPE, SIG_IGN)

private final class DaemonRuntimeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _didBeginShutdown = false
    var supervisor: Supervisor?
    var activeServer: IPCServer?
    var sigTermSource: DispatchSourceSignal?
    var sigIntSource: DispatchSourceSignal?

    func tryBeginShutdown() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if _didBeginShutdown { return false }
        _didBeginShutdown = true
        return true
    }
}

private func runDaemon() -> Never {
    // 1. Resolve paths via code-signing entitlements (`com.apple.security.application-groups[0]`).
    let paths: ToolDockPaths
    do {
        paths = try ToolDockPaths.live()
    } catch {
        fputs("[tooldockd] Fatal: \(error.localizedDescription)\n", stderr)
        exit(1)
    }

    // 2. Create ~/Library/Logs/ToolDock/ (0700), rotate > 5 MB, open tooldockd.log (0600), dup2 stdout/stderr.
    do {
        try DaemonLogManager.ensureLogsDirectory(paths: paths)
        _ = DaemonLogManager.rotateIfNeeded(paths: paths, reopenStdio: false)
        try DaemonLogManager.openAndRedirectStdio(paths: paths)
    } catch {
        fputs("[tooldockd] Fatal log setup error: \(error.localizedDescription)\n", stderr)
        exit(1)
    }

    fputs("[tooldockd] Starting (socket: \(paths.socketPath))\n", stderr)

    // 3. Fail fast if socket path >= 104 bytes (ENAMETOOLONG).
    do {
        _ = try paths.validatedSocketPath()
    } catch {
        fputs("[tooldockd] Fatal socket path error: \(error.localizedDescription)\n", stderr)
        exit(1)
    }

    let semaphore = DispatchSemaphore(value: 0)
    let box = DaemonRuntimeBox()

    Task {
        do {
            // 4. Create App Support (0700) and load services.json (0600).
            let configStore = ConfigStore(paths: paths)
            try await configStore.ensureDirectories()
            let initialConfig = try await configStore.loadConfig()

            // 5. Capture login shell PATH once at startup.
            let shellEnv = ShellEnv.load()
            fputs("[tooldockd] Captured PATH (\(shellEnv.path.count) chars)\n", stderr)

            // 6. Wire adapters + supervisor.
            let commandAdapter = CommandAdapter(
                shellEnv: shellEnv,
                logBufferProvider: { serviceId in
                    guard let sup = box.supervisor else { return LogRingBuffer(serviceId: serviceId) }
                    return await sup.logBuffer(for: serviceId)
                },
                onStateChange: { state in
                    await box.supervisor?.handleAdapterStateChange(state)
                },
                onRuntimeRecordChange: { serviceId, record in
                    await box.supervisor?.handleRuntimeRecordChange(serviceId: serviceId, record: record)
                }
            )

            let podmanAdapter = PodmanAdapter(
                shellEnv: shellEnv,
                settingsProvider: {
                    await box.supervisor?.currentSettings() ?? initialConfig.settings
                },
                logBufferProvider: { serviceId in
                    guard let sup = box.supervisor else { return LogRingBuffer(serviceId: serviceId) }
                    return await sup.logBuffer(for: serviceId)
                },
                onStateChange: { state in
                    await box.supervisor?.handleAdapterStateChange(state)
                },
                onMachineStateChange: { machineState in
                    await box.supervisor?.handlePodmanMachineStateChange(machineState)
                }
            )

            let ollamaAdapter = OllamaAdapter(
                shellEnv: shellEnv,
                paths: paths,
                logBufferProvider: { serviceId in
                    guard let sup = box.supervisor else { return LogRingBuffer(serviceId: serviceId) }
                    return await sup.logBuffer(for: serviceId)
                },
                onStateChange: { state in
                    await box.supervisor?.handleAdapterStateChange(state)
                },
                onRuntimeRecordChange: { serviceId, record in
                    await box.supervisor?.handleRuntimeRecordChange(serviceId: serviceId, record: record)
                },
                onPullProgress: { event in
                    await box.supervisor?.handleOllamaPullProgress(event)
                }
            )

            let supervisor = Supervisor(
                paths: paths,
                configStore: configStore,
                initialConfig: initialConfig,
                commandAdapter: commandAdapter,
                podmanAdapter: podmanAdapter,
                ollamaAdapter: ollamaAdapter
            )
            box.supervisor = supervisor

            // 7. Bind IPC socket (probe/unlink stale, chmod 0600).
            let server = IPCServer(socketPath: paths.socketPath, supervisor: supervisor)
            await supervisor.setEventHandlers(
                onBroadcastEvent: { envelope in
                    server.broadcast(envelope)
                },
                onClientLogEvent: { clientID, entry in
                    if let envelope = try? IPCEnvelope.event(name: .logLine, payload: entry) {
                        server.sendEvent(envelope, to: clientID)
                    }
                }
            )
            try server.start()
            box.activeServer = server
            fputs("[tooldockd] IPC server listening at \(paths.socketPath)\n", stderr)

            // 8. Install SIGTERM/SIGINT graceful shutdown handlers on a dedicated queue
            //    (NOT `.main`, which is blocked by `semaphore.wait()`).
            let signalQueue = DispatchQueue(label: "com.tooldock.daemon.signals")
            let shutdownOnce: @Sendable () -> Void = {
                guard box.tryBeginShutdown() else { return }
                Task {
                    fputs("[tooldockd] Shutting down gracefully...\n", stderr)
                    await supervisor.shutdown()
                    server.stop()
                    semaphore.signal()
                }
            }

            signal(SIGTERM, SIG_IGN)
            let termSrc = DispatchSource.makeSignalSource(signal: SIGTERM, queue: signalQueue)
            termSrc.setEventHandler(handler: shutdownOnce)
            termSrc.resume()
            box.sigTermSource = termSrc

            signal(SIGINT, SIG_IGN)
            let intSrc = DispatchSource.makeSignalSource(signal: SIGINT, queue: signalQueue)
            intSrc.setEventHandler(handler: shutdownOnce)
            intSrc.resume()
            box.sigIntSource = intSrc

            // 9. Crash-orphan recovery, login auto-start, and 30s reconciliation loop.
            await supervisor.cleanupOrphans()
            await supervisor.startAutoStartServices()
            await supervisor.startReconciliationLoop()
            fputs("[tooldockd] Ready\n", stderr)
        } catch {
            fputs("[tooldockd] Fatal startup error: \(error.localizedDescription)\n", stderr)
            box.activeServer?.stop()
            _ = box.sigTermSource
            _ = box.sigIntSource
            exit(1)
        }
    }

    semaphore.wait()
    box.activeServer?.stop()
    _ = box.sigTermSource
    _ = box.sigIntSource
    fputs("[tooldockd] Exited cleanly\n", stderr)
    exit(0)
}

runDaemon()
