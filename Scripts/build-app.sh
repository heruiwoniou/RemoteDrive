#!/bin/bash
# Builds build/RemoteDrive.app from the SwiftPM products.
#
# Usage: Scripts/build-app.sh [release]
#
# The app is a SwiftPM executable target; this script assembles the bundle
# (Info.plist, embedded askpass helper) and ad-hoc signs it. A real
# distribution build needs Developer ID signing + notarization (Phase 4).
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
CONFIG=${1:-debug}
cd "$ROOT"

swift build -c "$CONFIG"

BIN="$ROOT/.build/$CONFIG/RemoteDrive"
ASKPASS="$ROOT/.build/$CONFIG/remotedrive-askpass"
UNMOUNT="$ROOT/.build/$CONFIG/remotedrive-unmount"
APP="$ROOT/build/RemoteDrive.app"

test -x "$BIN"
test -x "$ASKPASS"
test -x "$UNMOUNT"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/RemoteDrive"
cp "$ASKPASS" "$APP/Contents/MacOS/remotedrive-askpass"
cp "$UNMOUNT" "$APP/Contents/MacOS/remotedrive-unmount"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleExecutable</key>
    <string>RemoteDrive</string>
    <key>CFBundleIdentifier</key>
    <string>com.remotedrive.app</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>RemoteDrive</string>
    <key>CFBundleDisplayName</key>
    <string>RemoteDrive</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.2.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSSupportsAutomaticTermination</key>
    <false/>
    <key>NSSupportsSuddenTermination</key>
    <false/>
</dict>
</plist>
PLIST

codesign --force --sign - --timestamp=none "$APP/Contents/MacOS/remotedrive-askpass"
codesign --force --sign - --timestamp=none "$APP/Contents/MacOS/remotedrive-unmount"
codesign --force --sign - --timestamp=none "$APP"

echo "built: $APP"
