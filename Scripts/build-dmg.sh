#!/bin/bash
# Builds a distributable DMG from the universal release build.
#
# Usage: Scripts/build-dmg.sh
#
# Set SKIP_BUILD=1 to package the existing build/RemoteDrive.app instead of
# rebuilding, which preserves a Developer ID signature (Scripts/sign-and-notarize.sh
# relies on this).
#
# Output:
#   build/RemoteDrive-<version>-universal.dmg
#   build/RemoteDrive-<version>-universal.dmg.sha256
#
# The default build is ad-hoc signed. A public release should be signed with a
# Developer ID and notarized first; see docs/release.md.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"

if [ "${SKIP_BUILD:-0}" != "1" ]; then
    "$ROOT/Scripts/build-app.sh" release
fi

VERSION=$(head -n 1 "$ROOT/VERSION" | tr -d '[:space:]')
DMG="$ROOT/build/RemoteDrive-${VERSION}-universal.dmg"

STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT
cp -R "$ROOT/build/RemoteDrive.app" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
# Ship the uninstaller next to the app so DMG users do not need a source tree.
cp "$ROOT/Scripts/uninstall.sh" "$STAGE/Uninstall RemoteDrive.command"

rm -f "$DMG" "$DMG.sha256"
hdiutil create \
    -volname "RemoteDrive $VERSION" \
    -srcfolder "$STAGE" \
    -ov -format UDZO \
    "$DMG" >/dev/null

# Write a checksum that verifies from the download directory (`shasum -c`),
# so it must contain the bare file name, not an absolute build path.
(cd "$(dirname "$DMG")" && shasum -a 256 "$(basename "$DMG")") | tee "$DMG.sha256"
echo "built: $DMG"
if [ "${SKIP_BUILD:-0}" != "1" ]; then
    echo "note: ad-hoc signed; users must allow it in System Settings > Privacy & Security"
    echo "      (or remove the quarantine attribute) before the first launch."
fi
