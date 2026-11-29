#!/bin/bash
# Builds a distributable DMG from the universal release build.
#
# Usage: Scripts/build-dmg.sh
#
# Output:
#   build/RemoteDrive-<version>-universal.dmg
#   build/RemoteDrive-<version>-universal.dmg.sha256
#
# The build is ad-hoc signed. A public release should be signed with a
# Developer ID and notarized first; see docs/release.md.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"

"$ROOT/Scripts/build-app.sh" release

VERSION=$(head -n 1 "$ROOT/VERSION" | tr -d '[:space:]')
DMG="$ROOT/build/RemoteDrive-${VERSION}-universal.dmg"

STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT
cp -R "$ROOT/build/RemoteDrive.app" "$STAGE/"
ln -s /Applications "$STAGE/Applications"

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
echo "note: ad-hoc signed; users must allow it in System Settings > Privacy & Security"
echo "      (or remove the quarantine attribute) before the first launch."
