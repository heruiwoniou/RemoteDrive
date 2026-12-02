# Changelog

All notable changes to this project are documented here.

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.4.0-alpha.2] - 2026-12-02

### Fixed

- Show the WebDAV editor labels in English ([#30](https://github.com/heruiwoniou/RemoteDrive/pull/30))
- Fix the WebDAV crash after a GUI mount and the setup page from the menu ([#31](https://github.com/heruiwoniou/RemoteDrive/pull/31))

## [0.4.0-alpha.1] - 2026-12-02

### Added

- Mount WebDAV and FTP servers and make SFTP a first-class protocol ([#23](https://github.com/heruiwoniou/RemoteDrive/pull/23))

### Fixed

- Refuse untrusted WebDAV certificates and keep native unmounts inside the helper's watchdog ([#28](https://github.com/heruiwoniou/RemoteDrive/pull/28))

## [0.3.0-alpha.8] - 2026-11-30

### Added

- Install FUSE-T and sshfs from the setup page ([#15](https://github.com/heruiwoniou/RemoteDrive/pull/15))

### Fixed

- Show an installed package instead of a stale install error ([#16](https://github.com/heruiwoniou/RemoteDrive/pull/16))
- Wait up to 60 minutes for a manually authorized install ([#17](https://github.com/heruiwoniou/RemoteDrive/pull/17))

## [0.3.0-alpha.7] - 2026-11-30

### Added

- Ship an app icon that matches the menu-bar symbol ([#11](https://github.com/heruiwoniou/RemoteDrive/pull/11))

### Fixed

- Retry a transient network failure when checking for updates ([#10](https://github.com/heruiwoniou/RemoteDrive/pull/10))
- Show the app icon at full size in Finder ([#14](https://github.com/heruiwoniou/RemoteDrive/pull/14))

## [0.3.0-alpha.6] - 2026-11-29

### Fixed

- Quit promptly when macOS asks the app to exit while an alert is open ([#9](https://github.com/heruiwoniou/RemoteDrive/pull/9))

## [0.3.0-alpha.5] - 2026-11-29

### Added

- Guide users through the ad-hoc first launch and updates ([#8](https://github.com/heruiwoniou/RemoteDrive/pull/8))

## [0.3.0-alpha.4] - 2026-11-29

### Added

- Update check: "Check for Updates…" in the menu bar and Settings, plus an
  optional daily GitHub Releases request (on by default). It compares the exact
  release tag embedded as `RemoteDriveVersion`, sends no identifiers, and opens
  the release page in the browser; in-place installation waits for a stable
  signing identity.

## [0.3.0-alpha.3] - 2026-11-29

### Added

- `Scripts/uninstall.sh`, also shipped as `Uninstall RemoteDrive.command` in the
  DMG: quits the app, detaches the volume, removes the login item, logs and
  runtime sockets; `--purge` also deletes connections, secrets, host keys, the
  sparsebundle and preferences.
- `Scripts/sign-and-notarize.sh`: Developer ID signing with Hardened Runtime,
  app and DMG notarization and stapling, and checksum regeneration.
- `Scripts/vm-upgrade-test.sh`: checks that connections, secrets and
  autoConnect mounts survive a bundle swap.
- `PRIVACY.md` / `PRIVACY.zh-CN.md`: what is stored locally, network access, and
  what a diagnostics report contains.

## [0.3.0-alpha.2] - 2026-11-29

### Fixed

- Mount-point probes and mount-point cleanup now run `rmdir` on a dedicated
  thread. Under load the global utility queue could start the worker after the
  3-second timeout, so a healthy mount point was reported as blocked (or an
  empty directory was left behind); this showed up as flaky tests on CI.
- A sparsebundle left attached without a mounted volume (for example after a
  crash or a quit during attach) made every later launch fail with
  `hdiutil: attach failed - Resource busy`. The stale attachment is now
  detected from `hdiutil info` and force-detached before attaching again.

## [0.3.0-alpha.1] - 2026-11-29

First public developer preview. Earlier phase work (0.0–0.2) was internal and
covered by `docs/phase-0-findings.md`, `docs/phase-1-cli.md` and
`docs/phase-2-app.md`.

### Added

- Menu-bar app that mounts several SSH/SFTP directories under one `RemoteDrive`
  volume (sparsebundle + sshfs + FUSE-T, sub-mounts hidden with `nobrowse`).
- Connection editor with key, password and `~/.ssh/config` alias modes; host-key
  confirmation, read-only connections, auto-connect and reconnection options.
- Disconnect/wake supervisor with exponential-backoff reconnect.
- Finder eject coordination through DiskArbitration.
- Copy Diagnostics: redacted support report on the pasteboard and under
  `~/Library/Logs/RemoteDrive/`; `unmount.log` rotates at 256 KB.
- English and Simplified Chinese UI.
- Universal release build (arm64 + x86_64) and `Scripts/build-dmg.sh`.

### Changed

- Quit only kills sshfs and the FUSE-T helper; the detached
  `remotedrive-unmount` process finishes cleanup.
- A busy connection can be cancelled from the connection list.
- Connection names reject whitespace and are normalized (NFC, 64 characters,
  collision suffixes).

### Fixed

- A dead FUSE-T mount that disappeared from `getmntinfo` could block `readdir`
  forever and strand an auto-connect at "Preparing disk image"; a bounded
  `rmdir` probe now detects and clears it.
- `isAttached()` treated any volume at `/Volumes/RemoteDrive` as ours; with a
  foreign disk of the same name, connections were mounted into it and quit
  cleanup detached the user's disk. Ownership is now verified through
  `hdiutil info`.
- Mount-point conflicts, non-empty mount points and volume-name conflicts now
  produce explicit errors instead of silent misbehavior.
