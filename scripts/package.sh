#!/usr/bin/env bash
# Build the release download: dist/Prose.zip (universal app) + dist/Prose.zip.sha256.
# .github/workflows/release.yml runs this on every v* tag.
set -euo pipefail
cd "$(dirname "$0")/.."

scripts/bundle.sh release --universal
codesign --verify --strict dist/Prose.app

rm -f dist/Prose.zip dist/Prose.zip.sha256
ditto -c -k --keepParent dist/Prose.app dist/Prose.zip
( cd dist && shasum -a 256 Prose.zip > Prose.zip.sha256 )
echo "▸ packaged dist/Prose.zip ($(du -h dist/Prose.zip | cut -f1 | tr -d ' '))"
