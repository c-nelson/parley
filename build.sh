#!/bin/bash
# Build Parley.app on the Mac mini and install it to ~/Applications.
# Ad-hoc signed, local use only (no Developer ID / notarisation).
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
codesign --force --deep --sign - "$APP"

DEST="$HOME/Applications/Parley.app"
mkdir -p "$HOME/Applications"
rm -rf "$DEST"
cp -R "$APP" "$DEST"
echo "installed: $DEST"
echo "launch:    open \"$DEST\""
