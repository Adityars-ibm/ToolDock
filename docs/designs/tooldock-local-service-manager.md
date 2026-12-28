# ToolDock: macOS Local Service Manager

*   **Author:** adityars
*   **Status:** Draft
*   **Date:** 2026-12-24

--------------------------------------------------------------------------------

## Overview

ToolDock v1 is a native macOS SwiftUI Menu Bar application (with a synced WidgetKit Desktop Widget) that acts as a single control point for local developer services. It starts at login, launches selected services, and lets the user onboard, start, stop, restart, and read recent logs for three service types: self-made local commands/binaries, existing Podman containers, and Ollama.

Throughout this document, **service** refers to any managed entry in ToolDock's configuration, and **tool** appears only in quoted UI labels (such as `"+ Add Tool"`).

## The Problem

After every macOS reboot or login, the user has to open terminal tabs and manually start each self-made script, local server, Podman container, and Ollama service. There is no single screen that shows which services are running, which exited with an error, or what their recent output says. Checking status or restarting a failed service requires remembering ports, directories, and separate CLI commands across services.

## Goals

*   Launch ToolDock at macOS login and start every service marked **Auto-start on login**.
*   Keep managed services running if the `ToolDock.app` Menu Bar UI quits, restarts, or crashes.
*   Provide one macOS Menu Bar panel to onboard, start, stop, restart, and inspect status (`stopped`, `starting`, `running`, `stopping`, `error`) for three service types:
    *   Local shell commands and compiled binaries.
    *   Existing Podman containers (with visibility into `podman machine` state on macOS and an optional setting to stop the VM when idle).
    *   Ollama server lifecycle (start/stop, plus listing and unloading models currently loaded in memory).
*   Stream recent `stdout` and `stderr` logs for each managed service inside ToolDock (including `podman logs` and Ollama server logs) so failures can be inspected without opening separate terminals.
*   Store all service definitions in a single human-readable local configuration file so onboarded services persist across app restarts and reboots and can be backed up or edited manually.
*   Provide a macOS Desktop Widget synced to the same service state for one-click toggling.

## Non-Goals

*   **Unified GitHub issue tracking and harness launching**: Pulling assigned issues from `github.com` and `github.ibm.com` via `gh` and mapping repos to local folders are out of scope for v1. Launching Antigravity (local AI coding-agent workspace) or IBM Bob (IBM's AI coding assistant) to run coding sessions inside a target repo folder is also deferred to Future Improvements.
*   **Embedded service UIs and interactive terminals**: Opening local service web interfaces inside embedded WebViews, running interactive PTY shells, and defining custom per-service action forms are out of scope for v1 (recorded under Future Improvements).
*   **Cross-platform support**: v1 targets macOS 14+ only. Linux and Windows support are out of scope.
*   **Full Podman lifecycle management**: Building images, composing multi-container stacks, and editing volumes or networks are out of scope. v1 only starts, stops, restarts, and reads logs for existing containers (plus manages `podman machine` readiness).
*   **Ollama model management and chat**: Downloading models, deleting models, fine-tuning, and providing a chat UI are out of scope. v1 only controls the server process, logs, and unloading models already in memory.

## Open Questions

None — all v1 architectural decisions (SwiftUI stack, hybrid helper daemon + Unix domain socket IPC, `SMAppService` registration, App Group socket/snapshot ownership, and Podman machine lifecycle) are captured in the Technical Plan below.

## Critical User Journeys (CUJs)

### CUJ 1: Automatic Startup After Mac Reboot

*   **Given**: The user has registered multiple services in ToolDock, with three marked **Auto-start on login** (for example, a local Python script, a Podman container, and Ollama) and two left manual-only.
*   **When**: The user reboots macOS and logs in.
*   **Then**: `tooldockd` and `ToolDock.app` both launch silently at login via `SMAppService`. `tooldockd` checks whether `podman machine` is running and starts it on demand if any auto-start service requires it, starts only the three auto-start services, leaves the two manual-only services stopped, and updates the Menu Bar badge (e.g., `3/5`) and Desktop Widget snapshot.

### CUJ 2: Onboard and Toggle a Self-Made Local Service

*   **Given**: The user has a local script or binary not yet registered in ToolDock.
*   **When**: The user opens the `"+ Add Tool"` form in ToolDock, enters a name, start command, working directory, optional port, and auto-start toggle, saves it, and toggles the service on.
*   **Then**: The entry is written to `services.json`, appears immediately in the Menu Bar list and Desktop Widget, spawns the command in the configured working directory (with `~` expanded), reports its `running` status and PID, and streams live `stdout`/`stderr` output inside the inspector panel. Toggling it off stops the process group and updates its status to `stopped`.

### CUJ 3: Start a Podman Container and Diagnose a Failure

*   **Given**: The user has onboarded an existing Podman container (currently stopped) and another service that exited with a non-zero status.
*   **When**: The user toggles the Podman container on from the Menu Bar (or Desktop Widget) and selects the failed service to inspect it.
*   **Then**: ToolDock starts the container using `PodmanAdapter` (booting `podman machine` once on demand if stopped), updates its status once running, streams `podman logs` when selected, and displays the failed service's `error` state alongside its captured `stderr` output and a working **Restart** action.

## Technical Plan (Architecture)

ToolDock v1 splits the user interface from process supervision. A Swift helper daemon (`tooldockd`) owns all running processes, Podman interactions, Ollama checks, in-memory log buffers, configuration persistence, and the WidgetKit snapshot file. The SwiftUI Menu Bar app (`ToolDock.app`) and WidgetKit Desktop Widget (`ToolDockWidget.appex`) act as clients communicating over a local Unix domain socket inside the shared App Group container (`$(TeamIdentifierPrefix)td`).

### Component Diagram

```text
+----------------------------------+     +-----------------------------------+
| ToolDock.app (SwiftUI Menu Bar)  |     | ToolDockWidget.appex (WidgetKit)  |
| - MenuBarExtra popover           |     | - Reads App Group status.json     |
| - Onboarding & Settings sheets   |     | - Button runs shared              |
| - Inspector & live log viewer    |     |   ToggleServiceIntent.perform()   |
| - Calls reloadAllTimelines()     |     |   inside sandboxed extension      |
+----------------+-----------------+     +-----------------+-----------------+
                 |                                         |
                 +--------------------+--------------------+
                                      |
                                      |  Unix domain socket (0600, NDJSON, max 1 MB/line)
                                      |  <App Group Container>/td.sock
                                      v
+----------------------------------------------------------------------------+
| tooldockd (Swift helper daemon, SMAppService.agent inside ToolDock.app)    |
| - Config store: ~/Library/Application Support/ToolDock/services.json (0600)|
| - Crash tracking: ~/Library/Application Support/ToolDock/runtime_state.json|
| - Sole atomic writer of <App Group Container>/status.json                  |
| - Login auto-start coordinator, per-service locks, 30s reconcile loop      |
| - Bounded in-memory log ring buffers (500 lines / 4 MB cap / 16 KB line)   |
+----+-------------------------------+-------------------------------+-------+
     |                               |                               |
     v                               v                               v
+-------------------+   +-------------------------+   +----------------------+
| CommandAdapter    |   | PodmanAdapter           |   | OllamaAdapter        |
| - posix_spawn     |   | - podman machine lock   |   | - HTTP :11434 checks |
| - SETPGROUP flag  |   | - podman info/ps/start  |   | - ollama serve spawn |
| - stdout/stderr   |   | - podman logs -f        |   | - /api/ps & unload   |
+-------------------+   +-------------------------+   +----------------------+
```

Shared types (config schema, service state models, IPC message envelopes, socket client helper, and validation rules) live in `ToolDockCore`, imported by all three targets. `ToggleServiceIntent.swift` lives in `./Sources/ToolDockShared/` and is compiled into both `ToolDock.app` and `ToolDockWidget.appex`.

### Component Responsibilities

*   **`ToolDockCore`**: Defines `ServiceDefinition`, `ServiceState`, `ServiceType` (`command`, `podman`, `ollama`), `AppSettings`, IPC request/response/event payloads, `IPCSocketClient`, path helpers, and schema validation. Contains no UI or `SMAppService` side effects.
*   **`tooldockd`**: Background helper daemon embedded at `ToolDock.app/Contents/Helpers/tooldockd` and registered once via `SMAppService.agent(plistName: "com.tooldock.daemon.plist")` (plist embedded at `ToolDock.app/Contents/Library/LaunchAgents/com.tooldock.daemon.plist` using `BundleProgram = "Contents/Helpers/tooldockd"`). Signed with App Group entitlement `$(TeamIdentifierPrefix)td` (expanded during build). Owns child process lifetimes so managed services stay running when `ToolDock.app` quits, crashes, or updates, and is the sole atomic writer of `<App Group Container>/status.json`.
*   **`ToolDock.app`**: Menu bar agent (`LSUIElement = true`) built with SwiftUI `MenuBarExtra`. Registers both `SMAppService.mainApp` (so `ToolDock.app` launches silently at login) and `SMAppService.agent(plistName: "com.tooldock.daemon.plist")` on first launch. Displays running counts, service toggles, onboarding/edit forms, settings, and the inspector/log view. Calls `WidgetCenter.shared.reloadAllTimelines()` when receiving `service_state_changed` events from `tooldockd`. Never spawns long-lived services or writes `status.json`.
*   **`ToolDockWidget.appex`**: Sandboxed WidgetKit Desktop Widget displaying up to 6 service tiles read from `<App Group Container>/status.json` (ordered: running first, then `autoStart`, then alphabetical, with a `"+N more"` overflow indicator when more than 6 services exist). Widget button clicks invoke the shared `ToggleServiceIntent.perform()` (parameters: `serviceId: String`, `shouldStart: Bool`) inside the sandboxed extension process, using `IPCSocketClient` to send `start_service` or `stop_service` directly to `tooldockd` even when `ToolDock.app` is quit. `ToggleServiceIntent.perform()` optionally polls `status.json` for up to 2 seconds so fast `command` transitions settle before requesting a timeline reload. Its `TimelineProvider` returns `.after(Date().addingTimeInterval(5))` (best-effort) whenever any service in `status.json` is `starting`/`stopping`, and `.after(Date().addingTimeInterval(900))` (15 minutes) otherwise to stay within WidgetKit's daily refresh budget.

### Data Storage & Configuration Schema

All persistent definitions live in one human-readable file inside `~/Library/Application Support/ToolDock/` (directory mode `0700`). `services.json` is read once at `tooldockd` startup; manual edits take effect after restarting `tooldockd` via `launchctl kickstart -k gui/$(id -u)/com.tooldock.daemon` or logging out and back in (quitting `ToolDock.app` intentionally leaves `tooldockd` running), and will be overwritten if a UI mutation saves before reload.

*   **App Group ID**: `$(TeamIdentifierPrefix)td` (short suffix keeps `/Users/<username>/Library/Group Containers/<10-char>.td/td.sock` at `59 + len(username)` bytes, fitting usernames up to 44 characters under macOS's 104-byte `sockaddr_un.sun_path` limit). In `ToolDock.app` and `ToolDockWidget.appex`, `APP_GROUP_ID` is read from `Info.plist`; in `tooldockd` (a bare Mach-O executable with no `Info.plist`), `Paths.swift` reads `com.apple.security.application-groups[0]` from the binary's own code-signing entitlements via `SecCodeCopySelf` and `SecCodeCopySigningInformation`. `Paths.swift` resolves the container via `FileManager.default.containerURL(forSecurityApplicationGroupIdentifier:)`, with an `init(baseDirectory:)` override for unentitled `swift test` runs.
*   **Config path**: `~/Library/Application Support/ToolDock/services.json` (file mode `0600`).
*   **Runtime state path**: `~/Library/Application Support/ToolDock/runtime_state.json` (file mode `0600`) — stores `bootTimeTvSec` (`kern.boottime`) and active managed `(serviceId, pgid, startTimeTvSec)` records for crash orphan recovery.
*   **Widget snapshot path**: `<App Group Container>/status.json` (written atomically only by `tooldockd`).
*   **Socket path**: `<App Group Container>/td.sock` (file mode `0600`). If the resolved full path is `>= 104` bytes, `tooldockd` and `IPCSocketClient` fail fast with a startup/connection error reporting the full path and `ENAMETOOLONG`.
*   **Daemon log path**: `~/Library/Logs/ToolDock/tooldockd.log` (directory `0700`, file mode `0600`), opened and redirected onto `STDOUT_FILENO`/`STDERR_FILENO` via `dup2` programmatically by `tooldockd` at startup (not via plist `StandardOutPath`, because `launchd` does not expand `~` or set `0600`). Rotated to `tooldockd.log.1` (`0600`) whenever file size exceeds 5 MB (checked at startup and during the 30s reconciliation tick). Per-service rotating log files on disk are excluded from v1.
*   **Write safety**: Config, runtime state, and widget snapshot files are written atomically (write to temporary sibling file, `fsync`, rename over target).

Illustrative `services.json` (`schemaVersion: 1`):

```json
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
```

Hardcoded v1 runtime defaults (not exposed in `AppSettings`): `logBufferLines = 500`, `maxLogLineBytes = 16384`, `maxLogBufferBytes = 4194304` (4 MB per service), `defaultLogTail = 100`, `reconcileIntervalSeconds = 30`, `maxConcurrentCommandStarts = 5`.

### Service Adapters

Each adapter conforms to a shared async protocol in `tooldockd` (`start`, `stop`, `restart`, `inspect`, `startLogStream`, `stopLogStream`).

*   **`CommandAdapter`**
    *   Spawns managed processes using `posix_spawn` with `POSIX_SPAWN_SETPGROUP` (`posix_spawnattr_setflags` / `posix_spawnattr_setpgroup`) and `posix_spawn_file_actions_t` pipe redirects so each service runs atomically in its own process group without parent-side `setpgid` races. Uses `posix_spawn_file_actions_addchdir_np` (macOS 10.15+) for thread-safe per-child `cwd` instead of process-global `chdir()`. `Foundation.Process` is reserved for short-lived CLI probes.
    *   Resolves bare executable names (e.g., `"ollama"` or non-absolute `executable`) against `ShellEnv`'s captured `PATH` into an absolute path before calling `posix_spawn`, returning `ERR_ADAPTER_UNAVAILABLE` if not found.
    *   `CommandSpec` supports two mutually exclusive launch modes:
        *   Structured mode: `executable` + `args`.
        *   Shell mode: `shellCommand` passed directly via argv `["/bin/zsh", "-lc", shellCommand]` with no string-quote interpolation.
    *   Expands leading `~` in `cwd` before validation and `addchdir_np`.
    *   Captures the user's login shell `PATH` once at daemon startup via non-interactive `/bin/zsh -l -c 'printenv PATH'` (with stdin redirected from `/dev/null` and a 3-second timeout), falling back to `/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin` on timeout or error. v1 captures `PATH` only; additional environment variables belong in `spec.env` or a wrapper/`.env` file.
    *   Stopping sends `SIGTERM` to the spawned process group (`kill(-pgid, SIGTERM)`), waits up to 5 seconds, then sends `SIGKILL` (`kill(-pgid, SIGKILL)`).
    *   Reads `stdout` and `stderr` pipes asynchronously into the service's in-memory ring buffer (truncated at 16 KB per UTF-8-safe line with `...[truncated]` suffix, capped at 500 lines and 4 MB total).
    *   Exit handling: exit code `0` after an intentional stop sets `status = stopped`; any unexpected or non-zero exit sets `status = error` with `exitCode` and preserves buffered log lines.

*   **`PodmanAdapter`**
    *   Uses the single `settings.podmanMachineName` (default `"podman-machine-default"`); appends `--connection <podmanMachineName>` to `podman` CLI invocations whenever `podmanMachineName != "podman-machine-default"`.
    *   Onboarding discovery (`discover_podman_containers`) checks `podman machine inspect <podmanMachineName>` first. If the VM is stopped, it returns `{ "machineRunning": false, "containers": [] }` without silently starting the VM. If running, it runs `podman ps -a --format json`.
    *   Serializes VM state transitions behind an async lock so starting multiple auto-start containers runs `podman machine start <podmanMachineName>` once.
    *   Start flow: inspects VM; if stopped, sets `status = starting` and `statusDetail = "Booting VM"`, runs `podman machine start <podmanMachineName>` (60s timeout), verifies readiness via `podman info --format json` (5s timeout, 1s retry up to 15s), then runs `podman start <containerName>` (30s timeout).
    *   Stop/Restart flow: runs `podman stop <containerName>` / `podman restart <containerName>` (30s timeout each).
    *   **Optional idle VM stop**: When `settings.autoStopPodmanMachineWhenIdle` is `true` and a ToolDock-managed container stops, `PodmanAdapter` checks whether any other ToolDock-managed container is running. If none are running, it queries `podman ps --format json` and runs `podman machine stop <podmanMachineName>` only if zero containers (managed or unmanaged) remain running.
    *   **Reconciliation when VM is stopped**: Checks `podman machine inspect` first; when the VM is stopped, skips `podman ps` and reports all Podman services as `stopped` (not `error`).
    *   **Lazy log streaming**: Spawns `podman logs -f --tail 100 <containerName>` only while at least one client is subscribed to that service's logs, and terminates the log tail process on unsubscribe.

*   **`OllamaAdapter`**
    *   Checks `GET http://<host>:<port>/api/tags` (1.5s timeout) to detect an already-running external Ollama instance (e.g., `Ollama.app` or Homebrew `brew services`).
    *   **External instances are read-only for stop/restart in v1**: When detected externally, sets `status = running`, `external = true`, and `statusDetail = "Managed externally"`. The Menu Bar and Widget disable the toggle switch, `Stop All` skips it, and the Inspector displays `"Managed externally — stop via Ollama.app or brew services"`. Log tailing (`~/.ollama/logs/server.log` if present, lazy while subscribed), `/api/ps` inspection, and model **Unload** remain active. When reconciliation later sees `/api/tags` fail for an `external == true` instance, it transitions to `status = stopped`, `external = false`, `statusDetail = nil` (not `error`).
    *   If not running and started by ToolDock, resolves `executablePath` against `ShellEnv`'s `PATH`, sets `OLLAMA_HOST=<host>:<port>` in the child environment, and spawns `<resolvedPath> serve` via `posix_spawn` with the same process-group management and ring buffer capture as `CommandAdapter`. Polls `GET http://<host>:<port>/api/tags` every 500ms (15s timeout) to transition `starting` -> `running` (or `error` on timeout).
    *   Loaded models: queries `GET http://<host>:<port>/api/ps`; **Unload** sends `POST http://<host>:<port>/api/generate` with `{"model": "<name>", "keep_alive": 0}`.

### Shared Data Models (`ToolDockCore`)

Configuration and persistence models:

*   `ServiceType`: `"command" | "podman" | "ollama"`
*   `ConfigFile`: `{ schemaVersion: Int, settings: AppSettings, services: [ServiceDefinition] }`
*   `AppSettings`: `{ autoStopPodmanMachineWhenIdle: Bool, podmanMachineName: String }`
*   `ServiceDefinition`: `{ id: String, name: String, type: ServiceType, autoStart: Bool, port: Int?, spec: CommandSpec | PodmanSpec | OllamaSpec }`
*   `CommandSpec`: `{ shellCommand: String?, executable: String?, args: [String], cwd: String, env: [String: String] }`
*   `PodmanSpec`: `{ containerName: String }`
*   `OllamaSpec`: `{ host: String, executablePath: String }`
*   `RuntimeStateFile`: `{ bootTimeTvSec: UInt64, records: [RuntimeStateRecord] }`
*   `RuntimeStateRecord`: `{ serviceId: String, pgid: Int32, startTimeTvSec: UInt64 }`

Runtime and snapshot models:

*   `ServiceStatus`: `"stopped" | "starting" | "running" | "stopping" | "error"`
*   `PodmanMachineState`: `"stopped" | "starting" | "running" | "stopping" | "error" | "unavailable"`
*   `ServiceState`: `{ serviceId: String, status: ServiceStatus, statusDetail: String?, pid: Int32?, startedAt: ISO8601String?, exitCode: Int32?, external: Bool, restartRequired: Bool, errorMessage: String? }`
*   `LogEntry`: `{ serviceId: String, timestamp: ISO8601String, stream: "stdout" | "stderr", text: String }`
*   `LoadedOllamaModel`: `{ name: String, sizeBytes: Int64, sizeVramBytes: Int64, expiresAt: ISO8601String? }`
*   `WidgetSnapshot`: `{ updatedAt: ISO8601String, podmanMachineState: PodmanMachineState, services: [{ id: String, name: String, type: ServiceType, status: ServiceStatus, autoStart: Bool, external: Bool, port: Int? }] }`

### IPC Protocol

*   **Transport**: Unix domain socket at `<App Group Container>/td.sock` (`0600`).
*   **Framing**: Newline-delimited JSON, maximum **1 MB** per line. Oversized lines receive an `ERR_FRAME_TOO_LARGE` error and the server closes the offending client socket.
*   **Envelopes**:
    *   Request: `{ "id": "<uuid>", "type": "request", "name": "<rpc>", "payload": { ... } }`
    *   Response: `{ "id": "<uuid>", "type": "response", "ok": true, "result": { ... }, "error": null }` or `{ "id": "<uuid>", "type": "response", "ok": false, "result": null, "error": { "code": "<ERR_*>", "message": "<text>" } }`
    *   Event: `{ "id": null, "type": "event", "name": "<event>", "payload": { ... } }`
*   **Standard error codes**: `ERR_INVALID_REQUEST`, `ERR_NOT_FOUND`, `ERR_VALIDATION`, `ERR_OPERATION_IN_PROGRESS`, `ERR_EXTERNAL_MANAGED`, `ERR_FRAME_TOO_LARGE`, `ERR_ADAPTER_UNAVAILABLE`, `ERR_INTERNAL`.
*   **Requests (15 typed RPCs)**:
    *   `list_services`: `{}` -> `{ services: ServiceDefinition[], states: ServiceState[], podmanMachineState: PodmanMachineState }`
    *   `add_service`: `{ service: ServiceDefinition (id optional; server generates unique slug matching ^[a-z0-9-]+$ with -2/-3 collision suffix if omitted) }` -> `{ service: ServiceDefinition, state: ServiceState }`
    *   `update_service`: `{ service: ServiceDefinition }` -> `{ service: ServiceDefinition, state: ServiceState, restartRequired: Bool }` (if running, saves changes without stopping and sets `restartRequired = true`)
    *   `remove_service`: `{ serviceId: String }` -> `{ removed: true }` (waits up to `10s` for `command`/`ollama` or `35s` for `podman` to stop a managed running service; returns `ERR_INTERNAL` without deleting from `services.json` if stop fails or times out)
    *   `start_service`: `{ serviceId: String }` -> `{ state: ServiceState }` (non-blocking: acquires per-service lock, transitions to `starting`, enters the shared 5-launch concurrency semaphore for `command` services, returns immediately; completion emitted via `service_state_changed`)
    *   `stop_service`: `{ serviceId: String }` -> `{ state: ServiceState }` (non-blocking: returns `ERR_EXTERNAL_MANAGED` for external Ollama; otherwise transitions to `stopping`, returns immediately, and emits terminal state via `service_state_changed`)
    *   `restart_service`: `{ serviceId: String }` -> `{ state: ServiceState }` (non-blocking: returns `ERR_EXTERNAL_MANAGED` for external Ollama; transitions to `starting`, clears `restartRequired`, returns immediately, and emits completion via `service_state_changed`)
    *   `subscribe_logs`: `{ serviceId: String }` -> `{ entries: LogEntry[] }` (returns current ring buffer snapshot and starts streaming subsequent lines as `log_line` events)
    *   `unsubscribe_logs`: `{ serviceId: String }` -> `{ unsubscribed: true }`
    *   `discover_podman_containers`: `{}` -> `{ machineRunning: Bool, containers: [{ name: String, image: String, state: String }] }`
    *   `start_podman_machine`: `{}` -> `{ state: PodmanMachineState }` (non-blocking: acquires `PodmanAdapter`'s VM lock, transitions to `starting`, returns immediately, runs 60s start + `podman info` readiness probe, and emits `podman_machine_state_changed`)
    *   `ollama_loaded_models`: `{ serviceId: String }` -> `{ models: LoadedOllamaModel[] }`
    *   `ollama_unload_model`: `{ serviceId: String, model: String }` -> `{ unloaded: true }`
    *   `get_settings`: `{}` -> `{ settings: AppSettings }`
    *   `update_settings`: `{ settings: AppSettings }` -> `{ settings: AppSettings }`
*   **Events (daemon push)**:
    *   `service_state_changed`: `ServiceState`
    *   `log_line`: `LogEntry`
    *   `podman_machine_state_changed`: `{ state: PodmanMachineState }`
*   **UI Batch Actions**: `Start All` in `MenuBarPopoverView` fans out `start_service` for every `stopped` and `error` service (daemon-side semaphore limits concurrent `command` spawns to 5). `Stop All` fans out `stop_service` for every `running` non-external service (skipping externally managed Ollama).
*   **Reconnection**: If `tooldockd` restarts, `ToolDock.app` reconnects with capped exponential backoff (0.5s to 5s) and requests `list_services`. When the Menu Bar popover opens, `ToolDock.app` sends an immediate `list_services` refresh.

### Login, Shutdown & Crash-Recovery Lifecycle

1.  At macOS login, `SMAppService.agent` starts `tooldockd` and `SMAppService.mainApp` starts `ToolDock.app` silently (`LSUIElement = true`).
2.  `tooldockd` creates `~/Library/Logs/ToolDock/` (`0700`), rotates `tooldockd.log` to `tooldockd.log.1` if over 5 MB, opens `tooldockd.log` (`0600`, append), and redirects `STDOUT_FILENO`/`STDERR_FILENO` via `dup2`. It then creates `~/Library/Application Support/ToolDock/` (`0700`), probes any existing `td.sock` (removing it only if unresponsive), binds a fresh `0600` socket (failing fast with `ENAMETOOLONG` if path `>= 104` bytes), and loads `services.json`.
3.  **Crash-orphan cleanup**: `tooldockd` reads `runtime_state.json` and compares `bootTimeTvSec` against current `kern.boottime` (`sysctlbyname`). If the boot times differ (e.g., after power loss or kernel panic), it discards all saved records without signaling any PGIDs. Within the same boot, it enumerates live PIDs in each saved `pgid` via `proc_listpids(PROC_PGRP_ONLY, pgid, ...)` and sends `SIGTERM` to `-pgid` (5s grace -> `SIGKILL`) only if at least one member satisfies `startTimeTvSec - 2 <= pbi_start_tvsec <= daemonStartupTvSec` (via `proc_pidinfo(..., PROC_PIDTBSDINFO)`), then clears stale entries.
4.  **Auto-start**: `command` and `ollama` services with `autoStart: true` start concurrently (gated by the shared 5-launch `command` semaphore); `podman` auto-start services queue behind the VM lock so `podman machine` starts once if stopped. `tooldockd` writes the initial `status.json` snapshot.
5.  **Per-service operation lock**: `Supervisor` serializes `start`/`stop`/`restart`/`remove` per `serviceId`. Overlapping requests fail immediately with `ERR_OPERATION_IN_PROGRESS`.
6.  **Graceful daemon shutdown (`SIGTERM`/`SIGINT`)**: `tooldockd` stops all managed `command` and `ollama` process groups (5s grace -> `SIGKILL`), clears `runtime_state.json`, closes the socket, and exits. Podman containers continue running inside `podman machine`.

## Alternatives Considered

### Alternative A: Existing CLI Process Managers (PM2, `process-compose`, or OrbStack)

*   **Pros**: No custom macOS app to build or maintain; built-in startup registration, restart policies, and terminal/web dashboards.
*   **Cons**: No native macOS Menu Bar popover or synced Desktop Widget; managing Podman containers and Ollama loaded-model controls requires extra wrapper scripts or manual terminal commands.
*   **Reason for Rejection**: Does not provide a unified native macOS Menu Bar popover and WidgetKit UI with built-in Podman and Ollama lifecycle adapters.

### Alternative B: Rust + Tauri (Web UI + System Tray)

*   **Pros**: Cross-platform potential (macOS, Linux, Windows); fast compiled backend; familiar HTML/CSS/TypeScript UI layer.
*   **Cons**: Embeds a `WKWebView` runtime that adds baseline memory overhead compared to a native SwiftUI process; a native macOS `WidgetKit` Desktop Widget still requires a Swift extension target.
*   **Reason for Rejection**: v1 is macOS-only, and native SwiftUI avoids `WKWebView` overhead while integrating directly with `MenuBarExtra`, `SMAppService`, and `WidgetKit`.

### Alternative C: Electron

*   **Pros**: Single JavaScript/TypeScript codebase; large ecosystem of UI and terminal libraries.
*   **Cons**: Bundles a Chromium runtime that adds baseline memory overhead and slower cold startup for an always-on utility; no native `WidgetKit` integration.
*   **Reason for Rejection**: Higher runtime resource cost and weaker macOS integration than SwiftUI for an always-on background utility.

### Alternative D: Direct Child Processes Inside `ToolDock.app`

*   **Pros**: Single binary with no IPC socket or serialization layer; simplest initial implementation; direct pipe-based log capture.
*   **Cons**: Quitting, updating, or crashing `ToolDock.app` terminates all managed local commands (or risks orphaned processes after `SIGKILL`).
*   **Reason for Rejection**: Managed local services must keep running across `ToolDock.app` quits and updates, which requires separating process supervision into `tooldockd`.

### Alternative E: Per-Service macOS `launchd` Agents

*   **Pros**: Services survive app restarts without building a custom supervisor daemon; macOS manages PIDs and crash restarts natively.
*   **Cons**: Generating, updating, and removing one `.plist` per service in `~/Library/LaunchAgents/` risks stale agents on delete/edit; requires file-tailing instead of live process pipes; requires extra work to mirror login shell `PATH`.
*   **Reason for Rejection**: The hybrid `tooldockd` daemon keeps services alive under a single `SMAppService.agent` registration without scattering per-service `.plist` files.

### Alternative F: Manual-Only or Never-Stop `podman machine` Lifecycle

*   **Pros**: A manual prerequisite toggle keeps VM startup explicitly user-initiated with no unexpected startup latency; never auto-stopping prevents interrupting unmanaged terminal containers.
*   **Cons**: A manual toggle adds an extra step after every reboot; never auto-stopping leaves VM RAM allocated even when all containers are stopped.
*   **Reason for Rejection**: Automatic VM startup on demand paired with an optional idle-stop check against `podman ps --format json` avoids both extra login clicks and unnecessary VM memory retention.

### Alternative G: Ship GitHub Issue Launcher and Embedded Service UIs in v1

*   **Pros**: Delivers issue tracking, harness launching, and embedded service UIs in one milestone.
*   **Cons**: Couples local process supervision with network calls to `github.ibm.com`, `gh` auth failures, git remote mapping, and coding-agent harness CLI behavior, expanding v1 complexity and failure modes.
*   **Reason for Rejection**: v1 is scoped to local service management (commands, Podman, Ollama); GitHub issue tracking and embedded service UIs are deferred to Future Improvements.

## Risks & Mitigations

*   **Service crashes on startup or mid-run**: Marked `error` with exit code and preserved tail logs. v1 does not automatically crash-loop; the user triggers **Restart**.
*   **Detached child processes or uninterruptible sleep**: `SIGTERM` to the spawned process group followed by `SIGKILL` after 5 seconds terminates unresponsive processes that remain in that process group. Processes that detach via `setsid` or enter uninterruptible kernel sleep (`D` state) are outside this signal boundary.
*   **Daemon crash orphans & PGID reuse**: `runtime_state.json` records `bootTimeTvSec` (`kern.boottime`) alongside active `(serviceId, pgid, startTimeTvSec)` entries. On restart, `tooldockd` discards records from a prior boot and signals only live PGID members whose `pbi_start_tvsec` lies inside `[startTimeTvSec - 2, daemonStartupTvSec]`.
*   **External state drift**: A 30-second background reconciliation loop (plus an immediate `list_services` refresh when opening the Menu Bar popover) detects externally stopped/started Podman containers and Ollama instances. When `podman machine` is stopped, reconciliation skips `podman ps` to avoid false `error` states. External Ollama stopping transitions to `stopped` (`external = false`).
*   **Widget refresh latency when `ToolDock.app` is quit**: `ToolDockWidget`'s `TimelineProvider` schedules a 5-second best-effort refresh while any service is `starting`/`stopping` and a 15-minute idle refresh otherwise to stay within WidgetKit's daily budget. `ToggleServiceIntent` polls `status.json` for up to 2 seconds so fast `command` toggles settle immediately; longer transitions (e.g., 60s `podman machine start`) or background crashes while `ToolDock.app` is quit update on WidgetKit's best-effort schedule.
*   **Scalability limits**: v1 targets up to **25 configured services** (aggregate ring-buffer cap `<= 100 MB` at 4 MB/service). A shared daemon-side semaphore caps concurrent `command` launches (auto-start and `Start All`) at **5** at a time. The `systemMedium` Desktop Widget displays at most **6 tiles** with a `"+N more"` overflow indicator.
*   **Missing CLI binaries (`podman` or `ollama`)**: Adapters return `ERR_ADAPTER_UNAVAILABLE` / `error` status (`"podman binary not found in PATH"`) instead of crashing `tooldockd`.
*   **Slow or hanging login shell init**: `ShellEnv` runs `/bin/zsh -l -c 'printenv PATH'` non-interactively with stdin from `/dev/null` and a 3-second timeout before falling back to standard macOS/Homebrew paths.
*   **Stale socket or long `sun_path`**: `tooldockd` probes whether an existing `td.sock` accepts connections before unlinking it. Using the short App Group ID `$(TeamIdentifierPrefix)td` keeps paths under 104 bytes for usernames up to 44 characters; longer paths fail fast with the full path and `ENAMETOOLONG`.
*   **Security & file permissions**: `~/Library/Application Support/ToolDock/` and `~/Library/Logs/ToolDock/` use mode `0700`; `services.json`, `runtime_state.json`, `td.sock`, and `tooldockd.log` use mode `0600`. `services.json` is plaintext JSON — do not store secrets or API tokens in `spec.env`; load them from a local `.env` file, wrapper script, or shell-mode profile sourcing instead. Shell mode passes raw strings via argv (`["-lc", shellCommand]`) without quote interpolation.
*   **Memory, disk & IPC limits**: Per-service ring buffers truncate lines at 16 KB (UTF-8 safe) and cap retention at 500 lines / 4 MB total. `tooldockd.log` rotates to `tooldockd.log.1` at 5 MB. `IPCServer` rejects lines over 1 MB and closes the offending client socket. Lazy log streaming stops `podman logs -f` and file tails whenever no client is subscribed.
*   **Check-then-act window on idle VM stop**: Between checking `podman ps --format json` and calling `podman machine stop`, a user in a terminal could start an unmanaged container. Keeping `autoStopPodmanMachineWhenIdle` `false` by default mitigates accidental interruption.

## Non-Functional Requirements

*   **Rollout & Cleanup**: Moving `ToolDock.app` to Trash unregisters the embedded `SMAppService.agent` and `SMAppService.mainApp` items automatically via macOS without leaving per-service `.plist` files behind in `~/Library/LaunchAgents/`. Manual cleanup steps for removing `~/Library/Application Support/ToolDock/`, `~/Library/Logs/ToolDock/`, and App Group container files (`td.sock`, `status.json`) are documented in `README.md`.
*   **Backup & Restore**: Backing up or restoring service definitions requires copying only `~/Library/Application Support/ToolDock/services.json`.

## Future Improvements

*   **Unified GitHub Issue Tracker & Harness Launcher**: Poll assigned open issues across `github.com` and `github.ibm.com` using the local `gh` CLI, map repository remotes to local base folders automatically, and provide one-click actions to launch Antigravity or IBM Bob targeted at the mapped folder with issue context.
*   **Direct Service Interaction Inside ToolDock**: Add a main hub window supporting embedded `WKWebView` tabs for services with local web UIs, a built-in interactive PTY terminal (for container shells or CLI utilities), and user-defined per-service quick actions.
*   **Keychain Secret References**: Store API tokens and credentials in the macOS Keychain instead of referencing local `.env` files or wrapper scripts.
*   **Local Reverse Proxy Routing**: Optionally integrate a local proxy (such as Caddy) to map custom `.localhost` hostnames to managed service ports.

## Detailed Implementation Plan

This plan covers a greenfield Swift package plus XcodeGen app bundle layout targeting macOS 14+, organized into four buildable phases with explicit verification checkpoints.

**Prerequisites**: Xcode 15+ (macOS 14 SDK), `xcodegen` (`brew install xcodegen`), and an Apple Developer Team configured for macOS App Group signing (`$(TeamIdentifierPrefix)td`).

### Phase 1: Shared Models, IPC Contract & Validation

1.  `./Package.swift` (Create)
    *   **Type / Scope**: Swift Package manifest (macOS 14+).
    *   **Proposed Changes**: Define `ToolDockCore` (library), `tooldockd` (executable), `ToolDockCoreTests`, and `tooldockdTests` targets.
2.  `./Sources/ToolDockCore/Models.swift` (Create)
    *   **Type / Scope**: Shared data models.
    *   **Proposed Changes**: Define `ServiceType`, `ServiceDefinition`, `CommandSpec` (mutually exclusive `shellCommand: String?` or `executable: String?` + `args: [String]`, `cwd`, `env`), `PodmanSpec` (`containerName`), `OllamaSpec` (`host`, `executablePath`), `AppSettings` (`autoStopPodmanMachineWhenIdle: Bool`, `podmanMachineName: String`), `ConfigFile` (`schemaVersion: 1`), `RuntimeStateFile` (`bootTimeTvSec: UInt64`, `records: [RuntimeStateRecord]`), `RuntimeStateRecord` (`serviceId`, `pgid`, `startTimeTvSec`), `ServiceStatus`, `ServiceState` (including `statusDetail: String?`, `restartRequired: Bool`), `PodmanMachineState`, `LoadedOllamaModel`, `LogEntry`, and `WidgetSnapshot` (each service entry includes `autoStart: Bool`).
3.  `./Sources/ToolDockCore/IPCProtocol.swift` (Create)
    *   **Type / Scope**: IPC contract and framing.
    *   **Proposed Changes**: Define `IPCEnvelope`, `IPCErrorCode`, `IPCRequestName` (15 typed RPCs including `start_podman_machine`), `IPCEventName` (`service_state_changed`, `log_line`, `podman_machine_state_changed`), typed payload structs matching the IPC Protocol section, and newline-delimited JSON encode/decode helpers with 1 MB frame limit constant.
4.  `./Sources/ToolDockCore/IPCSocketClient.swift` (Create)
    *   **Type / Scope**: Shared Unix domain socket client.
    *   **Proposed Changes**: Implement one-shot request/response and long-lived line-streaming socket operations against `td.sock` (failing fast with path + `ENAMETOOLONG` when `>= 104` bytes), reused by both `DaemonClient.swift` and `ToggleServiceIntent.swift`.
5.  `./Sources/ToolDockCore/Paths.swift` (Create)
    *   **Type / Scope**: Path resolution utility.
    *   **Proposed Changes**: Centralize paths for `~/Library/Application Support/ToolDock/` (`services.json`, `runtime_state.json`), `~/Library/Logs/ToolDock/` (`tooldockd.log`, `tooldockd.log.1`), `~/.ollama/logs/server.log`, and App Group container (`status.json`, `td.sock`). Read `APP_GROUP_ID` from `Info.plist` when present; otherwise read `com.apple.security.application-groups[0]` from code-signing entitlements via `SecCodeCopySelf` + `SecCodeCopySigningInformation` (used by `tooldockd`). Provide `init(baseDirectory:)` override for `swift test`.
6.  `./Sources/ToolDockCore/Validation.swift` (Create)
    *   **Type / Scope**: Config validator.
    *   **Proposed Changes**: Validate `schemaVersion == 1`, slug regex `^[a-z0-9-]+$` with `-2`/`-3` collision suffix generator for omitted IDs, mutually exclusive `shellCommand` vs `executable`/`args`, `~` expansion + directory existence for `cwd`, port bounds (`1...65535`), and defaulting `port = 11434` for `ollama` services.
7.  `./Tests/ToolDockCoreTests/ValidationTests.swift` (Create)
    *   **Type / Scope**: Unit tests.
    *   **Proposed Changes**: Test `ConfigFile` round-trip encoding/decoding, `schemaVersion` rejection, slug generation/collision suffixing, duplicate ID detection, `shellCommand` vs `executable` exclusivity, `~` `cwd` expansion, `ollama` default port `11434`, and IPC envelope/error framing.

*   **Phase 1 Checkpoint**: `swift test --filter ToolDockCoreTests` passes.

### Phase 2: Helper Daemon (`tooldockd`) & Adapters

8.  `./Sources/tooldockd/ConfigStore.swift` (Create)
    *   **Type / Scope**: Persistent config & runtime state store.
    *   **Proposed Changes**: Ensure `~/Library/Application Support/ToolDock/` exists with mode `0700`. Atomically load/save `services.json` and `runtime_state.json` (mode `0600`, temp sibling + `fsync` + rename); initialize empty v1 config if missing and preserve malformed JSON as `.bak`.
9.  `./Sources/tooldockd/ShellEnv.swift` (Create)
    *   **Type / Scope**: Environment helper.
    *   **Proposed Changes**: Run non-interactive `/bin/zsh -l -c 'printenv PATH'` (stdin `/dev/null`, 3s timeout) once at startup; fall back to `/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin`. Provide `resolveExecutable(_:)` helper mapping bare binary names against captured `PATH`.
10. `./Sources/tooldockd/LogRingBuffer.swift` (Create)
    *   **Type / Scope**: Bounded in-memory log buffer.
    *   **Proposed Changes**: Truncate each line at 16 KB (UTF-8 safe, appending `...[truncated]`), evict oldest entries past 500 lines or 4 MB total per service, and track active stream subscribers.
11. `./Sources/tooldockd/ServiceAdapter.swift` (Create)
    *   **Type / Scope**: Adapter protocol and `posix_spawn` helpers.
    *   **Proposed Changes**: Define the shared async adapter interface and implement `posix_spawn` with `POSIX_SPAWN_SETPGROUP`, `posix_spawn_file_actions_addchdir_np`, pipe file actions, executable path resolution via `ShellEnv`, kernel `pbi_start_tvsec` capture (`proc_pidinfo(..., PROC_PIDTBSDINFO)`), `kern.boottime` lookup (`sysctlbyname`), and `terminateProcessGroup(pgid:)` (`SIGTERM`, 5s grace, `SIGKILL`).
12. `./Sources/tooldockd/CommandAdapter.swift` (Create)
    *   **Type / Scope**: Local command adapter.
    *   **Proposed Changes**: Spawn structured `executable` + `args` or shell mode `["/bin/zsh", "-lc", shellCommand]` in expanded `cwd`, capture `stdout`/`stderr` pipes into `LogRingBuffer`, report `(pgid, startTimeTvSec)` for `runtime_state.json`, and map intentional stop exit `0` to `stopped` and unexpected/non-zero exits to `error`.
13. `./Sources/tooldockd/PodmanAdapter.swift` (Create)
    *   **Type / Scope**: Podman CLI adapter.
    *   **Proposed Changes**: Use `settings.podmanMachineName` (passing `--connection <name>` when non-default). Implement `discoverContainers` (checking `podman machine inspect` first, returning `machineRunning: false` if stopped), `startMachine` (serialized VM lock, 60s timeout + `podman info --format json` readiness check with 5s timeout and 1s retry up to 15s, emitting `podman_machine_state_changed`), `start`/`stop`/`restart` (30s timeout), lazy `podman logs -f --tail 100`, reconciliation skipping `podman ps` when VM stopped, and optional idle VM stop checking `podman ps --format json` for zero running containers.
14. `./Sources/tooldockd/OllamaAdapter.swift` (Create)
    *   **Type / Scope**: Ollama lifecycle and HTTP adapter.
    *   **Proposed Changes**: Probe `GET /api/tags` (1.5s timeout); mark external instances `running` with `external = true` (read-only for stop/restart; return `ERR_EXTERNAL_MANAGED`; transition back to `stopped`/`external = false` if `/api/tags` fails during reconciliation); resolve `executablePath` via `ShellEnv`, pass `OLLAMA_HOST=<host>:<port>`, and spawn `<resolvedPath> serve` via `posix_spawn` when managed; poll `/api/tags` (500ms interval, 15s timeout) to transition `starting` -> `running`; lazily tail `~/.ollama/logs/server.log` for external instances; implement `GET /api/ps` and `POST /api/generate` (`keep_alive: 0`).
15. `./Sources/tooldockd/Supervisor.swift` (Create)
    *   **Type / Scope**: Lifecycle coordinator.
    *   **Proposed Changes**: Enforce per-service serialized async locks (`ERR_OPERATION_IN_PROGRESS`); enforce a shared async semaphore (limit 5) gating all concurrent `command` starts (both login auto-start and `start_service` RPCs); perform crash-orphan cleanup discarding records on `bootTimeTvSec` mismatch and checking `startTimeTvSec - 2 <= pbi_start_tvsec <= daemonStartupTvSec` via `proc_listpids(PROC_PGRP_ONLY, pgid, ...)`; enforce adapter-matched `remove_service` stop timeouts (`10s` for `command`/`ollama`, `35s` for `podman`); run the 30s background reconciliation loop (including 5 MB `tooldockd.log` rotation check); write `<App Group Container>/status.json` atomically (including `autoStart`) on every state change; and handle graceful daemon shutdown.
16. `./Sources/tooldockd/IPCServer.swift` (Create)
    *   **Type / Scope**: Unix domain socket server.
    *   **Proposed Changes**: Fail fast with path + `ENAMETOOLONG` if `td.sock` path `>= 104` bytes; probe/unlink stale socket; bind with mode `0600`; enforce 1 MB max frame size (`ERR_FRAME_TOO_LARGE`); route all 15 RPCs (with non-blocking `start_service`/`stop_service`/`restart_service`/`start_podman_machine`); push events; and auto-unsubscribe disconnected clients so idle log streams stop.
17. `./Sources/tooldockd/main.swift` (Create)
    *   **Type / Scope**: Daemon entry point.
    *   **Proposed Changes**: Create `~/Library/Logs/ToolDock/` (`0700`), rotate `tooldockd.log` -> `tooldockd.log.1` (`0600`) if over 5 MB, open `tooldockd.log` (`0600`, append) and `dup2` onto `STDOUT_FILENO`/`STDERR_FILENO`, install `SIGTERM`/`SIGINT` handlers triggering graceful shutdown in `Supervisor`, load `ConfigStore`, resolve `ShellEnv`, bind `IPCServer`, and run orphan cleanup + login auto-start.
18. `./Tests/tooldockdTests/LogRingBufferTests.swift` (Create)
    *   **Type / Scope**: Unit tests.
    *   **Proposed Changes**: Verify 500-line eviction, 16 KB UTF-8-safe truncation, 4 MB total byte cap, and subscriber teardown.
19. `./Tests/tooldockdTests/ConfigStoreTests.swift` (Create)
    *   **Type / Scope**: Unit tests.
    *   **Proposed Changes**: Verify `0700`/`0600` permissions, missing-file initialization, atomic write, and `.bak` preservation on malformed JSON.
20. `./Tests/tooldockdTests/ShellEnvTests.swift` (Create)
    *   **Type / Scope**: Unit tests.
    *   **Proposed Changes**: Verify non-interactive `PATH` parsing, 3-second timeout fallback, and bare executable resolution.
21. `./Tests/tooldockdTests/PodmanAdapterTests.swift` (Create)
    *   **Type / Scope**: Unit tests (mocked CLI runner).
    *   **Proposed Changes**: Verify discovery when VM stopped vs running, `--connection` flag when non-default `podmanMachineName` is set, serialized VM lock (concurrent starts invoke `podman machine start` once), reconciliation skipping `podman ps` when VM stopped, and idle auto-stop guard with unmanaged container running.
22. `./Tests/tooldockdTests/OllamaAdapterTests.swift` (Create)
    *   **Type / Scope**: Unit tests (mocked HTTP transport).
    *   **Proposed Changes**: Verify external detection, `ERR_EXTERNAL_MANAGED` on stop/restart, external shutdown reconciliation (`running` -> `stopped`, `external = false`), `OLLAMA_HOST` propagation + `/api/tags` startup readiness polling, `/api/ps` decoding, and `/api/generate` (`keep_alive: 0`) unload payload.
23. `./Tests/tooldockdTests/CommandAdapterTests.swift` (Create)
    *   **Type / Scope**: Unit tests (local subprocess).
    *   **Proposed Changes**: Verify `stdout`/`stderr` capture, `shellCommand` argv handling (quotes/`$` intact), missing binary error, non-zero exit -> `error`, and `SIGTERM`-ignoring child tree killed by `SIGKILL` after 5s grace.
24. `./Tests/tooldockdTests/SupervisorTests.swift` (Create)
    *   **Type / Scope**: Unit tests (mocked adapters).
    *   **Proposed Changes**: Verify shared 5-launch semaphore across auto-start and `start_service` fan-out, serialized Podman boot, `ERR_OPERATION_IN_PROGRESS` on overlapping toggles, `update_service` setting `restartRequired = true`, `remove_service` adapter-matched stop timeout (`10s`/`35s`) preserving config on failure, and crash-orphan cleanup verifying `bootTimeTvSec` mismatch discard and `[startTimeTvSec - 2, daemonStartupTvSec]` bounds.
25. `./Tests/tooldockdTests/IPCServerTests.swift` (Create)
    *   **Type / Scope**: Unit tests.
    *   **Proposed Changes**: Verify `0600` socket permissions, newline framing, 1 MB `ERR_FRAME_TOO_LARGE` rejection, stale socket replacement, `start_podman_machine` routing, and auto-unsubscribe on client disconnect.

*   **Phase 2 Checkpoint**: `swift build && swift test` passes all `ToolDockCoreTests` and `tooldockdTests`.

### Phase 3: App Bundle, XcodeGen & Menu Bar App (`ToolDockApp`)

26. `./project.yml` (Create)
    *   **Type / Scope**: XcodeGen specification (`ToolDockApp` target only in Phase 3).
    *   **Proposed Changes**: Define `APP_GROUP_ID = $(TeamIdentifierPrefix)td` and `ToolDockApp` (`com.tooldock.app`) linking local `ToolDockCore`. Add a build script that builds `tooldockd` via SwiftPM, expands `$(TeamIdentifierPrefix)` -> `${DEVELOPMENT_TEAM}.` into `${DERIVED_FILE_DIR}/tooldockd.entitlements`, signs `tooldockd` with that derived entitlements file, copies it to `ToolDock.app/Contents/Helpers/tooldockd`, and copies `./Config/com.tooldock.daemon.plist` to `ToolDock.app/Contents/Library/LaunchAgents/`.
27. `./Config/tooldockd.entitlements` (Create)
    *   **Type / Scope**: Entitlements plist template.
    *   **Proposed Changes**: Grant App Group `$(TeamIdentifierPrefix)td` so `tooldockd` can bind `td.sock` and write `status.json` inside the shared container.
28. `./Config/ToolDock.entitlements` (Create)
    *   **Type / Scope**: Entitlements plist.
    *   **Proposed Changes**: Grant App Group `$(TeamIdentifierPrefix)td` with full App Sandbox disabled.
29. `./Config/ToolDockApp-Info.plist` (Create)
    *   **Type / Scope**: App bundle metadata.
    *   **Proposed Changes**: Set bundle ID `com.tooldock.app`, `LSUIElement = true`, and `APP_GROUP_ID = $(APP_GROUP_ID)`.
30. `./Config/com.tooldock.daemon.plist` (Create)
    *   **Type / Scope**: Embedded `SMAppService.agent` plist.
    *   **Proposed Changes**: Set `Label = com.tooldock.daemon`, `BundleProgram = Contents/Helpers/tooldockd`, `RunAtLoad = true`, and `KeepAlive = { SuccessfulExit: false }` (omitting `StandardOutPath`/`StandardErrorPath`; logging and 5 MB rotation are handled in `main.swift` / `Supervisor.swift`).
31. `./Sources/ToolDockApp/ToolDockApp.swift` (Create)
    *   **Type / Scope**: SwiftUI application entry point.
    *   **Proposed Changes**: Configure `MenuBarExtra` (icon + running count badge `X/Y`), secondary `Window` scenes (`id: "inspector"` and `id: "settings"`), and register both `SMAppService.mainApp` and `SMAppService.agent(plistName: "com.tooldock.daemon.plist")` on first launch.
32. `./Sources/ToolDockApp/DaemonClient.swift` (Create)
    *   **Type / Scope**: IPC client.
    *   **Proposed Changes**: Reuse `ToolDockCore.IPCSocketClient` to connect to App Group `td.sock`, correlate responses by `id`, decode push events, and reconnect with capped exponential backoff (0.5s–5s).
33. `./Sources/ToolDockApp/AppState.swift` (Create)
    *   **Type / Scope**: Observable UI state model.
    *   **Proposed Changes**: Hold service definitions/states, `podmanMachineState`, search/filter state, selected service, live log buffer mirror, and error banners. Trigger `WidgetCenter.shared.reloadAllTimelines()` on `service_state_changed` events (never writes `status.json`).
34. `./Sources/ToolDockApp/MenuBarPopoverView.swift` (Create)
    *   **Type / Scope**: Menu Bar popover UI.
    *   **Proposed Changes**: Trigger immediate `list_services` refresh on open; render running summary, compact `podmanMachineState` pill when at least one Podman service is configured, `Start All` / `Stop All` (skipping external Ollama), search box, filter pills (`All`, `Running`, `Auto-start`, `Stopped/Error`), service rows (status dot, type badge, name, port, `PID · up <uptime>`, external badge with disabled toggle, toggle switch; clicking a row selects it and calls `openWindow(id: "inspector")`), daemon connection banner, `"+ Add Tool"` button, footer Settings button calling `openWindow(id: "settings")`, and footer `Quit ToolDock` button calling `NSApp.terminate(nil)`.
35. `./Sources/ToolDockApp/OnboardingSheetView.swift` (Create)
    *   **Type / Scope**: Add/Edit service form.
    *   **Proposed Changes**: Provide type-specific forms (`Command` defaulting to single `shellCommand` field with expandable structured `executable`+`args` option, directory picker, optional port; `Podman` showing dropdown from `discover_podman_containers`, `"Start Podman Machine"` button wired to `start_podman_machine` when VM is stopped, manual container-name fallback, and optional `port`; `Ollama` with host, port defaulting to `11434`, and executable path), auto-start toggle, and inline validation errors.
36. `./Sources/ToolDockApp/InspectorWindowView.swift` (Create)
    *   **Type / Scope**: Service detail and log viewer UI.
    *   **Proposed Changes**: Show metadata, `Open :<port>` browser button (when `port` is set), `Start`/`Stop`/`Restart`/`Edit`/`Remove` controls, `Restart Required` badge when `restartRequired == true`, informational notice for externally managed Ollama (`"Managed externally — stop via Ollama.app or brew services"`), Auto-start toggle, Ollama loaded models list with **Unload** buttons, and live streaming `stdout`/`stderr` log panel with pause auto-scroll and `"Clear"` (clears local UI mirror only).
37. `./Sources/ToolDockApp/SettingsWindowView.swift` (Create)
    *   **Type / Scope**: Settings window UI.
    *   **Proposed Changes**: Expose `autoStopPodmanMachineWhenIdle`, `podmanMachineName`, `SMAppService.mainApp` and `SMAppService.agent` login-item statuses, and buttons to reveal `services.json` and `~/Library/Logs/ToolDock/` in Finder.
38. `./README.md` (Create)
    *   **Type / Scope**: Project documentation.
    *   **Proposed Changes**: Document XcodeGen setup (`xcodegen generate`), Apple Developer Team signing / App Group configuration, `SMAppService` registration, daemon reload command (`launchctl kickstart -k gui/$(id -u)/com.tooldock.daemon`), manual uninstall cleanup commands (`~/Library/Application Support/ToolDock/`, `~/Library/Logs/ToolDock/`, App Group files), and file/log locations.

*   **Phase 3 Checkpoint**: `xcodegen generate && xcodebuild -project ToolDock.xcodeproj -scheme ToolDockApp -configuration Debug build` succeeds; `ToolDock.app` embeds `Contents/Helpers/tooldockd` and `Contents/Library/LaunchAgents/com.tooldock.daemon.plist`; CUJ 1–3 pass manually.

### Phase 4: Desktop Widget (`ToolDockWidget`) & Shared Intent

39. `./project.yml` (Modify)
    *   **Type / Scope**: XcodeGen specification update.
    *   **Proposed Changes**: Add the `ToolDockWidget` (`com.tooldock.app.widget`) app-extension target linking `ToolDockCore`, embed it in `ToolDockApp`, and attach `./Sources/ToolDockShared/ToggleServiceIntent.swift` to both `ToolDockApp` and `ToolDockWidget`.
40. `./Config/ToolDockWidget.entitlements` (Create)
    *   **Type / Scope**: Entitlements plist.
    *   **Proposed Changes**: Enable WidgetKit App Sandbox and App Group `$(TeamIdentifierPrefix)td`.
41. `./Config/ToolDockWidget-Info.plist` (Create)
    *   **Type / Scope**: Extension bundle metadata.
    *   **Proposed Changes**: Set bundle ID `com.tooldock.app.widget`, `NSExtensionPointIdentifier = com.apple.widgetkit-extension`, and `APP_GROUP_ID = $(APP_GROUP_ID)`.
42. `./Sources/ToolDockShared/ToggleServiceIntent.swift` (Create)
    *   **Type / Scope**: Shared `AppIntent` (compiled into both `ToolDockApp` and `ToolDockWidget`).
    *   **Proposed Changes**: Define `@Parameter var serviceId: String` and `@Parameter var shouldStart: Bool`. Use `ToolDockCore.IPCSocketClient` inside `perform()` to send non-blocking `start_service` or `stop_service`, optionally poll `status.json` for up to 2 seconds so fast `command` transitions settle, and request a widget timeline reload.
43. `./Sources/ToolDockWidget/ToolDockWidget.swift` (Create)
    *   **Type / Scope**: WidgetKit extension UI.
    *   **Proposed Changes**: Define a `systemMedium` widget backed by a `TimelineProvider` reading `<App Group Container>/status.json` (scheduling `.after(Date().addingTimeInterval(5))` best-effort while any service is `starting`/`stopping`, `.after(Date().addingTimeInterval(900))` otherwise). Display at most 6 tiles (running first, then `autoStart`, then alphabetical) wired to `ToggleServiceIntent(serviceId:shouldStart:)` (disabled for `external == true`), plus a `"+N more"` overflow indicator.
44. `./Sources/ToolDockWidget/ToolDockWidgetBundle.swift` (Create)
    *   **Type / Scope**: Widget extension entry point.
    *   **Proposed Changes**: Register `ToolDockWidget` inside a `@main WidgetBundle`.

*   **Phase 4 Checkpoint**: `xcodegen generate && xcodebuild -project ToolDock.xcodeproj -scheme ToolDockApp -configuration Debug build` builds `.app` + `.appex`; toggling a fast `command` service from the Desktop Widget while `ToolDock.app` is quit updates to its terminal state within the 2-second poll + reload (long transitions such as a 60s VM boot update on WidgetKit's best-effort schedule).

## Verification Plan

*   **Compilation/Build**:
    *   `swift build -Xswiftc -warn-concurrency` passes for `ToolDockCore` and `tooldockd`.
    *   `xcodegen generate && xcodebuild -project ToolDock.xcodeproj -scheme ToolDockApp -configuration Debug build` succeeds with `tooldockd` and `ToolDockWidget.appex` embedded in `ToolDock.app`.
*   **Unit Tests & Coverage**:
    *   `swift test --enable-code-coverage` passes all suites in `ToolDockCoreTests` and `tooldockdTests`.
    *   `xcrun llvm-cov report .build/debug/ToolDockPackageTests.xctest/Contents/MacOS/ToolDockPackageTests --instr-profile=.build/debug/codecov/default.profdata` confirms 80%+ line coverage across `ToolDockCore` validation/IPC codec and `tooldockd` adapter state-transition logic.
*   **Manual E2E Verification**:
    *   Verify directory/file permissions: `ls -ld "$HOME/Library/Application Support/ToolDock"` (`0700`), `ls -l "$HOME/Library/Application Support/ToolDock/services.json"` (`0600`), `runtime_state.json` (`0600`), `"$HOME/Library/Logs/ToolDock/tooldockd.log"` (`0600`), and `"$HOME/Library/Group Containers/<TeamID>.td/td.sock"` (`0600`).
    *   **CUJ 1**: Register auto-start and manual-only services (command, Podman container, Ollama), log out and back in, and confirm both `tooldockd` and `ToolDock.app` start automatically, only auto-start services launch, and the Menu Bar badge matches.
    *   **CUJ 2**: Onboard a new local script via `"+ Add Tool"`, toggle it on, quit `ToolDock.app` via `Quit ToolDock` to verify the process stays running under `tooldockd`, toggle a service from the Desktop Widget while `ToolDock.app` is quit, reopen `ToolDock.app` to confirm state sync, then toggle off and verify status transitions to `stopped`.
    *   **CUJ 3**: Test onboarding a Podman container while `podman machine` is stopped (verify `"Start Podman Machine"` invokes `start_podman_machine` + manual fallback works), start the container (confirming VM boots once), inspect streaming `podman logs`, test `autoStopPodmanMachineWhenIdle` with an unmanaged container running (confirming VM stays up), verify external Ollama shows read-only notice with working model unload and transitions to `stopped` when quit externally, and trigger a failing command to confirm `error` state and `stderr` capture.

--------------------------------------------------------------------------------

*Drafted with EGM*
