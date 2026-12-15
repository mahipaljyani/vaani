#!/bin/bash
# Builds Vaani.app. `./build.sh install` also copies it to ~/Applications and (re)starts it.
set -euo pipefail
cd "$(dirname "$0")"

swift build -c release
BIN="$(swift build -c release --show-bin-path)/Vaani"

APP="build/Vaani.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Vaani"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

# A stable signing identity keeps macOS permissions (Accessibility, Microphone) across rebuilds.
# Ad-hoc signing works too, but then every rebuild has to be re-allowed in System Settings.
IDENTITY="${VAANI_SIGN_IDENTITY:-Developer ID Application}"
if ! codesign --force --sign "$IDENTITY" --identifier com.vaani.dictation "$APP" 2>/dev/null; then
    echo "Signing with '$IDENTITY' failed; signing ad-hoc instead."
    codesign --force --sign - --identifier com.vaani.dictation "$APP"
fi
echo "Built $APP"

if [[ "${1:-}" == "install" ]]; then
    pkill -x Vaani 2>/dev/null || true
    mkdir -p "$HOME/Applications"
    rm -rf "$HOME/Applications/Vaani.app"
    cp -R "$APP" "$HOME/Applications/Vaani.app"
    open "$HOME/Applications/Vaani.app"
    echo "Installed to ~/Applications/Vaani.app and started it"
fi
