#!/bin/bash
# Builds build/RemoteDrive.app from the SwiftPM products.
#
# Usage: Scripts/build-app.sh [debug|release]
#
# `release` builds a universal binary (arm64 + x86_64) for distribution and is
# what Scripts/build-dmg.sh uses. The debug build stays single-architecture so
# the edit/test loop remains fast.
#
# The bundle version comes from the VERSION file (CFBundleShortVersionString)
# and the git commit count (CFBundleVersion); do not hard-code either here.
# The app is ad-hoc signed; a public build needs Developer ID signing and
# notarization (see docs/release.md).
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
CONFIG=${1:-debug}
cd "$ROOT"

if [ "$CONFIG" = "release" ]; then
    ARCH_ARGS=(--arch arm64 --arch x86_64)
else
    ARCH_ARGS=()
fi

swift build -c "$CONFIG" ${ARCH_ARGS[@]+"${ARCH_ARGS[@]}"}
BIN_DIR=$(swift build -c "$CONFIG" ${ARCH_ARGS[@]+"${ARCH_ARGS[@]}"} --show-bin-path)

VERSION=$(head -n 1 "$ROOT/VERSION" | tr -d '[:space:]')
if [ -z "$VERSION" ]; then
    echo "VERSION file is empty" >&2
    exit 1
fi
BUILD_NUMBER=$(git -C "$ROOT" rev-list --count HEAD 2>/dev/null || echo 1)

# Release tags carry the prerelease suffix (v0.3.0-alpha.3) while
# CFBundleShortVersionString stays 0.3.0 for every prerelease. The update
# checker compares against the exact tag, so embed it when this commit is
# tagged; local builds fall back to the marketing version.
RELEASE_VERSION=$(git -C "$ROOT" describe --tags --exact-match --match 'v[0-9]*' 2>/dev/null | sed 's/^v//' || true)
RELEASE_VERSION=${RELEASE_VERSION:-$VERSION}

BIN="$BIN_DIR/RemoteDrive"
ASKPASS="$BIN_DIR/remotedrive-askpass"
UNMOUNT="$BIN_DIR/remotedrive-unmount"
APP="$ROOT/build/RemoteDrive.app"

test -x "$BIN"
test -x "$ASKPASS"
test -x "$UNMOUNT"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/RemoteDrive"
cp "$ASKPASS" "$APP/Contents/MacOS/remotedrive-askpass"
cp "$UNMOUNT" "$APP/Contents/MacOS/remotedrive-unmount"
# Localized UI strings. SwiftUI resolves Text/Button literals against
# Bundle.main, so the .lproj folders must live in Contents/Resources.
cp -R "$ROOT/Resources/"*.lproj "$APP/Contents/Resources/"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleLocalizations</key>
    <array>
        <string>en</string>
        <string>zh-Hans</string>
    </array>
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
    <string>${VERSION}</string>
    <key>RemoteDriveVersion</key>
    <string>${RELEASE_VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${BUILD_NUMBER}</string>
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

echo "built: $APP ($VERSION build $BUILD_NUMBER)"
