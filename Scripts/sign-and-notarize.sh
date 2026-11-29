#!/bin/bash
# Signs a release build with a Developer ID and notarizes it.
#
# Usage:
#   Scripts/sign-and-notarize.sh [--identity "Developer ID Application: ..."]
#                                [--profile NAME] [--skip-notarize]
#
# Identity defaults to $CODESIGN_IDENTITY, then to the first Developer ID
# Application certificate in the login keychain. Credentials default to
# $NOTARY_PROFILE, then to NOTARY_APPLE_ID + NOTARY_TEAM_ID + NOTARY_PASSWORD.
#
# Create the keychain profile once with:
#   xcrun notarytool store-credentials remotedrive \
#       --apple-id you@example.com --team-id TEAMID --password app-specific-password
#
# Steps: universal release build -> sign helpers, then the app (Hardened
# Runtime, secure timestamp) -> notarize and staple the app -> build the DMG
# from the signed app -> notarize and staple the DMG -> verify -> rewrite the
# SHA-256 file (stapling changes the DMG bytes).
#
# Requires a Developer ID Application certificate and network access to Apple.
# Ad-hoc builds need none of this; see docs/release.md §6.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"

IDENTITY=${CODESIGN_IDENTITY:-}
PROFILE=${NOTARY_PROFILE:-}
SKIP_NOTARIZE=0

while [ $# -gt 0 ]; do
    case "$1" in
        --identity) IDENTITY=${2:?--identity needs a value}; shift 2 ;;
        --profile) PROFILE=${2:?--profile needs a value}; shift 2 ;;
        --skip-notarize) SKIP_NOTARIZE=1; shift ;;
        -h|--help) sed -n '2,26p' "$0"; exit 0 ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
done

if [ -z "$IDENTITY" ]; then
    IDENTITY=$(security find-identity -v -p codesigning 2>/dev/null \
        | awk -F'"' '/Developer ID Application/ {print $2; exit}')
fi
if [ -z "$IDENTITY" ]; then
    echo "no Developer ID Application identity found" >&2
    echo "install the certificate, or pass --identity / set CODESIGN_IDENTITY" >&2
    exit 1
fi
echo "identity: $IDENTITY"

notarize() {
    local target=$1
    echo "notarizing $(basename "$target") (this usually takes a few minutes)"
    if [ -n "$PROFILE" ]; then
        xcrun notarytool submit "$target" --keychain-profile "$PROFILE" --wait
    elif [ -n "${NOTARY_APPLE_ID:-}" ] && [ -n "${NOTARY_TEAM_ID:-}" ] && [ -n "${NOTARY_PASSWORD:-}" ]; then
        xcrun notarytool submit "$target" \
            --apple-id "$NOTARY_APPLE_ID" \
            --team-id "$NOTARY_TEAM_ID" \
            --password "$NOTARY_PASSWORD" --wait
    else
        echo "no notarytool credentials: pass --profile or set NOTARY_APPLE_ID/NOTARY_TEAM_ID/NOTARY_PASSWORD" >&2
        exit 1
    fi
}

"$ROOT/Scripts/build-app.sh" release

APP="$ROOT/build/RemoteDrive.app"
for helper in remotedrive-askpass remotedrive-unmount; do
    test -f "$APP/Contents/MacOS/$helper"
    codesign --force --options runtime --timestamp --sign "$IDENTITY" \
        "$APP/Contents/MacOS/$helper"
done
# Sign the bundle last so its seal covers the helpers.
codesign --force --options runtime --timestamp --sign "$IDENTITY" "$APP"
codesign --verify --strict --verbose=2 "$APP"

if [ "$SKIP_NOTARIZE" = 1 ]; then
    SKIP_BUILD=1 "$ROOT/Scripts/build-dmg.sh"
    echo "signed but not notarized; Gatekeeper will still warn until it is"
    exit 0
fi

# Notarize the app itself first: the stapled ticket travels with the copy the
# user drags into /Applications. A zip is the transport notarytool accepts.
STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT
ditto -c -k --keepParent "$APP" "$STAGE/RemoteDrive.zip"
notarize "$STAGE/RemoteDrive.zip"
xcrun stapler staple "$APP"
xcrun stapler validate "$APP"
spctl -a -vv -t exec "$APP"

# Build the DMG around the signed, stapled app (do not rebuild it).
SKIP_BUILD=1 "$ROOT/Scripts/build-dmg.sh"
DMG=$(ls -t "$ROOT"/build/RemoteDrive-*-universal.dmg | head -1)
test -n "$DMG"

notarize "$DMG"
xcrun stapler staple "$DMG"
xcrun stapler validate "$DMG"
spctl -a -t open --context context:primary-signature -v "$DMG"

# Stapling rewrites the DMG, so the checksum written by build-dmg.sh is stale.
(cd "$(dirname "$DMG")" && shasum -a 256 "$(basename "$DMG")") > "$DMG.sha256"
cat "$DMG.sha256"
echo "signed and notarized: $DMG"
