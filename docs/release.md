# Release Process

This is the maintainer checklist for publishing a RemoteDrive build. The
project is in developer preview (0.x), so every release is a GitHub
pre-release.

## 1. Prepare the version

1. Update `VERSION` (for example `0.3.0`). `Scripts/build-app.sh` writes it to
   `CFBundleShortVersionString`; `CFBundleVersion` is the git commit count.
   The CI and release workflows check out the full history (`fetch-depth: 0`),
   and the package job fails if `CFBundleVersion` is not the commit count; a
   shallow checkout would produce build 1.
2. Add exactly one `type/*` label to every pull request. `Scripts/release.sh`
   generates the dated CHANGELOG section from the merged PR titles, grouped by
   that label:

   | label | section |
   | --- | --- |
   | `type/feature` | Added |
   | `type/fix` | Fixed |
   | `type/security` | Security |
   | `type/docs`, `type/internal` | not listed |

   Keep `[Unreleased]` empty; the script refuses to release when it contains
   hand-written text. Write PR titles as user-facing sentences, because they
   become the changelog lines. `.github/workflows/pr-labels.yml` enforces one
   `type/*` label per PR.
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
8. Upgrade: with the previous build installed and configured, stage the new
   bundle and run `Scripts/vm-upgrade-test.sh --new-app <bundle>`. Connections,
   `secrets/` files and autoConnect mounts must survive the swap.
9. Uninstall: `Scripts/uninstall.sh --dry-run` lists the expected paths; a real
   run leaves no app, login item, mounts or runtime state.
10. Update check: with the previous build installed, **Check for Updates**
    offers the new tag (or reports up to date when the running tag is newest),
    the automatic check writes `update.lastCheck`, and an already-announced tag
    is not announced twice. The alert must only open the release page.

## 3. Build the DMG

`Scripts/release.sh` leaves the DMG to the release workflow; to inspect a build
locally, run:

```bash
Scripts/build-dmg.sh
```

Outputs `build/RemoteDrive-<version>-universal.dmg` and a `.sha256` file. The
DMG contains the app, an `/Applications` shortcut, `Uninstall
RemoteDrive.command` and `First Launch.txt` (bilingual: drag to Applications,
allow the ad-hoc build under Privacy & Security, install FUSE-T). The build is
ad-hoc signed; §6 covers Developer ID signing and notarization, which are
required before calling a build stable.

The app's update checker reads the newest tag from the GitHub Releases API, so
the release must be built from the tagged commit: `Scripts/build-app.sh` then
embeds that tag in `RemoteDriveVersion`. The release workflow asserts that value
and `CFBundleVersion` before publishing. Prereleases are included on purpose
(`/releases/latest` would return nothing).

## 4. Tag and publish

Prepare the release locally: `Scripts/release.sh` runs the tests, checks the PR
labels, generates the CHANGELOG section, commits it as `Release <tag>`, and
creates the annotated tag.

```bash
Scripts/release.sh v0.3.0-alpha.5 --dry-run   # preflight and section only
Scripts/release.sh v0.3.0-alpha.5
```

`--since <tag>` overrides the base tag (default: the newest `v*` tag), which is
useful when the previous release never shipped. The tag must start with
`VERSION`.

The script refuses to tag when the generated section is empty: a release that
only contains `type/internal` or `type/docs` changes gives users no reason to
upgrade. For an artifact-only release (a build-metadata, packaging or signing
fix), pass `--allow-empty` and explain the reason in the release notes.

Push and publish with the script, which also waits for the workflow and verifies
the published DMG (checksum, `RemoteDriveVersion`, build number and
architectures):

```bash
Scripts/release.sh v0.3.0-alpha.5 --push
```

Or push the prepared commit and tag by hand:

```bash
git push origin main
git push origin v0.3.0-alpha.5
```

If the workflow fails after the tag was pushed, fix the cause and rerun the
workflow (`gh run rerun <id>`) or publish from the existing tag by hand; do not
rerun `release.sh`, because its release commit and tag already exist. If the
tag never reached the runner, delete and re-push it to trigger the workflow
again.

Pushing a `v*` tag runs `.github/workflows/release.yml`, which rebuilds the
universal DMG on a macOS runner and creates a GitHub pre-release with the DMG
and its checksum. The tag must start with the `VERSION` value (a suffix such as
`-alpha.1` is allowed).

If the workflow is unavailable, build from the tagged commit and create the
release manually:

```bash
Scripts/build-dmg.sh
gh release create v0.3.0-alpha.5 \
  build/RemoteDrive-0.3.0-universal.dmg \
  build/RemoteDrive-0.3.0-universal.dmg.sha256 \
  --title "RemoteDrive 0.3.0-alpha.5" --prerelease --generate-notes
Scripts/release-notes.sh v0.3.0-alpha.5
```

`release-notes.sh` prepends the ad-hoc signing limitation, the separate FUSE-T
install, the supported systems and the checksum command. The release workflow
runs it automatically, so automated and manual releases get the same preamble;
it is idempotent, and `--check` verifies the body without changing it.

## 5. After publishing

- Install the DMG on a clean VM or user account and repeat the launch check.
- Confirm the release body starts with the preview preamble (the workflow adds
  it with `Scripts/release-notes.sh`) and that the generated "What's Changed"
  section below it matches this release.
- Confirm the published release is visible to the update checker (prereleases
  are included), and that its tag matches `RemoteDriveVersion` inside the app.
- Update the Homebrew cask or download links if they exist.
- Watch issues for regressions in the first week.

## 6. Stable releases (deferred)

**Deferred (decision, 2026-11-30)**: there is no Developer ID Application
certificate, which requires an Apple Developer Program membership, and the
project is not pursuing one for now. Every build stays ad-hoc signed, macOS asks
the user to allow the download, and the 0.x line remains a developer preview
(the DMG's `First Launch.txt` and the release preamble say so). Notarization and
Sparkle in-place updates are therefore out of scope; the scripts below stay
ready for whenever the step is picked up. Dependencies are never bundled: the
guided install opens the official FUSE-T and sshfs packages instead of
redistributing them, which keeps FUSE-T's commercial-redistribution term and
sshfs's GPL-2 out of this DMG (`THIRD_PARTY_NOTICES.md`).

Before a 1.0 build:

- Install a Developer ID Application certificate, then sign and notarize in one
  step:

  ```bash
  xcrun notarytool store-credentials remotedrive \
      --apple-id you@example.com --team-id TEAMID --password app-specific-password
  Scripts/sign-and-notarize.sh --profile remotedrive
  ```

  The script signs `remotedrive-askpass` and `remotedrive-unmount` first, then
  the app with Hardened Runtime and a secure timestamp, notarizes and staples
  the app, builds the DMG around it, notarizes and staples the DMG, verifies
  both with `spctl`, and rewrites the SHA-256 file (stapling changes the DMG).
  Use `--skip-notarize` (or `CODESIGN_IDENTITY`) to stop after signing.
- Add the certificate and Apple ID credentials as repository secrets and extend
  `release.yml` to sign and notarize; until then the workflow publishes ad-hoc
  signed builds.
- Consider Sparkle 2 for updates once Developer ID signing is in place. Sparkle
  can only replace an app whose signing identity is stable across versions;
  until then the update check keeps opening the release page. A PKG that installs
  FUSE-T is not planned (decision, 2026-11-30): the guided install keeps both
  dependencies user-installed.
- Intel hardware and older macOS releases are covered by user feedback; CI only
  proves that the slice builds.
