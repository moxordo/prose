#!/bin/bash
# Assemble Prose.app from the SPM build and codesign it (scripts/codesign.sh picks
# a stable identity so the Accessibility grant survives rebuilds).
# Usage: scripts/bundle.sh [debug|release] [--universal]
#   --universal  build for Apple silicon and Intel
set -euo pipefail

CONFIG="${1:-release}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

# One build per architecture, joined with lipo. A single `swift build` with two
# --arch flags switches to another build system, which fails on Swift 6.1.
ARCHS=("$(uname -m)")
[ "${2:-}" = "--universal" ] && ARCHS=(arm64 x86_64)

BINS=()
for arch in "${ARCHS[@]}"; do
  echo "▸ building ($CONFIG, $arch)…"
  swift build -c "$CONFIG" --arch "$arch" --product prose
  BINS+=("$(swift build -c "$CONFIG" --arch "$arch" --show-bin-path)/prose")
done

APP="dist/Prose.app"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp install.sh "$APP/Contents/Resources/install.sh"   # for "Check for Updates…"
lipo -create "${BINS[@]}" -output "$APP/Contents/MacOS/prose"
# Stamp the version from Sources/ProseKit/Version.swift (single source of truth).
VERSION="$(grep -o 'current = "[^"]*"' Sources/ProseKit/Version.swift | cut -d'"' -f2)"
sed "s/__VERSION__/${VERSION:-0.0.0}/g" scripts/Info.plist > "$APP/Contents/Info.plist"

echo "▸ codesigning…"
bash scripts/codesign.sh "$APP" | sed 's/^/  /'

echo "▸ built $APP ($VERSION, $(lipo -archs "$APP/Contents/MacOS/prose"))"
