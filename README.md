# Prose

[![CI](https://github.com/moxordo/prose/actions/workflows/ci.yml/badge.svg)](https://github.com/moxordo/prose/actions/workflows/ci.yml)

A macOS menu-bar utility: **select text in any app and press ⌥⌘R (or force-click) to get a clearer rewrite** in a floating panel, with Copy / Replace-in-place. Bring your own model: Claude (subscription or API key), Codex (ChatGPT subscription), Ollama (local or cloud), or OpenAI.

You teach it *your* style: rules it must follow and preferences it uses when they help. They shape the prompt popup and every rewrite.

## Install

```bash
curl -fsSL https://raw.githubusercontent.com/moxordo/prose/main/install.sh | bash
```

That is all. It puts Prose in `~/Applications` and opens a setup window with three steps that tick themselves off:

1. **AI:** Prose picks the `claude` CLI if it is on this Mac, then `codex`, then Ollama, and checks that it answers.
2. **Accessibility:** press **Allow…** and switch Prose on. Prose needs it to paste, and to read text when you ask.
3. **Open at login**, if you want it.

Works on Apple silicon and Intel with macOS 14 or later. It needs no Xcode.

**Update:** ✨ → **Check for Updates…**. Prose looks for a new release at most once a day, when you open the menu. Your settings and the Accessibility grant stay.

**Uninstall:** `curl -fsSL https://raw.githubusercontent.com/moxordo/prose/main/uninstall.sh | bash` (add `-s -- --purge` after `bash` to also drop the config and key).

> Install with the command, not by downloading `Prose.zip` in a browser. Prose is not notarized, and macOS blocks un-notarized apps that a browser downloaded.

### Move your settings to another Mac

1. On the old Mac: ✨ → **Export Settings…**
2. Send the file to the new Mac (AirDrop, iCloud Drive).
3. On the new Mac: **Import settings from another Mac…** in the setup window, or ✨ → **Import Settings…**

The file holds your Rules, Preferences, backend, hotkeys, and Live Coach setup. It never holds API keys. On each Mac, sign in to the `claude` or `codex` CLI, or paste the key in Settings. Prose tells you after the import if the backend is not ready.

From a terminal: `~/Applications/Prose.app/Contents/MacOS/prose export FILE` and `… import FILE`. An import keeps the previous settings in `~/.config/prose/config.json.bak`.

<details>
<summary>Build from source</summary>

```bash
git clone https://github.com/moxordo/prose && cd prose
./install.sh                 # build + install to ~/Applications + launch
./scripts/bundle.sh release  # only build -> dist/Prose.app
```

Needs the Xcode Command Line Tools. The build is signed with your **Apple Development / Developer ID** identity if you have one (override with `PROSE_SIGN_IDENTITY`), so the Accessibility grant survives rebuilds. Without one it gets an ad-hoc signature, and macOS can drop the grant after a rebuild: use **Reset & re-grant** in the app. Switching between a release and a source build changes the signature, so macOS asks for the grant once more.
</details>

## New prompt — a popup to write in

Press **⌥⌘P** in any app. A small box opens. Write, then press **↩**: Prose pastes the text into the app you came from.

- When you pause, Prose shows the goal it understood and scores the draft: **Clear**, **Complete**, **Correct**, **Prose**. Only the weak scores show, each with what a better version would improve.
- **↓** opens the better version in the box, with the additions highlighted. **↩** sends what the box shows. **⇥** lets you edit it, and **↑** goes back to your draft.
- **⌘L** lets Prose read the text of the window behind the box, so it knows what "this" means. Press it again to take the text back.
- **⇧↩** makes a new line. **Esc** closes the box and keeps your draft.
- Change the shortcut in **Settings…**. In `~/.config/prose/config.json`, `"composer": {"suggestions": false}` turns scores and prompts off, and `"model"` picks another model for them.

**What your backend gets:** at each pause, the draft, the name of the app behind the box, and the last three prompts you sent to that app from the box. Prose keeps those prompts in memory only. Window text goes along only after you press ⌘L, and only until the box closes. It is text, never a screenshot. Prose never reads password managers or password fields. It masks common API keys and passwords in window text, but it cannot catch every secret.

## Use

1. Select text anywhere (Slack, Sublime, Terminal, a browser…).
2. Press **⌥⌘R** — or **force-click** the selection.
3. The panel streams a rewrite. Act with the mouse or keyboard:
   - **Esc** → Dismiss · **⌘C** → Copy · **⌘↩** → Replace in place

Everything lives under the menu-bar **✨** icon (which may hide behind the notch if your menu bar is full): trigger a rewrite, open **Settings… (⌘,)**, or quit.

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

## Teach it your style

**Settings… (⌘,)** → **Style** has two lists. Both shape the prompt popup and the rewrites:

- **Always** (`rules`): what Prose must follow. Default:
  - *Keep the original language. If the text mixes languages, infer and adapt to the user's own style.*
- **When it helps** (`preferences`): used when they improve the text. Defaults:
  - *Shorter is normally better.*
  - *If a shorter expression is closer to the lingua franca of the domain, suggest it.*
  - *Infer the context the text will appear in and fit that register.*

Changes apply at once and go to `~/.config/prose/config.json`. Your API key stays in the Keychain.

## Backends (pluggable)

Pick a provider in **Settings… (⌘,)** or via `config.json`'s `provider` field:

| Provider (`provider`) | Auth | Default model | Notes |
|---|---|---|---|
| **Claude — subscription** (`claude-subscription`) | The signed-in `claude` CLI (your Claude.ai OAuth) | `sonnet` | No API key, no per-token billing; shells out to `claude -p` in isolation mode (no MCP servers, tools, hooks/plugins, or saved transcript — see below) |
| **Codex — ChatGPT subscription** (`codex-subscription`) | The signed-in `codex` CLI (your ChatGPT plan) | the CLI's default | No API key; shells out to `codex exec` in isolation mode (no MCP servers, hooks, config, or saved session — see below) |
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
prose export [FILE]       # settings as JSON, without API keys
prose import FILE         # replace settings (old ones -> config.json.bak)
prose diagnose            # 20s force-click / event probe
prose snapshot --out p.png
```

## Development

```bash
swift build && swift test           # offline tests
scripts/package.sh                  # universal dist/Prose.zip
scripts/test-install.sh             # install that zip into a throwaway home
# live tests (opt-in):
PROSE_LIVE_OLLAMA=1 PROSE_OLLAMA_URL=https://ollama.com PROSE_MODEL=gemma3:27b PROSE_OLLAMA_KEY=… swift test --filter LiveOllamaTests
```

## Notes & limits

- **Accessibility is mandatory and manual** — no app can self-grant it. A grant is keyed to the app's code-signing requirement; ad-hoc builds lose it on every rebuild (the launch dialog explains and offers **Reset & re-grant**, which runs `tccutil reset Accessibility com.moxordo.prose` and re-prompts). The launch log line records the signature kind.
- **Force-click** is best-effort: macOS doesn't broadcast pressure events globally, so ⌥⌘R is the reliable trigger. Diagnostics land in `~/Library/Logs/Prose.log`.
- Not sandboxed / not notarized → installs through `curl`, which sets no Gatekeeper quarantine flag.
- Password/secure-input fields won't expose text (by design).

## Releasing

Once per repository: `scripts/setup-release-signing.sh` creates the self-signed release certificate and stores it as GitHub Actions secrets. Keep that certificate for all releases: a new one makes every Mac grant Accessibility again.

Per release:

1. Bump `ProseVersion.current` in `Sources/ProseKit/Version.swift`.
2. Move the `[Unreleased]` notes in `CHANGELOG.md` under the new version.
3. Merge to `main`, then `git tag vX.Y.Z && git push origin vX.Y.Z`. The Release workflow tests, signs, and publishes `Prose.zip`.

## License

MIT © moxordo
