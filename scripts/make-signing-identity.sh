#!/bin/bash
# One-time, on the Mac: make the self-signed certificate build.sh signs Parley
# with. macOS ties an Accessibility grant to the app's signature; an ad-hoc
# signature changes with every build, so the grant went stale on each rebuild.
# A fixed certificate keeps the grant across rebuilds.
#
# The identity lives in its own keychain, unlocked by build.sh with the
# password kept beside it, so a build over ssh (scripts/remote-build.sh) can
# sign without the login keychain. Re-running replaces the identity, which
# needs one more Accessibility grant.
set -euo pipefail
name="Parley Local Signing"
keychain="$HOME/Library/Keychains/parley-signing.keychain-db"
pwfile="$HOME/.config/parley/signing-keychain-password"

work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
umask 077
mkdir -p "$(dirname "$pwfile")"
openssl rand -hex 24 >"$pwfile"
pw=$(cat "$pwfile")
p12pw=$(openssl rand -hex 12)

openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj "/CN=$name" \
    -addext "keyUsage=critical,digitalSignature" -addext "extendedKeyUsage=critical,codeSigning" \
    -keyout "$work/key.pem" -out "$work/cert.pem" 2>/dev/null
openssl pkcs12 -export -inkey "$work/key.pem" -in "$work/cert.pem" -name "$name" \
    -out "$work/id.p12" -passout "pass:$p12pw"

security delete-keychain "$keychain" 2>/dev/null || true
security create-keychain -p "$pw" "$keychain"
security set-keychain-settings "$keychain" # no auto-lock
security unlock-keychain -p "$pw" "$keychain"
security import "$work/id.p12" -k "$keychain" -P "$p12pw" -T /usr/bin/codesign >/dev/null
# Let codesign use the key without a GUI prompt.
security set-key-partition-list -S apple-tool:,apple: -s -k "$pw" "$keychain" >/dev/null
# Untrusted (self-signed) identities still sign; they just are not listed as "valid".
security find-identity -p codesigning "$keychain"
echo "made: $name in $keychain"
