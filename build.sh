#!/bin/bash
# Builds Vaani.app (Apple silicon), as small as it goes.
#   ./build.sh            build/Vaani.app
#   ./build.sh install    also copies it to ~/Applications and (re)starts it
#   ./build.sh release    also makes build/Vaani.dmg, notarized by Apple so it opens on any Mac. Needs, once:
#                         xcrun notarytool store-credentials vaani
set -euo pipefail
cd "$(dirname "$0")"
MODE="${1:-}"

FLAGS=(-c release -Xswiftc -Osize -Xlinker -dead_strip)
swift build "${FLAGS[@]}"
BIN="$(swift build "${FLAGS[@]}" --show-bin-path)/Vaani"

APP="build/Vaani.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
strip -Sx "$BIN" -o "$APP/Contents/MacOS/Vaani" 2>/dev/null   # it warns that this drops the linker's signature
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

# A stable signing identity keeps macOS permissions (Accessibility, Microphone) across rebuilds.
# Ad-hoc signing works too, but then every rebuild has to be re-allowed in System Settings.
IDENTITY="${VAANI_SIGN_IDENTITY:-Developer ID Application}"
SIGN=(codesign --force --options runtime --entitlements Resources/Vaani.entitlements --identifier com.vaani.dictation)
if [[ "$MODE" == "release" ]]; then
    "${SIGN[@]}" --timestamp --sign "$IDENTITY" "$APP"
elif ! "${SIGN[@]}" --timestamp=none --sign "$IDENTITY" "$APP" 2>/dev/null; then
    echo "Signing with '$IDENTITY' failed; signing ad-hoc instead."
    "${SIGN[@]}" --sign - "$APP"
fi
echo "Built $APP ($(du -sk "$APP" | cut -f1) KB)"

if [[ "$MODE" == "install" ]]; then
    pkill -x Vaani 2>/dev/null || true
    mkdir -p "$HOME/Applications"
    rm -rf "$HOME/Applications/Vaani.app"
    cp -R "$APP" "$HOME/Applications/Vaani.app"
    open "$HOME/Applications/Vaani.app"
    echo "Installed to ~/Applications/Vaani.app and started it"
fi

if [[ "$MODE" == "release" ]]; then
    DMG="build/Vaani.dmg"
    STAGE="$(mktemp -d)"
    trap 'rm -rf "$STAGE"' EXIT
    cp -R "$APP" "$STAGE/Vaani.app"
    ln -s /Applications "$STAGE/Applications"
    rm -f "$DMG"
    hdiutil create -quiet -volname Vaani -srcfolder "$STAGE" -fs HFS+ -format ULMO "$DMG"
    codesign --sign "$IDENTITY" --timestamp "$DMG"
    echo "Made $DMG ($(du -k "$DMG" | cut -f1) KB)"
    xcrun notarytool submit "$DMG" --keychain-profile "${VAANI_NOTARY_PROFILE:-vaani}" --wait
    xcrun stapler staple "$DMG"
    spctl --assess --type open --context context:primary-signature "$DMG"
    echo "Notarized $DMG"
fi
