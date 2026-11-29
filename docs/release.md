# Release Process

This is the maintainer checklist for publishing a RemoteDrive build. The
project is in developer preview (0.x), so every release is a GitHub
pre-release.

## 1. Prepare the version

1. Update `VERSION` (for example `0.3.0`). `Scripts/build-app.sh` writes it to
   `CFBundleShortVersionString`; `CFBundleVersion` is the git commit count.
2. Move the `CHANGELOG.md` entries from `[Unreleased]` into a dated section.
3. Update the test count in `README.md`, `README.zh-CN.md`, `CLAUDE.md` and
   `docs/maintenance.md` if the suite size changed.
4. Check the documentation for behavior that changed since the last release.

## 2. Verify

Run locally:

```bash
swift build && swift test          # all tests must pass
Scripts/build-app.sh release       # universal bundle
lipo -archs build/RemoteDrive.app/Contents/MacOS/RemoteDrive   # arm64 x86_64
```

Run on a macOS VM (see `docs/maintenance.md` for VM setup):

1. Install the release build and launch it.
2. Every `autoConnect` connection mounts; the read-only connection is mounted
   with `-r` and rejects writes.
3. Quit: no sub-mounts under `/Volumes/RemoteDrive/`, no `sshfs` or FUSE-T
   helper processes, the volume is detached, and the run state is empty.
4. Relaunch: the connections reconnect automatically.
5. `Scripts/vm-quit-test.sh 3` passes.
6. Copy Diagnostics produces a `0600` report with no passwords.
7. Both English and Simplified Chinese UI render; the Finder eject dissenter is
   localized.

## 3. Build the DMG

```bash
Scripts/build-dmg.sh
```

Outputs `build/RemoteDrive-<version>-universal.dmg` and a `.sha256` file. The
DMG contains the app and an `/Applications` shortcut. The build is ad-hoc
signed; `docs/release.md` §6 covers Developer ID signing and notarization,
which are required before calling a build stable.

## 4. Tag and publish

```bash
git tag -a v0.3.0-alpha.1 -m "RemoteDrive 0.3.0-alpha.1"
git push origin main
git push origin v0.3.0-alpha.1
```

Pushing a `v*` tag runs `.github/workflows/release.yml`, which rebuilds the
universal DMG on a macOS runner and creates a GitHub pre-release with the DMG
and its checksum. The tag must start with the `VERSION` value (a suffix such as
`-alpha.1` is allowed).

If the workflow is unavailable, create the release manually:

```bash
gh release create v0.3.0-alpha.1 \
  build/RemoteDrive-0.3.0-universal.dmg \
  build/RemoteDrive-0.3.0-universal.dmg.sha256 \
  --title "RemoteDrive 0.3.0-alpha.1" --prerelease --generate-notes
```

Verify that the release notes call out the ad-hoc signing limitation, the
manual FUSE-T install, and the supported systems (macOS 13+, arm64/x86_64).

## 5. After publishing

- Install the DMG on a clean VM or user account and repeat the launch check.
- Update the Homebrew cask or download links if they exist.
- Watch issues for regressions in the first week.

## 6. Stable releases (Phase 4)

Before a 1.0 build:

- Sign the app and every helper (`remotedrive-askpass`, `remotedrive-unmount`)
  with a Developer ID Application certificate and Hardened Runtime.
- Notarize with `notarytool` and staple the ticket.
- Add the signing certificate and Apple ID credentials as repository secrets
  and extend `release.yml` to sign and notarize.
- Consider Sparkle 2 for updates and a PKG that installs FUSE-T (subject to its
  commercial license).
- Re-test on Intel hardware; CI only proves that the slice builds.
