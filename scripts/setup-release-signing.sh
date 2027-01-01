#!/usr/bin/env bash
# One-time setup: create the self-signed certificate that signs Prose releases,
# and store it as GitHub Actions secrets. The key exists nowhere else.
#
# Why self-signed: macOS ties the Accessibility grant to the signing certificate.
# Any certificate that stays the same across releases keeps the grant. An
# "Apple Development" certificate also works, but it prints your legal name in
# every public download. Notarization would need a paid Developer ID.
#
# Running it again replaces the certificate. Every Mac must then grant
# Accessibility once more after its next update.
#
# Usage: scripts/setup-release-signing.sh [--replace]
set -euo pipefail
REPO="moxordo/prose"

if gh secret list --repo "$REPO" | grep -q '^SIGNING_P12' && [ "${1:-}" != "--replace" ]; then
  echo "Release signing is already set up. Pass --replace to make a new certificate."
  exit 0
fi

umask 077
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
cat > "$TMP/cert.cnf" <<'CNF'
[req]
distinguished_name = dn
x509_extensions = v3
prompt = no
[dn]
CN = Prose Release
[v3]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
CNF
export P12_PASSWORD; P12_PASSWORD="$(/usr/bin/openssl rand -hex 24)"
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 7300 \
  -keyout "$TMP/key.pem" -out "$TMP/cert.pem" -config "$TMP/cert.cnf" 2>/dev/null
/usr/bin/openssl pkcs12 -export -inkey "$TMP/key.pem" -in "$TMP/cert.pem" \
  -out "$TMP/cert.p12" -passout env:P12_PASSWORD

base64 -i "$TMP/cert.p12" | gh secret set SIGNING_P12 --repo "$REPO"
printf %s "$P12_PASSWORD" | gh secret set SIGNING_P12_PASSWORD --repo "$REPO"
echo "Done. Push a vX.Y.Z tag to publish a signed release."
