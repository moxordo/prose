#!/usr/bin/env bash
# Prose installer and updater.
#
#   curl -fsSL https://raw.githubusercontent.com/moxordo/prose/main/install.sh | bash
#
# Downloads the latest release (Apple silicon + Intel), so it needs no Xcode.
# Prose is not notarized. That is fine here: Gatekeeper checks files that carry
# a quarantine flag, browsers set that flag, and curl does not.
#
# Run from a clone, or with --source, it builds the app on this Mac instead.
#
# What it does:
#   1. Installs Prose.app -> ~/Applications
#   2. Writes a default config -> ~/.config/prose/config.json  (if absent)
#   3. Launches the app. Its setup window does the rest.
#
# Environment: PROSE_VERSION=v0.3.0 pins a release. PROSE_NO_LAUNCH=1 skips the launch.
# PROSE_UPDATE=1 is set by "Check for Updates…" in the app.
set -euo pipefail

REPO="moxordo/prose"
BRANCH="main"
BUNDLE_ID="com.moxordo.prose"
APP="$HOME/Applications/Prose.app"

say()  { printf '\033[1;32m==>\033[0m %s\n' "$*"; }
fail() { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

[ "$(uname)" = "Darwin" ] || fail "macOS only."
[ "$(sw_vers -productVersion | cut -d. -f1)" -ge 14 ] || fail "Prose needs macOS 14 or later."

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# 1. Get a new Prose.app: build it from a clone, or download it.
SRC=""
if [ -f "${BASH_SOURCE[0]:-/dev/null}" ] && [ -f "$(dirname "${BASH_SOURCE[0]}")/Package.swift" ]; then
  SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
elif [ "${1:-}" = "--source" ]; then
  say "Fetching the source of $REPO@$BRANCH"
  curl -fsSL "https://github.com/$REPO/archive/refs/heads/$BRANCH.tar.gz" | tar -xz -C "$TMP"
  SRC="$TMP/$(ls "$TMP" | head -1)"
fi

if [ -n "$SRC" ]; then
  command -v swift >/dev/null 2>&1 || fail "swift not found. Install the Xcode Command Line Tools: xcode-select --install"
  say "Building from $SRC"
  bash "$SRC/scripts/bundle.sh" release
  NEW="$SRC/dist/Prose.app"
else
  if [ -n "${PROSE_VERSION:-}" ]; then URL="https://github.com/$REPO/releases/download/$PROSE_VERSION"
  else URL="https://github.com/$REPO/releases/latest/download"; fi
  URL="${PROSE_DOWNLOAD_URL:-$URL}"
  say "Downloading Prose"
  curl -fsSL "$URL/Prose.zip" -o "$TMP/Prose.zip" && curl -fsSL "$URL/Prose.zip.sha256" -o "$TMP/Prose.zip.sha256" \
    || fail "Download failed: $URL/Prose.zip"
  ( cd "$TMP" && shasum -a 256 -c Prose.zip.sha256 >/dev/null 2>&1 ) || fail "The download is corrupt. Nothing was changed."
  ditto -x -k "$TMP/Prose.zip" "$TMP/app"
  NEW="$TMP/app/Prose.app"
fi
codesign --verify --strict "$NEW" 2>/dev/null || fail "The new app has a broken signature. Nothing was changed."

# 2. Replace the installed app. The old one stays until the new one is in place.
requirement() { codesign -d -r- "$1" 2>/dev/null | sed -n 's/^.*designated => //p'; }
OLD_REQ=""; [ -d "$APP" ] && OLD_REQ="$(requirement "$APP" || true)"
NEW_REQ="$(requirement "$NEW" || true)"
# An update from inside the app must come from the same signer.
if [ -n "${PROSE_UPDATE:-}" ] && [ "$OLD_REQ" != "$NEW_REQ" ]; then
  fail "The download has a different signature than this copy of Prose. If you built Prose yourself, update it from your clone. Nothing was changed."
fi
say "Installing to ~/Applications"
mkdir -p "$HOME/Applications"
STAGED="$HOME/Applications/.Prose-new.app"; OLD="$HOME/Applications/.Prose-old.app"
rm -rf "$STAGED" "$OLD"
ditto "$NEW" "$STAGED" || { rm -rf "$STAGED"; fail "Could not copy the new app. Nothing was changed."; }
# -a: in an update, the running app is the parent of this script, which pkill skips by default.
pkill -a -f "$APP/Contents/MacOS/prose" 2>/dev/null && sleep 1 || true
[ ! -d "$APP" ] || mv "$APP" "$OLD"
mv "$STAGED" "$APP" || { [ ! -d "$OLD" ] || mv "$OLD" "$APP"; fail "Could not replace the app. The old one is still there."; }
rm -rf "$OLD"
# macOS ties the Accessibility grant to the signature. After a signature change,
# the old entry still shows ON but does nothing, so clear it for a clean prompt.
if [ -n "$OLD_REQ" ] && [ "$OLD_REQ" != "$NEW_REQ" ]; then
  say "The app's signature changed. Grant Accessibility once more when prompted."
  tccutil reset Accessibility "$BUNDLE_ID" >/dev/null 2>&1 || true
fi

# 3. Default config: use a CLI that is already on this Mac, else Ollama Cloud.
CFG="$HOME/.config/prose/config.json"
if [ ! -f "$CFG" ]; then
  has() { [ -n "$(PATH="$PATH:$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin" command -v "$1")" ]; }
  if has claude; then PROVIDER="claude-subscription"; MODEL="sonnet"
  elif has codex; then PROVIDER="codex-subscription"; MODEL=""
  else PROVIDER="ollama"; MODEL="gemma3:27b"; fi
  say "Writing default config ($PROVIDER) -> $CFG"
  mkdir -p "$(dirname "$CFG")"
  ( umask 077; cat > "$CFG" <<JSON
{
  "provider": "$PROVIDER",
  "ollamaBaseURL": "https://ollama.com",
  "model": "$MODEL",
  "forceClickEnabled": true
}
JSON
  )
fi

if [ -z "${PROSE_NO_LAUNCH:-}" ]; then
  say "Launching Prose…"
  open "$APP"
fi

say "Installed $("$APP/Contents/MacOS/prose" version)"
echo "    Finish in the setup window, then press ⌥⌘P in any app."
echo "    Prose lives in the menu bar: ✨"
