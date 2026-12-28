# Tabbed Service Detail Views and On-Demand Inspection

*   **Author:** adityars
*   **Status:** Proposed
*   **Date:** 2026-12-28

--------------------------------------------------------------------------------

## Overview

ToolDock is a native macOS 14+ application (`ToolDock.app`) backed by an embedded helper daemon (`tooldockd`) communicating over a Unix domain socket IPC protocol, plus a sandboxed WidgetKit extension (`ToolDockWidget.appex`). ToolDock supports two UI windows (`MainDashboardView` and `InspectorWindowView`) that both render the shared `ServiceDetailView` backed by a singleton `AppState`.

Today, all three service types — shell commands/binaries (`command`), Podman containers (`podman`), and Ollama servers (`ollama`, either ToolDock-managed or externally started by `Ollama.app`/`brew services`) — share one vertical layout in `ServiceDetailView`. This design restructures `ServiceDetailView` so each service type exposes the controls and metadata relevant to it without crowding logs or adding background polling:

*   **Ollama services:** `Models` (default) | `Logs` tabs below the shared header.
*   **Podman container services:** `Overview` (default) | `Logs` tabs below the shared header.
*   **Command services:** No tab switcher; quick actions (`Open in Finder`, `Open in Terminal`, `Copy Command`) live in the Command header action bar and `Logs` occupies the remaining detail-pane height.

Metadata is fetched on demand (on first uncached view of a tab, on explicit `Refresh` / `Cmd+R`, or once after a ToolDock-initiated Ollama model action), and daemon log subscriptions activate only while a `Logs` view is visible.

## Problem Statement

1. **Height-constrained and duplicated Ollama model lists:** In `ServiceDetailView`, Ollama's pull bar, active downloads, loaded models, and installed models are confined to a `maxHeight: 220` point scroll container above the live log pane. Loaded models appear twice (under both "Loaded in Memory" and "Installed Models"), there is no search or filter, and there is no summary of loaded memory or installed disk usage. Existing UI also labels Ollama's `/api/ps` `size` field as `RAM`, even though Ollama reports total loaded memory (RAM + VRAM combined).
2. **Missing container inspection and direct macOS hand-off actions:** Selecting a Podman container service shows header controls (`Open :<port>`, `Start`/`Stop`/`Restart`, `Edit`, `Remove`), an `Auto-start on login` toggle, and raw logs, but provides no container image, ID, port mappings, or mounts, no `Open Shell in Terminal` action, and no manual `Stop Podman Machine` control. Command services lack direct actions to open the working directory in Finder or Terminal or copy the command string.
3. **Limited log filtering and unconditional log streaming:** The log viewer has no search, no `stdout`/`stderr` filter, and no copy button. Selecting any service immediately subscribes to daemon logs (spawning `podman logs -f` or tailing Ollama's `server.log`) even when the user is viewing Ollama models or container metadata.

## Goals

*   Restructure `ServiceDetailView` so each tab or log pane uses the remaining detail-pane height below the shared header (keeping the existing `Auto-start on login` toggle and `statusDetail` bar pinned above the tab switcher):
    *   Ollama: `Models` (default) | `Logs`.
    *   Podman container: `Overview` (default) | `Logs`.
    *   Command: Action bar (`Open in Finder`, `Open in Terminal`, `Copy Command`) in the header with `Logs` occupying the detail body.
*   Replace Ollama's duplicated two-list UI with a single searchable, filterable model list showing total loaded memory, VRAM portion, and deduplicated installed disk usage; existing `InstalledOllamaModel` metadata (`name`, `sizeBytes`, `parameterSize`, `quantizationLevel`, `modifiedAt`); copyable server base URL (`http://<host>:<port>`) and per-model `ollama run <model>`; and pull progress.
*   Give Podman container services an on-demand `Overview` tab showing image, truncated container ID with a button to copy the full ID, port mappings (with clickable `http://localhost:<hostPort>` links for TCP host-bound ports), mounts (source → destination, read-only/read-write), `Open Shell in Terminal` (when running), and an `Updated HH:MM` timestamp with `Refresh` (`Cmd+R`).
*   Provide a manual `Stop Podman Machine` action (alongside `Start Podman Machine` when stopped) in global surfaces — the sidebar `VM:` menu pill in `MainDashboardView` and the `Podman Machine` section in `SettingsWindowView` — reusing the daemon's existing VM lock with an unconditional confirmation dialog warning that stopping the VM stops all running containers inside it.
*   Extend the shared `Logs` tab with client-side (in-buffer) text search, `All` / `stdout` / `stderr` filtering, match count (`filtered / total lines`), `Copy Filtered`, `Copy All`, view-local `Pause auto-scroll`, and `Clear` (clears all buffered UI lines for that service).
*   Subscribe to daemon log streams only while a window is displaying that service's `Logs` view, keeping per-window reference counting intact across `MainDashboardView` and `InspectorWindowView`.
*   Avoid adding background metadata polling in the UI: fetch Ollama model lists and container inspect metadata on demand, refresh Ollama once after each ToolDock-initiated pull/load/unload/delete, and support manual `Refresh` (`Cmd+R`).

## Non-Goals

*   Per-second CPU, RAM, or network polling and live resource charts.
*   An embedded Ollama chat UI or prompt playground.
*   Per-model Ollama `/api/show` inspection (`context_length`, `modelfile`, `tensors`).
*   Adding `family` to `InstalledOllamaModel` (reuse the existing `ToolDockCore` model schema unchanged).
*   Multiple Podman machines or Docker CLI/adapter implementation (deferred to GitHub Issue [#1](https://github.com/Adityars-ibm/ToolDock/issues/1)).
*   Inline environment variables, `.env` file editing, or reserving speculative layout space for them (tracked in GitHub Issue [#3](https://github.com/Adityars-ibm/ToolDock/issues/3)).
*   Changing external Ollama sidebar stop-toggle behavior (tracked in GitHub Issue [#4](https://github.com/Adityars-ibm/ToolDock/issues/4) — currently disabled with tooltip only when `state.external` is true).
*   Changing the read-only `VM:` pill in `MenuBarPopoverView.swift`.
*   Custom `NSTextView` wrapping for live drag-selection preservation across streaming log inserts (use `Pause auto-scroll` + `Copy Filtered` / `Copy All` instead).
*   Persisting service logs to disk (logs remain in the existing 500-line in-memory daemon ring buffer).
*   Changing the daemon's existing 30-second reconciliation loop (`ToolDockDefaults.reconcileIntervalSeconds`).

## Critical User Journeys (CUJs)

### CUJ 1: Managing Ollama Models in a Single List

*   **Given:** An Ollama service (ToolDock-managed or externally started via `Ollama.app` / `brew services`) is running and selected.
*   **When:** The user opens the service (defaulting to `Models`), searches by name/parameter size/quantization, filters by `All`, `Loaded`, or `Installed Only` (unloaded), pulls/loads/unloads/deletes a model, or copies the server base URL or `ollama run <model>`.
*   **Then:** The `Models` tab uses the remaining height below the shared header, displays each model once with loaded/unloaded badges reflecting `/api/ps` and `/api/tags`, shows total loaded memory, VRAM portion, and deduplicated disk size, refreshes once after each pull/load/unload/delete initiated in ToolDock, and displays a static `Updated HH:MM` timestamp with a manual `Refresh` (`Cmd+R`) button.

### CUJ 2: Inspecting a Podman Container and Opening a Shell

*   **Given:** A Podman container service is configured in ToolDock.
*   **When:** The user selects the service (defaulting to `Overview`), and optionally clicks `Open Shell in Terminal` (if running) or `Refresh` (`Cmd+R`).
*   **Then:**
    *   **VM running, container running:** ToolDock fetches container inspect metadata on demand and shows image, truncated ID with a copy-full-ID button, port mappings (clickable localhost links for TCP host-bound ports), mounts, `Updated HH:MM`, and an enabled `Open Shell in Terminal` button that launches a shell via a `0700` temporary `.command` script in `Terminal.app` with no macOS Automation permission prompts.
    *   **VM running, container stopped:** ToolDock shows the container's inspect metadata (if present), disables `Open Shell in Terminal` with a tooltip, and leaves `Start` available in the header.
    *   **VM stopped (or transitioning):** ToolDock does not start the Podman machine during inspection; it shows a VM-stopped card with a `Start Podman Machine` button (disabled while `.starting`, `.stopping`, or `.unavailable`).

### CUJ 3: Stopping the Shared Podman Machine

*   **Given:** The Podman machine is running.
*   **When:** The user clicks `Stop Podman Machine` from the sidebar `VM:` pill menu or `SettingsWindowView` and confirms the warning dialog.
*   **Then:** ToolDock warns that stopping the Podman machine stops all running containers inside the VM (including any not managed by ToolDock). Upon confirmation, `tooldockd` acquires the VM lock, runs `podman machine stop <machineName>`, stops active `podman logs -f` streams, clears managed running state, broadcasts `podman_machine_state_changed`, and reconciles managed container states to `stopped`.

### CUJ 4: Opening a Command Service's Working Directory

*   **Given:** A Command service is configured with a working directory and optional port.
*   **When:** The user selects the service and clicks `Open in Finder`, `Open in Terminal`, `Copy Command`, or `Open :<port>` in the header action bar.
*   **Then:** ToolDock opens the tilde-expanded working directory (via `ToolDockPaths.expandTilde`) in Finder or Terminal without triggering macOS Automation permission prompts, copies the command string to the clipboard, or opens `http://localhost:<port>` in the default browser. If the directory does not exist on disk, `Open in Finder` and `Open in Terminal` are disabled and a tooltip states that the path is missing. The detail body opens directly to `Logs`.

### CUJ 5: Searching Logs Without Background Streaming on Other Tabs

*   **Given:** A user selects a running Ollama or Podman container service on its primary tab (`Models` or `Overview`).
*   **When:** The user switches to the `Logs` tab, enters a search query, selects `stderr`, and clicks `Copy Filtered`.
*   **Then:** ToolDock subscribes to daemon logs only while the `Logs` tab is active (unsubscribing once no window is displaying that service's `Logs` view), displays matching lines with a `filtered / total lines` count, and copies only the filtered lines. Switching back to `Models` or `Overview` releases that window's subscription.

## Proposed Architecture

### System Data Flow

```text
+-------------------------------------------------------------------+
| ToolDockApp (MainDashboardView + InspectorWindowView)             |
|                                                                   |
|  ServiceDetailView (pinned header + conditional tab switcher)     |
|   ├── OllamaModelsTabView       (Models tab; default for ollama)  |
|   ├── ContainerOverviewTabView  (Overview tab; default for podman)|
|   ├── ServiceLogsTabView        (Logs tab; default for command)   |
|   └── TerminalLauncher          (NSWorkspace / 0700 .command)     |
|                                                                   |
|  Sidebar VM: menu pill & SettingsWindowView                       |
|   └── Start / Stop Podman Machine (global VM confirmation dialog) |
|                                                                   |
|  AppState (shared cache: models, inspect, updatedAt, logs)        |
|   └── Tab-scoped UUID owner map for subscribe_logs / unsubscribe  |
+---------------------------+---------------------------------------+
                            | Unix socket IPC (ToolDockCore DTOs)
                            v
+-------------------------------------------------------------------+
| tooldockd                                                         |
|  ├── Supervisor                                                   |
|  │    ├── inspectContainer(serviceId)  [new RPC]                  |
|  │    └── stopPodmanMachine()          [new RPC, non-blocking]    |
|  └── PodmanAdapter                                                |
|       ├── inspectContainer(service:)   [podman inspect --format]  |
|       └── stopMachineLocked(...)       [shared with idle stop]    |
+-------------------------------------------------------------------+
```

### Key Architectural Decisions

1. **Two new IPC RPCs (21 total, keeping `IPCProtocol.swift`, `IPCServer.swift`, `Supervisor.swift`, and `README.md` in sync):**
   *   `inspect_container` (`ServiceIDRequest` → `ContainerInspectResponse`): Read-only, does not acquire the exclusive VM lock (matching existing `discoverContainers()`). If `currentMachineState` is `.starting` or `.stopping`, it short-circuits immediately with `machineRunning: false, inspect: nil`. Otherwise it checks VM state via existing `inspectMachineLocked` without booting the VM; if stopped, it returns `machineRunning: false, inspect: nil`. If running, it runs `podman [connectionArgs] inspect <containerName> --format json` (reusing existing `connectionArgs(for:)` and `timeouts.listContainers` = 15s) and parses a runtime-agnostic `ContainerInspectInfo` (`containerId`, `image`, `state`, `ports`, `mounts`). If the VM is running and the container is missing, it returns `machineRunning: true, inspect: nil`. Keeping `ContainerInspectInfo` runtime-agnostic avoids UI rework when GitHub Issue [#1](https://github.com/Adityars-ibm/ToolDock/issues/1) adds Docker.
   *   `stop_podman_machine` (empty request → `StartPodmanMachineResponse`): Non-blocking, guarded by `Supervisor.podmanMachineOperationActive`. If an operation is already active, returns `StartPodmanMachineResponse(state: podmanMachineState)`. Otherwise delegates to a shared `stopMachineLocked` helper extracted from `PodmanAdapter.maybeStopIdleMachine` (reusing `acquireVMLock()` and existing `timeouts.machineStop` = 30s), treats already-stopped VM output benignly, stops active `podman logs -f` streams, clears `managedRunningServices`, emits `podman_machine_state_changed`, updates `status.json` (the WidgetKit snapshot file), and reconciles managed `.podman` services outside `activeOperations` to `.stopped`.

2. **Reusing existing `ToolDockCore` Ollama models:**
   *   No changes to `InstalledOllamaModel` or `LoadedOllamaModel`.
   *   Unified list merges loaded and installed models by exact name, falling back to `:latest` only when no `:` appears after the last `/` (so registry-prefixed names such as `localhost:5000/model` are not misclassified). A loaded model missing from `/api/tags` stays visible as a Loaded-only row with `Unload`.
   *   Filter chips: `All` (every unique model), `Loaded` (currently in `/api/ps`), `Installed Only` (in `/api/tags` and not in `/api/ps`).
   *   List sort order: loaded models first, then alphabetical (case-insensitive) by name.
   *   Memory & disk summary:
       *   Total loaded memory = `sum(loaded.sizeBytes)`
       *   VRAM portion = `sum(loaded.sizeVramBytes)`
       *   RAM portion (shown only when `> 0`) = `sum(max(0, loaded.sizeBytes - loaded.sizeVramBytes))`
       *   Installed disk size = sum of `sizeBytes` deduplicated by non-nil `digest` (falling back to per-row `sizeBytes` when `digest` is nil), labeled as approximate if any model lacks a digest.

3. **On-Demand Caching and Refresh Policy:**
   *   Use global `appState.podmanMachineState` as the single source of truth for VM running state (no duplicate per-service VM-running map).
   *   Track per-service loading with `Set<String>` in-flight sets instead of global booleans or a separate request-token dictionary (caches are already keyed by `serviceId`).
   *   Fetch on first uncached view of a tab, on explicit `Refresh` (`Cmd+R`), and (for Ollama) once after each pull completion, load, unload, or delete action.
   *   On refresh failure, keep the previous cached snapshot and surface the error inline instead of wiping cached arrays to `[]`.
   *   On `podman_machine_state_changed` / `service_state_changed`, clear affected `containerInspectByService` cache entries (without prefetching unselected services); if that service's `Overview` tab is currently visible and the VM is `.running`, trigger one on-demand re-fetch.
   *   Attach `.keyboardShortcut("r", modifiers: .command)` directly to the active tab's `Refresh` button so `Cmd+R` routes natively to the key window's active view without `@FocusedValue` plumbing.
   *   Clear all per-service cache keys when a service is removed.

4. **Safe macOS hand-off actions (`TerminalLauncher` + `ToolDockCore` script builder):**
   *   **Open in Finder:** Tilde-expand with `ToolDockPaths.expandTilde(in:)` and call `NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath:)`.
   *   **Open in Terminal (`cwd`):** Tilde-expand and open the directory URL with `Terminal.app` (`com.apple.Terminal`, fallback `/System/Applications/Utilities/Terminal.app`) via `NSWorkspace.shared.open(_:withApplicationAt:configuration:)` — no AppleScript Automation permission prompts.
   *   **Open Shell in Terminal (container):** Build the `.command` script using pure helpers in `ToolDockCore` (so `ToolDockCoreTests` can unit-test escaping directly, since `Package.swift` has no `ToolDockApp` test target). Write the `0700` script to `FileManager.default.temporaryDirectory` with:
       *   `#!/bin/zsh -l` and `export PATH="/opt/homebrew/bin:/usr/local/bin:/opt/podman/bin:$PATH"` so `podman` resolves even when launched from a GUI app.
       *   Immediate self-deletion (`rm -f -- "$0"`).
       *   POSIX single-quote escaping (`'` → `'\''`) on every interpolated argument: optional `--connection` and `machineName` (read from `appState.settings.podmanMachineName`, included when `!= AppSettings.defaultPodmanMachineName && !isEmpty`), `exec`, `-it`, container name, and `sh -c 'command -v bash >/dev/null 2>&1 && exec bash || exec sh'`.
       *   Explicit launch with `Terminal.app` via `NSWorkspace.shared.open([scriptURL], withApplicationAt: terminalURL, configuration: .init())` — no AppleScript TCC prompts and no hijacking by text editors associated with `.command`.
   *   **Clickable port mappings:** Render `http://localhost:<hostPort>` as a clickable link only for `tcp` mappings with a non-empty single `hostPort` (not port ranges or `udp`). All other mappings display as copyable plain text.

5. **Dual-window isolation & tab-scoped log subscriptions:**
   *   View-local `@State`: `selectedTab`, model search/filter, log search/stream filter, and `pauseAutoScroll` (so pausing scroll in one window does not freeze the other window).
   *   Shared in `AppState`: fetched model/inspect caches, `updatedAt` timestamps, `logsByService`, and the per-view `UUID` owner map for reference-counted log subscriptions.
   *   Subscribe to daemon logs only when logs are visible (always for Command services; `selectedTab == .logs` for Ollama and Podman), and unsubscribe when leaving `Logs`, switching services, or disappearing.
   *   When switching to a service type that lacks the currently selected tab, reset to that service type's primary tab; preserve `Logs` across service switches.

6. **Log stability & filtering performance:**
   *   Wrap incoming lines in `AppState` with a monotonic local sequence ID (`IdentifiedLogLine`) so SwiftUI's `ForEach` stops using shifting array offsets when the 500-line ring buffer evicts old lines.
   *   Keep SwiftUI `ScrollView` + `LazyVStack` (no `NSTextView`). Compute filtered lines in the tab view; `Clear` clears all locally buffered lines for the service.

## Alternatives Considered

### Alternative A: Vertical Split Pane Keeping Logs Always Visible
*   **Pros:** Logs stay visible while inspecting Ollama models or container metadata.
*   **Cons:** Compresses both sections vertically (the root cause of Ollama's current 220pt scroll container) and still triggers log streaming on every selection.
*   **Reason for Rejection:** Tabs give each view the remaining detail-pane height below the shared header and prevent unconditional log streaming.

### Alternative B: Background Polling Timer and 5-Minute `Stale` State Machine
*   **Pros:** Detects external CLI changes automatically or flags older snapshots with a timed `Stale` badge.
*   **Cons:** Continuous polling uses extra CPU/battery and risks waking the Podman VM. A 5-minute `Stale` timer is misleading for immutable `podman inspect` metadata and adds visibility/debounce/timer state-machine complexity.
*   **Reason for Rejection:** On-demand fetching, a static `Updated HH:MM` timestamp, manual `Refresh` (`Cmd+R`), event-driven cache clearing, and a single post-action refresh for ToolDock-initiated Ollama actions keep the view current without polling or timer state-machine complexity.

### Alternative C: Per-Model Ollama `/api/show` Inspection
*   **Pros:** Surfaces `context_length` and full model architecture details.
*   **Cons:** Adds N+1 HTTP calls or a new IPC RPC, and raw `/api/show` JSON can exceed the 1 MB IPC frame limit due to `modelfile` and `tensors`.
*   **Reason for Rejection:** Existing `InstalledOllamaModel` and `LoadedOllamaModel` fields cover the required metadata without N+1 calls or IPC payload growth.

### Alternative D: Command `Overview` Tab Duplicating Header Fields
*   **Pros:** Uniform two-tab chrome across all three service types.
*   **Cons:** `ServiceDetailView`'s header already displays command/args, `cwd`, PID, uptime, exit code, and `Open :<port>`. Adding an `Overview` tab repeats existing fields and forces an extra click to reach logs.
*   **Reason for Rejection:** Placing Command quick actions in the header action bar and opening Command services directly to `Logs` avoids an extra click and duplicate header fields.

### Alternative E: Global `Stop Podman Machine` Inside Every Container's `Overview` Tab
*   **Pros:** Accessible right next to container info.
*   **Cons:** The Podman machine is a single shared VM across all containers; placing a VM-wide kill switch inside each per-container screen mixes scopes and encourages redundant preflight container-counting code.
*   **Reason for Rejection:** Placed once in global surfaces (sidebar `VM:` menu pill and `SettingsWindowView`) reusing the shared VM stop helper with an unconditional confirmation dialog.

### Alternative F: AppleScript for `Open in Terminal` / `Open Shell in Terminal`
*   **Pros:** Avoids writing a temporary file.
*   **Cons:** Triggers macOS Automation (TCC) permission prompts, breaks if denied, and complicates escaping.
*   **Reason for Rejection:** `NSWorkspace` directory open (for Command `cwd`) and a `0700` self-deleting `.command` script with POSIX single-quote escaping (for container shells) avoid TCC prompts.

### Alternative G: Custom `NSTextView` Wrapper for Live Log Selection Preservation
*   **Pros:** Preserves drag-selection across streaming inserts and supports multi-line drag selection.
*   **Cons:** Adds AppKit bridging, styling, and scroll-pinning maintenance cost that is unnecessary when `Pause auto-scroll` + `Copy Filtered` / `Copy All` already cover log copying.
*   **Reason for Rejection:** Keep SwiftUI `LazyVStack` with monotonic row IDs.

## Risks & Mitigations

| Risk | Impact | Mitigation |
|---|---|---|
| **Shell injection via `containerName` or `podmanMachineName` in `.command` script** | Arbitrary command execution when opening a container shell (`Validation.swift` checks non-empty only). | POSIX single-quote every interpolated argument (`'` → `'\''`), set script mode `0700`, write inside `FileManager.default.temporaryDirectory`, self-delete (`rm -f -- "$0"`), and unit-test escaping in `ToolDockCoreTests`. |
| **Stopping shared Podman VM kills unmanaged containers** | Data loss or disrupted dev environments outside ToolDock. | Show an unconditional confirmation dialog stating that all running containers inside the Podman machine will stop. Place the button only in global VM surfaces (sidebar `VM:` pill and Settings). |
| **Minimal/distroless containers lacking `bash` or `sh`** | Opened Terminal window exits immediately with an error. | Use `sh -c 'command -v bash >/dev/null 2>&1 && exec bash || exec sh'` (so Alpine works); if `sh` is absent, Terminal prints the shell exit error rather than failing silently. |
| **Duplicate overlapping refreshes for the same service** | Redundant CLI/HTTP work or stale state overwriting newer results. | Track per-service in-flight `Set<String>` guards in `AppState` and disable `Refresh` while in flight. |
| **Non-HTTP TCP ports (e.g., Postgres `5432`) opened in browser** | Browser shows connection reset / invalid HTTP response when clicked. | Restrict clickable links to single-port `tcp` bindings; display a neutral link style/tooltip (`Open http://localhost:<port>`). |
| **Large ring buffer filtering on `@MainActor` (500 × 16 KB lines)** | Momentary lag when typing in the log search box on high-volume services. | Perform case-insensitive substring matching only on query/filter/revision changes, not on unrelated view updates. |
| **Leftover `.command` script if `NSWorkspace` launch or Terminal execution fails** | Minor temp file clutter. | Unlink at script start (`rm -f -- "$0"`) and write under `NSTemporaryDirectory()`, which macOS purges periodically. |

## Non-Functional Requirements

*   **Security:** `.command` launcher scripts use mode `0700` and POSIX single-quote escaping. No AppleScript Automation entitlements or TCC prompts are added.
*   **Performance & Timeouts:** No additional background polling timers or RPC loops. `inspect_container` reuses `timeouts.listContainers` (15s); `stop_podman_machine` reuses `timeouts.machineStop` (30s). Log filtering operates within the existing 500-line / 4 MB daemon ring buffer bound.
*   **Concurrency:** All new `ToolDockCore` models conform to `Codable`, `Sendable`, and `Equatable` (`swift build -Xswiftc -warn-concurrency` clean with 0 warnings). `DaemonClient`'s event read loop remains non-blocking (dispatch `onConnectionStateChanged` and follow-up RPC refreshes inside `Task` blocks rather than awaiting inline before `for try await` completes).
*   **Backward Compatibility:** No changes to `services.json` (persistent service config), `runtime_state.json` (crash-orphan tracking), or `status.json` (WidgetKit snapshot) schemas. Existing RPCs retain their exact wire formats.

--------------------------------------------------------------------------------

## Detailed Implementation Plan

### Phase 1: `ToolDockCore` Models, IPC Contract & Shell Escaping Helpers

#### 1. `Sources/ToolDockCore/Models.swift` (Modify)
*   **Type / Scope:** Shared models (`ToolDockCore`)
*   **Proposed Changes:** Add `Codable, Sendable, Equatable` structs for runtime-agnostic container inspection:
    *   `ContainerPortMapping` (`containerPort: String`, `proto: String`, `hostIp: String?`, `hostPort: String?`).
    *   `ContainerMount` (`type: String`, `source: String`, `destination: String`, `rw: Bool`).
    *   `ContainerInspectInfo` (`containerId: String`, `image: String`, `state: String`, `ports: [ContainerPortMapping]`, `mounts: [ContainerMount]`).
    *   No changes to `InstalledOllamaModel`, `LoadedOllamaModel`, or `LogEntry`.

#### 2. `Sources/ToolDockCore/IPCProtocol.swift` (Modify)
*   **Type / Scope:** IPC protocol definition (`ToolDockCore`)
*   **Proposed Changes:**
    *   Add `IPCRequestName.inspectContainer = "inspect_container"` and `IPCRequestName.stopPodmanMachine = "stop_podman_machine"`.
    *   Add `ContainerInspectResponse` (`machineRunning: Bool`, `inspect: ContainerInspectInfo?`).
    *   Reuse `ServiceIDRequest` for `inspect_container` and existing `StartPodmanMachineResponse` (`{ state: PodmanMachineState }`) for `stop_podman_machine`.

#### 3. `Sources/ToolDockCore/ShellCommandBuilder.swift` (Create)
*   **Type / Scope:** Pure shell-escaping utility (`ToolDockCore`)
*   **Proposed Changes:**
    *   Add pure helpers to POSIX single-quote arguments (`'` → `'\''`) and build the self-deleting container shell `.command` script (`#!/bin/zsh -l`, `export PATH="/opt/homebrew/bin:/usr/local/bin:/opt/podman/bin:$PATH"`, `rm -f -- "$0"`, optional `--connection <machineName>` when `machineName != AppSettings.defaultPodmanMachineName && !machineName.isEmpty`, `exec -it <containerName> sh -c 'command -v bash >/dev/null 2>&1 && exec bash || exec sh'`).

#### 4. `Tests/ToolDockCoreTests/ShellCommandBuilderTests.swift` (Create)
*   **Type / Scope:** Unit tests (`Swift Testing`)
*   **Proposed Changes:** Verify POSIX single-quoting and script output for normal names, spaces, single quotes, backticks, `$(...)`, semicolons, default vs. non-default `machineName`, and empty `machineName`.

*   **Phase 1 Checkpoint:** `swift build -Xswiftc -warn-concurrency && swift test --enable-swift-testing --disable-xctest`

---

### Phase 2: `tooldockd` Adapter, Supervisor, IPC & Tests

#### 5. `Sources/tooldockd/ServiceAdapter.swift` (Modify)
*   **Type / Scope:** Adapter protocol (`tooldockd`)
*   **Proposed Changes:** Add `inspectContainer(service: ServiceDefinition) async throws -> ContainerInspectResponse` and `stopMachine() async throws -> PodmanMachineState` to `PodmanAdapterProtocol`.

#### 6. `Sources/tooldockd/PodmanAdapter.swift` (Modify)
*   **Type / Scope:** Podman daemon adapter (`tooldockd`)
*   **Proposed Changes:**
    *   Implement `inspectContainer(service:)`: resolve `podman`, read `settings.podmanMachineName`, short-circuit with `ContainerInspectResponse(machineRunning: false, inspect: nil)` if `currentMachineState` is `.starting` or `.stopping` (no `acquireVMLock()`). Otherwise check VM state via existing `inspectMachineLocked` without starting the VM; if not `.running`, return `machineRunning: false, inspect: nil`. When running, execute `podman [connectionArgs] inspect <containerName> --format json` with existing `timeouts.listContainers` (15s). If exit code is non-zero (e.g., container deleted externally), return `machineRunning: true, inspect: nil`.
    *   Parse `podman inspect --format json` array element `[0]` with exact key mapping:
        *   `Id` → `containerId`
        *   `ImageName` fallback `Config.Image` fallback `Image` → `image`
        *   `State.Status` → `state`
        *   `NetworkSettings.Ports`: handle `null`/missing map; for each `"<port>/<proto>"` entry, expand `null`/empty bindings to one unmapped `ContainerPortMapping`, or each `{"HostIp", "HostPort"}` object to one mapping; sort deterministically by `(containerPort, proto, hostPort ?? "")`.
        *   `Mounts`: handle `null`/missing array; map `Type`, `Source`, `Destination`, `RW` (default `true`).
        *   Empty array or invalid JSON throws `IPCErrorPayload(code: .internal, ...)`.
    *   Extract private `stopMachineLocked(podman:machineName:)` shared by both `maybeStopIdleMachine` and new `stopMachine()`: acquires `acquireVMLock()` / `defer { releaseVMLock() }`, sets `.stopping`, runs `podman machine stop <machineName>` with existing `timeouts.machineStop` (30s), treats `"is not running"` / `"already stopped"` stderr benignly as `.stopped`, stops active `podman logs -f` streams (`stopAllLogStreams()`), clears `managedRunningServices`, and transitions to `.stopped` (or `.error` on failure).

#### 7. `Sources/tooldockd/Supervisor.swift` & `Sources/tooldockd/IPCServer.swift` (Modify)
*   **Type / Scope:** Daemon RPC router and coordinator (`tooldockd`)
*   **Proposed Changes:**
    *   Add `Supervisor.inspectContainer(serviceId:)` validating service exists (`.notFound`) and has type `.podman` (`.validation`).
    *   Add non-blocking `Supervisor.stopPodmanMachine()`: if `podmanMachineOperationActive == true`, return `StartPodmanMachineResponse(state: podmanMachineState)`. Otherwise set `podmanMachineOperationActive = true`, set state `.stopping`, emit `podman_machine_state_changed`, update `status.json`, and run `podmanAdapter.stopMachine()` inside a `Task`. When final state is `.stopped`, transition managed `.podman` services not in `activeOperations` to `.stopped`, update `status.json`, and emit final `podman_machine_state_changed`.
    *   Route `inspect_container` and `stop_podman_machine` in `IPCServer.swift`.

#### 8. `Tests/tooldockdTests/PodmanAdapterTests.swift`, `Tests/tooldockdTests/IPCServerTests.swift`, `Tests/tooldockdTests/SupervisorTests.swift` (Modify)
*   **Type / Scope:** Unit tests (`Swift Testing`)
*   **Proposed Changes:**
    *   Update `StubPodmanAdapter` (`IPCServerTests.swift:7`) and `FakePodmanAdapter` (`SupervisorTests.swift:49`) to conform to the extended `PodmanAdapterProtocol`.
    *   `PodmanAdapterTests`: parse `podman inspect` JSON (full ports/mounts, `null` ports/mounts, unmapped exposed ports, multi-binding expansion, `ImageName` vs `Config.Image` fallback, empty array/invalid JSON errors); verify `inspectContainer` short-circuits during `.starting`/`.stopping` and returns `machineRunning: false` when VM stopped without booting VM; verify missing container returns `machineRunning: true, inspect: nil`; verify `stopMachine` transitions `.stopping → .stopped`, treats already-stopped benignly, stops log streams, clears `managedRunningServices`, and transitions to `.error` on failure.
    *   `IPCServerTests`: round-trip encode/decode for `inspect_container` and `stop_podman_machine`.
    *   `SupervisorTests`: `inspectContainer` rejects non-podman services and unknown IDs; `stopPodmanMachine` is non-blocking, deduplicates concurrent calls via `podmanMachineOperationActive`, emits `podman_machine_state_changed`, and reconciles managed Podman services outside `activeOperations` to `.stopped`.

*   **Phase 2 Checkpoint:** `swift build -Xswiftc -warn-concurrency && swift test --enable-swift-testing --disable-xctest`

---

### Phase 3: `ToolDockApp` State, Hand-Off Utility & Views

#### 9. `Sources/ToolDockApp/AppState.swift` (Modify)
*   **Type / Scope:** Client state store (`ToolDockApp`)
*   **Proposed Changes:**
    *   Add `IdentifiedLogLine: Identifiable, Sendable, Equatable` (`id: Int`, `entry: LogEntry`) and monotonic `nextLogLineId` counter; update `logsByService`, `selectedLogs`, `subscribeLogs(serviceId:)`, and `handleEvent(.logLine)`.
    *   Add caches: `ollamaModelsUpdatedAt: [String: Date]`, `containerInspectByService: [String: ContainerInspectInfo]`, `containerInspectUpdatedAt: [String: Date]`, `containerInspectError: [String: String]`. Use global `podmanMachineState` (no duplicate `containerInspectVMRunning`).
    *   Replace global `isLoadingModels` / `isLoadingInstalledModels` booleans with per-service `Set<String>` in-flight sets (`loadingOllamaModels: Set<String>`, `loadingInstalledOllamaModels: Set<String>`, `inspectingContainers: Set<String>`) to prevent multi-window flicker and duplicate overlapping refreshes for the same `serviceId`.
    *   Preserve last-known-good Ollama model arrays and container inspect snapshots on transient refresh errors instead of clearing to `[]` or `nil`.
    *   Update `unloadOllamaModel` to refresh `/api/ps` and stamp `ollamaModelsUpdatedAt[serviceId]`. Keep existing Ollama auto-fetch on `.running` in `handleEvent(.serviceStateChanged)` and stamp `ollamaModelsUpdatedAt[serviceId]` after successful fetches.
    *   In `handleEvent(.podmanMachineStateChanged)` and `.serviceStateChanged` (for `.podman`), clear affected `containerInspectByService` entries; do not prefetch unselected services.
    *   Add `inspectContainer(serviceId:)` and `stopPodmanMachine()` RPC methods.
    *   Clean up all new per-service cache keys in `removeService(id:)`.

#### 10. `Sources/ToolDockApp/Detail/TerminalLauncher.swift` (Create)
*   **Type / Scope:** macOS hand-off utility (`ToolDockApp`)
*   **Proposed Changes:**
    *   `openInFinder(cwd:)`: tilde-expand via `ToolDockPaths.expandTilde(in:)`, check directory exists, open with `NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath:)`.
    *   `openInTerminal(cwd:)`: tilde-expand, check directory exists, resolve `Terminal.app` via `NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal")` (fallback `/System/Applications/Utilities/Terminal.app`), open directory URL with `NSWorkspace.shared.open(_:withApplicationAt:configuration:)`.
    *   `openContainerShell(containerName:machineName:)`: generate script using `ToolDockCore`'s shell-command builder, write to `FileManager.default.temporaryDirectory` with mode `0700`, and open explicitly with `Terminal.app`.

#### 11. `Sources/ToolDockApp/InspectorWindowView.swift` (Modify)
*   **Type / Scope:** Inspector window shell (`ToolDockApp`)
*   **Proposed Changes:** Move `ServiceDetailView` into `Sources/ToolDockApp/Detail/ServiceDetailView.swift`, retaining `InspectorWindowView`, `ServiceDetailEmptyStateView`, and `ServiceStatusStyle` in `InspectorWindowView.swift`.

#### 12. `Sources/ToolDockApp/Detail/ServiceDetailView.swift` (Create)
*   **Type / Scope:** Shared detail shell (`ToolDockApp`)
*   **Proposed Changes:**
    *   Shared pinned header: status dot, name, status label, existing `Restart Required` pill (shown when config changed while running), summary text, `cwd` / PID / uptime / exit code / error message, primary action buttons (`Open :<port>`, `Start`/`Stop`/`Restart`, `Edit`, `Remove`), external-Ollama notice banner, and existing Secondary Controls bar (`Auto-start on login` toggle + `statusDetail`) pinned above the tab switcher.
    *   For Command services: add `Open in Finder`, `Open in Terminal`, and `Copy Command` buttons to the header action bar (disabling directory buttons with missing-path tooltip if directory does not exist), and render `ServiceLogsTabView` directly below the header.
    *   For Ollama and Podman container services: render segmented tab switcher (`Models` | `Logs` or `Overview` | `Logs`) using view-local `@State`, resetting to primary tab only when switching to a service type that lacks the selected tab (preserving `Logs` across service switches).
    *   Tab-scoped log subscription: call `acquireLogSubscription` only when logs are visible (always for Command; `selectedTab == .logs` for Ollama/Podman), and `releaseLogSubscription` when leaving logs, changing services, or disappearing.

#### 13. `Sources/ToolDockApp/Detail/OllamaModelsTabView.swift` (Create)
*   **Type / Scope:** Ollama Models tab (`ToolDockApp`)
*   **Proposed Changes:**
    *   Move `pullModelName`, `modelPendingDeletion` alert, and `formatBytes` here from `ServiceDetailView`.
    *   Summary & freshness strip: total loaded memory, VRAM portion (and RAM portion when `> 0`), deduplicated installed disk size, model count, `Updated HH:MM`, and `Refresh` button with `.keyboardShortcut("r", modifiers: .command)` (disabled while in flight).
    *   Quick-copy server base URL (`http://<host>:<port>`).
    *   Search box + filter chips (`All`, `Loaded`, `Installed Only`).
    *   Pull bar + active pull progress rows (insert optimistic `"Starting pull…"` placeholder before sending `.ollamaPullModel` and never overwrite a faster daemon `ollama_pull_progress` event after the RPC returns).
    *   Unified deduplicated model list merging `/api/ps` and `/api/tags` (append `:latest` fallback only when no `:` appears after the last `/`; loaded-only rows preserved), sorted loaded-first then alphabetically, showing `name`, `sizeBytes`, `parameterSize`, `quantizationLevel`, `modifiedAt`, loaded/unloaded badge, copy `ollama run <model>`, `Load`/`Unload`, and `Delete` confirmation.

#### 14. `Sources/ToolDockApp/Detail/ContainerOverviewTabView.swift` (Create)
*   **Type / Scope:** Podman container Overview tab (`ToolDockApp`)
*   **Proposed Changes:**
    *   Freshness bar: `Updated HH:MM` + `Refresh` button with `.keyboardShortcut("r", modifiers: .command)` (disabled while in flight).
    *   When `appState.podmanMachineState != .running`: render a VM-stopped card with a `Start Podman Machine` button (disabled during `.starting`, `.stopping`, or `.unavailable`); trigger one-shot `inspectContainer` when `podmanMachineState` transitions to `.running` while this tab is visible.
    *   When VM is running: handle initial spinner (in-flight with no cached data), inline error banner (preserving any cached inspect snapshot), and `inspect == nil` empty state (container not found in VM). Otherwise render runtime-agnostic inspect cards showing Image, truncated Container ID (12 chars) with Copy Full ID button, State, Port Mappings (clickable `http://localhost:<hostPort>` for single `tcp` host-bound ports, copyable plain text otherwise), Mounts (`source → destination`, `RW`/`RO`), and `Open Shell in Terminal` (disabled when container is not running, passing `appState.settings.podmanMachineName`).
    *   No `Stop Podman Machine` button inside this per-container tab.

#### 15. `Sources/ToolDockApp/Detail/ServiceLogsTabView.swift` (Create)
*   **Type / Scope:** Shared Logs tab (`ToolDockApp`)
*   **Proposed Changes:**
    *   Toolbar: search field, stream filter (`All` / `stdout` / `stderr`), match counter (`filtered / total lines`), `Copy Filtered`, `Copy All`, view-local `@State pauseAutoScroll`, and `Clear` (with tooltip noting it clears all locally buffered lines for this service).
    *   `ScrollViewReader` + `ScrollView` + `LazyVStack` keyed by `IdentifiedLogLine.id`.

#### 16. `Sources/ToolDockApp/MainDashboardView.swift` & `Sources/ToolDockApp/SettingsWindowView.swift` (Modify)
*   **Type / Scope:** Global Podman machine controls (`ToolDockApp`)
*   **Proposed Changes:**
    *   Convert the sidebar `VM:` pill in `MainDashboardView` into a menu offering `Start Podman Machine` (when stopped/error) or `Stop Podman Machine` (when running) — disabled while `.starting`, `.stopping`, or `.unavailable` — with an unconditional confirmation dialog warning that stopping the Podman machine stops all running containers inside it. (Leave `MenuBarPopoverView.swift`'s `VM:` pill read-only.)
    *   Add matching `Start Podman Machine` / `Stop Podman Machine` button and confirmation dialog to the `Podman Machine` section of `SettingsWindowView`, increasing the fixed window height from `420` to `460` if needed so controls do not clip.
    *   Leave the `MainDashboardView` toolbar `Refresh` button calling `refreshServices()` (no conflicting `Cmd+R` shortcut on the toolbar button).

*   **Phase 3 Checkpoint:** `xcodegen generate && xcodebuild -project ToolDock.xcodeproj -scheme ToolDockApp -configuration Debug build && codesign --verify --deep --strict "<path-to-ToolDock.app>"`

---

### Phase 4: Documentation

#### 17. `README.md` (Modify)
*   **Type / Scope:** Documentation
*   **Proposed Changes:** Update the architecture bullet for `Sources/ToolDockCore/` (`**19 typed RPCs**` → `**21 typed RPCs**`) and the `Sources/ToolDockApp/` detail-view summary bullet.

### Verification Plan

*   **Compilation & Strict Concurrency:** `swift build -Xswiftc -warn-concurrency` (0 warnings).
*   **Unit Tests:** `swift test --enable-swift-testing --disable-xctest`.
*   **Xcode Project & App Bundle:** `xcodegen generate && xcodebuild -project ToolDock.xcodeproj -scheme ToolDockApp -configuration Debug build`.
*   **Code Signature:** `codesign --verify --deep --strict "<path-to-ToolDock.app>"`.
*   **Daemon Reload:** `launchctl kickstart -k "gui/$(id -u)/com.tooldock.daemon"`.
*   **Manual Verification:**
    *   Ollama `Models` tab: verify single deduplicated list, `:latest` matching (including `localhost:5000/model`), loaded-first sort, memory/VRAM/disk summary, search/filter chips, copy base URL and `ollama run <model>`, pull/load/unload/delete refresh, and `Updated HH:MM`.
    *   Podman `Overview` tab: verify inspect renders image/ID/ports/mounts when VM running, does not boot VM when stopped, auto-refreshes once when VM transitions to `.running` while open, `Open Shell in Terminal` works on both `bash` and Alpine (`sh`-only) containers without Automation prompts and resolves `podman` from Homebrew, and global `Stop Podman Machine` shows confirmation and updates managed container states.
    *   Command detail view: verify `Open in Finder`, `Open in Terminal`, `Copy Command`, missing-directory disabled state, and immediate `Logs` view without an `Overview` tab.
    *   Dual-window & `Logs` tab: open both `MainDashboardView` and `InspectorWindowView` on the same service; confirm switching away from `Logs` in one window does not stop streaming in the other, `pauseAutoScroll` stays independent per window, `Cmd+R` targets the active tab in the key window, and search, `stderr` filter, `Copy Filtered`, `Copy All`, and `Clear` work as expected.

--------------------------------------------------------------------------------

*Drafted with EGM*
