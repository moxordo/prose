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

"$BIN" config | grep -qF "configFile: $CFG" || { echo "not isolated from the real home"; exit 1; }
echo "── settings move between Macs"
"$BIN" export "$H/s.json"; rm "$CFG"; "$BIN" import "$H/s.json"; grep -q 'KEEP ME' "$CFG"
echo "PASS"
