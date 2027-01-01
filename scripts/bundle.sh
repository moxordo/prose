#!/bin/bash
# Assemble Prose.app from the SPM build and codesign it (scripts/codesign.sh picks
# a stable identity so the Accessibility grant survives rebuilds).
# Usage: scripts/bundle.sh [debug|release] [--universal]
#   --universal  build for Apple silicon and Intel (needs Xcode, not only the
#                Command Line Tools)
set -euo pipefail

CONFIG="${1:-release}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

ARCHS=()
[ "${2:-}" = "--universal" ] && ARCHS=(--arch arm64 --arch x86_64)

echo "▸ building ($CONFIG${ARCHS[*]:+, universal})…"
swift build -c "$CONFIG" ${ARCHS[@]+"${ARCHS[@]}"}

BIN="$(swift build -c "$CONFIG" ${ARCHS[@]+"${ARCHS[@]}"} --show-bin-path)/prose"
APP="dist/Prose.app"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/prose"
# Stamp the version from Sources/ProseKit/Version.swift (single source of truth).
VERSION="$(grep -o 'current = "[^"]*"' Sources/ProseKit/Version.swift | cut -d'"' -f2)"
sed "s/__VERSION__/${VERSION:-0.0.0}/g" scripts/Info.plist > "$APP/Contents/Info.plist"

echo "▸ codesigning…"
bash scripts/codesign.sh "$APP" | sed 's/^/  /'

echo "▸ built $APP ($VERSION, $(lipo -archs "$APP/Contents/MacOS/prose"))"
