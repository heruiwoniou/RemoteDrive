#!/bin/bash
# Prepares and publishes a release.
#
#   Scripts/release.sh <tag> [--since <tag>] [--dry-run] [--push] [--skip-tests]
#                       [--allow-empty]
#
# The CHANGELOG section is generated from merged pull requests by
# Scripts/changelog.sh and classified by their type/* labels, so [Unreleased]
# must stay empty between releases. A release whose section would be empty is
# rejected: internal/docs changes do not give users a reason to upgrade. Pass
# --allow-empty only when the artifact itself must change (for example a build
# metadata or packaging fix) and explain it in the release notes.
#
# Without --push the script commits the generated changelog and creates the
# annotated tag, then prints the push commands. With --push it also pushes
# main and the tag, waits for release.yml, and verifies the published DMG
# (checksum, RemoteDriveVersion, build number, architectures).
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"

usage() {
    sed -n '2,17p' "$0" | sed 's/^# \{0,1\}//'
}
die() {
    echo "error: $*" >&2
    exit 1
}
step() {
    echo "==> $*"
}

tag=""
since=""
dry_run=0
push=0
skip_tests=0
allow_empty=0
while [ $# -gt 0 ]; do
    case "$1" in
        --since)
            [ $# -ge 2 ] || die "--since needs a tag"
            since=$2
            shift 2
            ;;
        --dry-run)
            dry_run=1
            shift
            ;;
        --push)
            push=1
            shift
            ;;
        --skip-tests)
            skip_tests=1
            shift
            ;;
        --allow-empty)
            allow_empty=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        -*)
            die "unknown option: $1"
            ;;
        *)
            [ -z "$tag" ] || die "only one tag may be given"
            tag=$1
            shift
            ;;
    esac
done
[ -n "$tag" ] || { usage >&2; exit 2; }

case "$tag" in
    v[0-9]*) ;;
    *) die "tag must look like v0.3.0-alpha.5" ;;
esac
version=${tag#v}
file_version=$(head -n1 VERSION | tr -d '[:space:]')
case "$version" in
    "$file_version"*) ;;
    *) die "tag $tag does not start with VERSION $file_version" ;;
esac

step "preflight"
[ "$(git symbolic-ref --short HEAD)" = "main" ] \
    || die "release from main, not $(git symbolic-ref --short HEAD)"
[ -z "$(git status --porcelain)" ] || die "working tree is not clean"
if git rev-parse -q --verify "refs/tags/$tag" >/dev/null; then
    die "tag $tag already exists"
fi
if git ls-remote --exit-code --tags origin "refs/tags/$tag" >/dev/null 2>&1; then
    die "tag $tag already exists on origin"
fi
[ "$(git rev-list --count HEAD)" -gt 1 ] \
    || die "shallow clone: full history is required for CFBundleVersion"

git fetch --quiet origin main
[ "$(git rev-parse HEAD)" = "$(git rev-parse origin/main)" ] \
    || die "main is not up to date with origin/main"

if [ "$dry_run" -eq 1 ]; then
    step "would run swift test"
elif [ "$skip_tests" -eq 0 ]; then
    step "swift test"
    swift test
fi

base=${since:-$(git describe --tags --abbrev=0 --match 'v[0-9]*' HEAD 2>/dev/null || true)}
if [ -n "$base" ]; then
    step "checking PR labels since $base"
    Scripts/changelog.sh --since "$base" --check
else
    step "checking PR labels"
    Scripts/changelog.sh --check
fi

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
if [ -n "$base" ]; then
    Scripts/changelog.sh --since "$base" > "$tmp/section.md"
else
    Scripts/changelog.sh > "$tmp/section.md"
fi
if [ ! -s "$tmp/section.md" ]; then
    if [ "$allow_empty" -eq 1 ]; then
        echo "warning: no labelled PRs since ${base:-the beginning}; continuing because --allow-empty was given" >&2
    else
        die "no labelled PRs since ${base:-the beginning}: the CHANGELOG section would be empty.
Internal and documentation changes do not give users a reason to upgrade. Accumulate user-facing
changes, or pass --allow-empty for an artifact-only release and explain it in the release notes."
    fi
fi

date=$(date +%F)
render_changelog() {
    python3 - "$version" "$date" "$tmp/section.md" "$1" <<'PY'
import pathlib
import re
import sys

version, date, section_path, mode = sys.argv[1:5]
path = pathlib.Path("CHANGELOG.md")
text = path.read_text()
heading = "## [Unreleased]"
start = text.find(heading)
if start < 0:
    sys.exit("CHANGELOG.md has no [Unreleased] heading")
end = start + len(heading)
rest = text[end:]
next_heading = re.search(r"^## \[", rest, re.M)
body = rest[: next_heading.start()] if next_heading else rest
if body.strip():
    sys.exit(
        "[Unreleased] is not empty; entries are generated from PR labels, "
        "so remove the manual text before releasing"
    )
section = pathlib.Path(section_path).read_text().strip()
if mode == "check":
    sys.exit(0)
if mode == "dry":
    print("## [%s] - %s" % (version, date))
    if section:
        print()
        print(section)
    sys.exit(0)

insert = "\n\n## [%s] - %s\n" % (version, date)
if section:
    insert += "\n" + section + "\n"
tail = rest.lstrip("\n") if next_heading else ""
path.write_text(text[:end] + insert + "\n" + tail)
PY
}

render_changelog check

if [ "$dry_run" -eq 1 ]; then
    echo "--- CHANGELOG.md section that would be inserted ---"
    render_changelog dry
    echo "---------------------------------------------------"
else
    step "updating CHANGELOG.md"
    render_changelog write
fi

if [ "$dry_run" -eq 1 ]; then
    step "dry run: would commit 'Release $tag' and create annotated tag $tag"
    exit 0
fi

git add CHANGELOG.md
git commit -m "Release $tag"
git tag -a "$tag" -m "RemoteDrive $version"

if [ "$push" -eq 0 ]; then
    step "prepared $tag locally"
    echo "push with:"
    echo "  git push origin main"
    echo "  git push origin $tag"
    exit 0
fi

head=$(git rev-parse HEAD)
step "pushing main and $tag"
git push origin main
git push origin "$tag"

step "waiting for the release workflow"
run_id=""
for _ in $(seq 1 30); do
    run_id=$(gh run list --workflow release.yml --limit 20 \
        --json databaseId,headSha \
        --jq ".[] | select(.headSha == \"$head\") | .databaseId" | head -n1)
    [ -n "$run_id" ] && break
    sleep 2
done
[ -n "$run_id" ] || die "release workflow did not start; check the Actions tab"
gh run watch "$run_id" --exit-status \
    || die "release workflow failed: https://github.com/$(gh repo view --json nameWithOwner -q .nameWithOwner)/actions/runs/$run_id"

step "adding the preview preamble to the release notes"
Scripts/release-notes.sh "$tag"

step "verifying the published release"
is_prerelease=$(gh release view "$tag" --json isPrerelease --jq .isPrerelease) \
    || die "release $tag was not created"
case "$tag" in
    *-*) [ "$is_prerelease" = "true" ] || die "expected a pre-release for $tag" ;;
esac
assets=$(gh release view "$tag" --json assets --jq '.assets[].name')
printf '%s\n' "$assets" | grep -q 'universal\.dmg$' || die "DMG asset is missing"
printf '%s\n' "$assets" | grep -q 'sha256$' || die "checksum asset is missing"

download=$(mktemp -d)
mnt=""
cleanup() {
    if [ -n "$mnt" ]; then
        hdiutil detach "$mnt" >/dev/null 2>&1 || true
    fi
    rm -rf "$download"
    rm -rf "$tmp"
}
trap cleanup EXIT
gh release download "$tag" --dir "$download" --pattern '*.dmg' --pattern '*.sha256'
dmg=$(ls "$download"/*.dmg)
sha_file=$(ls "$download"/*.sha256)
got=$(shasum -a 256 "$dmg" | awk '{print $1}')
want=$(awk 'NR==1 {print $1}' "$sha_file")
[ "$got" = "$want" ] || die "checksum does not match the .sha256 asset"
digest=$(gh release view "$tag" --json assets \
    --jq '.assets[] | select(.name | endswith(".dmg")) | .digest')
if [ -n "$digest" ] && [ "sha256:$got" != "$digest" ]; then
    die "checksum does not match the GitHub asset digest"
fi

mnt=$(mktemp -d)
hdiutil attach -readonly -nobrowse -mountpoint "$mnt" "$dmg" >/dev/null
app="$mnt/RemoteDrive.app"
embedded=$(/usr/libexec/PlistBuddy -c 'Print RemoteDriveVersion' "$app/Contents/Info.plist")
[ "$embedded" = "$version" ] || die "RemoteDriveVersion is $embedded, expected $version"
build=$(/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' "$app/Contents/Info.plist")
expected_build=$(git rev-list --count "$tag")
[ "$build" = "$expected_build" ] || die "CFBundleVersion is $build, expected $expected_build"
archs=$(lipo -archs "$app/Contents/MacOS/RemoteDrive")
case " $archs " in *" arm64 "*) ;; *) die "arm64 slice is missing ($archs)" ;; esac
case " $archs " in *" x86_64 "*) ;; *) die "x86_64 slice is missing ($archs)" ;; esac
hdiutil detach "$mnt" >/dev/null
mnt=""

step "published $tag: checksum, RemoteDriveVersion $version, build $build, $archs"
