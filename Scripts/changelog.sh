#!/bin/bash
# Generates Keep a Changelog entries from merged pull requests.
#
# A squash merge leaves "(#123)" in the commit subject, which is how this
# script finds the pull requests between two tags. Each PR is classified by
# its type/* label:
#
#   type/feature  -> ### Added
#   type/fix      -> ### Fixed
#   type/security -> ### Security
#   type/docs, type/internal -> not listed
#   unlabeled     -> ### Changed (--check reports it as an error)
#
# Legacy labels enhancement/bug are still understood, so PRs merged before the
# type/* labels existed do not disappear from the output.
#
# Usage:
#   Scripts/changelog.sh [--since <tag>] [--check]
#
# --since  start after this tag (default: newest v* tag reachable from HEAD)
# --check  verify every PR in the range has exactly one type/* label; list the
#          offenders and exit 1 instead of printing Markdown
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"

usage() {
    sed -n '2,22p' "$0" | sed 's/^# \{0,1\}//'
}

since=""
check=0
while [ $# -gt 0 ]; do
    case "$1" in
        --since)
            [ $# -ge 2 ] || { echo "--since needs a tag" >&2; exit 2; }
            since=$2
            shift 2
            ;;
        --check)
            check=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "unknown argument: $1" >&2
            usage >&2
            exit 2
            ;;
    esac
done

if [ -n "$since" ]; then
    if ! git rev-parse -q --verify "refs/tags/$since^{commit}" >/dev/null; then
        echo "no such tag: $since" >&2
        exit 2
    fi
    range="$since..HEAD"
else
    latest=$(git describe --tags --abbrev=0 --match 'v[0-9]*' HEAD 2>/dev/null || true)
    if [ -n "$latest" ]; then
        range="$latest..HEAD"
    else
        range="HEAD"
    fi
fi

added=()
changed=()
fixed=()
security=()
offenders=()

while IFS= read -r number; do
    [ -n "$number" ] || continue
    if ! row=$(gh pr view "$number" \
        --json number,state,title,labels,url \
        --jq '[.number, .state, ([.labels[].name] | join(",")), .title, .url] | join("\u001f")' \
        2>/dev/null); then
        echo "failed to read PR #$number (is gh installed and authenticated?)" >&2
        exit 1
    fi
    IFS=$'\x1f' read -r number state labels title url <<<"$row"
    [ "$state" = "MERGED" ] || continue

    type_count=0
    old_ifs=$IFS
    IFS=','
    for name in $labels; do
        case "$name" in
            type/*) type_count=$((type_count + 1)) ;;
        esac
    done
    IFS=$old_ifs

    if [ "$check" -eq 1 ]; then
        if [ "$type_count" -ne 1 ]; then
            offenders+=("#$number $title (labels: ${labels:-none})")
        fi
        continue
    fi

    entry="- $title ([#$number]($url))"
    case ",$labels," in
        *",type/security,"*) security+=("$entry") ;;
        *",type/feature,"*|*",enhancement,"*) added+=("$entry") ;;
        *",type/fix,"*|*",bug,"*) fixed+=("$entry") ;;
        *",type/docs,"*|*",type/internal,"*|*",documentation,"*) ;;
        *) changed+=("$entry") ;;
    esac
done < <(
    git log --reverse --format=%s "$range" |
        sed -nE 's/.*\(#([0-9]+)\)$/\1/p; s/^Merge pull request #([0-9]+).*/\1/p' |
        awk '!seen[$0]++'
)

if [ "$check" -eq 1 ]; then
    if [ "${#offenders[@]}" -gt 0 ]; then
        echo "Pull requests without exactly one type/* label:" >&2
        printf '  %s\n' "${offenders[@]}" >&2
        echo "Add one of type/feature, type/fix, type/security, type/docs or type/internal." >&2
        exit 1
    fi
    exit 0
fi

emit() {
    heading=$1
    shift
    if [ $# -gt 0 ]; then
        printf '### %s\n\n' "$heading"
        printf '%s\n' "$@"
        printf '\n'
    fi
}

if [ "${#added[@]}" -gt 0 ]; then emit Added "${added[@]}"; fi
if [ "${#changed[@]}" -gt 0 ]; then emit Changed "${changed[@]}"; fi
if [ "${#fixed[@]}" -gt 0 ]; then emit Fixed "${fixed[@]}"; fi
if [ "${#security[@]}" -gt 0 ]; then emit Security "${security[@]}"; fi
