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
# First-launch instructions live in the DMG: the ad-hoc signature means macOS
# blocks the app until the user allows it, and that is not obvious from the
# mounted volume.
cat > "$STAGE/First Launch.txt" <<'TXT'
RemoteDrive — First Launch
==========================

1. Drag RemoteDrive.app into Applications.
2. The preview build is ad-hoc signed and not notarized, so macOS blocks the
   first launch. Open System Settings → Privacy & Security, scroll down, click
   "Open Anyway", then confirm. Terminal alternative:
       xattr -dr com.apple.quarantine /Applications/RemoteDrive.app
3. Launch the app: the setup page offers "Download and Install" for FUSE-T and
   then sshfs. Offline, install them from https://www.fuse-t.org/ and
   https://github.com/macos-fuse-t/sshfs/releases.

中文
----
1. 把 RemoteDrive.app 拖入“应用程序”。
2. 预览版为 ad-hoc 签名、未公证，首次启动会被 macOS 拦截。打开“系统设置 →
   隐私与安全性”，在下方点“仍要打开”并确认。终端方式：
       xattr -dr com.apple.quarantine /Applications/RemoteDrive.app
3. 启动 app，设置页会依次为 FUSE-T 和 sshfs 提供“下载并安装”。离线时可从
   https://www.fuse-t.org/ 与 https://github.com/macos-fuse-t/sshfs/releases
   手动安装。
TXT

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
