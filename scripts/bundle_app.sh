#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_NAME="FilmScanner"
BUILD_CONFIG="${1:-debug}"
APP_BUNDLE="$ROOT_DIR/dist/${APP_NAME}.app"
BIN_SRC="$ROOT_DIR/macos/.build/${BUILD_CONFIG}/FilmScannerApp"
RES_BUNDLE_SRC="$ROOT_DIR/macos/.build/${BUILD_CONFIG}/FilmScanner_FilmScannerApp.bundle"
ICON_SRC="$ROOT_DIR/macos/Sources/FilmScannerApp/Resources/AppIcon.icns"

if [[ ! -f "$BIN_SRC" ]]; then
    echo "Binary not found at $BIN_SRC — run scripts/build.sh first." >&2
    exit 1
fi

rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"

cp "$BIN_SRC" "$APP_BUNDLE/Contents/MacOS/$APP_NAME"
chmod +x "$APP_BUNDLE/Contents/MacOS/$APP_NAME"

if [[ -f "$ICON_SRC" ]]; then
    cp "$ICON_SRC" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
fi

if [[ -d "$RES_BUNDLE_SRC" ]]; then
    cp -R "$RES_BUNDLE_SRC" "$APP_BUNDLE/Contents/Resources/"
fi

cat > "$APP_BUNDLE/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>FilmScanner</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.filmscanner.app</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>FilmScanner</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
PLIST

touch "$APP_BUNDLE"
echo "Bundled $APP_BUNDLE"
