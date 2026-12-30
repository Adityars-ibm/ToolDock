import Darwin
import Foundation
import Testing
@testable import ToolDockCore

@Suite("ToolDockCore Validation, Models, IPC, Paths & Socket Client")
final class ValidationTests {
    private let tempDir: URL

    init() throws {
        // Use a short directory under /tmp so Unix domain sockets fit well under 104 bytes.
        let id = String(UUID().uuidString.prefix(8))
        self.tempDir = URL(fileURLWithPath: "/tmp/tdc-\(id)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: tempDir)
    }

    // MARK: - ConfigFile & Models

    @Test("ConfigFile round-trip matches design doc schema")
    func configFileRoundTripMatchesDesignDocSchema() throws {
        let json = """
        {
          "schemaVersion": 1,
          "settings": {
            "autoStopPodmanMachineWhenIdle": false,
            "podmanMachineName": "podman-machine-default"
          },
          "services": [
            {
              "id": "notes-api",
              "name": "Local Notes API",
              "type": "command",
              "autoStart": true,
              "port": 5050,
              "spec": {
                "shellCommand": null,
                "executable": "/usr/bin/env",
                "args": ["python3", "app.py"],
                "cwd": "~/tools/notes-api",
                "env": {}
              }
            },
            {
              "id": "dev-docs",
              "name": "Dev Docs Server",
              "type": "command",
              "autoStart": true,
              "port": 3000,
              "spec": {
                "shellCommand": "npm run dev",
                "executable": null,
                "args": [],
                "cwd": "~/Projects/internal-docs",
                "env": {}
              }
            },
            {
              "id": "postgres-dev",
              "name": "Dev Postgres",
              "type": "podman",
              "autoStart": true,
              "port": 5432,
              "spec": {
                "containerName": "postgres-dev"
              }
            },
            {
              "id": "ollama",
              "name": "Ollama",
              "type": "ollama",
              "autoStart": false,
              "port": 11434,
              "spec": {
                "host": "127.0.0.1",
                "executablePath": "ollama"
              }
            }
          ]
        }
        """

        let decoded = try JSONDecoder().decode(ConfigFile.self, from: Data(json.utf8))
        #expect(decoded.schemaVersion == 1)
        #expect(decoded.settings.autoStopPodmanMachineWhenIdle == false)
        #expect(decoded.settings.podmanMachineName == "podman-machine-default")
        #expect(decoded.services.count == 4)

        let notes = decoded.services[0]
        #expect(notes.spec.commandSpec?.executable == "/usr/bin/env")
        #expect(notes.spec.commandSpec?.shellCommand == nil)
        #expect(notes.spec.commandSpec?.isStructuredMode == true)
        #expect(notes.spec.commandSpec?.isShellMode == false)
        #expect(notes.spec.commandSpec?.args == ["python3", "app.py"])

        let docs = decoded.services[1]
        #expect(docs.spec.commandSpec?.shellCommand == "npm run dev")
        #expect(docs.spec.commandSpec?.executable == nil)
        #expect(docs.spec.commandSpec?.isShellMode == true)

        let encoded = try JSONEncoder().encode(decoded)
        let redecoded = try JSONDecoder().decode(ConfigFile.self, from: encoded)
        #expect(redecoded == decoded)

        // Ensure explicit null for shellCommand/executable is preserved on encode
        let object = try JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        let services = object?["services"] as? [[String: Any]]
        let notesSpec = services?[0]["spec"] as? [String: Any]
        #expect(notesSpec?.keys.contains("shellCommand") == true)
        #expect(notesSpec?["shellCommand"] is NSNull)
    }

    @Test("RuntimeStateFile and WidgetSnapshot round-trip and widget sorting")
    func runtimeStateFileAndWidgetSnapshotRoundTrip() throws {
        let runtime = RuntimeStateFile(
            bootTimeTvSec: 1_700_000_000,
            records: [
                RuntimeStateRecord(serviceId: "notes-api", pgid: 4242, startTimeTvSec: 1_700_000_123)
            ]
        )
        let runtimeData = try JSONEncoder().encode(runtime)
        #expect(try JSONDecoder().decode(RuntimeStateFile.self, from: runtimeData) == runtime)

        let snapshot = WidgetSnapshot(
            updatedAt: "2026-12-24T09:00:00.000Z",
            podmanMachineState: .running,
            services: [
                WidgetServiceEntry(id: "z-manual", name: "Zebra", type: .command, status: .stopped, autoStart: false, external: false, port: 8001),
                WidgetServiceEntry(id: "b-auto", name: "Beta", type: .podman, status: .stopped, autoStart: true, external: false, port: 5432),
                WidgetServiceEntry(id: "a-auto", name: "Alpha", type: .command, status: .stopped, autoStart: true, external: false, port: 3000),
                WidgetServiceEntry(id: "r-run", name: "Omega", type: .ollama, status: .running, autoStart: false, external: true, port: 11434)
            ]
        )
        let snapData = try JSONEncoder().encode(snapshot)
        let decodedSnap = try JSONDecoder().decode(WidgetSnapshot.self, from: snapData)
        #expect(decodedSnap == snapshot)
        #expect(decodedSnap.hasTransitionalService == false)

        let sorted = decodedSnap.sortedServicesForWidget().map(\.id)
        #expect(sorted == ["r-run", "a-auto", "b-auto", "z-manual"])

        var transitional = snapshot
        transitional.services[0].status = .starting
        #expect(transitional.hasTransitionalService == true)

        let machineTransitional = WidgetSnapshot(podmanMachineState: .stopping, services: [])
        #expect(machineTransitional.hasTransitionalService == true)
    }

    @Test("ISO8601Timestamp formatting and parsing")
    func iso8601TimestampRoundTrip() throws {
        let now = ISO8601Timestamp.now()
        #expect(ISO8601Timestamp.date(from: now) != nil)
        #expect(ISO8601Timestamp.date(from: "2026-12-24T09:00:00Z") != nil)
        #expect(ISO8601Timestamp.date(from: "not-a-date") == nil)
    }

    // MARK: - Validation

    @Test("Rejects unsupported schemaVersion and empty podmanMachineName")
    func schemaVersionAndPodmanMachineValidation() {
        let badSchema = ConfigFile(schemaVersion: 2, settings: AppSettings(podmanMachineName: "   "), services: [])
        let issues = ToolDockValidator.validateConfig(badSchema, checkWorkingDirectoryExists: false)
        #expect(issues.contains { $0.field == "schemaVersion" })
        #expect(issues.contains { $0.field == "settings.podmanMachineName" })
        #expect(throws: ValidationError.self) {
            try ToolDockValidator.assertValidConfig(badSchema, checkWorkingDirectoryExists: false)
        }
    }

    @Test("Slug validation and -2/-3 collision suffix generation")
    func slugValidationAndCollisionSuffixGenerator() {
        #expect(ToolDockValidator.isValidSlug("notes-api-2") == true)
        #expect(ToolDockValidator.isValidSlug("a0") == true)
        #expect(ToolDockValidator.isValidSlug("") == false)
        #expect(ToolDockValidator.isValidSlug("Notes_API") == false)
        #expect(ToolDockValidator.isValidSlug("has space") == false)
        #expect(ToolDockValidator.isValidSlug("bad/slug") == false)

        var existing: Set<String> = []
        let first = ToolDockValidator.generateSlug(from: "Local Notes API!", existingIDs: existing)
        #expect(first == "local-notes-api")
        existing.insert(first)

        let second = ToolDockValidator.generateSlug(from: "Local Notes API!", existingIDs: existing)
        #expect(second == "local-notes-api-2")
        existing.insert(second)

        let third = ToolDockValidator.generateSlug(from: "Local Notes API!", existingIDs: existing)
        #expect(third == "local-notes-api-3")

        let fallback = ToolDockValidator.generateSlug(from: "!!!", existingIDs: [])
        #expect(fallback == "service")
    }

    @Test("Detects duplicate service IDs in ConfigFile")
    func duplicateIDDetection() {
        let svc1 = ServiceDefinition(id: "api", name: "API 1", type: .podman, spec: .podman(PodmanSpec(containerName: "c1")))
        let svc2 = ServiceDefinition(id: "api", name: "API 2", type: .podman, spec: .podman(PodmanSpec(containerName: "c2")))
        let config = ConfigFile(services: [svc1, svc2])
        let issues = ToolDockValidator.validateConfig(config, checkWorkingDirectoryExists: false)
        #expect(issues.contains { $0.field == "services[1].id" && $0.message.contains("Duplicate") })
    }

    @Test("Enforces CommandSpec shellCommand vs executable mutual exclusivity")
    func commandSpecMutualExclusivity() {
        let both = ServiceDefinition(
            id: "both",
            name: "Both",
            type: .command,
            spec: .command(CommandSpec(shellCommand: "echo hi", executable: "/bin/echo", cwd: "/tmp"))
        )
        let bothIssues = ToolDockValidator.validateService(both, checkWorkingDirectoryExists: false)
        #expect(bothIssues.contains { $0.message.contains("mutually exclusive") })

        let neither = ServiceDefinition(
            id: "neither",
            name: "Neither",
            type: .command,
            spec: .command(CommandSpec(cwd: "/tmp"))
        )
        let neitherIssues = ToolDockValidator.validateService(neither, checkWorkingDirectoryExists: false)
        #expect(neitherIssues.contains { $0.message.contains("Either shellCommand or executable") })

        let shellWithArgs = ServiceDefinition(
            id: "shell-args",
            name: "Shell Args",
            type: .command,
            spec: .command(CommandSpec(shellCommand: "npm run dev", args: ["--port", "3000"], cwd: "/tmp"))
        )
        let argsIssues = ToolDockValidator.validateService(shellWithArgs, checkWorkingDirectoryExists: false)
        #expect(argsIssues.contains { $0.field == "spec.args" })

        let blankShell = ServiceDefinition(
            id: "blank-shell",
            name: "Blank Shell",
            type: .command,
            spec: .command(CommandSpec(shellCommand: "   ", cwd: "/tmp"))
        )
        #expect(ToolDockValidator.validateService(blankShell, checkWorkingDirectoryExists: false).contains { $0.field == "spec.shellCommand" })

        let blankExec = ServiceDefinition(
            id: "blank-exec",
            name: "Blank Exec",
            type: .command,
            spec: .command(CommandSpec(executable: "  ", cwd: "/tmp"))
        )
        #expect(ToolDockValidator.validateService(blankExec, checkWorkingDirectoryExists: false).contains { $0.field == "spec.executable" })
    }

    @Test("Expands ~ in cwd and verifies directory existence")
    func cwdTildeExpansionAndDirectoryExistence() throws {
        let projectDir = tempDir.appendingPathComponent("tools/my-app", isDirectory: true)
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)

        let regularFile = tempDir.appendingPathComponent("not-a-dir.txt", isDirectory: false)
        try Data("hi".utf8).write(to: regularFile)

        let valid = ServiceDefinition(
            id: "ok",
            name: "OK",
            type: .command,
            spec: .command(CommandSpec(shellCommand: "echo hi", cwd: "~/tools/my-app"))
        )
        #expect(ToolDockValidator.validateService(valid, homeDirectory: tempDir.path).isEmpty)

        let missing = ServiceDefinition(
            id: "miss",
            name: "Missing",
            type: .command,
            spec: .command(CommandSpec(shellCommand: "echo hi", cwd: "~/tools/missing"))
        )
        #expect(ToolDockValidator.validateService(missing, homeDirectory: tempDir.path).contains { $0.field == "spec.cwd" && $0.message.contains("does not exist") })

        let fileAsDir = ServiceDefinition(
            id: "file",
            name: "File",
            type: .command,
            spec: .command(CommandSpec(shellCommand: "echo hi", cwd: "~/not-a-dir.txt"))
        )
        #expect(ToolDockValidator.validateService(fileAsDir, homeDirectory: tempDir.path).contains { $0.field == "spec.cwd" && $0.message.contains("not a directory") })
    }

    @Test("Validates port bounds 1...65535 and defaults ollama port to 11434")
    func portBoundsAndOllamaDefaultPort() throws {
        for badPort in [0, -1, 65536] {
            let svc = ServiceDefinition(
                id: "svc",
                name: "Svc",
                type: .podman,
                port: badPort,
                spec: .podman(PodmanSpec(containerName: "pg"))
            )
            #expect(ToolDockValidator.validateService(svc, checkWorkingDirectoryExists: false).contains { $0.field == "port" })
        }

        let minPort = ServiceDefinition(id: "p1", name: "P1", type: .podman, port: 1, spec: .podman(PodmanSpec(containerName: "pg")))
        let maxPort = ServiceDefinition(id: "p2", name: "P2", type: .podman, port: 65535, spec: .podman(PodmanSpec(containerName: "pg")))
        #expect(ToolDockValidator.validateService(minPort, checkWorkingDirectoryExists: false).isEmpty)
        #expect(ToolDockValidator.validateService(maxPort, checkWorkingDirectoryExists: false).isEmpty)

        let ollamaInput = ServiceInput(name: "Ollama Local", type: .ollama, port: nil, spec: .ollama(OllamaSpec()))
        let materialized = try ToolDockValidator.prepareNewService(
            ollamaInput,
            existingIDs: ["ollama-local"],
            checkWorkingDirectoryExists: false
        )
        #expect(materialized.id == "ollama-local-2")
        #expect(materialized.port == 11434)

        let dupInput = ServiceInput(id: "ollama-local", name: "Ollama Local", type: .ollama, spec: .ollama(OllamaSpec()))
        #expect(throws: ValidationError.self) {
            try ToolDockValidator.prepareNewService(dupInput, existingIDs: ["ollama-local"], checkWorkingDirectoryExists: false)
        }
    }

    @Test("Detects spec/type mismatch and empty adapter fields")
    func specTypeMismatchAndEmptyAdapterFields() {
        let mismatch = ServiceDefinition(
            id: "bad-type",
            name: "Bad Type",
            type: .command,
            spec: .podman(PodmanSpec(containerName: "pg"))
        )
        #expect(ToolDockValidator.validateService(mismatch, checkWorkingDirectoryExists: false).contains { $0.field == "spec" })

        let emptyPodman = ServiceDefinition(id: "pm", name: "PM", type: .podman, spec: .podman(PodmanSpec(containerName: " ")))
        #expect(ToolDockValidator.validateService(emptyPodman, checkWorkingDirectoryExists: false).contains { $0.field == "spec.containerName" })

        let emptyOllama = ServiceDefinition(id: "ol", name: "OL", type: .ollama, spec: .ollama(OllamaSpec(host: "", executablePath: "")))
        let olIssues = ToolDockValidator.validateService(emptyOllama, checkWorkingDirectoryExists: false)
        #expect(olIssues.contains { $0.field == "spec.host" })
        #expect(olIssues.contains { $0.field == "spec.executablePath" })
    }

    @Test("CommandSpec envFile backward compatibility, omit-on-nil encoding, and zero decode I/O")
    func commandSpecEnvFileCodableCompatibility() throws {
        // Legacy JSON without envFile decodes cleanly with envFile == nil.
        let legacyJSON = """
        {
          "shellCommand": "npm run dev",
          "executable": null,
          "args": [],
          "cwd": "~/app",
          "env": {"PORT": "3000"}
        }
        """
        let legacy = try JSONDecoder().decode(CommandSpec.self, from: Data(legacyJSON.utf8))
        #expect(legacy.envFile == nil)
        #expect(legacy.trimmedEnvFile == nil)
        #expect(legacy.hasEnvFile == false)
        #expect(legacy.env == ["PORT": "3000"])

        // encodeIfPresent omits envFile when nil.
        let encodedNil = try JSONEncoder().encode(legacy)
        let objNil = try JSONSerialization.jsonObject(with: encodedNil) as? [String: Any]
        #expect(objNil?.keys.contains("envFile") == false)

        // Decoding a non-existent envFile performs zero filesystem I/O.
        let missingPath = tempDir.appendingPathComponent("does-not-exist-\(UUID().uuidString).env").path
        let linkedJSON = """
        {
          "shellCommand": "npm run dev",
          "executable": null,
          "args": [],
          "cwd": "\(tempDir.path)",
          "env": {},
          "envFile": "  \(missingPath)  "
        }
        """
        let linked = try JSONDecoder().decode(CommandSpec.self, from: Data(linkedJSON.utf8))
        #expect(linked.envFile == "  \(missingPath)  ")
        #expect(linked.trimmedEnvFile == missingPath)
        #expect(linked.hasEnvFile == true)

        let encodedLinked = try JSONEncoder().encode(linked)
        let objLinked = try JSONSerialization.jsonObject(with: encodedLinked) as? [String: Any]
        #expect(objLinked?["envFile"] as? String == "  \(missingPath)  ")
    }

    @Test("Validates env/envFile mutual exclusion, whitespace/NUL envFile, and secret-free invalid inline keys")
    func commandSpecEnvValidation() {
        // Mutual exclusion between env and envFile.
        let both = ServiceDefinition(
            id: "both-env",
            name: "Both Env",
            type: .command,
            spec: .command(CommandSpec(
                shellCommand: "echo hi",
                cwd: "/tmp",
                env: ["PORT": "3000"],
                envFile: ".env"
            ))
        )
        let bothIssues = ToolDockValidator.validateService(both, checkWorkingDirectoryExists: false)
        #expect(bothIssues.contains { $0.field == "spec" && $0.message.contains("mutually exclusive") })

        // Whitespace-only envFile rejected.
        let whitespaceEnvFile = ServiceDefinition(
            id: "ws-env-file",
            name: "WS Env File",
            type: .command,
            spec: .command(CommandSpec(
                shellCommand: "echo hi",
                cwd: "/tmp",
                envFile: "   \t  "
            ))
        )
        let wsIssues = ToolDockValidator.validateService(whitespaceEnvFile, checkWorkingDirectoryExists: false)
        #expect(wsIssues.contains { $0.field == "spec.envFile" && $0.message.contains("must not be empty") })

        // NUL byte in envFile rejected.
        let nulEnvFile = ServiceDefinition(
            id: "nul-env-file",
            name: "NUL Env File",
            type: .command,
            spec: .command(CommandSpec(
                shellCommand: "echo hi",
                cwd: "/tmp",
                envFile: ".env\0bad"
            ))
        )
        let nulFileIssues = ToolDockValidator.validateService(nulEnvFile, checkWorkingDirectoryExists: false)
        #expect(nulFileIssues.contains { $0.field == "spec.envFile" && $0.message.contains("NUL") })

        // Synthetic dummy test fixture only (not a real credential).
        let dummySecret = ["sk", "fake", "val", "123456"].joined(separator: "-") // ggignore
        let invalidKeyWithEquals = "API_TOKEN=\(dummySecret)" // ggignore
        let badInline = ServiceDefinition(
            id: "bad-inline",
            name: "Bad Inline",
            type: .command,
            spec: .command(CommandSpec(
                shellCommand: "echo hi",
                cwd: "/tmp",
                env: [
                    "A_VALID": "ok",
                    invalidKeyWithEquals: "x",
                    "Z_NUL_VAL": "abc\0def"
                ]
            ))
        )
        let inlineIssues = ToolDockValidator.validateService(badInline, checkWorkingDirectoryExists: false)
        #expect(inlineIssues.contains { $0.field == "spec.env" && $0.message.contains("#1") })
        #expect(inlineIssues.contains { $0.field == "spec.env" && $0.message.contains("#3") && $0.message.contains("NUL") })
        for issue in inlineIssues {
            #expect(!issue.message.contains(dummySecret))
            #expect(!issue.message.contains(invalidKeyWithEquals))
        }
    }

    // MARK: - IPC Protocol & Framing

    @Test("IPC contract defines 21 RPCs, 4 events, 8 error codes, and exact wire envelopes")
    func ipcContractCountsAndWireEnvelopes() throws {
        #expect(IPCRequestName.allCases.count == 21)
        #expect(IPCRequestName.allCases.contains(.inspectContainer))
        #expect(IPCRequestName.allCases.contains(.startPodmanMachine))
        #expect(IPCRequestName.allCases.contains(.stopPodmanMachine))
        #expect(IPCRequestName.allCases.contains(.ollamaInstalledModels))
        #expect(IPCRequestName.allCases.contains(.ollamaPullModel))
        #expect(IPCRequestName.allCases.contains(.ollamaLoadModel))
        #expect(IPCRequestName.allCases.contains(.ollamaDeleteModel))
        #expect(IPCEventName.allCases.count == 4)
        #expect(IPCEventName.allCases.contains(.ollamaPullProgress))
        #expect(IPCErrorCode.allCases.count == 8)

        let inspectEnvelope = try IPCEnvelope.successResponse(
            id: "req-inspect",
            result: ContainerInspectResponse(
                machineRunning: true,
                inspect: ContainerInspectInfo(
                    containerId: "abcdef0123456789",
                    image: "postgres:16",
                    state: "running",
                    ports: [ContainerPortMapping(containerPort: "5432", proto: "tcp", hostIp: "127.0.0.1", hostPort: "5432")],
                    mounts: [ContainerMount(type: "volume", source: "pgdata", destination: "/var/lib/postgresql/data", rw: true)]
                )
            )
        )
        let decodedInspect = try IPCFraming.decodeEnvelope(from: IPCFraming.encodeLine(inspectEnvelope))
        #expect(try decodedInspect.decodeResult(ContainerInspectResponse.self).inspect?.image == "postgres:16")

        let req = try IPCEnvelope.request(
            id: "req-1",
            name: .addService,
            payload: AddServiceRequest(service: ServiceInput(name: "Docs", type: .podman, spec: .podman(PodmanSpec(containerName: "docs"))))
        )
        let reqLine = try IPCFraming.encodeLine(req)
        #expect(reqLine.last == 0x0A)
        let decodedReq = try IPCFraming.decodeEnvelope(from: reqLine)
        #expect(decodedReq.type == .request)
        #expect(decodedReq.requestName == .addService)
        let addPayload = try decodedReq.decodePayload(AddServiceRequest.self)
        #expect(addPayload.service.id == nil)
        #expect(addPayload.service.name == "Docs")

        let okResp = try IPCEnvelope.successResponse(
            id: "req-1",
            result: StartPodmanMachineResponse(state: .starting)
        )
        let okLine = try IPCFraming.encodeLine(okResp)
        let okObj = try JSONSerialization.jsonObject(with: okLine.dropLast()) as? [String: Any]
        #expect(okObj?["ok"] as? Bool == true)
        #expect(okObj?["error"] is NSNull)
        let decodedOK = try IPCFraming.decodeEnvelope(from: okLine)
        #expect(try decodedOK.decodeResult(StartPodmanMachineResponse.self).state == .starting)

        let errResp = IPCEnvelope.errorResponse(id: "req-2", code: .externalManaged, message: "managed externally")
        let errLine = try IPCFraming.encodeLine(errResp)
        let errObj = try JSONSerialization.jsonObject(with: errLine.dropLast()) as? [String: Any]
        #expect(errObj?["ok"] as? Bool == false)
        #expect(errObj?["result"] is NSNull)
        let decodedErr = try IPCFraming.decodeEnvelope(from: errLine)
        #expect(decodedErr.error?.code == .externalManaged)

        let evt = try IPCEnvelope.event(name: .podmanMachineStateChanged, payload: PodmanMachineStatePayload(state: .running))
        let evtLine = try IPCFraming.encodeLine(evt)
        let evtObj = try JSONSerialization.jsonObject(with: evtLine.dropLast()) as? [String: Any]
        #expect(evtObj?["id"] is NSNull)
        let decodedEvt = try IPCFraming.decodeEnvelope(from: evtLine)
        #expect(decodedEvt.eventName == .podmanMachineStateChanged)
        #expect(try decodedEvt.decodePayload(PodmanMachineStatePayload.self).state == .running)
    }

    @Test("Ollama model-management models, RPC payloads, and pull progress event round-trip")
    func ollamaModelManagementRoundTrip() throws {
        let model = InstalledOllamaModel(
            name: "llama3.2:3b",
            sizeBytes: 2_019_393_189,
            modifiedAt: "2026-12-27T12:00:00Z",
            digest: "sha256:abc123",
            parameterSize: "3.2B",
            quantizationLevel: "Q4_K_M"
        )
        #expect(model.id == "llama3.2:3b")

        let installedResp = OllamaInstalledModelsResponse(models: [model])
        let installedEnv = try IPCEnvelope.successResponse(id: "ol-1", result: installedResp)
        let decodedInstalled = try IPCFraming.decodeEnvelope(from: try IPCFraming.encodeLine(installedEnv))
        #expect(try decodedInstalled.decodeResult(OllamaInstalledModelsResponse.self) == installedResp)

        let minimalModel = InstalledOllamaModel(name: "nomic-embed-text:latest", sizeBytes: 274_302_450)
        let minimalData = try JSONEncoder().encode(minimalModel)
        let decodedMinimal = try JSONDecoder().decode(InstalledOllamaModel.self, from: minimalData)
        #expect(decodedMinimal == minimalModel)
        #expect(decodedMinimal.modifiedAt == nil)
        #expect(decodedMinimal.digest == nil)
        #expect(decodedMinimal.parameterSize == nil)
        #expect(decodedMinimal.quantizationLevel == nil)

        let actionReq = OllamaModelActionRequest(serviceId: "ollama", model: "llama3.2:3b")
        for rpc in [IPCRequestName.ollamaPullModel, .ollamaLoadModel, .ollamaDeleteModel] {
            let env = try IPCEnvelope.request(id: "ol-\(rpc.rawValue)", name: rpc, payload: actionReq)
            let decoded = try IPCFraming.decodeEnvelope(from: try IPCFraming.encodeLine(env))
            #expect(decoded.requestName == rpc)
            #expect(try decoded.decodePayload(OllamaModelActionRequest.self) == actionReq)
        }

        let pullResp = OllamaPullModelResponse(accepted: true, model: "llama3.2:3b")
        let pullRespEnv = try IPCEnvelope.successResponse(id: "ol-pull", result: pullResp)
        let decodedPullResp = try IPCFraming.decodeEnvelope(from: try IPCFraming.encodeLine(pullRespEnv))
        #expect(try decodedPullResp.decodeResult(OllamaPullModelResponse.self) == pullResp)

        let loadResp = OllamaLoadModelResponse(loaded: true)
        let loadRespEnv = try IPCEnvelope.successResponse(id: "ol-load", result: loadResp)
        let decodedLoadResp = try IPCFraming.decodeEnvelope(from: try IPCFraming.encodeLine(loadRespEnv))
        #expect(try decodedLoadResp.decodeResult(OllamaLoadModelResponse.self) == loadResp)

        let deleteResp = OllamaDeleteModelResponse(deleted: true)
        let deleteRespEnv = try IPCEnvelope.successResponse(id: "ol-del", result: deleteResp)
        let decodedDeleteResp = try IPCFraming.decodeEnvelope(from: try IPCFraming.encodeLine(deleteRespEnv))
        #expect(try decodedDeleteResp.decodeResult(OllamaDeleteModelResponse.self) == deleteResp)

        let progress = OllamaPullProgressEvent(
            serviceId: "ollama",
            model: "llama3.2:3b",
            status: "pulling manifest",
            completedBytes: 1_024,
            totalBytes: 2_048,
            done: false,
            error: nil
        )
        let progressEnv = try IPCEnvelope.event(name: .ollamaPullProgress, payload: progress)
        let decodedProgress = try IPCFraming.decodeEnvelope(from: try IPCFraming.encodeLine(progressEnv))
        #expect(decodedProgress.id == nil)
        #expect(decodedProgress.eventName == .ollamaPullProgress)
        #expect(try decodedProgress.decodePayload(OllamaPullProgressEvent.self) == progress)

        let failedProgress = OllamaPullProgressEvent(
            serviceId: "ollama",
            model: "bad:model",
            status: "error",
            completedBytes: nil,
            totalBytes: nil,
            done: true,
            error: "model not found"
        )
        let failedEnv = try IPCEnvelope.event(name: .ollamaPullProgress, payload: failedProgress)
        let decodedFailed = try IPCFraming.decodeEnvelope(from: try IPCFraming.encodeLine(failedEnv))
        #expect(try decodedFailed.decodePayload(OllamaPullProgressEvent.self) == failedProgress)
    }

    @Test("IPC framing enforces empty frame rejection and 1 MB max frame limit")
    func ipcFramingLimitsAndEdgeCases() throws {
        #expect(throws: IPCEncodingError.emptyFrame) {
            try IPCFraming.decodeEnvelope(from: Data("\r\n".utf8))
        }

        let oversized = Data(repeating: UInt8(ascii: "a"), count: IPCConstants.maxFrameBytes + 1)
        do {
            _ = try IPCFraming.decodeEnvelope(from: oversized)
            Issue.record("Expected frameTooLarge")
        } catch IPCEncodingError.frameTooLarge {
            // expected
        }

        let bigPayload = OllamaUnloadModelRequest(
            serviceId: "ollama",
            model: String(repeating: "x", count: IPCConstants.maxFrameBytes)
        )
        do {
            _ = try IPCFraming.encodeLine(bigPayload)
            Issue.record("Expected frameTooLarge")
        } catch IPCEncodingError.frameTooLarge {
            // expected
        }
    }

    // MARK: - Paths & Socket Client

    @Test("Paths override layout, tilde expansion, and 104-byte socket path check")
    func pathsOverrideAndSocketPathValidation() {
        let paths = ToolDockPaths(baseDirectory: tempDir)
        #expect(paths.configFile.path.hasSuffix("/Library/Application Support/ToolDock/services.json"))
        #expect(paths.runtimeStateFile.path.hasSuffix("/Library/Application Support/ToolDock/runtime_state.json"))
        #expect(paths.daemonLogFile.path.hasSuffix("/Library/Logs/ToolDock/tooldockd.log"))
        #expect(paths.daemonLogRotatedFile.path.hasSuffix("/Library/Logs/ToolDock/tooldockd.log.1"))
        #expect(paths.ollamaServerLogFile.path.hasSuffix("/.ollama/logs/server.log"))
        #expect(paths.widgetSnapshotFile.path.hasSuffix("/GroupContainer/status.json"))
        #expect(paths.socketFile.path.hasSuffix("/GroupContainer/td.sock"))

        #expect(ToolDockPaths.expandTilde(in: "~", homeDirectory: "/Users/alice") == "/Users/alice")
        #expect(ToolDockPaths.expandTilde(in: "~/proj", homeDirectory: "/Users/alice") == "/Users/alice/proj")
        #expect(ToolDockPaths.expandTilde(in: "/usr/bin", homeDirectory: "/Users/alice") == "/usr/bin")

        let okPath = "/" + String(repeating: "a", count: 102) // 103 bytes
        #expect(throws: Never.self) {
            try ToolDockPaths.validateSocketPath(okPath)
        }

        let tooLongPath = "/" + String(repeating: "a", count: 103) // 104 bytes
        do {
            try ToolDockPaths.validateSocketPath(tooLongPath)
            Issue.record("Expected socketPathTooLong")
        } catch let error as ToolDockPathError {
            let text = error.localizedDescription
            #expect(text.contains("ENAMETOOLONG"))
            #expect(text.contains(tooLongPath))
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        // Unentitled swift test binary should not crash when inspecting entitlements.
        _ = ToolDockPaths.resolveAppGroupID()
    }

    @Test("IPCSocketClient fails fast with ENAMETOOLONG when path >= 104 bytes")
    func ipcSocketClientFailsFastOnLongPath() async {
        let longPath = "/tmp/" + String(repeating: "x", count: 100) + ".sock"
        let client = IPCSocketClient(socketPath: longPath)
        do {
            _ = try await client.sendRequest(
                name: .getSettings,
                responseType: SettingsResponse.self
            )
            Issue.record("Expected pathTooLong")
        } catch let error as IPCSocketError {
            guard case .pathTooLong(let path, _, _) = error else {
                Issue.record("Unexpected IPCSocketError: \(error)")
                return
            }
            #expect(path == longPath)
            #expect(error.localizedDescription.contains("ENAMETOOLONG"))
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test("IPCSocketClient round-trip one-shot, remote error, probe, and streaming")
    func ipcSocketClientRoundTripAndStreaming() async throws {
        let socketPath = tempDir.appendingPathComponent("test.sock").path
        #expect(IPCSocketClient.probe(socketPath: socketPath, timeout: 0.2) == false)

        var addr = try UnixSocketSupport.makeSockAddrUn(path: socketPath)
        let listenFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        #expect(listenFD >= 0)
        defer { Darwin.close(listenFD) }

        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(listenFD, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        #expect(bindRes == 0)
        #expect(Darwin.listen(listenFD, 4) == 0)

        let serverTask = Task.detached {
            // Connection 1: probe
            let probeConn = Darwin.accept(listenFD, nil, nil)
            if probeConn >= 0 { Darwin.close(probeConn) }

            // Connection 2: one-shot get_settings
            let c1 = Darwin.accept(listenFD, nil, nil)
            if c1 >= 0 {
                var buf = [UInt8](repeating: 0, count: 4096)
                let n = Darwin.read(c1, &buf, buf.count)
                if n > 0, let req = try? IPCFraming.decodeEnvelope(from: Data(buf[0..<n])), let id = req.id {
                    let resp = try! IPCEnvelope.successResponse(id: id, result: SettingsResponse(settings: .default))
                    let line = try! IPCFraming.encodeLine(resp)
                    try? UnixSocketSupport.writeAll(fd: c1, data: line)
                }
                Darwin.close(c1)
            }

            // Connection 3: one-shot error response
            let c2 = Darwin.accept(listenFD, nil, nil)
            if c2 >= 0 {
                var buf = [UInt8](repeating: 0, count: 4096)
                let n = Darwin.read(c2, &buf, buf.count)
                if n > 0, let req = try? IPCFraming.decodeEnvelope(from: Data(buf[0..<n])) {
                    let resp = IPCEnvelope.errorResponse(id: req.id, code: .notFound, message: "missing")
                    let line = try! IPCFraming.encodeLine(resp)
                    try? UnixSocketSupport.writeAll(fd: c2, data: line)
                }
                Darwin.close(c2)
            }

            // Connection 4: streaming push event
            let c3 = Darwin.accept(listenFD, nil, nil)
            if c3 >= 0 {
                let evt = try! IPCEnvelope.event(name: .podmanMachineStateChanged, payload: PodmanMachineStatePayload(state: .running))
                try? UnixSocketSupport.writeAll(fd: c3, data: try! IPCFraming.encodeLine(evt))
                Darwin.close(c3)
            }
        }

        #expect(IPCSocketClient.probe(socketPath: socketPath, timeout: 1.0) == true)

        let client = IPCSocketClient(socketPath: socketPath)
        let settingsResp = try await client.sendRequest(name: .getSettings, responseType: SettingsResponse.self)
        #expect(settingsResp.settings == .default)

        do {
            _ = try await client.sendRequest(
                name: .stopService,
                payload: ServiceIDRequest(serviceId: "none"),
                responseType: ServiceStateResponse.self
            )
            Issue.record("Expected remote error")
        } catch let IPCSocketError.remoteError(payload) {
            #expect(payload.code == .notFound)
        }

        let stream = try client.connectStream()
        var received: [IPCEnvelope] = []
        for try await env in stream.lines() {
            received.append(env)
        }
        stream.close()
        #expect(received.count == 1)
        #expect(received[0].eventName == .podmanMachineStateChanged)

        await serverTask.value
    }

    @Test("WidgetSnapshot orders running/transitional first, then error, then autoStart stopped, then manual stopped")
    func widgetSortingPriority() {
        let snapshot = WidgetSnapshot(
            services: [
                WidgetServiceEntry(id: "m1", name: "Alpha Manual", type: .command, status: .stopped, autoStart: false),
                WidgetServiceEntry(id: "a1", name: "Beta Auto", type: .command, status: .stopped, autoStart: true),
                WidgetServiceEntry(id: "e1", name: "Gamma Err", type: .command, status: .error, autoStart: false),
                WidgetServiceEntry(id: "s1", name: "Delta Starting", type: .podman, status: .starting, autoStart: false),
                WidgetServiceEntry(id: "r1", name: "Alpha Running", type: .ollama, status: .running, autoStart: false)
            ]
        )
        let ids = snapshot.sortedServicesForWidget().map(\.id)
        #expect(ids == ["r1", "s1", "e1", "a1", "m1"])
    }

    @Test("IPCSocketConnection.lines terminates and closes cleanly on Task cancellation")
    func streamCancellationClosesCleanly() async throws {
        var fds: [Int32] = [0, 0]
        #expect(Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        let serverFD = fds[0]
        defer { _ = Darwin.close(serverFD) }

        let connection = IPCSocketConnection(fd: fds[1])
        let task = Task {
            for try await _ in connection.lines() {}
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        task.cancel()
        _ = await task.result

        // Writing to peer after reader closes should not hang; connection is closed.
        let sendError: Error?
        do {
            try connection.send(try IPCEnvelope.event(name: .podmanMachineStateChanged, payload: PodmanMachineStatePayload(state: .stopped)))
            sendError = nil
        } catch {
            sendError = error
        }
        #expect(sendError != nil)
    }
}
