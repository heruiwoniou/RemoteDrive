# RemoteDrive

[![CI](https://github.com/heruiwoniou/RemoteDrive/actions/workflows/ci.yml/badge.svg)](https://github.com/heruiwoniou/RemoteDrive/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/heruiwoniou/RemoteDrive?include_prereleases)](https://github.com/heruiwoniou/RemoteDrive/releases)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
![Platform](https://img.shields.io/badge/macOS-13%2B%20arm64%20%7C%20x86__64-lightgrey)

RemoteDrive is a macOS menu-bar app that mounts several SSH, SFTP, WebDAV and
FTP remotes under a single **RemoteDrive** location in Finder, so you can
browse and edit remote files with any app instead of switching between terminal
`sshfs` commands.

```text
Finder → Locations
└── RemoteDrive
    ├── server-a
    ├── server-b
    └── ...
```

Only one volume appears in Finder; each connection is a subdirectory. The
sub-mounts use `nobrowse`, so they never show up as separate volumes.

![The RemoteDrive main window](docs/images/main-window.png)

> **Status: developer preview (0.3.0-alpha).** The app is usable day to day,
> but builds are ad-hoc signed and not notarized yet. See
> [Known limitations](#known-limitations).

## Features

- Multiple connections under one Finder volume; connect and disconnect them
  independently.
- SSH, SFTP, WebDAV (HTTP/HTTPS) and read-only FTP connections. WebDAV and FTP
  use macOS's built-in NetFS stack, so they need no FUSE-T or sshfs.
- Key, password, and `~/.ssh/config` alias authentication (aliases keep
  `ProxyJump`/`Include`/`IdentityFile` semantics).
- Read-only connections.
- Automatic reconnect after a dropped transport, a network change, or wake
  from sleep (exponential backoff, at most six attempts).
- Finder eject coordination: ejecting `RemoteDrive` disconnects the
  connections and explains what happened instead of leaving a stale volume.
- Copy Diagnostics: a redacted support report (versions, mount table, recent
  logs) on the pasteboard and under `~/Library/Logs/RemoteDrive/`.
- English and Simplified Chinese UI.
- Launch at login (`SMAppService`).
- Update check: a daily GitHub Releases lookup (can be turned off) and a
  **Check for Updates** menu item that opens the release page.
- Universal build for Apple silicon and Intel.

The menu-bar menu mirrors the main window: connect or disconnect any
connection, open the volume in Finder, and reach Settings and the update check.

<img src="docs/images/menu-bar.png" width="306" alt="The RemoteDrive menu-bar menu">

## Requirements

- macOS 13 Ventura or later (arm64 or x86_64).
- For SSH and SFTP connections: [FUSE-T](https://www.fuse-t.org/) 1.2.9 or
  later (userspace FUSE; no kernel extension) and `sshfs` 1.0.2 or later, from
  its own upstream installer (the FUSE-T installer does not include it),
  expected at `/usr/local/bin/sshfs`. WebDAV and FTP connections use the
  system's NetFS stack and need neither.
- Capable of reaching the remote hosts; no root access is needed at runtime.

Installing FUSE-T/sshfs needs an administrator's authorization. RemoteDrive
downloads and opens the official installers for you; the password prompt comes
from Apple's Installer, and the app never asks for the password itself.

## Install

1. Download `RemoteDrive-<version>-universal.dmg` from
   [Releases](https://github.com/heruiwoniou/RemoteDrive/releases).
2. Open the DMG and drag **RemoteDrive** to `/Applications`. The DMG also
   contains a bilingual `First Launch.txt` with these steps.
3. The preview build is ad-hoc signed, so Gatekeeper will block the first
   launch. Either right-click the app and choose **Open**, or clear the
   quarantine attribute once:

   ```bash
   xattr -dr com.apple.quarantine /Applications/RemoteDrive.app
   ```

4. Launch RemoteDrive. The setup page offers **Download and Install** for
   FUSE-T and then for sshfs; each opens Apple's Installer. Offline, install
   them manually from <https://www.fuse-t.org/> and the
   [sshfs releases](https://github.com/macos-fuse-t/sshfs/releases).
5. The menu-bar icon opens the connection list; add a connection with
   **Add Connection**, then connect it. `RemoteDrive` appears under
   Finder → Locations.

## Uninstall

The DMG includes `Uninstall RemoteDrive.command`; in a source checkout use
`Scripts/uninstall.sh`. Quit RemoteDrive first, then:

```bash
Scripts/uninstall.sh --dry-run   # list what would be removed
Scripts/uninstall.sh             # app, login item, logs, runtime sockets
Scripts/uninstall.sh --purge     # also connections, secrets, host keys, sparsebundle
```

The default keeps your connection settings, secrets, host keys and sparsebundle,
so reinstalling resumes where you left off. `--purge` also deletes
`~/Library/Application Support/RemoteDrive`, `~/.remotedrive`, the Keychain items
and the `com.remotedrive.app` preferences.

## Security and privacy

- Passwords are stored in the login Keychain for properly signed builds.
  Ad-hoc development builds use `0600` files under
  `~/Library/Application Support/RemoteDrive/secrets/` instead, because their
  signature changes on every build and the Keychain would keep prompting.
- RemoteDrive does not collect telemetry and does not send data anywhere; it
  runs `ssh` and `sshfs` against the hosts you configure. Update checks only
  ask the GitHub Releases API for version tags (no identifiers, no usage
  data); see [PRIVACY.md](PRIVACY.md).
- Diagnostics redact credential-looking values, but review a report before
  sharing it: it contains host names, paths, and recent `ssh -v` output.
- No administrator password is requested at runtime. Do not grant the app
  permissions it asks for only when you choose to.
- [PRIVACY.md](PRIVACY.md) lists every file RemoteDrive keeps on your Mac and
  every network connection it makes.

## How it works

An APFS sparsebundle is attached as `/Volumes/RemoteDrive`. Each connection is
a sub-mount inside it: SSH and SFTP use `sshfs` over a shared `ssh`
ControlMaster, while WebDAV and FTP go through the system's NetFS stack (FTP is
always read-only). On quit, the app stops its own processes, and a separate
`remotedrive-unmount` process unmounts the sub-mounts and detaches the volume.

The design and all known pitfalls are documented in
[docs/architecture.md](docs/architecture.md) and
[docs/maintenance.md](docs/maintenance.md).

## Development

Requirements: CommandLineTools or Xcode with Swift 6, plus FUSE-T/sshfs for
mount testing.

```bash
swift build && swift test        # 214 swift-testing unit tests
swift run remotedrivectl doctor
swift run remotedrivectl mount --name dev --host example.com --user me \
    --path /home/me/project --key ~/.ssh/id_ed25519 --trust-host-key
swift run remotedrivectl list
swift run remotedrivectl unmount dev
```

App and packaging:

```bash
Scripts/build-app.sh             # debug app bundle in build/RemoteDrive.app
Scripts/build-app.sh release     # universal (arm64 + x86_64) release bundle
Scripts/build-dmg.sh             # universal DMG + SHA-256 in build/
swift Scripts/make-icon.swift    # regenerate Resources/AppIcon.icns
Scripts/install-vm-app.sh        # install to the test VM (macvm.host)
Scripts/vm-quit-test.sh 3        # quit-cleanup regression inside the VM
Scripts/vm-upgrade-test.sh --new-app <bundle>   # upgrade-preservation test in the VM
Scripts/sign-and-notarize.sh     # Developer ID signing + notarization (needs a certificate)
Scripts/changelog.sh             # CHANGELOG section from labelled pull requests
Scripts/release.sh               # prepare/publish a release (see docs/release.md)
Scripts/uninstall.sh             # uninstall from this Mac (--purge for a full wipe)
```

Mounting and quit-cleanup changes must be tested on a macOS VM with one
launch → quit → relaunch round, including a read-only connection; see
[CLAUDE.md](CLAUDE.md) and [docs/phase-2-app.md](docs/phase-2-app.md) §5.12.

## Known limitations

- The preview is **ad-hoc signed and not notarized**; expect a Gatekeeper
  warning on first launch.
- The Intel slice is built and checked in CI but has not been run on Intel
  hardware yet; Apple silicon is the tested platform.
- FUSE-T/sshfs installation needs an administrator's authorization; RemoteDrive
  opens the official installers, Apple's Installer asks for it.
- The menu-bar status item is not exposed by name in the accessibility tree,
  and the Finder Locations sidebar cannot be inspected through it; those two
  are verified manually.
- Automatic reconnect stops after six attempts (~2 minutes) and the health
  check runs every 30 seconds, so recovering a dead ControlMaster can take up
  to a minute.
- Mount-layer error strings are currently Chinese even in the English UI;
  UI-level strings are localized.
- Ejecting an individual sub-mount is not intercepted; disconnect the
  connection in the app instead.
- Updates are not installed in place: **Check for Updates** opens the GitHub
  release page. Silent installation needs a stable signing identity (Sparkle 2),
  which the ad-hoc preview builds do not have.
- Commercial distribution of FUSE-T requires a commercial license from its
  authors.

## Contributing

Bug reports and pull requests are welcome. Read
[CONTRIBUTING.md](CONTRIBUTING.md) (also available in
[Chinese](CONTRIBUTING.zh-CN.md)) and the
[Code of Conduct](CODE_OF_CONDUCT.md) first. Security issues: see
[SECURITY.md](SECURITY.md).

## License

MIT — see [LICENSE](LICENSE). Third-party runtime dependencies (FUSE-T,
sshfs, OpenSSH) are not bundled; see
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
