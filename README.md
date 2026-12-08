# Prose

[![CI](https://github.com/moxordo/prose/actions/workflows/ci.yml/badge.svg)](https://github.com/moxordo/prose/actions/workflows/ci.yml)

A macOS menu-bar utility: **select text in any app and press ⌥⌘R (or force-click) to get a clearer rewrite** in a floating panel, with Copy / Replace-in-place. Bring your own model: Claude (subscription or API key), Codex (ChatGPT subscription), Ollama (local or cloud), or OpenAI.

You teach it *your* style: editable **Rules** (hard constraints) and **Preferences** (soft guidance) that shape every rewrite.

## Install

```bash
curl -fsSL https://raw.githubusercontent.com/moxordo/prose/main/install.sh | bash
```

Builds from source on your machine (so Gatekeeper doesn't quarantine it) into `~/Applications/Prose.app`, writes a default config, and launches it. Then **grant Accessibility** when prompted (System Settings → Privacy & Security → Accessibility) — it's required to read your selection and post ⌘V.

The installer signs the app with your **Apple Development / Developer ID** identity if you have one (override with `PROSE_SIGN_IDENTITY`), so the Accessibility grant survives rebuilds. Without one it falls back to an ad-hoc signature, which macOS keys to that exact build: after a rebuild, Prose still shows as ON in Accessibility but isn't trusted — use the app's **Reset & re-grant** button (or menu item) and switch it on again.

Requirements: macOS 14+, Xcode Command Line Tools (`xcode-select --install`), and an [Ollama Cloud](https://ollama.com) key *or* a local Ollama.

Uninstall: `curl -fsSL https://raw.githubusercontent.com/moxordo/prose/main/uninstall.sh | bash` (add `--purge` to also drop config + key).

<details>
<summary>Manual / from a clone</summary>

```bash
git clone https://github.com/moxordo/prose && cd prose
./install.sh                 # build + install to ~/Applications + launch
# or just build the bundle without installing:
./scripts/bundle.sh release  # -> dist/Prose.app
```
</details>

## Use

1. Select text anywhere (Slack, Sublime, Terminal, a browser…).
2. Press **⌥⌘R** — or **force-click** the selection.
3. The panel streams a rewrite. Act with the mouse or keyboard:
   - **Esc** → Dismiss · **⌘C** → Copy · **⌘↩** → Replace in place

Everything lives under the menu-bar **✨** icon (which may hide behind the notch if your menu bar is full): trigger a rewrite, open **Preferences… (⌘,)**, or quit.

## Live Coach — suggestions while you type

Turn on **Live Coach** in the ✨ menu. Prose then watches the focused text field in allowed apps. When you pause typing (1.5 s), it suggests a stronger version of the draft, usually a better prompt for an AI assistant. The panel never takes focus, so you keep typing.

- **Keep typing** → the suggestion disappears. **⌥⌘↩** → Apply. **✕** → dismiss.
- **Apply** selects the field's text (⌘A) and pastes the suggestion. In terminals and long documents, Apply copies the suggestion instead, because ⌘A would select the whole screen or document.
- The panel shows **Goal** (what Prose thinks you want) and **Added** (the gaps it filled). Unknown details come back as `[questions in brackets]`, never as invented facts.

**How it reads text.** It uses the Accessibility API, the same grant the rewrite uses. It does not log keystrokes, so it needs no Input Monitoring permission. It reads the field's value as the app renders it, so Korean and Japanese input-method composition, autocorrect, and pastes are already applied.

**What it never reads.**
- Apps outside `coach.allowedApps`. The default list: Ghostty, Terminal, iTerm2, Warp, Claude, ChatGPT, Slack, Linear, Notion, Notes, TextEdit. Browsers are left out. Add their bundle IDs to coach them.
- Password fields, and any field while macOS Secure Input is on.
- Terminal scrollback. In a terminal, only the visible Claude Code prompt box is sent: the `>` line between two `────` rules. A plain shell prompt is ignored.

**Backend.** By default the coach uses your rewrite provider and model. Each pause sends one request. The CLI backends (`claude-subscription`, `codex-subscription`) start a process per request and take about 8–10 s. For near-instant suggestions, point the coach at a fast API model:

```jsonc
// ~/.config/prose/config.json
"coach": {
  "enabled": true,
  "provider": "anthropic",        // omit to use the rewrite provider
  "model": "claude-haiku-4-5",    // omit for the provider's default
  "pauseSeconds": 1.5,
  "minCharacters": 25,
  "maxCharacters": 4000,
  "allowedApps": ["com.mitchellh.ghostty", "com.anthropic.claudefordesktop"],
  "applyHotkey": { "keyCode": 36, "modifiers": 2304, "label": "⌥⌘↩" }
}
```

The coach keeps your **Rules** and drops your **Preferences**, which target copy-editing. Its prompt is built in. Set `coach.systemPrompt` to override it.

**Debugging.**
- `prose coach-probe` waits 3 s, then prints what the coach reads from the focused field. Run it from a terminal that has the Accessibility grant.
- `prose coach-test --text "…" [--app BUNDLE_ID] [--provider P --model M]` coaches a draft headlessly.
- Coach events go to `~/Library/Logs/Prose.log`, prefixed `coach:`.

## Preferences — teach it your style

**Preferences… (⌘,)** opens an editor with two lists (one item per line):

- **Rules** — hard constraints the model must always follow. Default:
  - *Keep the original language. If the text mixes languages, infer and adapt to the user's own style.*
- **Preferences** — soft guidance applied when it improves the text. Defaults:
  - *Shorter is normally better.*
  - *If a shorter expression is closer to the lingua franca of the domain, suggest it.*
  - *Infer the context the text will appear in and fit that register.*

Plus the **model** and **creativity** (temperature). Saving writes `~/.config/prose/config.json` (your API key stays in the Keychain, never on disk) and applies to the next rewrite immediately.

## Backends (pluggable)

Pick a provider in **Preferences… (⌘,)** or via `config.json`'s `provider` field:

| Provider (`provider`) | Auth | Default model | Notes |
|---|---|---|---|
| **Claude — subscription** (`claude-subscription`) | The signed-in `claude` CLI (your Claude.ai OAuth) | `sonnet` | No API key, no per-token billing; shells out to `claude -p` in isolation mode (no MCP servers, tools, hooks/plugins, or saved transcript — see below) |
| **Codex — ChatGPT subscription** (`codex-subscription`) | The signed-in `codex` CLI (your ChatGPT plan) | `gpt-5.6-sol` | No API key; shells out to `codex exec` in isolation mode (no MCP servers, hooks, config, or saved session — see below) |
| **Claude — API key** (`anthropic`) | `ANTHROPIC_API_KEY` | `claude-opus-4-8` | Anthropic Messages API; no `temperature`, no thinking (fast) |
| **Ollama** (`ollama`) | optional key | `gemma3:27b` (cloud) / `llama3.2:3b` (local) | `ollamaBaseURL: https://ollama.com` + key, or `http://localhost:11434` |
| **OpenAI / ChatGPT** (`openai`) | `OPENAI_API_KEY` | `gpt-4o` | Chat Completions API |

The subscription backend runs `claude -p … --output-format json --strict-mcp-config --tools "" --setting-sources "" --no-session-persistence` with your login shell's `PATH`, and reads the rewrite from the JSON `result` envelope. That keeps your Claude Code MCP servers, hooks, and plugins out of every rewrite — their startup chatter used to leak into the panel, and a hook that needed `node` failed under the app's bare PATH. (`--bare` would be simpler but also skips the keychain, so the subscription login is lost.)

The Codex backend gets the same treatment: `codex exec … --ignore-user-config --ephemeral --sandbox read-only --skip-git-repo-check --color never -c model_reasoning_effort=low -o <file>`, reading the rewrite from the `-o` last-message file. `--ignore-user-config` drops `~/.codex/config.toml` — MCP servers, hooks, and the (often `xhigh`) reasoning default — while auth still comes from `CODEX_HOME`. Both CLIs run with an augmented PATH (login shell + nvm/volta/bun/`~/.local/bin`), because `codex` is a `#!/usr/bin/env node` script that a bare GUI PATH can't even start, and both are bounded by `requestTimeout`.

**Key resolution** (per active provider): `PROSE_<PROVIDER>_KEY` / `<PROVIDER>_API_KEY` env → Keychain (`prose-<provider>-api-key`) → nothing. Keys live in the **Keychain**, never in config.json. Settings writes a pasted key into the right Keychain service automatically.

```jsonc
// ~/.config/prose/config.json — switch backend by changing "provider" + "model"
{ "provider": "claude-subscription", "model": "sonnet", "forceClickEnabled": true }
```

CLI: `prose selftest --provider anthropic --model claude-haiku-4-5 --text "…"`

## How it works

Four stages, each behind a protocol with a real implementation and a test double — so the whole pipeline runs headlessly from the CLI:

| Stage | Production impl | Notes |
|---|---|---|
| **Trigger** | `HotkeyTrigger` (⌥⌘R, Carbon) + `ForceClickTrigger` | Hotkey needs no Accessibility. Force-click uses an `NSEvent` monitor + `CGEventTap`; auto-re-arms when Accessibility is granted |
| **Capture** | `AXSelectionCapture` → `ClipboardCopyCapture` | AX first; synthetic-⌘C fallback with pasteboard save/restore covers Terminal/Electron |
| **Rewrite** | `makeRewriter(config)` → Ollama / Anthropic / OpenAI / Claude-CLI / Codex-CLI | Pluggable provider behind one `Rewriting` protocol; Rules + Preferences composed into the prompt |
| **Present** | `PanelPresenter` (key `NSPanel` + SwiftUI) | Streams the rewrite; Copy / Replace-in-place; returns focus to the source app |

## CLI

```bash
prose run                 # menu-bar app (default)
prose selftest [--local]  # headless capture→rewrite→stdout
prose coach-test          # headless Live Coach on a sample draft
prose coach-probe         # print what the coach reads from the focused field
prose config              # show resolved config (key redacted)
prose diagnose            # 20s force-click / event probe
prose snapshot --out p.png
```

## Development

```bash
swift build && swift test           # 18 offline tests
# live tests (opt-in):
PROSE_LIVE_OLLAMA=1 PROSE_OLLAMA_URL=https://ollama.com PROSE_MODEL=gemma3:27b PROSE_OLLAMA_KEY=… swift test --filter LiveOllamaTests
```

## Notes & limits

- **Accessibility is mandatory and manual** — no app can self-grant it. A grant is keyed to the app's code-signing requirement; ad-hoc builds lose it on every rebuild (the launch dialog explains and offers **Reset & re-grant**, which runs `tccutil reset Accessibility com.moxordo.prose` and re-prompts). The launch log line records the signature kind.
- **Force-click** is best-effort: macOS doesn't broadcast pressure events globally, so ⌥⌘R is the reliable trigger. Diagnostics land in `~/Library/Logs/Prose.log`.
- Not sandboxed / not notarized → installs by building locally (no Gatekeeper quarantine).
- Password/secure-input fields won't expose text (by design).

## Releasing

1. Bump `ProseVersion.current` in `Sources/ProseKit/Version.swift` (it is stamped into `Info.plist` and printed by `prose version`).
2. Move the `[Unreleased]` notes in `CHANGELOG.md` under the new version.
3. Tag and push: `git tag vX.Y.Z && git push origin vX.Y.Z` — CI checks the tag against `Info.plist` and uploads the bundle.

## License

MIT © moxordo
