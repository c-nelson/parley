#!/bin/bash
# Build Parley.app on the Mac mini and install it to ~/Applications.
# Signed with a local self-signed certificate (scripts/make-signing-identity.sh)
# so the Accessibility grant survives rebuilds; ad hoc without one. Local use
# only (no Developer ID / notarisation).
set -euo pipefail
cd "$(dirname "$0")"

swift build -c release

APP="build/Parley.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp ".build/release/Parley" "$APP/Contents/MacOS/Parley"
cp Info.plist "$APP/Contents/Info.plist"
# CFBundleIconFile=AppIcon; regenerate with scripts/make-icon.swift
# (swift scripts/make-icon.swift .build/icon).
if [ -f Resources/AppIcon.icns ]; then
    cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
else
    echo "warning: Resources/AppIcon.icns missing; Parley gets the generic icon"
fi
chmod +x "$APP/Contents/MacOS/Parley"
keychain="$HOME/Library/Keychains/parley-signing.keychain-db"
pwfile="$HOME/.config/parley/signing-keychain-password"
if [ -f "$keychain" ] && [ -f "$pwfile" ]; then
    security unlock-keychain -p "$(cat "$pwfile")" "$keychain"
    codesign --force --deep --keychain "$keychain" --sign "Parley Local Signing" "$APP"
else
    echo "warning: no signing identity (scripts/make-signing-identity.sh); signing ad hoc," \
        "so macOS forgets the Accessibility grant on every rebuild"
    codesign --force --deep --sign - "$APP"
fi
codesign -dr - "$APP" 2>&1 | tail -1

DEST="$HOME/Applications/Parley.app"
mkdir -p "$HOME/Applications"
rm -rf "$DEST"
cp -R "$APP" "$DEST"
echo "installed: $DEST"
echo "launch:    open \"$DEST\""
