# AGENTS.md

Instructions for AI coding agents working in the **ToolDock** repository.

## Project Summary

ToolDock is a native macOS 14+ SwiftUI application with an embedded helper daemon (`tooldockd`) and a synced WidgetKit extension (`ToolDockWidget.appex`) for supervising local developer services:
- Local shell commands and compiled binaries (`CommandAdapter`)
- Existing Podman containers and `podman machine` (`PodmanAdapter`)
- Ollama server lifecycle and full model management (`OllamaAdapter`)

Design reference: [`docs/designs/tooldock-local-service-manager.md`](docs/designs/tooldock-local-service-manager.md).

## Repository Layout & Target Ownership

| Path | Target | Notes |
|---|---|---|
| `Package.swift` | SwiftPM manifest | macOS 14+, defines `ToolDockCore`, `tooldockd`, `ToolDockCoreTests`, `tooldockdTests`. |
| `Sources/ToolDockCore/` | `ToolDockCore` | Shared `Codable`/`Sendable` models, IPC protocol (19 RPCs, 4 events, 8 error codes), `IPCSocketClient`, `Paths`, `Validation`. No UI or `SMAppService` code. |
| `Sources/tooldockd/` | `tooldockd` | Background helper daemon embedded at `ToolDock.app/Contents/Helpers/tooldockd`. Owns processes, config persistence, crash-orphan recovery, log ring buffers, and atomic `status.json` writes. |
| `Sources/ToolDockApp/` | `ToolDockApp` | Windowed SwiftUI app (`LSUIElement = false`, `NavigationSplitView` in `MainDashboardView.swift`) + secondary `MenuBarExtra` popover, onboarding, inspector/logs, and settings. |
| `Sources/ToolDockShared/` | Shared (`ToolDockApp` + `ToolDockWidget`) | `ToggleServiceIntent.swift` — reuses `ToolDockCore.IPCSocketClient`. |
| `Sources/ToolDockWidget/` | `ToolDockWidget` | Sandboxed `systemMedium` WidgetKit extension reading `<App Group>/status.json` (max 6 tiles, 5s transitional / 900s idle refresh). |
| `Config/` | Signing & plist templates | `Info.plist` files, entitlements (`$(TeamIdentifierPrefix)td`), and `com.tooldock.daemon.plist`. |
| `project.yml` | XcodeGen spec | Generates `ToolDock.xcodeproj` (gitignored). |
| `Tests/` | Swift Testing suites | Uses `import Testing` (no `XCTest` dependency). |

## Build, Lint & Test Commands

```bash
# Core + daemon (strict concurrency)
swift build -Xswiftc -warn-concurrency

# Unit tests (Swift Testing; no XCTest required)
swift test --enable-swift-testing --disable-xctest
swift test --enable-swift-testing --disable-xctest --enable-code-coverage

# Validate plists and entitlements
plutil -lint Config/*.plist Config/*.entitlements

# Generate Xcode project and build ToolDock.app + tooldockd + ToolDockWidget.appex
xcodegen generate
xcodebuild -project ToolDock.xcodeproj -scheme ToolDockApp -configuration Debug build

# Verify deep strict code signature on the built app bundle
codesign --verify --deep --strict "<path-to-ToolDock.app>"

# Reload background daemon after modifying tooldockd or ToolDockCore
launchctl kickstart -k "gui/$(id -u)/com.tooldock.daemon"
```

## Key Invariants & Pitfalls

1. **Do NOT add empty `info:` or `entitlements:` blocks to `project.yml`.** Keep `INFOPLIST_FILE` and `CODE_SIGN_ENTITLEMENTS` under `settings.base` instead. Empty XcodeGen blocks overwrite the hand-maintained files in `Config/` with blank defaults on `xcodegen generate`.
2. **Keep the App Group ID short (`$(TeamIdentifierPrefix)td`).** Longer IDs can push `<App Group>/td.sock` past macOS's 104-byte `sockaddr_un.sun_path` limit.
   - `ToolDock.app` and `ToolDockWidget.appex` read `APP_GROUP_ID` from `Info.plist`.
   - `tooldockd` has no `Info.plist`, so `Paths.swift` reads `com.apple.security.application-groups[0]` via `SecCodeCopySelf` + `SecCodeCopySigningInformation`.
   - `project.yml`'s build script expands `$(TeamIdentifierPrefix)` → `${DEVELOPMENT_TEAM}.` into `${DERIVED_FILE_DIR}/tooldockd.entitlements` before calling `codesign` (raw `codesign` does not expand Xcode variables).
3. **Never write `StandardOutPath`/`StandardErrorPath` into `Config/com.tooldock.daemon.plist`.** `launchd` does not expand `~` or enforce `0600`. `tooldockd` creates `~/Library/Logs/ToolDock/` (`0700`), rotates `tooldockd.log` at 5 MB, opens it `0600`, and `dup2`s `stdout`/`stderr` at startup.
4. **Single writer for `status.json`.** Only `tooldockd` writes `<App Group>/status.json` atomically. `ToolDock.app` only calls `WidgetCenter.shared.reloadAllTimelines()`.
5. **Do NOT block `DaemonClient`'s event read loop.** Dispatch `onConnectionStateChanged` and follow-up RPC refreshes inside `Task` blocks — awaiting `sendOnStream` inline before entering `for try await envelope in connection.lines()` deadlocks the stream on reconnect.
6. **Guard optimistic UI state against fast daemon events.** In `AppState.pullOllamaModel`, insert `"Starting pull…"` *before* sending `.ollamaPullModel` and never overwrite an existing daemon event after the RPC returns.
7. **Use `posix_spawn` with `POSIX_SPAWN_SETPGROUP` + `posix_spawn_file_actions_addchdir_np`** in `CommandAdapter` / `ServiceAdapter`. Do not call process-global `chdir()` or rely on `setpgid()` after `Foundation.Process.run()`.
8. **Reference-count log subscriptions.** `ServiceDetailView` acquires/releases log subscriptions via a per-instance `UUID` owner in `AppState` so `MainDashboardView` and `InspectorWindowView` do not collide.
9. **Restart `tooldockd` after daemon rebuilds.** `SMAppService.agent` keeps the old `tooldockd` running even after quitting `ToolDock.app`. Always run `launchctl kickstart -k "gui/$(id -u)/com.tooldock.daemon"` when verifying daemon/IPC changes.
10. **Ollama model operations work for external instances too.** Only `stop_service`/`restart_service` return `ERR_EXTERNAL_MANAGED` for external Ollama. `loadModel` falls back to `POST /api/embed` (`{"input": "", "keep_alive": "5m"}`) when `/api/generate` returns HTTP 400 `"does not support generate"` (for embedding models such as `nomic-embed-text:latest`).
11. **Do not commit secrets.** `services.json` is plaintext JSON (`0600`); keep credentials out of `spec.env` and out of git.

## Conventions

- Target Swift strict concurrency (`Sendable`, actor isolation, `-Xswiftc -warn-concurrency` clean with 0 warnings).
- Use `service` in code and architectural prose; reserve `tool` for UI labels (such as `"+ Add Tool"`).
- Write unit tests with Swift Testing (`import Testing`, `@Suite`, `@Test`, `#expect`).
- Keep `IPCProtocol.swift`, `IPCServer.swift`, `DaemonClient.swift`, and `README.md` in sync whenever adding or changing RPCs or events.
