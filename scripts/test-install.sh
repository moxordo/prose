#!/usr/bin/env bash
# Install dist/Prose.zip with install.sh into a throwaway home, as a new Mac
# would. Touches neither your installed Prose nor your settings.
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$PWD"
H="$(mktemp -d)"
trap 'rm -rf "$H"' EXIT
# Foundation ignores $HOME. CFFIXED_USER_HOME is what keeps `prose` off the real config.
export HOME="$H" CFFIXED_USER_HOME="$H" PROSE_DOWNLOAD_URL="file://$ROOT/dist" PROSE_NO_LAUNCH=1
BIN="$H/Applications/Prose.app/Contents/MacOS/prose"
CFG="$H/.config/prose/config.json"
run() { ( cd "$H" && PATH="$1" bash < "$ROOT/install.sh" ); }   # piped, like curl | bash

echo "── fresh install, no Swift and no CLI on PATH"
run /usr/bin:/bin:/usr/sbin:/sbin
"$BIN" version
codesign --verify --strict "$H/Applications/Prose.app"
[ -f "$CFG" ]

echo "── an update keeps the settings"
printf '{"rules":["KEEP ME"],"provider":"codex-subscription"}' > "$CFG"
run /usr/bin:/bin:/usr/sbin:/sbin
grep -q 'KEEP ME' "$CFG"

echo "── a corrupt download leaves the installed app alone"
mkdir "$H/bad"; cp "$ROOT/dist/Prose.zip.sha256" "$H/bad/"; echo broken > "$H/bad/Prose.zip"
if PROSE_DOWNLOAD_URL="file://$H/bad" run /usr/bin:/bin:/usr/sbin:/sbin; then echo "expected a failure"; exit 1; fi
"$BIN" version

echo "── an update from the app itself replaces it and keeps the settings"
touch "$H/Applications/Prose.app/old-copy"
PROSE_SMOKE_UPDATE=1 PROSE_SUPPRESS_AX_PROMPT=1 "$BIN" run >/dev/null 2>&1 &
APP_PID=$!
for _ in $(seq 40); do [ -e "$H/Applications/Prose.app/old-copy" ] || break; sleep 0.5; done
[ ! -e "$H/Applications/Prose.app/old-copy" ] || { echo "the app did not update itself"; cat "$H/Library/Logs/Prose.log"; exit 1; }
if kill -0 "$APP_PID" 2>/dev/null; then echo "the old app still runs"; kill "$APP_PID"; exit 1; fi
for _ in $(seq 20); do [ -e "$H/Applications/.Prose-old.app" ] || break; sleep 0.25; done
"$BIN" version; grep -q 'KEEP ME' "$CFG"

echo "── an update with another signature is refused"
mkdir "$H/other"; ditto -x -k "$ROOT/dist/Prose.zip" "$H/other"
codesign --force --sign - --identifier com.example.other "$H/other/Prose.app" 2>/dev/null
( cd "$H/other" && ditto -c -k --keepParent Prose.app Prose.zip && shasum -a 256 Prose.zip > Prose.zip.sha256 )
touch "$H/Applications/Prose.app/old-copy"
if PROSE_UPDATE=1 PROSE_DOWNLOAD_URL="file://$H/other" run /usr/bin:/bin:/usr/sbin:/sbin; then echo "expected a refusal"; exit 1; fi
[ -e "$H/Applications/Prose.app/old-copy" ]; rm "$H/Applications/Prose.app/old-copy"

"$BIN" config | grep -qF "configFile: $CFG" || { echo "not isolated from the real home"; exit 1; }
echo "── settings move between Macs"
"$BIN" export "$H/s.json"; rm "$CFG"; "$BIN" import "$H/s.json"; grep -q 'KEEP ME' "$CFG"
echo "PASS"
