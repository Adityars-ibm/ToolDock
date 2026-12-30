# ToolDock

ToolDock is a native macOS 14+ SwiftUI application (Dock icon + main dashboard window, secondary Menu Bar icon, and synced WidgetKit Desktop Widget) for managing local developer services from one control point:

- **Local commands & binaries** — structured `executable` + `args` or login shell command, inline environment variables or linked `.env` files, live `stdout`/`stderr` streaming, and process-group teardown.
- **Existing Podman containers** — auto-discovery, on-demand `podman machine` boot, optional idle VM stop, and lazy `podman logs -f` streaming.
- **Ollama server & models** — managed lifecycle or external instance detection (`Ollama.app` / Homebrew), live logs, **Pull Model** with NDJSON download progress, **Installed Models** (`/api/tags`) with disk size and parameter/quantization badges, **Load** (with `/api/embed` fallback for embedding-only models), **Unload** (`keep_alive: 0`), and **Delete** (with confirmation).

Process supervision runs inside the embedded helper daemon (`tooldockd`), so managed services stay running when `ToolDock.app` quits, restarts, or crashes.

---

## Prerequisites

- macOS 14 (Sonoma) or later
- Xcode 15+ (full Xcode app bundle, not Command Line Tools only)
- [XcodeGen](https://github.com/yonaskolb/XcodeGen): `brew install xcodegen`
- An Apple Developer Team configured for macOS App Group signing (`$(TeamIdentifierPrefix)td`)

---

## Quick Start

1. Set your Apple Developer Team ID in [`project.yml`](project.yml) under `settings.base.DEVELOPMENT_TEAM` (or pass `DEVELOPMENT_TEAM=<TEAM_ID>` to `xcodebuild`).
2. Generate the Xcode project:

   ```bash
   xcodegen generate
   ```

3. Build `ToolDock.app` (which also compiles/signs `tooldockd` and embeds `ToolDockWidget.appex`):

   ```bash
   xcodebuild -project ToolDock.xcodeproj \
     -scheme ToolDockApp \
     -configuration Debug \
     DEVELOPMENT_TEAM=<TEAM_ID> \
     build
   ```

   Or open `ToolDock.xcodeproj` in Xcode and press **`⌘R`**.

4. After rebuilding anything under `Sources/tooldockd/` or `Sources/ToolDockCore/`, restart the running background daemon so it loads the new binary:

   ```bash
   launchctl kickstart -k "gui/$(id -u)/com.tooldock.daemon"
   ```

During the build, the `Build, Sign & Embed tooldockd` script phase:

1. Compiles `tooldockd` via SwiftPM (`--product tooldockd`).
2. Expands `$(TeamIdentifierPrefix)` to `${DEVELOPMENT_TEAM}.` in `Config/tooldockd.entitlements` into `${DERIVED_FILE_DIR}/tooldockd.entitlements`.
3. Signs `tooldockd` with that derived entitlements file and copies it to `ToolDock.app/Contents/Helpers/tooldockd`.
4. Copies `Config/com.tooldock.daemon.plist` to `ToolDock.app/Contents/Library/LaunchAgents/com.tooldock.daemon.plist`.

### SwiftPM Build & Tests (`ToolDockCore` + `tooldockd`)

Tests use Swift Testing (`import Testing`, no `XCTest` dependency):

```bash
swift build -Xswiftc -warn-concurrency
swift test --enable-swift-testing --disable-xctest --enable-code-coverage
```

---

## Signing & App Group

ToolDock uses a short App Group identifier — `$(TeamIdentifierPrefix)td` — so the Unix domain socket path stays within macOS's 104-byte `sockaddr_un.sun_path` limit:

```text
/Users/<username>/Library/Group Containers/<TEAM_ID>.td/td.sock
```

- `ToolDock.app` and `ToolDockWidget.appex` read `APP_GROUP_ID` from `Info.plist`.
- `tooldockd` (a bare Mach-O executable with no `Info.plist`) reads `com.apple.security.application-groups[0]` from its own code-signing entitlements via `SecCodeCopySelf` and `SecCodeCopySigningInformation`.
- Entitlements live in:
  - `Config/ToolDock.entitlements` (App Sandbox disabled, App Group enabled)
  - `Config/tooldockd.entitlements` (template expanded by build script before `codesign`)
  - `Config/ToolDockWidget.entitlements` (App Sandbox enabled, App Group enabled)

Ensure your Apple Developer Team has the **App Groups** capability enabled for `com.tooldock.app` and `com.tooldock.app.widget` with group `<TEAM_ID>.td`.

---

## Login Item Registration (`SMAppService`)

On first launch, `ToolDock.app` registers two items via `SMAppService`:

- `SMAppService.mainApp` — launches `ToolDock.app` at login.
- `SMAppService.agent(plistName: "com.tooldock.daemon.plist")` — starts `tooldockd` at login using `BundleProgram = Contents/Helpers/tooldockd` (`RunAtLoad = true`, `KeepAlive = { SuccessfulExit: false }`).

Both statuses are visible in **Settings**, and users can approve or revoke them in **System Settings → General → Login Items**.

---

## Reloading the Daemon & Editing `services.json`

`tooldockd` reads `services.json` once at startup. Quitting `ToolDock.app` intentionally leaves `tooldockd` running. After manually editing `services.json`, restart the daemon so changes take effect (otherwise the next UI mutation will overwrite your manual edit):

```bash
launchctl kickstart -k "gui/$(id -u)/com.tooldock.daemon"
```

Inspect daemon registration status with:

```bash
launchctl print "gui/$(id -u)/com.tooldock.daemon"
```

---

## Command Service Environment Variables & `.env` Files

Command services support two **mutually exclusive** environment variable sources configured from the onboarding/edit sheet (**Environment Variables → Edit…**):

- **Inline table (`CommandSpec.env`)** — add, edit, or remove masked key-value pairs directly in the UI (with Reveal/Hide toggle), bulk paste `KEY=VALUE` blocks, or run a one-time merge import from a `.env` file. Values are stored as **plaintext JSON** in `services.json` (`0600`).
- **Linked `.env` file (`CommandSpec.envFile`)** — point the service at a project `.env` file (relative to `cwd`, `~/...`, or absolute). Only the path is stored in `services.json`; `tooldockd` validates the file on save and reads it fresh on every start and restart. The UI preview shows parsed key names and count only (never storing linked values in UI state).

Notes & caveats:

- **Single-line `.env` grammar:** Supports blank lines, full-line `#` comments, optional leading `export `, single quotes (verbatim), double quotes (`\"` and `\\` unescaping only), literal `$`/`#`/`=` in unquoted values, CRLF/LF, and optional UTF-8 BOM. Rejects unclosed quotes, multiline values, trailing tokens after closing quotes, NUL bytes, non-regular files, and files over 1 MB.
- **macOS folder permissions (TCC):** Linking a `.env` file under `~/Desktop`, `~/Documents`, or `~/Downloads` may preview inside `ToolDock.app` via `NSOpenPanel`, while `tooldockd` fails with `EPERM`/`EACCES` on save. Move the project outside TCC-protected folders or grant `tooldockd` folder access.
- **Shell-mode `PATH` caveat:** Shell-mode commands run `/bin/zsh -lc`, which sources `/etc/zprofile` and `~/.zprofile` *after* `tooldockd` injects environment variables. Those login profiles can overwrite `PATH` or other profile-exported variables. Use **structured executable mode** when overriding `PATH` (ToolDock resolves `executable` against the merged `PATH` override).

> **Security note:** `services.json` is plaintext JSON (`0600`). Avoid putting API keys or secrets in inline `spec.env`; use a **Linked `.env` file** instead.

---

## File & Log Locations

| Purpose | Path | Mode |
|---|---|---|
| Service configuration | `~/Library/Application Support/ToolDock/services.json` | `0600` (dir `0700`) |
| Crash-orphan runtime state | `~/Library/Application Support/ToolDock/runtime_state.json` | `0600` (dir `0700`) |
| Daemon stdout/stderr log | `~/Library/Logs/ToolDock/tooldockd.log` | `0600` (dir `0700`) |
| Rotated daemon log (> 5 MB) | `~/Library/Logs/ToolDock/tooldockd.log.1` | `0600` |
| External Ollama server log | `~/.ollama/logs/server.log` | (read-only tail) |
| IPC Unix domain socket | `~/Library/Group Containers/<TEAM_ID>.td/td.sock` | `0600` |
| WidgetKit status snapshot | `~/Library/Group Containers/<TEAM_ID>.td/status.json` | atomic write |

> **Security note:** `services.json` is plaintext JSON (`0600`). For Command services, prefer a **Linked `.env` file** (`spec.envFile`) over inline `spec.env` for secrets.

---

## Backup & Restore

Copy `~/Library/Application Support/ToolDock/services.json` to back up or migrate your service definitions. Restart `tooldockd` after restoring.

---

## Manual Uninstall & Cleanup

Moving `ToolDock.app` to the Trash causes macOS to unregister the embedded `SMAppService.mainApp` and `SMAppService.agent` items automatically (no per-service `.plist` files are created in `~/Library/LaunchAgents/`).

To remove all configuration, logs, and App Group container files:

```bash
# Stop the daemon if still running
launchctl bootout "gui/$(id -u)/com.tooldock.daemon" 2>/dev/null || true

# Remove config, runtime state, and daemon logs
rm -rf "$HOME/Library/Application Support/ToolDock"
rm -rf "$HOME/Library/Logs/ToolDock"

# Remove App Group container files (replace <TEAM_ID> with your Apple Developer Team ID)
rm -f "$HOME/Library/Group Containers/<TEAM_ID>.td/td.sock"
rm -f "$HOME/Library/Group Containers/<TEAM_ID>.td/status.json"
```

---

## Architecture Overview

- `Sources/ToolDockCore/` — Shared models, IPC envelopes/protocol (**21 typed RPCs**, **4 push events**, **8 error codes**), `IPCSocketClient`, `Paths`, `ShellCommandBuilder`, and `Validation`.
- `Sources/tooldockd/` — Helper daemon (`Supervisor`, `IPCServer`, `ConfigStore`, `ShellEnv`, `LogRingBuffer`, `ServiceAdapter`, `CommandAdapter`, `PodmanAdapter`, `OllamaAdapter`, `main.swift`).
- `Sources/ToolDockApp/` — Regular windowed macOS SwiftUI app (`LSUIElement = false`): `MainDashboardView` (`NavigationSplitView` with global `VM:` menu controls), secondary `MenuBarExtra` popover, `OnboardingSheetView`, `InspectorWindowView`, tabbed `ServiceDetailView` (Ollama `Models` | `Logs`, Podman `Overview` | `Logs`, Command quick actions + `Logs`), `SettingsWindowView`, `AppState`, and `DaemonClient`.
- `Sources/ToolDockShared/` — Shared `ToggleServiceIntent` compiled into both `ToolDockApp` and `ToolDockWidget`.
- `Sources/ToolDockWidget/` — Sandboxed `systemMedium` WidgetKit extension reading `status.json` (up to 6 tiles, 5s transitional / 900s idle refresh).
- `Config/` — Entitlements and `Info.plist` / `SMAppService` LaunchAgent templates.
- `Tests/` — Swift Testing suites (`ToolDockCoreTests`, `tooldockdTests`).
- `docs/designs/` — Design documentation (`tooldock-local-service-manager.md`).
