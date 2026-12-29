# Changelog

All notable changes to Warp Command Runner will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- Declarative command safety profiles via `--profile <name>`, `WCR_PROFILE`, or `security.profile` in `config.json`, including built-in `standard` and `read-only` profiles, custom JSON profiles under `<WCR_HOME>/safety-profiles/<name>.json` (with `extends`, `readOnly`, allowlist/denylist commands & regexes, and `allowedTools`/`deniedTools`), `security.allowedPatterns`, and profile-aware MCP `Tool.Annotations` (`readOnlyHint`, `destructiveHint`, `idempotentHint`, `openWorldHint`) ([#28](https://github.com/M-Pineapple/warp-command-runner/issues/28)).

### Security

- SSH execution now validates `host`, `username`, and `port`, passes `-l <username> -- <host>` to prevent OpenSSH option injection, and single-quotes `defaultDirectory` before remote `cd --` interpolation ([#33](https://github.com/M-Pineapple/warp-command-runner/issues/33)).
- OAuth token store persistence (`oauth-store.json`) and headless output JSON writes now create temporary files directly with mode `0600` (`O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW`), `fchmod`, `fsync`, and atomic `rename(2)` ([#35](https://github.com/M-Pineapple/warp-command-runner/issues/35)).
- `remote-audit.log` is now created directly with mode `0600` using `O_CREAT | O_WRONLY | O_APPEND | O_NOFOLLOW` ([#36](https://github.com/M-Pineapple/warp-command-runner/issues/36)).

### Fixed

- `save_ssh_profile` (and `ssh_execute`) now accept numeric and string `port` arguments via `intArgument` and reject out-of-range ports outside `1...65535` ([#34](https://github.com/M-Pineapple/warp-command-runner/issues/34)).
- `add_file_watch` now parses numeric `debounce_seconds` via `doubleArgument`, validating finite non-negative values; `WarpLaunchConfig` now interpolates `AppIdentity.version` in the header comment, quotes leading `-`/`:`, trailing `:`, and `...`, and escapes `\r`/CRLF/control scalars via Unicode scalars ([#36](https://github.com/M-Pineapple/warp-command-runner/issues/36)).

## [8.1.1] - 2026-12-19

### Fixed

- Streamable HTTP `/mcp` now answers `GET` (SSE keepalives), `HEAD`, `DELETE` (`405` with `Allow`), and `OPTIONS` instead of `404`, with CORS headers on `/mcp` responses and SSE streams, so web MCP hosts that probe or open a `GET` stream after OAuth stay connected ([#31](https://github.com/M-Pineapple/warp-command-runner/pull/31)).
- `GET /.well-known/openid-configuration` (and `/mcp` suffix) serves the same authorization-server metadata as `/.well-known/oauth-authorization-server`.
- Refresh tokens keep a 30-day lifetime independent of the 1-hour access token and preserve existing token scopes on rotation.
- Declared `items` schemas on array tool parameters (`execute_pipeline.steps` and `save_workspace_profile.default_commands`) so strict MCP hosts accept `tools/list`.
- Hardened the HTTP handler and JSON-RPC bridge: FIFO response ordering, half-closed `POST /mcp` delivery, disconnect guards before SSE startup, `EventLoopGroup` shutdown on bind errors, JSON-RPC 2.0 request validation with `-32600` error objects on invalid or batch payloads, internal-UUID waiter keys with timeout and cancellation cleanup, and coalesced concurrent `initialize` calls.
- Every HTTP request logs `HTTP <method> <path> -> <status>` to stderr without authorization headers, tokens, query strings, or bodies.

## [8.1.0] - 2026-12-17

### Added

- Zero-TCC headless subprocess execution mode is now the default for `execute_command`, `execute_with_auto_retrieve`, `execute_with_streaming`, and `run_template`, so unsigned and Homebrew installations work out of the box without macOS Accessibility or Automation TCC prompts ([#27](https://github.com/M-Pineapple/warp-command-runner/issues/27), [#29](https://github.com/M-Pineapple/warp-command-runner/pull/29)).
- Opt-in visible Warp/terminal tab routing via per-call `execution_mode: "terminal"`, `WCR_EXECUTION_MODE=terminal`, or `terminal.executionMode` in `config.json` (backwards-compatible with older configs).
- `execute_command`, `execute_with_auto_retrieve`, `execute_with_streaming`, and `run_template` now also run on Linux in headless mode while refusing `execution_mode: "terminal"` off macOS.

### Fixed

- Rebuilt `ProcessRunner` on POSIX `posix_spawn` with dedicated process groups (`POSIX_SPAWN_SETPGROUP`), `/dev/null` stdin redirection, `FD_CLOEXEC` pipe isolation across concurrent spawns, bounded pipe reads, and `waitid(..., WNOWAIT)` + synchronised `SIGTERM`/`SIGKILL` group sweeps before `waitpid` reap.
- Added `InteractiveCommandDetector` and `maxCommandLength` enforcement, atomic exit-code file writes, bounded reads, and `defer` process-group cleanup to `execute_with_streaming`.
- Isolated `WCR_HOME` in `examples/http_test_client.py` and `HeadlessExecutionTests`.

## [8.0.5] - 2026-12-16

### Added

- Linux container build (`Dockerfile`). On Linux the server lists the same 40 tools; the ten that drive Warp or other macOS apps return a "needs macOS" error, and `--http` is refused.
- `resources/templates/list` answers with an empty list instead of "method not found".
- `SECURITY.md` with private vulnerability reporting instructions and loopback/OAuth boundaries.
- Prebuilt universal macOS release binary and Homebrew formula support.

### Fixed

- Tests: the test target now compiles and runs on Linux. Remote-mode tests are macOS-only, matching the remote sources.
- The server exits 0 on SIGTERM or SIGINT. Before, it kept running until stdin closed.
- The server exits 0 when stdin closes. Before, it exited 1 with "service finished unexpectedly".
- Process output is read with a loop that retries interrupted reads. On Linux, Foundation's `readDataToEndOfFile()` crashed the server when a signal interrupted it.
- The app bundle's `Info.plist` version is read from `Sources/WCRIdentity/AppIdentity.swift`. The bundle script no longer falls back to 7.0.0 when that declaration is missing.

## [8.0.4] - 2026-10-15

### Security

- Command scripts and captured output now go to a private scratch folder inside the data folder (`<data folder>/tmp`, owner-only `0700`) instead of the shared `/tmp`. Scripts are written owner-only and run with `umask 077`.
- `execute_pipeline` and `execute_with_streaming` now apply the blocked-commands policy, and the check is less sensitive to spacing and flag order. The list is a guard against mistakes, not a security boundary; the README now says so.
- The remote HTTP server caps request bodies at 1 MiB and answers larger requests with 413.
- `WCR_HOME` no longer accepts the filesystem root or your home folder itself (for example `~` or `/`), so the `0700` lock-down can't apply to them.

Details are in a private advisory and will be published after release.

## [8.0.3] - 2026-10-15

### Added

- `WCR_HOME` environment variable overrides the data folder. The default remains `~/.warp-command-runner`. Isolated folders skip the legacy `~/.claude-command-runner` copy. ConfigManager uses the same `AppPaths` resolution. Relative `WCR_HOME` values are ignored. The folder is created with owner-only permissions (`0700`). README example is `~/wcr-test`.
- The data folder is now set to owner-only permissions (`0700`) on launch, including an existing folder.

### Changed

- README: clone command pins tag `v8.0.2`. What's new heading is 8.0.2. Cursor config quotes the `/Applications/Warp Command Runner.app/...` path. Tool table documents required parameters for `load_workspace_profile` (`name`), `remove_file_watch` (`watcher_id` from `add_file_watch`), `ssh_execute` (`username` or `profile`), and `emit_warp_event` (`event_type`).

## [8.0.2] - 2026-10-15

### Changed

- Build: swift-sdk updated from 0.10.x to 0.12.1, which compiles under Swift 6.4 without a local patch. `scripts/patch-swift-sdk.sh` is retired and `build.sh` no longer patches dependencies.
- Build: `Package.resolved` is now committed so fresh clones resolve the same dependency versions. `DependencyFloorTests` fails if Package.swift or the lockfile drop below swift-sdk 0.12.1 or swift-nio 2.100.0.
- README: badge row (licence, Swift/macOS, stars), a short Quick start from `./build.sh`, and a 'More MCP servers by M-Pineapple' block. Buy Me A Coffee is unchanged.
- Docs: removed an internal governance reference (#9), and the README now says where `build.sh` puts the app bundle (#10).

## [8.0.1] - 2026-10-13

### Security

- Security: remote (--http) mode now requires a one-time pairing code shown on the Mac to authorize new clients. Remote-mode users should update and delete ~/.warp-command-runner/oauth-store.json to re-pair.

### Changed

- The Allow page asks for an 8-character pairing code. The code appears only on the Mac (a notification, plus the Terminal and log of the `--http` process). It is single use, expires after 10 minutes, is compared in constant time, and is replaced after 5 wrong attempts.
- Dynamic client registration is capped (20 clients in total, 5 new registrations per 10 minutes).
- Remote calls to `execute_pipeline`, `ssh_execute` and the keystroke tools are refused at the HTTP bridge unless they carry a validated access token.

## [8.0.0] - 2026-08-27 — remote MCP for phone and cloud hosts

Stdio is unchanged. Opt-in Streamable HTTP so Grok, ChatGPT, and Claude can call this Mac when you publish HTTPS yourself.

### Added

- `warp-command-runner --http` — Streamable HTTP on `127.0.0.1` only (default port 8741)
- OAuth 2.1 with PKCE, Dynamic Client Registration, protected-resource metadata, refresh tokens
- `remote` block in `config.json`: `listenPort`, `publicBaseURL`, `allowKeystrokeTools` (`requireMacApproval` is parsed and reserved; it does not yet show a Mac prompt)
- `--remote-doctor`, `--install-agent`, `--uninstall-agent`
- [`docs/REMOTE.md`](docs/REMOTE.md) and [`config/remote.example.json`](config/remote.example.json) (fictional `https://mcp.example.com`)

### Changed

- Remote sessions refuse the five Warp-routing tools unless `allowKeystrokeTools` is true. Use `execute_pipeline`.
- Compatibility docs describe the tunnel path. This project still does not host a relay.

### Notes

- The public URL is whatever you create (Cloudflare named tunnel, Tailscale Funnel, or a reverse proxy on your account). Quick tunnels change hostname every start.
- The Mac must stay awake and the `--http` process must stay running.
- ChatGPT write tools need Developer mode. Whether iOS can invoke them is a host limit.

## [7.0.0] - 2026-08-25 — Warp Command Runner rebrand

Formerly **Claude Command Runner**. Same MCP server; names and docs match how the protocol actually works.

### Why this release exists

The v6 binary already spoke standard MCP over stdio. Any local host (Warp Agent with Grok/GPT/Claude/Gemini, Claude Desktop, ChatGPT desktop, Cursor, VS Code, Continue, …) could call it. The product name still said "Claude", which hid that. v7.0 renames the project and records the compatibility boundary: **local MCP hosts yes, browser cloud chats no**.

### Changed

- Package, executable, Swift module, `.app` bundle, and MCP `serverInfo` name: `warp-command-runner` / **Warp Command Runner**
- Bundle ID `com.m-pineapple.warp-command-runner` (v6 TCC grants on the old ID do not transfer — re-grant once)
- Config/history directory `~/.warp-command-runner` (copies `~/.claude-command-runner` on first launch; old folder is not deleted)
- Capture files `/tmp/wcr_*` (still reads leftover `/tmp/claude_*` from in-flight v6 commands)
- Shell shim socket `/tmp/wcr-shell-shim-<uid>.sock`; installer replaces the v6 rc marker
- `WCR_CODESIGN_IDENTITY` (the v6 `CCR_CODESIGN_IDENTITY` alias still works)
- Docs and `config/` snippets for Warp, Claude Desktop, ChatGPT desktop, Cursor, VS Code, and generic stdio
- New [`docs/COMPATIBILITY.md`](docs/COMPATIBILITY.md)

### Docs

- Cursor splits MCP `command` on spaces, so `/Applications/Warp Command Runner.app/...` fails with `spawn /Applications/Warp ENOENT`. Documented in [`config/cursor-mcp.json`](config/cursor-mcp.json); `helper/install-cursor-wrapper.sh` installs a no-space shim at `~/.local/bin/warp-command-runner`. Warp and Claude Desktop keep the official bundle path. Do not rename the `.app`.

### Migration

1. Build v7, copy the bundle to `/Applications/Warp Command Runner.app`
2. Change every MCP config key and path from `claude-command-runner` to `warp-command-runner`
3. Re-grant Full Disk Access, Input Monitoring, Accessibility, and Automation for the new bundle
4. Restart the host. Config and command history should already be in `~/.warp-command-runner`

### Notes

- This is **not** a remote/HTTPS MCP. Do not tunnel it to chatgpt.com / grok.com / claude.ai. Those sites cannot spawn stdio servers; exposing the terminal on the public internet would be unsafe.
- Tool count and behavior are unchanged from 6.2.0.

## [6.2.0] - 2026-06-09 — full code audit: reliability, security ordering, real test suite

### Why this release exists

A full audit of the codebase (~9,500 lines) found two classes of live bug — stdout writes corrupting the MCP protocol stream, and a pipe-handling pattern that could deadlock every spawn site — plus a security guard that only existed in dead code. This release fixes all of it, removes ~900 lines of verified dead code, and replaces the placeholder test with a 30-test suite.

### Fixed

- **Protocol corruption**: `DatabaseManager` wrote ~25 `print()` messages to stdout, which is the JSON-RPC channel under stdio transport. One fired on every `execute_command`. All logging now goes to stderr.
- **Pipe deadlocks**: every process spawn site waited for exit before reading pipes, so any child writing more than the ~64 KB pipe buffer deadlocked permanently (build logs, `git log`, remote output). A new shared `runProcess()` drains pipes concurrently — proven by a 1 MB-per-stream test.
- **Unbounded hangs**: no execution path had a timeout. Now: pipeline steps and SSH execution 600s, file-watch commands 300s, AppleScript dispatch 30s, with SIGTERM → SIGKILL escalation. Blocking waits also moved off the Swift cooperative pool, so concurrent slow calls can no longer starve the server.
- **Interactive-command guard now actually runs**: the editor/REPL/pager detection only existed in an unreachable copy of the execute handler, so `vim`, bare `ssh`, `top` etc. would hang the capture script. The guard is now in the live path (and `check_interactive` patterns that span a pipe, like `curl … | sh`, can now match — they previously never could).
- **Security ordering**: the blocked-command check ran *after* the command was saved to history and analytics, so blocked commands were recorded as executed. Checks now run first, and cover the full command including the `cd` prefix.
- **`working_directory` quoting**: user-supplied paths were interpolated into `cd "…"` unescaped, so a crafted path could break out of the quotes (bypassing the blocklist). Now escaped everywhere, with an injection test pinning the behaviour.
- **Database hardening**: a failed open left a NULL SQLite handle that later calls passed to `sqlite3_prepare_v2` (undefined behaviour, likely crash); the single connection was used from a concurrent queue (a data race unless the system SQLite is in serialized mode). Now: serial queue + `SQLITE_OPEN_FULLMUTEX`, nil-handle guards on every operation, `PRAGMA user_version` schema versioning.
- **Unbounded database growth**: `cleanupOldCommands` and `vacuum` existed but had no callers, and analytics had no cleanup at all. Retention now runs at startup per `history.retentionDays` (default 90), including new analytics pruning. The health check also counts via `COUNT(*)` instead of materialising 9,999 full records.
- **FileWatcher**: cancelling a paused watch crashed libdispatch (cancel of a suspended source); double pause/resume unbalanced the suspend count; watch commands blocked the actor (one hung command froze all watch tools). All fixed.
- **Schema/handler mismatches**: `open_terminal_tab` now honours the documented `working_directory` (it read `directory` only) and declares its `terminal` parameter; `cleanup_sessions inactive_minutes`, ssh `port`/`timeout`, `update_interval` and `max_duration` accept JSON numbers as their schemas declare (previously string-only, numbers silently ignored).
- SSH profile persistence failures are now logged instead of silently swallowed.
- `make-app-bundle.sh` no longer dies silently if the version grep fails.

### Changed

- AppleScript escaping centralised in one helper (three files had hand-rolled copies; one path escaped nothing).
- Version string consolidated to a single constant (the binary previously reported "6.1.0", "v2.0" and "Version 2.0" in different places); `--version` now works.
- ~900 lines of verified dead code removed: the unreachable `handleExecuteCommandV2`, `AutoRetrieve.swift` (superseded by the enhanced version), `PendingCommands.swift` (tool was never registered), `CommandHistory.swift` (never instantiated), `waitForCommandOutput`, duplicate `SSHProfileStore.loadFromDisk`, and `build.sh.bak`.

### Removed

- The `--port` / `-p` CLI option. It configured a TCP listener that was retired in v6.0 — the option did nothing. If your MCP config passes `-p`/`--port` in `args`, remove it.

### Tests

- Placeholder test replaced with a 30-test suite covering the interactive-command detector (table-driven), database round-trips plus a 50-writer concurrency test, the process runner (large-output no-deadlock proof, timeout termination), the output-capture script executed for real, shell/AppleScript escaping including a live injection-prevention check, and the auto-retrieve command-ID contract.

## [6.1.0] - 2026-06-08

### Added

- **`delete_template`** — new tool to remove a saved template by name, completing the template CRUD (save / run / list / delete). Tool count 39 → 40.
- **Shell-shim exit-code confirmation.** When the optional shell shim is active, `get_command_output` now confirms completion using the shell's authoritative exit code (the shim observes the real command finishing). It cross-checks the `/tmp` capture, prefers the shim's value if they disagree, and can report completion even when the capture file is missing. No-op when the shim isn't installed.

### Changed

- **`capture_environment` now captures your real shell environment.** It previously ran a non-login `/bin/bash` that inherited the MCP server's minimal environment (~9 vars, no profile sourced), which made before/after diffs useless. It now spawns your login + interactive shell (`$SHELL -l -i -c env`) so `~/.zprofile` / `~/.zshrc` are sourced, with a timeout watchdog and a graceful fallback to the process environment.
- **`execute_pipeline` steps are now recorded in command history** (exit code + duration), visible via `list_recent_commands`. Previously only `execute_command` was logged.
- **`suggest_command` accepts an optional `working_directory`**, so its context-aware git / Swift / Node suggestions actually fire (the server's own CWD is `/`, which suppressed them). The find-pattern no longer emits nonsense globs for natural-language queries.
- **`TerminalConfig.getPreferredTerminal()` honours `config.json`** (`terminal.preferred` and `terminal.fallbackOrder`) before auto-detecting.
- MCP `serverInfo.version` 6.0.5 → 6.1.0.

### Notes

- Deterministic per-tab / per-pane targeting remains intentionally out of scope — Warp exposes no API for it. That work is gated on Warp's "Warp CLI" roadmap item and will land when their control surface ships.

## [6.0.5] - 2026-06-07

### Fixed

- `open_terminal_tab` (Warp): status now reflects that the new tab is requested via the `warp://` deeplink and can't be confirmed from outside Warp (Warp exposes no API to verify the tab or return a session UUID); the returned id is labeled a local tracking id.
- `get_command_output`: the documented `last` alias now resolves to the most recent output instead of returning "not found".
- `add_file_watch`: the `pattern` filter is now applied (the handler read a different parameter name, so patterns were ignored).
- Command history: completed commands now record exit code and duration when their output is retrieved, instead of staying pending.
- `self_check`: Warp running-state detection now matches the app path (Warp's executable is named `stable`), fixing a false "not running".
- Internal: resolved a latent re-entrant `DispatchQueue` deadlock in `DatabaseManager.updateCommand`.
- MCP `serverInfo.version` 6.0.4 → 6.0.5.

## [6.0.4] - 2026-05-16 — full macOS Sequoia TCC setup recipe documented

### Why this release exists

v6.0.3 shipped the `.app` bundle wrapper. Verifying it end-to-end on a live install revealed a fifth layer of macOS Sequoia's TCC enforcement that wasn't obvious from the code: **`kTCCServiceSystemPolicyAllFiles` (Full Disk Access) is checked by the sandbox preflight before the AppleEvents/Input Monitoring chain even runs.** Bundle ID grants in System Settings → Privacy & Security → Automation/Input Monitoring don't help if the bundle lacks Full Disk Access — sandboxd denies first, the user sees the misleading "send keystrokes" error, and they spend hours toggling the wrong panels.

Once FDA is granted to the bundle (in addition to Automation, Input Monitoring, and Accessibility), the chain works permanently. Empirically verified on macOS Sequoia 26.x with a 6-hour debugging session captured in detail.

### Documentation

- **README "🛡️ macOS Sequoia full setup recipe (the 7 ordered steps)"** — a new top-level section under Installation replacing the old "Stable code signing" section. Documents the empirically-verified procedure for getting the 5 keystroke-routing tools working on macOS Sequoia:
    1. Have an Apple Development cert (or self-signed Code Signing cert) in Keychain
    2. `./build.sh` produces the `.app` bundle at `.build/release/warp-command-runner.app/`
    3. **Copy the bundle into `/Applications/`** (TCC refuses to prompt for bundles in dev directories — this was the second-to-last layer)
    4. Point Claude Desktop / Warp Agent config at the `/Applications/` bundle path
    5. `tccutil reset AppleEvents/ListenEvent/PostEvent/Accessibility` for the bundle ID
    6. Grant THREE permissions in System Settings → Privacy & Security: Full Disk Access (the surprise), Input Monitoring, Accessibility
    7. Restart Claude Desktop, accept the Automation prompt on first `execute_command`
- Includes the diagnostic command for reading the TCC log (`log show --predicate 'process == "tccd"'`) and what to look for in the output (`promptPolicy=0` vs `=2`, `Service Policy: Denied`, attribution chain identifier).
- **README "Error 1002" troubleshooting** rewritten to point users at the canonical recipe instead of repeating outdated partial fixes. Adds a quick-triage matrix mapping log signals to specific recipe steps.
- **MCP `serverInfo.version` 6.0.3 → 6.0.4**.

### Notes

- No code changes — pure documentation pass that captures real install experience.
- Tool count unchanged at 39.
- The bundle architecture from v6.0.3 stays exactly as-is; this release is about helping the next user avoid the trap.

## [6.0.3] - 2026-05-16 — .app bundle wrapper (TCC prompts actually appear now)

### Why this release exists

v6.0.2 added stable code-signing to fix cdhash drift across rebuilds. That solved one layer of the TCC problem but uncovered the next: **modern macOS (Sequoia and later) silently denies TCC permission prompts for CLI binaries that lack an embedded `Info.plist` with `NSXxxUsageDescription` strings.** No dialog appears; no error in System Settings; just silent denial. The 5 keystroke-routing tools (`execute_command`, `execute_with_auto_retrieve`, `execute_with_streaming`, `run_template`, `send_to_session`) hit this. Hours of TCC-cleanup and re-grant cycles did not resolve it — the permission prompts the user needed to grant **were never being shown** because the binary had no Info.plist to drive them.

Empirical confirmation from the live TCC log: `auth_value=1` (Unknown) on every request from `warp-command-runner` to `kTCCServiceListenEvent`, no `Prompting` entry ever appearing — the textbook silent-deny pattern for CLI binaries.

### Fixed

- **`scripts/make-app-bundle.sh`** (new) wraps the built CLI binary in a proper `.app` bundle at `.build/release/warp-command-runner.app/`. The bundle structure is minimal — `Contents/MacOS/warp-command-runner` + `Contents/Info.plist`, no Resources, no icon. The `Info.plist` declares:
    - `CFBundleIdentifier=com.m-pineapple.warp-command-runner` (stable, reverse-DNS, so TCC can target the bundle by identity rather than by cdhash)
    - `LSUIElement=true` (don't show in Dock when launched — we're a CLI, not a UI app)
    - `NSAppleEventsUsageDescription`, `NSInputMonitoringUsageDescription`, `NSAccessibilityUsageDescription` — these are what macOS shows in the permission prompt; missing them = silent denial
- **`build.sh`** now invokes `scripts/make-app-bundle.sh` after the binary is built (and code-signed if `WCR_CODESIGN_IDENTITY` is set). The bundle is signed as a unit when the env var is present.
- **`config/claude-desktop-config.json`** and **`config/warp-agent-mcp.json`** updated to point at the binary inside the bundle: `.build/release/warp-command-runner.app/Contents/MacOS/warp-command-runner`. README + `docs/WARP_AGENT.md` follow.
- **MCP `serverInfo.version` 6.0.2 → 6.0.3**.

### Changed (potentially breaking — see Migration)

- **Recommended install path moved** from `.build/release/warp-command-runner` to `.build/release/warp-command-runner.app/Contents/MacOS/warp-command-runner`. The bare-binary path still exists (we keep a copy for backwards compat) and still works for the 34 tools that don't use keystroke routing. The 5 keystroke-routing tools require the bundle path.

### Migration (existing v6.0.x users)

Edit your config files and **append `.app/Contents/MacOS/warp-command-runner`** to the existing path:

```diff
-  "command": ".../warp-command-runner/.build/release/warp-command-runner",
+  "command": ".../warp-command-runner/.build/release/warp-command-runner.app/Contents/MacOS/warp-command-runner",
```

Restart Claude Desktop / Warp. On the next `execute_command`, macOS should **finally prompt** for AppleEvents / Input Monitoring permission — grant once and it sticks (combined with v6.0.2's stable signing, the grant survives future rebuilds).

If you'd previously added the bare `warp-command-runner` binary to System Settings → Privacy & Security → Input Monitoring / Automation, those entries become orphans (different identity from the bundle). Safe to remove for hygiene; not required for functionality.

### Notes

- Tool count unchanged: 39.
- No source code changes beyond the version-string bump.
- `scripts/make-app-bundle.sh` is idempotent — re-runs overwrite the bundle cleanly.

## [6.0.2] - 2026-05-16 — stable code signing opt-in

### Why this release exists

Live diagnosis on a user's machine revealed that the persistent "osascript is not allowed to send keystrokes (1002)" issue affecting the 5 AppleScript-routed tools is **not** a configuration problem — it's a structural one. Empirical evidence captured via `log show --predicate 'process == "tccd"'`:

1. The TCC service being denied is `kTCCServiceAppleEvents`, NOT `kTCCServiceAccessibility`. The error message's "keystrokes" wording is misleading; the actual gate failing is the AppleEvents/Automation permission.
2. The binary is **ad-hoc signed** (Swift's default for `swift build`). Every rebuild produces a new `cdhash`. macOS treats each rebuild as a separate program for TCC purposes, orphaning the previous grant.
3. The user's `System Settings → Privacy & Security → Automation` panel had **three separate `warp-command-runner` entries** — one per rebuild cycle — visually confirming the drift.
4. Claude Desktop spawns the MCP server via Apple's `responsibility_spawnattrs_setdisclaim` helper (`/Applications/Claude.app/Contents/Helpers/disclaimer`), which deliberately prevents Claude.app's TCC grants from propagating to the child. So granting Claude.app permissions doesn't help; the child binary's own identity is what TCC checks.

**Every user who ever rebuilds this project hits this.** The first install works (TCC prompts, user grants). The first `git pull && ./build.sh` silently breaks it. Until v6.0.2, the only "fix" was to re-grant after every rebuild — tedious and confusing.

### Fixed

- **build.sh now supports stable code signing via `WCR_CODESIGN_IDENTITY` env var.** When set, the binary is signed with the user's chosen certificate (typically a self-signed cert from Keychain Access). Resulting cdhash is **stable across rebuilds**. Grant TCC once, it persists indefinitely. Opt-in to preserve backwards compatibility — unset means ad-hoc behavior unchanged from v6.0.x.
- **build.sh: dropped stale `--port 9876` invocation hint** from the post-build install instructions (the TCP listener was deleted in Tier A of v6.0.0).
- **build.sh: updated install hint** to point at both Claude Desktop and Warp Agent config paths (was Warp-only and outdated).
- **MCP `serverInfo.version` 6.0.1 → 6.0.2**.

### Documentation

- **README "Stable code signing" section** added under Installation (after the optional shell shim step). Explains the cdhash-drift problem in 3 sentences, the 5-step Keychain Access cert-generation flow, the `WCR_CODESIGN_IDENTITY` env var, verification command, and the `execute_pipeline` fallback for users who'd rather not sign.
- **CHANGELOG v6.0.2 entry** (this one) captures the empirical TCC log evidence so future readers don't have to re-do the investigation.

### Migration

For existing users hitting the TCC stuckness:

1. Generate a self-signed code-signing cert in Keychain Access (5 steps, see README)
2. `export WCR_CODESIGN_IDENTITY="warp-command-runner"` (or whatever you named the cert)
3. `./build.sh`
4. Remove all stale `warp-command-runner` entries from `System Settings → Privacy & Security → Automation`
5. Restart Claude Desktop
6. Trigger an `execute_command` → TCC prompts fresh → grant → done. Permanent until you replace the cert.

### Notes

- No behavior change for users who don't set `WCR_CODESIGN_IDENTITY` — backwards-compatible.
- Tool count unchanged: 39.
- No API changes.

## [6.0.1] - 2026-05-07 — patch follow-up to v6.0.0

Three real findings surfaced from the v6.0.0 live verification, plus one already-staged fix that was waiting for a tag.

### Fixed

- **`execute_and_parse` git_status parser** garbled output for human-readable input. The parser was hardcoded for `git status --porcelain` (2-char status code at line start) and would treat the first character of every prose line as a status code — producing nonsense like `Staged: 3 file(s) • O branch main` for actual `git status` output. v6.0.1 now detects format (presence of "On branch", "HEAD detached", "Changes to be committed", etc.) and dispatches to a human-format parser or the existing porcelain parser. Output for both formats is now correct.
- **`Configuration` decoder** failed loudly with `keyNotFound` errors when an existing on-disk `~/.warp-command-runner/config.json` predated one or more top-level schema fields (e.g. `security`). Swift's auto-synthesized `Codable` init uses `decode` (not `decodeIfPresent`) and ignores property defaults. v6.0.1 adds a custom `init(from:)` to `Configuration` that uses `decodeIfPresent ?? <default>` for every top-level field. Old configs continue to load without error logs; new fields silently fall back to defaults.
- **MCP `serverInfo.version`** was hardcoded to `"5.0.0"`. v6.0.1 reports `"6.0.1"`. (Already fixed on `main` between v6.0.0 and v6.0.1; rolled into this tag.)

### Documentation

- **README troubleshooting** for "Error 1002 / osascript not allowed to send keystrokes" rewritten with a "Why this is so painful" section explaining macOS responsible-process attribution. Step 5 (manual `osascript -e 'tell application "System Events" to keystroke "x"'` from a real shell) is now flagged as **mandatory, not optional** — that's the step that actually causes macOS to re-prompt and unstick the chain. Empirically validated during v6.0.0 install: every System Settings toggle was correct, full Mac restart performed, but the chain only unstuck after step 5. Also adds a workaround note: `execute_pipeline` is a fully-functional substitute for `execute_command` while TCC is being figured out — no Apple Events involved.

### Notes

- Tool count unchanged: still 39.
- No API breaking changes.
- AGPL hygiene unchanged (no new vendoring).

## [6.0.0] - 2026-05-07 — Warp re-pivot

This release is a **re-pivot back to Warp Terminal**, triggered by Warp going open source under AGPL-3.0 ([github.com/warpdotdev/warp](https://github.com/warpdotdev/warp)) in early May 2026. It re-establishes Warp as the primary integration target, replaces fragile AppleScript paths with documented surfaces, and adds a new install path: **Warp's native agent panel** as a first-class consumer alongside Claude Desktop.

### Headline

`warp-command-runner` is now a **dual-consumer MCP server**: the same binary serves both Claude Desktop and Warp's built-in agent. Same code, same tools, just two consumers. See [`docs/WARP_AGENT.md`](docs/WARP_AGENT.md) for the new install path.

### Added

- **Warp Agent registration story** (Tier D). Documented `~/.warp/.mcp.json` setup so Warp's native agent panel can call our tools. Sample at `config/warp-agent-mcp.json`.
- **`focus_warp_session`** tool — dispatches `warp://session/<uuid>` to focus a previously-opened pane. Requires a UUID Warp itself recognises (typically from the optional shell shim's OSC 777 stream).
- **`emit_warp_event`** tool — builds a `printf` invocation that emits an OSC 777 `warp://cli-agent` JSON event into Warp's notification UI. Schema reimplemented from upstream `event/v1.rs`. Surfaces session_start / prompt_submit / tool_complete / stop / permission_request / idle_prompt.
- **`shell_shim_status`** tool — reports the optional shell shim's listening state and recent events.
- **Optional shell shim** (Tier E, opt-in beta, `helper/install-shim.sh`). Adds zsh/bash hooks that emit preexec/command_finished events to a per-uid Unix domain socket the MCP listens on. Auto-disables outside Warp panes (gated on `$WARP_SESSION_ID`). Observability surface in v6.0; `execute_command` auto-routing through shim events is deferred to v6.0.x.
- **Workspace profiles → Warp launch configs** (Tier C). `save_workspace_profile` accepts `include_warp_launch_config: true`; when set, also writes a YAML to `~/.warp/launch_configurations/<name>.yaml` so the profile appears in Warp's launch UI. Schema reimplemented from upstream `LaunchConfig` / `TabTemplate` / `PaneTemplateType` / `CommandTemplate`. Env vars are not emitted into the YAML (Warp's schema does not have a top-level env map); they remain in the private CCR JSON.
- **Session UUID tracking** — `TerminalSession` now carries a locally-minted UUID (returned by `open_terminal_tab`). Used by our registry; not bound to Warp's internal session UUID.
- **`PRODUCT.md` and `TECH.md`** — checked-in product/tech specs for v6.0.

### Changed

- **`open_terminal_tab` (Warp path)** uses `warp://action/new_tab?path=...` instead of clicking `menu item "New Tab"` via System Events. The open path no longer requires Accessibility permission. Directory is baked into the URL — no follow-up `cd` keystroke. AppleScript path remains for iTerm2 / Terminal / Alacritty (unchanged).
- **`README.md`** — rewritten for the dual-consumer story. Tool count corrected from 30 to 39 (was previously under-counted; v6.0 adds 3 new).
- **swift-sdk pinned to `0.10.x`** with a reproducible patch script (`scripts/patch-swift-sdk.sh`). Previous loose `from: "0.1.0"` resolved 0.9.0 and failed under current Swift toolchains. The patch applies `nonisolated(unsafe)` to two `Bool` decls in `NetworkTransport.swift`. Build is reproducible from a fresh clone via `./build.sh`.
- **`config/`** — dropped `--port 9876` and `--verbose` from the example `claude_desktop_config.json` (port 9876 was for the now-deleted TCP listener). Removed `warp-mcp-config.json` and `warp-mcp-config-correct.json`; replaced with a single canonical `warp-agent-mcp.json`.

### Removed (dead code)

- `WarpDatabaseIntegration.swift` (260 LOC) — never reached from any registered tool. Hardcoded Warp SQLite schema; would silently break on Warp updates.
- `CommandReceiverService.swift` (201 LOC) — TCP listener on `127.0.0.1:9876` with mock-only handlers; never invoked from production. The live `MCPService` struct that was sharing the file has been extracted to its own file.
- `CommandHistoryManager.loadFromWarpDatabase` and the `warpDB` property — neither was reachable.
- The unreachable `Task`-based background monitor in `CommandHandlers.swift` — dispatch goes through `CommandHandlersStable`. The dead Task was the prior crash trigger.

### Fixed

- README claimed 30 tools; the dispatch table actually registered 36. Six previously-undocumented tools surfaced: `set_notification_preference`, `cleanup_sessions`, `list_file_watches`, `delete_workspace_profile`, `list_ssh_profiles`, `delete_ssh_profile`. With v6.0's three new tools (`focus_warp_session`, `emit_warp_event`, `shell_shim_status`), the live count is **39**.

### Tool count

| Version | Tools | Note |
|---|---|---|
| v5.0.0 advertised | 30 | README claim |
| v5.0.0 actual | 36 | dispatch table |
| **v6.0.0** | **39** | dispatch table |

### Migration

- **Existing Claude Desktop users:** edit `claude_desktop_config.json` to drop `--port 9876` from `args`. The MCP server still tolerates the flag (it's parsed and ignored), but it serves no purpose post-v6.0.
- **New Warp Agent users:** see [`docs/WARP_AGENT.md`](docs/WARP_AGENT.md).
- **Optional shim users:** `helper/install-shim.sh` adds a clearly-marked block to your `~/.zshrc` or `~/.bashrc`. `helper/uninstall-shim.sh` removes it.
- **Build:** run `./build.sh` (now invokes `scripts/patch-swift-sdk.sh` automatically). Or for manual builds: `swift package resolve && ./scripts/patch-swift-sdk.sh && swift build -c release`.

### Non-goals (deliberately out of scope)

- Bridging Claude Desktop conversations into Warp (would require server-push; reinvents Claude Code).
- Replacing Claude Code as a TUI agent in a Warp pane.
- Reading Warp's internal SQLite (~80 Diesel migrations in 5 years; schema unstable).
- Becoming a Warp plugin (no third-party plugin API exists; `CLIAgent` registry is a closed enum).
- Wave Terminal support (the prior local repurposing was incorrect; Wave is not a target).

### AGPL hygiene

Warp is AGPL-3.0. Our MCP communicates with Warp over IPC (`warp://` URLs and OSC escape sequences) and through the MCP protocol — copyleft does not propagate. **No Warp source is vendored.** All schemas (OSC 777 event JSON, launch config YAML) are reimplemented from observed shape, not copied.

## [5.0.2] - 2026-02-19

### Fixed
- **Tab proliferation (actual fix)**: `createAppleScript()` in TerminalUtilities.swift still contained `click menu item "New Tab"` for every Warp command, causing a new tab per tool call. Removed the new-tab logic so regular commands (`execute_command`, `execute_with_auto_retrieve`, `execute_pipeline`, etc.) reuse the active Warp tab. Only `open_terminal_tab` creates new tabs.
- **Double-tab on open_terminal_tab**: The initial `cd` command after opening a new tab was routed through `createAppleScript()` which opened yet another tab. Changed to use `keystrokeSendToCurrentTab()` instead.

## [5.0.1] - 2026-02-19

### Added
- **Session cleanup**: `cleanup_sessions` tool (tool #31) to remove stale terminal sessions after a configurable inactivity period and optionally close their associated Warp tabs.
- Session manager tracks `lastActivity` timestamps for stale session detection

## [5.0.0] - 2026-02-18

### Added

- **Clipboard Bridge** (`copy_to_clipboard`, `read_from_clipboard`): Read and write the macOS clipboard directly from Claude Desktop via NSPasteboard.

- **macOS Notifications** (`set_notification_preference`): Native macOS notifications when long-running commands complete. Configurable sound, success/failure filtering, and minimum duration threshold.

- **Environment Intelligence** (`get_environment_context`): Single-call probe of terminal context including current directory, git branch and status, active Python venv, Node version, Docker containers, Conda environment, and NVM version.

- **Output Parsers** (`execute_and_parse`): Structured JSON parsing for common command outputs. Supported parsers: `git status`, `git log`, `docker ps`, `npm test`/`pytest`, `ls -la`, plus generic JSON passthrough.

- **Environment Snapshots** (`capture_environment`, `diff_environment`): Capture named snapshots of all environment variables and diff any two snapshots to see additions, removals, and changes.

- **Workspace Profiles** (`save_workspace_profile`, `load_workspace_profile`, `list_workspace_profiles`, `delete_workspace_profile`): Save and restore project contexts including working directory, environment variables, default commands, and terminal preference. Stored at `~/.warp-command-runner/profiles.json`.

- **Multi-Terminal Sessions** (`open_terminal_tab`, `send_to_session`, `list_sessions`, `close_session`): Orchestrate multiple named terminal tabs. Open tabs, send commands to specific sessions, and manage the session lifecycle.

- **Interactive Command Detection**: Smart detection of interactive commands (ssh, vim, nano, python REPL, psql, etc.) with graceful handling. Instead of timing out, returns a warning and directs the user to interact directly in the terminal. Configurable via `interactiveDetection.customPatterns`.

- **File System Watchers** (`add_file_watch`, `remove_file_watch`, `list_file_watches`): Watch directories for file changes using FSEvents. Trigger commands automatically with configurable glob patterns and debounce. Max 5 concurrent watchers with auto-expiry.

- **SSH Remote Execution** (`ssh_execute`, `save_ssh_profile`, `list_ssh_profiles`, `delete_ssh_profile`): Run commands on remote hosts via SSH key authentication. Connection profiles stored at `~/.warp-command-runner/ssh_profiles.json`. Key-only auth by default for security.

### Changed
- Version bumped from 4.1.0 to 5.0.0
- Tool count expanded from 12 to 30
- Configuration extended with 5 new sections: `notifications`, `workspace`, `fileWatching`, `ssh`, `interactiveDetection`
- Security blocked-command checks now also apply to SSH remote commands

### Technical
- 8 new source files: `ClipboardBridge.swift`, `EnvironmentContext.swift`, `OutputParsers.swift`, `EnvironmentSnapshot.swift`, `WorkspaceProfiles.swift`, `TerminalSessions.swift`, `FileWatcher.swift`, `SSHExecution.swift`
- Modified: `CommandHandlers.swift` (interactive detection), `NotificationSupport.swift` (real macOS notifications), `Configuration.swift` (new config sections + validation), `WarpCommandRunner.swift` (tool registration)
- All new features use Foundation/AppKit — no new external dependencies
- Actor-based concurrency for thread-safe state management (EnvironmentStore, FileWatcher, SessionManager, SSHProfileStore)

## [4.1.0] - 2025-12-30

### Added
- **Command History** (`list_recent_commands`): View recent command history from SQLite database
  - Filter by status: `all`, `success`, `failed`
  - Search within command text
  - Configurable limit (1-50 commands)
  - Shows exit codes, duration, timestamps, and working directories

- **Health Check** (`self_check`): Comprehensive system diagnostics
  - Configuration validation
  - Database integrity check with statistics
  - Terminal (Warp) availability detection
  - Temp directory writability verification
  - Recent error rate analysis
  - Returns overall health status with warnings

- **Auto Temp Cleanup**: Automatic cleanup of orphaned temp files on startup
  - Removes `wcr_output_*`, `wcr_stream_*`, `wcr_script_*` files older than 24 hours
  - Prevents `/tmp` pollution from interrupted sessions
  - Logs cleanup statistics

### Technical
- New file: `HealthAndHistory.swift` containing all v4.1 features
- Cleanup runs non-blocking on MCP server startup
- Leverages existing SQLite command history infrastructure

## [4.0.1] - 2025-12-30

### Fixed
- **Critical: Streaming Exit Code Bug** - Fixed `execute_with_streaming` incorrectly reporting exit code 0 for failed commands
  - The `$?` was capturing the `while` loop's exit code (always 0) instead of the actual command's exit code
  - Now uses `set -o pipefail` and `${PIPESTATUS[0]}` to correctly capture the original command's exit status
  - Credit: Discovered during Warp AI code audit

### Technical
- Updated bash wrapper script to use `pipefail` and `PIPESTATUS` array for proper pipeline exit code propagation

## [4.0.0] - 2025-12-01

### Added
- **Command Pipelines** (`execute_pipeline`): Chain multiple commands with conditional logic
  - `on_fail: stop` - Stop pipeline on failure (default)
  - `on_fail: continue` - Continue to next step regardless of failure
  - `on_fail: warn` - Log warning but continue
  - Named steps for clear output
  - Detailed execution summary with timing

- **Output Streaming** (`execute_with_streaming`): Real-time output for long-running commands
  - Configurable update interval (default: 2 seconds)
  - Maximum duration limit (default: 120 seconds)
  - Progressive output display
  - Ideal for builds that previously appeared to "hang"

- **Command Templates**: Save and reuse command patterns
  - `save_template` - Store templates with `{{variable}}` placeholders
  - `run_template` - Execute templates with variable substitution
  - `list_templates` - View all saved templates
  - Category organization
  - Templates stored in `~/.warp-command-runner/templates.json`

### Changed
- Version bumped to 4.0.0
- Moved disabled WarpCode integration out of Sources to fix build

### Technical
- New file: `PipelineAndStreaming.swift` containing all v4.0 features
- Fixed MCP Value type handling (uses string parsing for integers)
- Maintained backward compatibility with all v3.0 tools

## [3.0.1] - 2025-06-30

### Fixed
- Added database logging diagnostics to identify command save failures
- Enhanced error reporting for SQLite operations
- Improved database connection verification

### Known Issues
- Database command logging not functioning - investigation ongoing
- Command suggestions returning empty results

## [2.2.0] - 2025-06-29

### Added
- **Standard Warp Terminal Support**: Full compatibility with production Warp Terminal (not just Preview)
- **Terminal Auto-Detection**: Automatically detects and configures available terminals
- **Configuration System**: Comprehensive config file at `~/.warp-command-runner/config.json`
- **Config Manager Tool**: CLI utility for managing configuration

- **Installation Script**: Automated setup with `install.sh`
- **Terminal Fallback System**: Automatic fallback to available terminals
- **Warp Database Integration**: Direct access to Warp's SQLite command history
- **Pending Commands**: Check for commands completed while Claude was idle
- **Security Configuration**: Customizable blocked commands and patterns
- **Custom Terminal Support**: Add any terminal via configuration
- **Command Validation**: Pre-execution security checks

### Changed
- Refactored terminal detection to use bundle identifiers
- Improved error messages when terminal not found
- Modularized command handlers for better maintainability
- Enhanced AppleScript generation per terminal type
- Updated directory structure for better organization

### Fixed
- Terminal detection now works with standard Warp installations
- Better handling of missing terminals
- Improved error recovery in command execution

### Security
- Added configurable command blocking patterns
- Implemented maximum command length limits
- Added dangerous command confirmation requirements

## [2.1.0] - 2025-06-14

### Added
- **Auto-Retrieve Mode**: `execute_with_auto_retrieve` tool for automatic output capture
- **Two-Way Communication**: Seamless command execution and output retrieval
- **Suggest Command Tool**: AI-powered command suggestions
- **Preview Command**: Preview commands before execution
- **Verbose Logging**: Detailed debugging information

### Changed
- Improved MCP protocol implementation
- Enhanced error handling and recovery
- Better output formatting for readability

### Fixed
- Output capture timing issues
- JSON parsing errors in edge cases
- Terminal focus handling

## [2.0.0] - 2025-06-07

### Added
- Complete rewrite in Swift
- MCP server implementation
- JSON-RPC communication
- Warp Preview integration
- Security approval system

### Changed
- Migrated from Python to Swift
- New architecture for better performance
- Improved security model

### Removed
- Python dependencies
- Direct terminal control

## [1.0.0] - 2025-05-15

### Added
- Initial release
- Basic command execution
- Output capture
- Warp terminal support

---

## Versioning Guide

- **Major version (X.0.0)**: Breaking changes or complete rewrites
- **Minor version (0.X.0)**: New features, backward compatible
- **Patch version (0.0.X)**: Bug fixes and minor improvements

## Upgrade Guide

### From 4.x to 5.0.0
- No breaking changes — all existing tools work identically
- Rebuild with `swift build -c release`
- Restart Claude Desktop to load updated MCP
- New config sections are auto-populated with sensible defaults on first run
- New data files (`profiles.json`, `ssh_profiles.json`) are created on first use

### From 4.0.0 to 4.0.1
- No breaking changes - patch fix only
- Rebuild with `swift build -c release`
- Restart Claude Desktop to load updated MCP

### From 2.1 to 2.2
1. Update configuration path from Warp Preview to standard Warp
2. Run `./install.sh` to set up new configuration system
3. Review and customize `~/.warp-command-runner/config.json`
4. Update Claude Desktop configuration if needed

### From 2.0 to 2.1
- No breaking changes
- Simply rebuild and restart Claude Desktop

### From 1.x to 2.x
- Complete reinstallation required
- New Swift-based implementation
- Update Claude Desktop MCP configuration
