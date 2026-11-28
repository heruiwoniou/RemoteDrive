#!/bin/bash
# Deploys remotedrivectl into a test VM.
#
# Usage: Scripts/deploy-vm.sh [ssh-alias]   (default: macvm.host)
#
# The binary is copied to a temporary name and then renamed into place.
# Writing over a path whose current binary is still executing poisons that
# inode on macOS: every later exec of the same path is killed with SIGKILL
# (exit 137). Renaming creates a fresh inode, so a running supervisor keeps
# its old copy and new invocations work.
set -euo pipefail

ALIAS=${1:-macvm.host}
ROOT=$(cd "$(dirname "$0")/.." && pwd)
BIN="$ROOT/.build/debug/remotedrivectl"
ASKPASS="$ROOT/.build/debug/remotedrive-askpass"
UNMOUNT="$ROOT/.build/debug/remotedrive-unmount"

cd "$ROOT"
swift build
test -x "$BIN"
test -x "$ASKPASS"
test -x "$UNMOUNT"

scp -q "$BIN" "$ALIAS:bin/.remotedrivectl.new"
scp -q "$ASKPASS" "$ALIAS:bin/.remotedrive-askpass.new"
scp -q "$UNMOUNT" "$ALIAS:bin/.remotedrive-unmount.new"
ssh "$ALIAS" 'chmod +x ~/bin/.remotedrivectl.new ~/bin/.remotedrive-askpass.new ~/bin/.remotedrive-unmount.new \
  && mv -f ~/bin/.remotedrivectl.new ~/bin/remotedrivectl \
  && mv -f ~/bin/.remotedrive-askpass.new ~/bin/remotedrive-askpass \
  && mv -f ~/bin/.remotedrive-unmount.new ~/bin/remotedrive-unmount \
  && ~/bin/remotedrivectl selftest'
