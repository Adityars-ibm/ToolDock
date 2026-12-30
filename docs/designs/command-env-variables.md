# Command Service Environment Variables & `.env` Support

- **Author:** adityars
- **Status:** Draft
- **Date:** 2026-12-30

--------------------------------------------------------------------------------

## Overview

ToolDock lets macOS developers register and supervise local Command services from the onboarding and edit sheet ([OnboardingSheetView.swift](../../Sources/ToolDockApp/OnboardingSheetView.swift)). Although `CommandSpec.env` already exists in the persisted service model ([Models.swift](../../Sources/ToolDockCore/Models.swift)) and is merged into child processes by `tooldockd` ([CommandAdapter.swift](../../Sources/tooldockd/CommandAdapter.swift)), the UI exposes no way to configure environment variables or point a service at a project `.env` file.

This design adds environment variable configuration for **Command services only** through a compact **Environment Variables** summary row in `OnboardingSheetView` that opens a dedicated popup editor. Users choose one mutually exclusive source per service: either an **Inline table** stored in `services.json` (`0600` plaintext) or a **Linked `.env` file path** read fresh by `tooldockd` on every start and restart.

## The Problem

Local developer services routinely depend on environment variables—API URLs, feature flags, database connection strings, port overrides, or third-party tokens. Today in ToolDock:

1. **No UI for `CommandSpec.env`:** Users cannot set or inspect inline environment variables in `OnboardingSheetView` without hand-editing `services.json`, and editing an existing service offers no visibility into preserved `env` entries.
2. **Workaround friction:** Users who rely on a project `.env` file must wrap every command in a custom shell snippet (for example, `set -a; source .env; set +a; ...`), which is error-prone across quoting styles, does not work in structured executable mode, and hides syntax or missing-file failures inside service stdout/stderr logs.
3. **Secret hygiene tension:** Copying project secrets into plaintext `services.json` duplicates sensitive values outside the project directory, while macOS Keychain is not lightweight for ToolDock's standalone SwiftPM LaunchAgent (`tooldockd`) due to provisioning profile and ACL prompt constraints.

**Proposed Solution:** Expose a compact summary row and popup editor in `OnboardingSheetView` supporting mutually exclusive Inline or Linked `.env` configuration, backed by a shared `.env` loader/parser in `ToolDockCore`, daemon save-time validation, and default value masking in the UI.

## Goals

- Allow users to configure environment variables for any Command service directly from `OnboardingSheetView` without increasing form height for services that need none.
- Support two mutually exclusive sources per Command service:
  - **Inline table:** Add/edit/remove key-value rows, bulk-paste `KEY=VALUE` blocks, and run one-time merge import from a `.env` file, saved in `services.json` (`0600`) with a plaintext storage warning.
  - **Linked `.env` file:** Select a `.env` file via file picker (with hidden dotfiles visible) or enter a path (relative to `spec.cwd`, `~/...`, or absolute), storing only the path in `services.json` and loading values fresh on every start/restart.
- Block saving during onboarding/editing if a linked `.env` file is missing, unreadable by `tooldockd`, or malformed, and abort startup (transitioning the service to `.error`) if an already-configured `.env` file later fails to load or parse.
- Protect secret values from leaking into `services.json` (in Linked mode), `status.json` (WidgetKit snapshot), `ServiceState.errorMessage`, `tooldockd.log`, or unmasked UI views.
- Preserve `schemaVersion = 1` backward compatibility with existing `services.json` files and prevent deleted `.env` files from triggering config resets at daemon boot.
- Allow structured-mode Command services to resolve `spec.executable` using a custom `PATH` override.

## Non-Goals

- **Podman container environment overrides:** ToolDock supervises existing containers via `podman start`, which cannot inject `-e` or `--env-file` values without recreating containers.
- **Ollama environment variables:** Excluded because ToolDock cannot inject env vars into already-running external Ollama servers and `OLLAMA_HOST` overlaps the existing Host and Port fields.
- **macOS Keychain storage:** Deferred due to provisioning-profile requirements for Data Protection Keychain on standalone `tooldockd` and ACL authorization prompts for Legacy login Keychain.
- **Layering Linked `.env` + Inline overrides simultaneously:** Each Command service uses at most one active source to avoid precedence ambiguity.
- **Live file watching or auto-restart on `.env` edits:** No FSEvents watcher or periodic `stat()` polling; users manually restart running services to pick up external `.env` edits.
- **Shell-style variable interpolation or multiline `.env` values:** `$` is treated literally (no `${VAR}` expansion) to avoid corrupting passwords and hashes; grammar is strictly single-line.
- **Environment UI in `ServiceDetailView` / inspector windows:** UI scope stays inside `OnboardingSheetView` in v1.

## Open Questions

None.

## Critical User Journeys (CUJs)

### CUJ 1: Configure Inline Environment Variables for a Command Service

- **Given:** The user opens `OnboardingSheetView` to add or edit a Command service.
- **When:** The user clicks the **Environment Variables** summary row to open the popup editor, selects **Inline**, adds key/value rows, pastes a `KEY=VALUE` block, or imports from a `.env` file, clicks **Done**, and saves the service.
- **Then:** Values appear masked by default (`••••••`) with a Reveal/Hide toggle, a plaintext storage warning is shown, duplicate or invalid keys block applying/saving without echoing secrets, `services.json` persists `CommandSpec.env` with `envFile` omitted, and starting the service passes those variables to the child process.

### CUJ 2: Link a Project `.env` File to a Command Service

- **Given:** A project directory (`spec.cwd`) contains a valid `.env` file (a hidden dotfile).
- **When:** The user opens the Environment Variables popup editor, selects **Linked `.env` file**, picks `.env` via the file picker (which shows hidden files) or enters `.env`, verifies the parsed key names and count in the preview, clicks **Done**, and saves the service.
- **Then:** `tooldockd` validates that the file exists, is a regular readable file within the 1 MB limit, and parses cleanly before saving; `services.json` stores only `envFile` with `env = [:]`; and every `start` or `restart` reads the current on-disk `.env` file fresh and injects its variables into the child process.

### CUJ 3: Linked `.env` File Missing, Unreadable, or Malformed

- **Given:** A Command service is configured with a linked `.env` file (either during onboarding/edit or after saving).
- **When:** The `.env` file is missing, unreadable (for example, macOS `EPERM` in a TCC-protected folder), not a regular file, or contains invalid syntax, and the user either clicks **Save** or starts/restarts the service.
- **Then:** Save is blocked during onboarding/edit, and startup is aborted (transitioning the service to `.error`) if the failure happens after saving. The error reports the file path, 1-based line number (for syntax errors), and structural reason—never echoing raw line contents or secret values.

### CUJ 4: Switch Between Sources or Clear Environment Variables

- **Given:** An existing Command service has inline variables configured (or a linked `.env` file).
- **When:** The user opens the popup editor, switches to the other source (or clears the active source), clicks **Done**, and saves.
- **Then:** Only the active source is persisted (`env = [:]` when Linked; `envFile = nil` when Inline; both cleared when empty), eliminating stale secrets from `services.json`. If the service is currently running, `tooldockd` marks it `restartRequired = true`.

## Technical Plan (Architecture)

### End-to-End Flow

```text
+-----------------------------------------------------------------------+
| ToolDockApp (OnboardingSheetView -> EnvironmentVariablesEditorSheet)  |
|  - Compact summary row ("None", "3 inline vars", "Linked: .env")      |
|  - Popup editor: mutually exclusive Inline table vs Linked .env file  |
|  - Inline: masked rows + bulk paste popover + one-time .env import    |
|  - Linked: hidden-file picker + debounced async key-names preview     |
+------------------------------------+----------------------------------+
                                     | IPC: add_service / update_service
                                     | (existing RPCs; additive optional
                                     |  CommandSpec.envFile field)
                                     v
+-----------------------------------------------------------------------+
| tooldockd (Supervisor.addService / updateService)                     |
|  1. ToolDockValidator (structural invariants, zero .env disk I/O)     |
|  2. If envFile != nil & checkWorkingDirectoryExists:                  |
|       DotEnvLoader.load(path:) -> DotEnvParser.parse(_:sourceLabel:)  |
|       (blocks save on missing, non-regular, >1 MB, EPERM, bad syntax) |
|  3. ConfigStore.saveConfig() (0600 atomic write; schemaVersion = 1)   |
|  4. Marks running service restartRequired = true on update_service    |
+------------------------------------+----------------------------------+
                                     | On start / restart
                                     v
+-----------------------------------------------------------------------+
| tooldockd (CommandAdapter.start)                                      |
|  1. Enforces mutual exclusion between spec.env and spec.envFile       |
|  2. If envFile != nil: loads & parses fresh via DotEnvLoader/Parser   |
|     (aborts start and sets ServiceState.error on failure)             |
|  3. Computes env = shellEnv.mergedEnvironment(overrides:)             |
|  4. Shell mode: /bin/zsh -lc <shellCommand> (unchanged)               |
|     Structured mode: resolves spec.executable using merged PATH       |
+-----------------------------------------------------------------------+
```

### Data Model & Schema Compatibility (`ToolDockCore`)

- Add an optional `envFile` path field to `CommandSpec` in [Models.swift](../../Sources/ToolDockCore/Models.swift), preserving `schemaVersion = 1` compatibility and omitting the `envFile` key in `services.json` when unset.
- Decoding `CommandSpec` performs zero filesystem I/O so a deleted or malformed `.env` file never causes [ConfigStore.swift](../../Sources/tooldockd/ConfigStore.swift) to back up and reset `services.json` on daemon boot.
- `ConfigStore` persistence (`0600`, atomic write) and `WidgetSnapshot` (`status.json`, which does not serialize `CommandSpec`) remain unchanged.

### Path Resolution & Structural Validation (`ToolDockCore`)

- Path resolution for `envFile` (absolute, `~/...`, or relative to `spec.cwd`) and display normalization (relative to `cwd` when inside `cwd`, else `~/...` when inside home directory, with directory-boundary matching) live in [Paths.swift](../../Sources/ToolDockCore/Paths.swift), sharing tilde contraction with `OnboardingSheetView`.
- [Validation.swift](../../Sources/ToolDockCore/Validation.swift) (`ToolDockValidator`) stays limited to structural invariants for environment configuration (no `.env` disk reads): mutual exclusion between `env` and `envFile`, non-empty trimmed `envFile` when present, valid inline keys, and rejection of NUL bytes in keys, values, and `envFile`.
- Validation errors never echo raw invalid keys containing `=`; errors report by 1-based sorted entry index instead.

### Shared `.env` Loader & Minimal Grammar (`ToolDockCore`)

- A shared `ToolDockCore` module (`DotEnv.swift`) is used by both `ToolDockApp` and `tooldockd` without adding new IPC RPC methods.
- **Regular-file loader (`DotEnvLoader`):** Performs a non-blocking regular-file read capped at 1 MB, rejecting directories, FIFOs, sockets, device files, NUL bytes, and invalid UTF-8, and mapping `EPERM`/`EACCES` to remediation text pointing out macOS folder-permission restrictions.
- **Single-line parser (`DotEnvParser`):** Strips optional UTF-8 BOM, handles `\r\n`/`\n`, skips blank lines and full-line `#` comments, supports optional leading `export ` (with optional leading horizontal whitespace), splits on the first `=`, trims horizontal whitespace around keys and before opening quotes, parses single-quoted raw values and double-quoted values (`\"` and `\\` unescaping only, other backslash sequences such as `\n`/`\t` kept literal), rejects unclosed quotes, multiline values, unescaped interior quotes, and trailing non-whitespace tokens after closing quotes, preserves `=`, `$`, and `#` literally in unquoted values, and resolves duplicate keys last-wins.
- Parse errors report only source label, 1-based line number, and structural reason—never raw line text or values.

### Save-Time Validation & Runtime Injection (`tooldockd`)

- **`Supervisor.addService` & `Supervisor.updateService`** ([Supervisor.swift](../../Sources/tooldockd/Supervisor.swift)): After structural validation passes, if a Command service specifies a linked `envFile` and `checkWorkingDirectoryExists` is `true` (a test-fixture flag on `Supervisor` that defaults to `true` in production), `Supervisor` resolves and parses the file via `DotEnvLoader` / `DotEnvParser`, blocking Save on any failure. Existing `updateService` behavior keeps setting `restartRequired = true` on running/starting services.
- **`CommandAdapter.start`** ([CommandAdapter.swift](../../Sources/tooldockd/CommandAdapter.swift)): Enforces mutual exclusion against hand-edited `services.json`, loads and parses `envFile` fresh on every start/restart (aborting startup, recording an `.error` state, and throwing an IPC validation error on failure), and merges variables via `ShellEnv`.
- **Shell mode (`/bin/zsh -lc`):** Retained unchanged so existing services relying on login-profile variables and shell functions continue to work.
- **Structured mode (`spec.executable` + `spec.args`):** Merges environment overrides *before* executable resolution so custom `PATH` overrides resolve `spec.executable` itself (an explicit empty `PATH=""` honors empty `PATH` and fails bare executable lookup).

### UI Design & Draft State (`ToolDockApp`)

- [OnboardingSheetView.swift](../../Sources/ToolDockApp/OnboardingSheetView.swift) replaces its existing static plaintext note ([line 183](../../Sources/ToolDockApp/OnboardingSheetView.swift#L183)) with a compact **Environment Variables** summary row (`"None"`, `"N inline vars"`, or `"Linked: <path>"`) and an **Edit…** button opening `EnvironmentVariablesEditorSheet`.
- `EnvironmentVariablesEditorSheet` preserves unsaved draft edits for both Inline and Linked modes while open; **Cancel** discards popup edits and **Done** applies the active source (clearing both if the active source is empty).
- **Inline mode:** Shows a plaintext storage warning (`0600`), masked key/value table with a Reveal/Hide toggle, a Bulk Paste popover (atomic syntax check + merge), and a one-time **Import from `.env`…** file picker (hidden files shown, merges into rows). Duplicate or invalid keys block **Done** with row-indexed, secret-free errors; completely blank rows are pruned.
- **Linked `.env` mode:** Path field plus hidden-file picker normalizing selected paths relative to `spec.cwd` or `~/...`. Live preview runs asynchronously off `@MainActor` via debounced task cancellation (and immediately on picker selection), displaying parsed key count and sorted **key names only** (never holding linked values in UI state). Clicking **Done** checks structural path validity (no NUL bytes) and defers missing/unreadable/syntax blocking to `tooldockd` at Save time so users can configure `.env` before adjusting `cwd`.
- `OnboardingSheetView.save()` stops unconditionally carrying forward `oldSpec.env` and emits only the active source.

## Non-Functional Requirements

- **Security & Privacy:** Linked `.env` secrets never enter `services.json`, `status.json`, `ServiceState.errorMessage`, `tooldockd.log`, or SwiftUI view state. Inline mode displays a plaintext `0600` warning and masks values by default. Parse and validation errors never echo raw line text or invalid keys containing `=`.
- **DoS & Concurrency Safety:** `DotEnvLoader` rejects non-regular files and reads at most 1 MB via non-blocking open and `fstat`, protecting `tooldockd` from FIFOs, device files, and oversized files. Linked preview runs asynchronously off `@MainActor` with debouncing.
- **Backward Compatibility & Rollout:** Existing `services.json` files (`schemaVersion = 1`) decode cleanly with `envFile == nil`. No new IPC RPC methods are added; `CommandSpec.envFile` is an optional additive payload field (`decodeIfPresent`/`encodeIfPresent`), and restarting `tooldockd` (`launchctl kickstart`) is required on upgrade so the running daemon recognizes `envFile`.
- **Performance:** `.env` files are loaded synchronously in `tooldockd` only on `add_service`/`update_service` and `CommandAdapter.start` (bounded ≤ 1 MB), with zero background polling or boot-time I/O in `ConfigStore.loadConfig()`.

## Risks & Mitigations

- **Restart Downtime on Malformed `.env` Edits:** `CommandAdapter.restart` executes `stop` before `start`. If a user introduces a syntax error into a linked `.env` file and clicks Restart, `tooldockd` stops the healthy process and then fails startup in `.error` state. *Mitigation:* Accepted tradeoff to avoid state-machine desync in `Supervisor.executeRestart` (which transitions to `.starting` before restart and would otherwise mark a still-running process as `.error`); matches existing behavior for deleted `cwd` or missing executables.
- **macOS TCC Preview-vs-Save Divergence:** Picking a `.env` file under `~/Desktop`, `~/Documents`, or `~/Downloads` via `NSOpenPanel` grants access to `ToolDock.app` (so local preview succeeds), not to the headless LaunchAgent `tooldockd`. *Mitigation:* `tooldockd` validates readability on Save and maps `EPERM`/`EACCES` to remediation text instructing the user to move the project outside TCC-protected folders or grant `tooldockd` folder access.
- **Shell-Mode Login Profile Clobbering:** Under `/bin/zsh -lc`, `/etc/zprofile` and `~/.zprofile` run after `posix_spawn` sets `envp` and can overwrite variables (such as `PATH` or other profile-exported variables) configured in Inline or Linked `.env` mode. *Mitigation:* Accepted constraint to preserve existing shell-mode compatibility (`nvm`, `pyenv`, `GOPATH`, `LANG`); documented in the UI and `README.md`, advising structured mode when overriding `PATH`.
- **Plaintext & Child-Process Secret Exposure:** `0600` on `services.json` protects against other OS users, not same-user processes or backups, and child processes that print their environment can still emit injected secrets into ToolDock's log ring buffer. *Mitigation:* Plaintext warning in Inline mode, Linked `.env` mode for secrets, default masking in UI, and secret-free parser/validator errors.
- **Stalled Network Mounts or Evicted iCloud Drive Files:** On macOS, `O_NONBLOCK` does not prevent blocking on regular files stored on stalled SMB/NFS/FUSE mounts or unmaterialized FileProvider folders. *Mitigation:* Accepted limit for local developer repos; `tooldockd` matches existing synchronous `FileManager` and `posix_spawn` calls, while UI preview runs asynchronously off `@MainActor`.

## Alternatives Considered

### Alternative A: Support Podman Container Environment Overrides

- **Pros:** Exposes a uniform environment-variable UI across Command and Podman services.
- **Cons:** ToolDock supervises existing containers via `podman start`, which does not accept `-e` or `--env-file` flags. Injecting new env vars would require inspecting, removing, and recreating user-owned containers.
- **Reason for Rejection:** Recreating existing containers violates ToolDock's non-destructive supervision model for Podman.

### Alternative B: Support Ollama Environment Variables (`OLLAMA_MODELS`, `OLLAMA_ORIGINS`, etc.)

- **Pros:** Lets users tune Ollama server behavior from the onboarding sheet.
- **Cons:** ToolDock cannot inject environment variables into an already-running external Ollama instance, and `OLLAMA_HOST` overlaps the existing Host and Port fields in `OllamaSpec`.
- **Reason for Rejection:** External Ollama limitations and `OLLAMA_HOST` overlap leave too little value relative to the confusion and special-case UI needed.

### Alternative C: macOS Keychain Storage for Inline Secrets

- **Pros:** Avoids storing inline secrets in plaintext `services.json` (`0600`).
- **Cons:** Data Protection Keychain requires an embedded provisioning profile that the standalone SwiftPM `tooldockd` binary lacks (`errSecMissingEntitlement`). Legacy login Keychain works without a provisioning profile only if `tooldockd` owns all reads/writes, and local ad-hoc rebuilds change its code hash and trigger macOS ACL authorization prompts at login.
- **Reason for Rejection:** Deferred because provisioning and ACL prompt friction outweigh the benefit over plaintext `0600` plus Linked `.env` mode for v1.

### Alternative D: Layer Linked `.env` + Inline Overrides Simultaneously

- **Pros:** Lets users keep shared defaults in `.env` while overriding individual keys in the UI.
- **Cons:** Introduces precedence rules between inherited shell env, `.env`, and inline overrides, complicates error reporting and preview, and encourages mixing secret and non-secret storage across two places.
- **Reason for Rejection:** Mutually exclusive sources per service remove precedence ambiguity and keep editing and troubleshooting straightforward.

### Alternative E: Allow Saving Services with Missing or Malformed Linked `.env` Files

- **Pros:** Allows pre-configuring a service before creating its `.env` file, or editing unrelated fields (such as `port`) while `.env` is temporarily absent.
- **Cons:** Defers typos, syntax errors, and macOS `EPERM` permission failures until the user tries to start the service.
- **Reason for Rejection:** Catching invalid or unreadable `.env` files at Save time prevents silent onboarding mistakes while still aborting startup if the file breaks later on disk.

### Alternative F: Dedicated Daemon-Side Preview RPC for TCC-Protected Folders

- **Pros:** Lets the Linked `.env` preview verify `tooldockd` readability before clicking Save, eliminating the mismatch where `ToolDock.app` succeeds via `NSOpenPanel` powerbox while `tooldockd` fails with `EPERM`.
- **Cons:** Expands `IPCProtocol`, `IPCServer`, `DaemonClient`, and `README.md` with an extra RPC solely for previewing `.env` files stored inside TCC-protected folders (`~/Desktop`, `~/Documents`, `~/Downloads`).
- **Reason for Rejection:** Deferred because `tooldockd` already validates readability during `add_service`/`update_service` and maps `EPERM`/`EACCES` to actionable guidance without adding a new IPC RPC method.

### Alternative G: Embed a 3-State (`None` / `Inline` / `Linked`) Editor Directly in `OnboardingSheetView`

- **Pros:** Eliminates one modal click when configuring environment variables.
- **Cons:** `OnboardingSheetView` uses a compact `440×500` layout; embedding full table, paste, import, and file-picker controls exceeds the default sheet height and adds unused controls for services without custom env vars.
- **Reason for Rejection:** A single compact summary row opening a dedicated popup editor keeps default onboarding uncluttered.

### Alternative H: Switch Shell Mode from `/bin/zsh -lc` to `/bin/zsh -c`

- **Pros:** Prevents `/etc/zprofile` (`path_helper`) and `~/.zprofile` from overwriting variables like `PATH` after `posix_spawn` applies `envp`.
- **Cons:** [ShellEnv.swift](../../Sources/tooldockd/ShellEnv.swift) only captures `PATH` (not `NVM_DIR`, `PYENV_ROOT`, `GOPATH`, `CARGO_HOME`, `HOMEBREW_PREFIX`, `LANG`, or shell functions like `nvm`/`pyenv`/`conda`/`direnv`). Dropping `-l` breaks existing shell-mode Command services that depend on login-profile setup.
- **Reason for Rejection:** Breaks backward compatibility for existing shell-mode services; structured mode is updated instead to resolve `spec.executable` against the merged `PATH`.

### Alternative I: Periodic `stat()` Polling for External `.env` Edits

- **Pros:** Flags running services as `restartRequired = true` within 30 seconds when a linked `.env` file changes on disk, matching `update_service` parity.
- **Cons:** Adds per-service snapshot state (`mtime`/`size`), transient-missing false positives during atomic editor saves, symlink-target edge cases, and extra `ServiceState` broadcasts, conflicting with the non-goal of no live file watching.
- **Reason for Rejection:** Unnecessary runtime complexity for a manual-restart workflow.

### Alternative J: Drop One-Time "Import from `.env`…" Action in Inline Mode

- **Pros:** Reduces duplicate file-picker and merge code and avoids copying secrets from a `.env` file into plaintext `services.json`.
- **Cons:** Users who want to snapshot a template `.env.example` or project `.env` into editable inline overrides without mutating the file on disk would have to open and copy-paste it manually.
- **Reason for Rejection:** Retaining one-time merge import into Inline mode reuses the same `DotEnvLoader`/`DotEnvParser` path and avoids manual copy-paste for template-based inline setups while keeping Linked `.env` mode available for live project secrets.

### Alternative K: Show Masked Values with Reveal/Hide Toggle in Linked `.env` Preview

- **Pros:** Allows inspecting linked `.env` values directly inside the popup without opening the file externally.
- **Cons:** Holds linked secret values in SwiftUI view state and adds an extra value-reveal surface for a file ToolDock does not own.
- **Reason for Rejection:** Displaying parsed key names and count only confirms the file resolved and parsed cleanly with zero secret values held in UI state.

--------------------------------------------------------------------------------

## Detailed Implementation Plan

### Phase 1: `ToolDockCore` (Models, Path Helpers, `.env` Loader/Parser, Validation & Core Tests)

#### 1. `Sources/ToolDockCore/Models.swift` (Modify)

- **Type / Scope:** Shared `Codable` / `Sendable` data model (`ToolDockCore`).
- **Proposed Changes:**
  - Add `public var envFile: String?` (default `nil`) to `CommandSpec`.
  - Add `.envFile` to `CommandSpec.CodingKeys`.
  - Update `CommandSpec.init(shellCommand:executable:args:cwd:env:envFile:)` to default `envFile: String? = nil`.
  - Update `CommandSpec.init(from:)` to decode `envFile` via `decodeIfPresent(String.self, forKey: .envFile)` with zero filesystem I/O.
  - Update `CommandSpec.encode(to:)` to emit `envFile` via `encodeIfPresent(envFile, forKey: .envFile)` so services without a linked `.env` file omit the `envFile` key from `services.json`.
  - Add computed `public var trimmedEnvFile: String?` (returns trimmed string if non-empty, else `nil`) and `public var hasEnvFile: Bool` (`trimmedEnvFile != nil`).

#### 2. `Sources/ToolDockCore/Paths.swift` (Modify)

- **Type / Scope:** Shared path resolution and display helper (`ToolDockCore`).
- **Proposed Changes:**
  - Add `public static func contractTilde(in path: String, homeDirectory: String = NSHomeDirectory()) -> String`: standardizes both paths and replaces a leading `homeDirectory` only on a directory boundary (`path == home` → `"~"`, `path.hasPrefix(home + "/")` → `"~/" + suffix`).
  - Add `public static func resolveEnvFilePath(_ envFile: String, cwd: String, homeDirectory: String = NSHomeDirectory()) -> String`:
    - Trim whitespace/newlines from `envFile` and expand leading `~` / `~/` via `expandTilde(in:homeDirectory:)`.
    - If the expanded path starts with `/`, return `(expanded as NSString).standardizingPath`.
    - Trim `cwd`; if `cwd` is empty/whitespace-only, return the trimmed `envFile` unchanged (avoiding a bogus `/.env` join when called pre-Save from the UI).
    - Otherwise expand `cwd` via `expandTilde(in:homeDirectory:)`, join with `envFile`, and return `standardizingPath`.
  - Add `public static func displayEnvFilePath(_ absolutePath: String, cwd: String, homeDirectory: String = NSHomeDirectory()) -> String` for `NSOpenPanel` selection normalization:
    - Standardize `absolutePath`.
    - If trimmed `cwd` is non-empty, standardize expanded `cwd` and check exact directory boundary (`absolutePath.hasPrefix(cwdWithSlash)`); if matched, return the relative suffix (for example, `.env` or `config/.env.local`).
    - Otherwise return `contractTilde(in: absolutePath, homeDirectory: homeDirectory)`.

#### 3. `Sources/ToolDockCore/DotEnv.swift` (Create)

- **Type / Scope:** Shared `.env` file loader and single-line parser (`ToolDockCore`).
- **Proposed Changes:**
  - Define `public enum DotEnvError: Error, Sendable, Equatable, LocalizedError`:
    - `case fileNotFound(displayPath: String)`
    - `case notARegularFile(displayPath: String)`
    - `case permissionDenied(displayPath: String)` (includes remediation text instructing the user to move the project outside `~/Desktop`, `~/Documents`, `~/Downloads` or grant `tooldockd` folder access)
    - `case fileTooLarge(displayPath: String, maxBytes: Int)`
    - `case unreadable(displayPath: String, reason: String)` (maps POSIX `errno` description without file contents)
    - `case invalidUTF8(displayPath: String)`
    - `case containsNulByte(sourceLabel: String, line: Int?)`
    - `case syntaxError(sourceLabel: String, line: Int, reason: String)` (never includes raw line text or secret values)
  - Define `public enum DotEnvLoader`:
    - `public static let maxFileBytes = 1_048_576` (1 MB).
    - `public static func load(path: String, displayPath: String? = nil, maxBytes: Int = maxFileBytes) throws -> String`:
      - Calls `Darwin.open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)` and closes via `defer`.
      - Calls `Darwin.fstat(fd, &st)`; verifies `(st.st_mode & S_IFMT) == S_IFREG` (Swift does not import the `S_ISREG` C macro from `Darwin`) and `st.st_size <= maxBytes`.
      - Reads in a loop up to `maxBytes + 1` bytes from `fd` (retrying on `EINTR`, mapping unexpected `EAGAIN` to `DotEnvError.unreadable`, aborting with `fileTooLarge` if total exceeds `maxBytes`).
      - Rejects any `0x00` byte (`containsNulByte`) and decodes strictly as UTF-8 (`invalidUTF8`).
    - `public static func loadAndParse(path: String, displayPath: String? = nil, maxBytes: Int = maxFileBytes) throws -> [String: String]` convenience method.
  - Define `public struct DotEnvEntry: Sendable, Equatable { public let key: String; public let value: String }`.
  - Define `public enum DotEnvParser`:
    - `public static func isValidKey(_ key: String) -> Bool`: non-empty, contains no `=`, whitespace, newlines, or `\0`.
    - `public static func parseEntries(_ contents: String, sourceLabel: String) throws -> [DotEnvEntry]` implementing a single-pass character-by-character scanner:
      - Rejects `\0` bytes anywhere in input.
      - Strips optional leading UTF-8 BOM and splits lines on `\r\n` / `\n`.
      - Skips blank/whitespace-only lines and lines whose first non-whitespace character is `#`.
      - Trims leading horizontal whitespace (` ` / `\t`), then strips optional `export` followed by one or more horizontal whitespace characters.
      - Splits on the first `=`; rejects lines without `=`.
      - Trims horizontal whitespace around the key; validates `isValidKey`.
      - Trims leading horizontal whitespace after `=` before inspecting the value prefix:
        - **Single-quoted (`'`):** Scans to the next `'`; rejects unclosed quotes, multiline values, and any non-horizontal-whitespace trailing characters after the closing `'`; contents are taken verbatim.
        - **Double-quoted (`"`):** Scans character-by-character tracking backslash escapes: unescapes `\"` → `"` and `\\` → `\`, keeps all other backslash sequences (such as `\n`, `\t`) literal; correctly distinguishes `KEY="hello\\"` (escaped backslash + closing quote) from `KEY="hello\""` (unclosed quote); rejects unclosed quotes, multiline values, and any non-horizontal-whitespace trailing characters after the closing `"`.
        - **Unquoted:** Trims trailing horizontal whitespace; preserves `=`, `$`, and `#` literally (no `${VAR}` interpolation, no inline `#` comment stripping); empty `KEY=` yields `""`.
    - `public static func parse(_ contents: String, sourceLabel: String) throws -> [String: String]` folding `parseEntries` with last-wins semantics for duplicate keys.

#### 4. `Sources/ToolDockCore/Validation.swift` (Modify)

- **Type / Scope:** Structural config validation (`ToolDockCore`).
- **Proposed Changes:**
  - In `ToolDockValidator.validateService` under `case .command(let spec):` (no `.env` disk reads):
    - Validate `spec.envFile` when non-nil (`field: "spec.envFile"`): reject whitespace-only string (`"envFile must not be empty when set"`) and `\0` bytes.
    - Enforce mutual exclusion (`field: "spec"`): if `!spec.env.isEmpty` and `spec.hasEnvFile`, append issue stating `env` and `envFile` are mutually exclusive.
    - Validate each entry in `spec.env` (`field: "spec.env"`, iterating keys sorted for deterministic error ordering with 1-based index):
      - Reject invalid keys via `DotEnvParser.isValidKey`. If an invalid key contains `=` or `\0`, report `"Inline env key #\(index) is invalid (must not contain '=', whitespace, or NUL)"` without echoing the key string.
      - Reject values containing `\0` (`"Inline env value for entry #\(index) must not contain NUL bytes"`).

#### 5. Core Unit Tests (`Tests/ToolDockCoreTests/DotEnvTests.swift` [Create], `Tests/ToolDockCoreTests/ValidationTests.swift` [Modify])

- **`DotEnvTests.swift` (Create):**
  - Parser grammar coverage: blank lines, full-line `#` comments, leading whitespace + `export `, leading whitespace after `=` before quotes, single/double quotes, `KEY="hello\\"` vs. `KEY="hello\""`, literal `\n`/`\t` in double quotes, trailing token after closing quote rejection, `=` inside values, literal `$`/`${VAR}`, `#` preserved in unquoted values, empty `KEY=`, CRLF, UTF-8 BOM, duplicate key last-wins, unclosed quotes, multiline quoted rejection, missing `=`, invalid keys, NUL bytes.
  - **Secret-safety test:** Pass synthetic dummy values (assembled dynamically at runtime with `// ggignore` markers) and assert `DotEnvError.localizedDescription` does not contain the secret value.
  - `DotEnvLoader` safety tests: missing file, directory rejection (`(st.st_mode & S_IFMT) == S_IFREG`), FIFO/named pipe non-blocking rejection (`mkfifo`), > 1 MB cap rejection, invalid UTF-8, `0000`-mode permission error (`EPERM`/`EACCES`) messaging.
  - `ToolDockPaths` tests: `contractTilde`, `resolveEnvFilePath` (relative, empty `cwd`, `~/...`, absolute), and `displayEnvFilePath` (inside `cwd`, sibling `/Users/alice/app-v2/.env` boundary check, `~/...`, outside home).
- **`ValidationTests.swift` (Modify):**
  - `CommandSpec` decode backward compatibility without `envFile`; `encodeIfPresent` omits `envFile` when `nil`; zero I/O when decoding a non-existent `envFile` path.
  - Mutual exclusion (`field: "spec"`), whitespace-only `envFile` (`field: "spec.envFile"`), `\0` rejection in inline values and `envFile`, invalid inline key containing `=` rejected without echoing the key string (`field: "spec.env"`).
- **Phase 1 Checkpoint:**
  ```bash
  swift build -Xswiftc -warn-concurrency && swift test --enable-swift-testing --disable-xctest --filter ToolDockCoreTests
  ```

---

### Phase 2: `tooldockd` (ShellEnv, Supervisor, CommandAdapter & Daemon Tests)

#### 6. `Sources/tooldockd/ShellEnv.swift` (Modify)

- **Type / Scope:** Environment merging and executable lookup (`tooldockd`).
- **Proposed Changes:**
  - Add an optional `pathOverride: String? = nil` parameter to `resolveExecutable(_ name: String, pathOverride: String? = nil) -> String?`. When `pathOverride` is `nil`, use `self.path`; when `pathOverride` is non-nil (including `""`), search strictly `pathOverride` so an explicit `PATH=""` fails bare executable lookup rather than silently falling back to `self.path`.

#### 7. `Sources/tooldockd/Supervisor.swift` (Modify)

- **Type / Scope:** Daemon RPC handlers (`add_service`, `update_service`) (`tooldockd`).
- **Proposed Changes:**
  - Add a private helper `validateCommandEnvFileIfNeeded(for service: ServiceDefinition) throws` invoked in both `addService` and `updateService` immediately after `ToolDockValidator` passes:
    - Early-return unless `checkWorkingDirectoryExists == true` and `case .command(let spec) = service.spec`, `let envFile = spec.trimmedEnvFile`.
    - Resolve `path = ToolDockPaths.resolveEnvFilePath(envFile, cwd: spec.cwd, homeDirectory: homeDirectory)`.
    - Invoke `_ = try DotEnvLoader.loadAndParse(path: path, displayPath: envFile)`.
    - Catch `DotEnvError` and throw `IPCErrorPayload(code: .validation, message: error.localizedDescription)`.
  - Existing `updateService` logic keeps flagging `restartRequired = true` for running/starting services.

#### 8. `Sources/tooldockd/CommandAdapter.swift` (Modify)

- **Type / Scope:** Command process launcher (`tooldockd`).
- **Proposed Changes:**
  - At the start of `CommandAdapter.start(service:)`, before spawning:
    - Reject hand-edited whitespace-only `spec.envFile` (when `spec.envFile != nil && spec.trimmedEnvFile == nil`) and enforce mutual exclusion between `!spec.env.isEmpty` and `spec.hasEnvFile`. On violation, record `ServiceState(serviceId: service.id, status: .error, errorMessage: ...)` in `lastStates[service.id]` and throw `IPCErrorPayload(code: .validation, ...)` (which `Supervisor` catches to update `states[service.id]`, write `status.json`, and broadcast the error to UI clients).
    - Resolve `overrides`:
      - If `let envFile = spec.trimmedEnvFile`: resolve via `ToolDockPaths.resolveEnvFilePath` and call `DotEnvLoader.loadAndParse(path:displayPath: envFile)`. On `DotEnvError`, record `ServiceState(serviceId: service.id, status: .error, errorMessage: error.localizedDescription)` in `lastStates[service.id]` and throw `IPCErrorPayload(code: .validation, message: error.localizedDescription)`.
      - Otherwise use `spec.env`.
    - Compute `let env = shellEnv.mergedEnvironment(overrides: overrides)` **before** executable resolution.
    - **Shell mode:** Keep `executable = "/bin/zsh"`, `args = ["-lc", shellCommand]` unchanged.
    - **Structured mode:** Call `shellEnv.resolveExecutable(rawExecutable, pathOverride: overrides["PATH"])`. If nil, report `"Executable not found in PATH: \(rawExecutable)"` (appending a note when `overrides["PATH"] != nil`).

#### 9. Daemon Unit Tests (`Tests/tooldockdTests/SupervisorTests.swift`, `CommandAdapterTests.swift`, `ShellEnvTests.swift` [Modify])

- **`SupervisorTests.swift` (Modify):**
  - Update `makeFixture` ([line 192](../../Tests/tooldockdTests/SupervisorTests.swift#L192), currently hardcoded to `checkWorkingDirectoryExists: false`) to accept `checkWorkingDirectoryExists: Bool = false`.
  - Add tests passing `checkWorkingDirectoryExists: true` verifying `addService` and `updateService` block saving when linked `.env` is missing, malformed, or a directory/FIFO; succeed when valid; switching Inline → Linked clears `env` and Linked → Inline clears `envFile`; `updateService` on running service sets `restartRequired = true`.
- **`CommandAdapterTests.swift` (Modify):**
  - Linked `.env` file loaded fresh on each `start` (modify file between two starts and verify updated value is observed by child process).
  - Missing/malformed linked `.env` aborts `start` and sets `ServiceState(serviceId:status: .error, errorMessage: ...)` with secret-safe `errorMessage`.
  - Hand-edited `services.json` with both `env` and `envFile` set (or whitespace-only `envFile`) fails `start` with validation error.
  - Structured mode resolves `spec.executable` against a custom `PATH` override and fails bare lookup on explicit `PATH=""`.
  - Shell mode continues running `/bin/zsh -lc` unchanged.
- **`ShellEnvTests.swift` (Modify):**
  - `resolveExecutable(_:pathOverride:)` resolves binaries from override `PATH`, fails bare lookup when `pathOverride: ""`, and leaves `ShellEnv.path` unchanged.
- **Phase 2 Checkpoint:**
  ```bash
  swift build -Xswiftc -warn-concurrency && swift test --enable-swift-testing --disable-xctest
  ```

---

### Phase 3: `ToolDockApp` & Documentation

#### 10. `Sources/ToolDockApp/EnvironmentVariablesEditorSheet.swift` (Create)

- **Type / Scope:** SwiftUI popup editor for Command service environment variables (`ToolDockApp`).
- **Proposed Changes:**
  - Define `enum CommandEnvEditorMode: String, CaseIterable { case inline; case envFile }`.
  - Define `struct EnvEditorRow: Identifiable, Equatable { let id: UUID; var key: String; var value: String }`.
  - Initial state: selects `.envFile` if `initialEnvFile` is non-empty, else `.inline`; initializes `inlineRows` from `initialEnv` sorted by key.
  - Retains draft state for both `inlineRows` and `envFilePath` while open so switching modes does not discard unsaved edits before **Done**.
  - **Mode picker:** Segmented control (`Inline` / `Linked .env file`).
  - **Inline mode view:**
    - Plaintext storage warning banner (`services.json` `0600`; recommend Linked `.env` mode for secrets).
    - Toolbar: `+ Add`, **Bulk Paste…** (presented as a `.popover` or inline toggleable `TextEditor` to avoid a 3rd nested modal `.sheet`), **Import from `.env`…**, and **Reveal / Hide Values** toggle (`isRevealed = false` by default).
    - Scrollable list of rows with stable `UUID` identity (monospace key `TextField`, `SecureField` when hidden / `TextField` when revealed, delete button).
    - Validation on **Done**: prunes rows where both trimmed key and value are empty; rejects rows with empty key + non-empty value, invalid keys (`DotEnvParser.isValidKey`), `\0` bytes, or duplicate keys using 1-based row index (never echoing raw keys containing `=`).
    - **Bulk Paste** popover: parses pasted text via `DotEnvParser.parseEntries(_:sourceLabel: "Pasted text")`; fails atomically with a line-numbered error on syntax failure; merges into `inlineRows` (updating existing keys in place, appending new keys).
    - **Import from `.env`…**: opens `NSOpenPanel` (`canChooseFiles = true`, `canChooseDirectories = false`, `showsHiddenFiles = true`), loads via `DotEnvLoader.load` + `DotEnvParser.parseEntries`, and merges into `inlineRows`.
  - **Linked `.env` file mode view:**
    - Path `TextField` + **Choose…** button (`NSOpenPanel` with `showsHiddenFiles = true`), normalizing via `ToolDockPaths.displayEnvFilePath`.
    - Live validation/preview via debounced `.task(id: envFilePath)` (150–200 ms, off `@MainActor`, with immediate refresh on `NSOpenPanel` selection) calling `DotEnvLoader.loadAndParse` against `ToolDockPaths.resolveEnvFilePath(envFilePath, cwd: cwd)`:
      - Displays parsed key count and sorted **key names only** (drops values immediately; never stores linked values in `@State`).
      - Displays `DotEnvError.localizedDescription` on missing/unreadable/malformed files.
    - Help note advising structured mode if overriding `PATH` because `/bin/zsh -lc` sources login profiles (`~/.zprofile`).
    - Validation on **Done** in `.envFile` mode: trims `envFilePath`; if empty, clears env config (`env: [:], envFile: nil`); if non-empty, checks structural validity (no `\0` bytes) and applies to parent draft (deferring missing/unreadable/syntax blocking to `tooldockd` at Save time so users can enter `.env` before adjusting `cwd`).
  - **Actions:** **Cancel** dismisses without modifying parent form draft; **Done** validates active source and calls `onApply(env: [String: String], envFile: String?)`.

#### 11. `Sources/ToolDockApp/OnboardingSheetView.swift` (Modify)

- **Type / Scope:** Command service onboarding/edit sheet (`ToolDockApp`).
- **Proposed Changes:**
  - Add `@State private var envVars: [String: String] = [:]`, `@State private var envFilePath: String = ""`, and `@State private var showEnvEditor = false`.
  - Replace the static plaintext note ([line 183](../../Sources/ToolDockApp/OnboardingSheetView.swift#L183)) with a compact **Environment Variables** row showing the active summary (`"None"`, `"1 inline var"` / `"N inline vars"`, or `"Linked: \(envFilePath)"`) and an **Edit…** button presenting `EnvironmentVariablesEditorSheet`.
  - Update `pickDirectory()` to reuse `ToolDockPaths.contractTilde(in:)` instead of naive `url.path.hasPrefix(home)`.
  - In `populateFromEditingService()`, load `spec.env` and `spec.trimmedEnvFile ?? ""`.
  - In `save()`, remove the unconditional `oldSpec.env` carryover and emit only the active source (`env: envVars, envFile: nil` or `env: [:], envFile: trimmedEnvFile`, or `env: [:], envFile: nil` when empty). Note that editing `cwd` after linking a relative `.env` re-roots the relative path and is re-validated by `tooldockd` on Save.

#### 12. `README.md` (Modify)

- **Type / Scope:** Project documentation.
- **Proposed Changes:**
  - Document Command service inline environment variables vs. linked `.env` file support and the shell-mode `~/.zprofile` `PATH` caveat.

### Verification Plan

- **Phase 1 & 2 (Core + Daemon):**
  ```bash
  swift build -Xswiftc -warn-concurrency
  swift test --enable-swift-testing --disable-xctest
  ```
  Must compile with 0 warnings and pass all suites (`DotEnvTests`, `ValidationTests`, `SupervisorTests`, `CommandAdapterTests`, `ShellEnvTests`, `ConfigStoreTests`).
- **Phase 3 (Xcode Project, App Build & Signing):**
  ```bash
  xcodegen generate
  xcodebuild -project ToolDock.xcodeproj -scheme ToolDockApp -configuration Debug build
  codesign --verify --deep --strict "<path-to-ToolDock.app>"
  ```
- **Daemon Reload & Manual Smoke Check:**
  ```bash
  launchctl kickstart -k "gui/$(id -u)/com.tooldock.daemon"
  ```
  Verify manually in `ToolDock.app`:
  1. Inline table: add rows, bulk paste via popover, import from `.env`, verify masking + Reveal/Hide, confirm plaintext warning and `services.json` persistence (`envFile` omitted).
  2. Linked `.env`: pick hidden `.env` via `NSOpenPanel`, confirm preview shows sorted key names and count only, confirm `services.json` omits secret values, edit `.env` on disk, restart service, and verify child sees updated value.
  3. Error path: break/delete linked `.env` and confirm Save is blocked when editing and startup fails with `.error` when starting an already-saved service.
  4. Mode switch: switch Inline → Linked and Linked → Inline, inspect `services.json` to confirm inactive field is cleared.

--------------------------------------------------------------------------------

*Drafted with EGM*
