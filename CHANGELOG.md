# Changelog

All notable changes to Prose are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/); versions follow
[Semantic Versioning](https://semver.org/).

## [Unreleased]

## [0.4.0] — 2027-01-02

### Added
- **New prompt popup (⌥⌘P).** Write a prompt in a small box over any app. Return pastes it into that app. At a pause, Prose shows the goal it understood, scores the draft on four criteria, lists what to improve, and opens a better version on request (↓).
- **Read the window behind the popup (⌘L).** Sends its text, not a screenshot, and only when you press the key.
- **Setup window.** Checks that the AI answers, guides the Accessibility grant, and offers to open Prose at login. It replaces the two first-launch dialogs.
- **Check for Updates…** in the ✨ menu installs a new release in one click. It refuses a download with a different signature.

### Changed
- **Settings** has three tabs (General, Shortcuts, Style), and changes apply at once. New there: the popup's own model, the Ollama server, force-click, scores on or off, and Live Coach. Creativity shows only for Ollama, the only backend that uses it.
- Your rules and preferences now shape the popup too.
- The installer keeps the old app until the new one is in place.

## [0.3.1] — 2027-01-02

### Fixed
- Codex backend: the default model `gpt-5.6-sol` no longer works on ChatGPT plans. The default is now the CLI's own choice, and Preferences lists the models the CLI offers.

## [0.3.0] — 2027-01-02

### Added
- **Live Coach** (menu toggle, off by default): at a typing pause in an allowed app, suggests a stronger version of the draft (usually a prompt) in a panel that never takes focus. ⌥⌘↩ applies, typing dismisses. Reads the focused field through Accessibility, not keystrokes, so input-method composition is already applied and no Input Monitoring grant is needed. Skips password fields and Secure Input. In terminals, reads only the Claude Code prompt box.
- `coach` config block: `enabled`, `provider`, `model`, `pauseSeconds`, `minCharacters`, `maxCharacters`, `allowedApps`, `terminalApps`, `systemPrompt`, `applyHotkey`.
- `prose coach-test`, `prose coach-probe`, `prose snapshot --coach`.
- **Prebuilt releases**: `install.sh` downloads a universal (Apple silicon + Intel) app, so a new Mac needs no Xcode. Running it again updates Prose. A constant release certificate keeps the Accessibility grant across updates.
- **Export / Import Settings** (menu, `prose export`, `prose import`) to move Rules, Preferences, and setup between Macs. API keys are never exported. An import backs up the previous settings.
- `prose config` and Import report a backend that is not ready on this Mac (missing CLI or API key).

### Changed
- `install.sh` builds from source only in a clone or with `--source`. A failed download leaves the installed app in place.
- On a new Mac, the installer picks the `claude` or `codex` CLI if present, and no longer asks for an Ollama key.

### Fixed
- A rewrite could hang forever when the CLI behind it exited very fast: the exit was missed, and the timeout did not help.
- `HotkeyTrigger` now handles only its own hot-key ID. Before, every Carbon handler fired on any registered hotkey, so a second hotkey would also have started a rewrite.

## [0.2.0] — 2026-08-31

### Added
- **Codex backend** (`codex-subscription`): rewrites through the signed-in `codex` CLI on a ChatGPT plan. Model presets from the local Codex catalog (`gpt-5.6-sol` default).
- **Reset & re-grant** for Accessibility (dialog button + menu item): runs `tccutil reset Accessibility com.moxordo.prose` and re-prompts, for grants left stale by a rebuild.
- Launch log records the code-signature kind, so a stale grant is diagnosable.
- `CHANGELOG.md`, CI (build + test + bundle on macOS), single version source (`ProseVersion`).

### Changed
- **Claude backend** now runs `claude -p` in isolation: `--output-format json --strict-mcp-config --tools "" --setting-sources "" --no-session-persistence`; the rewrite is read from the JSON `result` envelope. MCP-server chatter no longer leaks into the panel, and Claude Code hooks/plugins no longer run (or fail) per rewrite.
- Both CLI backends run with an augmented `PATH` (login shell ∪ nvm/volta/bun/`~/.local/bin`, tool's own directory first) and a watchdog bound to `requestTimeout`; stdin is closed; pipes are drained concurrently.
- `install.sh` / `bundle.sh` sign with your Apple Development / Developer ID identity when available (`PROSE_SIGN_IDENTITY` overrides), so the Accessibility grant survives rebuilds. Ad-hoc fallback carries an identifier-based requirement.
- Provider errors are labelled `Provider error:` (was `Ollama error:` for every backend).
- Launch dialog explains the stale-grant case instead of asking for a relaunch.

## [0.1.0] — 2026-07-09

### Added
- Menu-bar app: select text in any app, press ⌥⌘R (or force-click) → streamed rewrite in a floating panel with Dismiss ⎋ / Copy ⌘C / Replace ⌘↩.
- Backends: Claude (subscription CLI or API key), Ollama (local or ollama.com), OpenAI.
- Editable **Rules** (hard) and **Preferences** (soft) that shape the system prompt; model picker; creativity slider.
- Configurable hotkey with an Alfred-style recorder.
- Force-click trigger (best-effort) with auto re-arm when Accessibility is granted.
- `install.sh` / `uninstall.sh` build-from-source installer; CLI: `selftest`, `config`, `diagnose`, `snapshot`.

[Unreleased]: https://github.com/moxordo/prose/compare/v0.4.0...HEAD
[0.4.0]: https://github.com/moxordo/prose/compare/v0.3.1...v0.4.0
[0.3.1]: https://github.com/moxordo/prose/compare/v0.3.0...v0.3.1
[0.3.0]: https://github.com/moxordo/prose/compare/v0.2.0...v0.3.0
[0.2.0]: https://github.com/moxordo/prose/compare/v0.1.0...v0.2.0
[0.1.0]: https://github.com/moxordo/prose/releases/tag/v0.1.0
