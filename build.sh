#!/bin/bash
# Builds Glint.app (release, signed). Usage: ./build.sh [--install]
set -euo pipefail
cd "$(dirname "$0")"

swift build -c release --arch arm64 --arch x86_64 2>/dev/null || swift build -c release
BIN="$(swift build -c release --show-bin-path)/Glint"

APP="build/Glint.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Glint"
cp Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

# Ad-hoc signatures change on every build, which makes macOS forget the screen recording,
# microphone and camera grants. Use GLINT_SIGN_IDENTITY, else the first valid local
# code-signing identity (self-signed is fine), else ad-hoc.
IDENTITY="${GLINT_SIGN_IDENTITY:-}"
if [[ -z "$IDENTITY" ]]; then
    IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | awk '/[0-9]\)/{print $2; exit}')"
fi
IDENTITY="${IDENTITY:--}"
if [[ "$IDENTITY" == "-" ]]; then echo "Signing ad-hoc: macOS will ask for permissions again after each rebuild"; fi
codesign --force --sign "$IDENTITY" --options runtime --entitlements Glint.entitlements "$APP" >/dev/null
echo "Built $APP"

if [[ "${1:-}" == "--install" ]]; then
    pkill -x Glint 2>/dev/null || true
    rm -rf /Applications/Glint.app
    cp -R "$APP" /Applications/
    open /Applications/Glint.app
    echo "Installed to /Applications and launched"
fi
