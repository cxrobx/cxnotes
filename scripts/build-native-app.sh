#!/bin/bash
# Build the native CXNotes.app bundle (Swift, no Electron) and sign it.
#
#   scripts/build-native-app.sh            → macos/dist/CXNotes.app
#
# Signing identity: $CXNOTES_SIGN_IDENTITY if set ("-" = ad-hoc), else the first
# "Developer ID Application" identity in the keychain, else ad-hoc. Use the same
# identity every time: macOS keys Microphone, Screen Recording, System Audio
# Recording and Calendar grants to the code signature (gotchas #7/#8), and the
# four former helpers now live inside this one binary, so ONE grant covers them.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PKG="$ROOT/macos"
DIST="$PKG/dist"
APP="$DIST/CXNotes.app"
VERSION="$(node -p "require('$ROOT/package.json').version" 2>/dev/null || echo 1.0.0)"
BUILD="$(git -C "$ROOT" rev-list --count HEAD 2>/dev/null || echo 1)"

echo "[build-native] swift build -c release"
swift build -c release --package-path "$PKG" --product CXNotes
BIN="$(swift build -c release --package-path "$PKG" --show-bin-path)/CXNotes"

echo "[build-native] assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/CXNotes"
sed -e "s/__VERSION__/$VERSION/" -e "s/__BUILD__/$BUILD/" "$PKG/Resources/Info.plist" > "$APP/Contents/Info.plist"
printf 'APPL????' > "$APP/Contents/PkgInfo"

# Resources the app reads at runtime: the packaged dependency installer
# (gotcha #18: `bash <script>`, so no execute bit is written into the bundle),
# the tray template images and the app icon.
cp "$ROOT/setup-packaged.sh" "$APP/Contents/Resources/setup-packaged.sh"
cp "$ROOT/assets/trayIconTemplate.png" "$ROOT/assets/trayIconTemplate@2x.png" "$APP/Contents/Resources/"
# The icon is generated straight into the bundle (a checked-in
# assets/icon.icns, if someone made one with make-icon.py, wins).
if [ -f "$ROOT/assets/icon.icns" ]; then
  cp "$ROOT/assets/icon.icns" "$APP/Contents/Resources/icon.icns"
elif command -v iconutil >/dev/null; then
  ICONSET="$(mktemp -d)/icon.iconset"; mkdir -p "$ICONSET"
  for s in 16 32 128 256 512; do
    sips -z $s $s "$ROOT/assets/icon.png" --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
    sips -z $((s*2)) $((s*2)) "$ROOT/assets/icon.png" --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
  done
  iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/icon.icns"
  rm -rf "$(dirname "$ICONSET")"
fi

IDENTITY="${CXNOTES_SIGN_IDENTITY:-}"
if [ -z "$IDENTITY" ]; then
  IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | sed -n 's/.*"\(Developer ID Application:[^"]*\)".*/\1/p' | head -1)"
  [ -z "$IDENTITY" ] && IDENTITY="-"
fi
echo "[build-native] signing with: $IDENTITY"
OPTS=(--force --options runtime --entitlements "$PKG/Resources/CXNotes.entitlements")
[ "$IDENTITY" != "-" ] && OPTS+=(--timestamp)
codesign "${OPTS[@]}" --sign "$IDENTITY" "$APP"
codesign --verify --strict --verbose=1 "$APP"
echo "[build-native] built $APP ($VERSION, build $BUILD)"
