import Darwin
import Foundation
import Testing
import ToolDockCore
@testable import tooldockd

@Suite("ConfigStoreTests")
struct ConfigStoreTests {
    private func makeTempPaths() throws -> (URL, ToolDockPaths) {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("tooldock-cfg-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return (base, ToolDockPaths(baseDirectory: base))
    }

    private func posixMode(of url: URL) throws -> Int {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let number = try #require(attrs[.posixPermissions] as? NSNumber)
        return number.intValue & 0o777
    }

    @Test("Initializes missing config with 0700 dir and 0600 file permissions")
    func missingFileInitializationAndPermissions() async throws {
        let (base, paths) = try makeTempPaths()
        defer { try? FileManager.default.removeItem(at: base) }

        let store = ConfigStore(paths: paths)
        let loaded = try await store.loadConfig()

        #expect(loaded == ConfigFile())
        #expect(FileManager.default.fileExists(atPath: paths.configFile.path))
        #expect(try posixMode(of: paths.appSupportDirectory) == 0o700)
        #expect(try posixMode(of: paths.configFile) == 0o600)
    }

    @Test("Atomically writes config, runtime state, and widget snapshot with 0600")
    func atomicWrites() async throws {
        let (base, paths) = try makeTempPaths()
        defer { try? FileManager.default.removeItem(at: base) }

        let store = ConfigStore(paths: paths)
        let service = ServiceDefinition(
            id: "api",
            name: "API",
            type: .ollama,
            autoStart: true,
            port: 11434,
            spec: .ollama(OllamaSpec())
        )
        let config = ConfigFile(
            settings: AppSettings(autoStopPodmanMachineWhenIdle: true, podmanMachineName: "dev-vm"),
            services: [service]
        )
        try await store.saveConfig(config)
        let roundTrip = try await store.loadConfig()
        #expect(roundTrip == config)
        #expect(try posixMode(of: paths.configFile) == 0o600)

        let rt = RuntimeStateFile(
            bootTimeTvSec: 123456,
            records: [RuntimeStateRecord(serviceId: "api", pgid: 42, startTimeTvSec: 123459)]
        )
        try await store.saveRuntimeState(rt)
        let rtRoundTrip = try await store.loadRuntimeState()
        #expect(rtRoundTrip == rt)
        #expect(try posixMode(of: paths.runtimeStateFile) == 0o600)

        let snap = WidgetSnapshot(
            podmanMachineState: .running,
            services: [WidgetServiceEntry(id: "api", name: "API", type: .ollama, status: .running, autoStart: true, port: 11434)]
        )
        try await store.saveWidgetSnapshot(snap)
        #expect(try posixMode(of: paths.widgetSnapshotFile) == 0o600)

        // Ensure no leftover .tmp files remain.
        let siblings = try FileManager.default.contentsOfDirectory(atPath: paths.appSupportDirectory.path)
        #expect(siblings.allSatisfy { !$0.contains(".tmp.") })
    }

    @Test("Preserves malformed JSON as .bak and reinitializes empty v1 config")
    func malformedJSONBackup() async throws {
        let (base, paths) = try makeTempPaths()
        defer { try? FileManager.default.removeItem(at: base) }

        let store = ConfigStore(paths: paths)
        try await store.ensureDirectories()
        let broken = Data("{ not valid json".utf8)
        try broken.write(to: paths.configFile)

        let loaded = try await store.loadConfig()
        #expect(loaded == ConfigFile())

        let backupURL = paths.configFile.appendingPathExtension("bak")
        #expect(FileManager.default.fileExists(atPath: backupURL.path))
        #expect(try Data(contentsOf: backupURL) == broken)
        #expect(try posixMode(of: backupURL) == 0o600)
        #expect(try posixMode(of: paths.configFile) == 0o600)
    }

    @Test("DaemonLogManager rotates log file exceeding maxBytes with 0600 permissions")
    func daemonLogRotation() throws {
        let (base, paths) = try makeTempPaths()
        defer { try? FileManager.default.removeItem(at: base) }

        try DaemonLogManager.ensureLogsDirectory(paths: paths)
        #expect(try posixMode(of: paths.logsDirectory) == 0o700)

        let payload = Data(repeating: 0x41, count: 200)
        try payload.write(to: paths.daemonLogFile)

        let rotated = DaemonLogManager.rotateIfNeeded(paths: paths, maxBytes: 100, reopenStdio: false)
        #expect(rotated == true)
        #expect(FileManager.default.fileExists(atPath: paths.daemonLogRotatedFile.path))
        #expect(try Data(contentsOf: paths.daemonLogRotatedFile) == payload)
        #expect(try posixMode(of: paths.daemonLogRotatedFile) == 0o600)
        #expect(try posixMode(of: paths.daemonLogFile) == 0o600)

        // Small fresh log should not rotate again.
        let rotatedAgain = DaemonLogManager.rotateIfNeeded(paths: paths, maxBytes: 100, reopenStdio: false)
        #expect(rotatedAgain == false)
    }
}
