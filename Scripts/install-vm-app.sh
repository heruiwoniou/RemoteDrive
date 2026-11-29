#!/bin/bash
# Builds and installs RemoteDrive.app into a test VM.
#
# Usage: Scripts/install-vm-app.sh [ssh-alias] [debug|release]   (default: macvm.host debug)
#
# `release` installs the universal bundle, which is how a distribution build is
# smoke-tested on Apple silicon.
#
# The bundle is copied to a temporary path and renamed into place: replacing a
# bundle in place while macOS has it registered can leave stale LaunchServices
# state (see docs/phase-1-cli.md §4.6 for the same inode problem with binaries).
set -euo pipefail

ALIAS=${1:-macvm.host}
CONFIG=${2:-debug}
ROOT=$(cd "$(dirname "$0")/.." && pwd)

"$ROOT/Scripts/build-app.sh" "$CONFIG"

STAGE=$(mktemp -d)/RemoteDrive.app
cp -R "$ROOT/build/RemoteDrive.app" "$STAGE"

ssh "$ALIAS" 'mkdir -p ~/Applications'
scp -q -r "$STAGE" "$ALIAS:rdapp.tmp"
ssh "$ALIAS" 'rm -rf ~/Applications/RemoteDrive.app && mv ~/rdapp.tmp ~/Applications/RemoteDrive.app'

echo "installed: ~/Applications/RemoteDrive.app on $ALIAS"
echo "launch with: ssh $ALIAS 'open ~/Applications/RemoteDrive.app'"
