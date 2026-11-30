#!/bin/bash
# Prepends the standard developer-preview preamble to a GitHub release.
#
#   Scripts/release-notes.sh <tag> [--check] [--dry-run]
#
# release.yml calls this after `gh release create --generate-notes`, and
# `release.sh --push` calls it again (it is idempotent). Manual publishers
# should run it too. The preamble covers the ad-hoc signature, the FUSE-T and
# sshfs prerequisites, the supported systems and the checksum command; the
# generated "What's Changed" section follows it.
#
# --check    verify the preamble is present; print an error and exit 1 if not
# --dry-run  print the resulting body instead of editing the release
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"

usage() {
    sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'
}

tag=""
check=0
dry_run=0
while [ $# -gt 0 ]; do
    case "$1" in
        --check)
            check=1
            shift
            ;;
        --dry-run)
            dry_run=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        -*)
            echo "unknown option: $1" >&2
            exit 2
            ;;
        *)
            [ -z "$tag" ] || { echo "only one tag may be given" >&2; exit 2; }
            tag=$1
            shift
            ;;
    esac
done
[ -n "$tag" ] || { usage >&2; exit 2; }

dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT

gh release view "$tag" --json body --jq .body > "$dir/body.md"
dmg=$(gh release view "$tag" --json assets \
    --jq '.assets[] | select(.name | endswith(".dmg")) | .name' | head -n1)
[ -n "$dmg" ] || { echo "release $tag has no DMG asset" >&2; exit 1; }

first_line=$(head -n1 "$dir/body.md")
case "$first_line" in
    "Developer preview."*)
        if [ "$check" -eq 1 ]; then
            echo "release notes already have the preview preamble: $tag"
        fi
        if [ "$dry_run" -eq 1 ]; then
            cat "$dir/body.md"
        fi
        exit 0
        ;;
esac

if [ "$check" -eq 1 ]; then
    echo "release $tag has no preview preamble; run Scripts/release-notes.sh $tag" >&2
    exit 1
fi

cat > "$dir/preamble.md" <<EOF
Developer preview. Universal build for Apple silicon and Intel (macOS 13+); the Intel slice is built and checked in CI but has not been run on Intel hardware yet.

The app is ad-hoc signed and not notarized: allow it under System Settings > Privacy & Security (or \`xattr -dr com.apple.quarantine /Applications/RemoteDrive.app\`) on first launch. The setup page downloads and installs FUSE-T and sshfs for you, and each installer asks for your administrator password; offline, install them from https://www.fuse-t.org/ and https://github.com/macos-fuse-t/sshfs/releases.

Verify the download with \`shasum -a 256 -c ${dmg}.sha256\`.
EOF

{
    cat "$dir/preamble.md"
    echo
    cat "$dir/body.md"
} > "$dir/notes.md"

if [ "$dry_run" -eq 1 ]; then
    cat "$dir/notes.md"
    exit 0
fi

gh release edit "$tag" --notes-file "$dir/notes.md"
echo "release notes updated: $tag"
