# RemoteDrive

RemoteDrive is a macOS menu-bar app: it mounts multiple SSH/SFTP remote directories under a single **RemoteDrive** location in Finder.

```text
Finder → Locations
└── RemoteDrive
    ├── server-a
    ├── server-b
    └── ...
```

Only one volume, `RemoteDrive`, appears in the Finder sidebar; each connection is a subdirectory under it.

## Current Status

**Phase 0 is complete**, validated end to end on a macOS 26.6.2 arm64 VM + FUSE-T 1.2.9 + sshfs 1.0.2:

- The APFS sparsebundle is named `RemoteDrive` and appears automatically in Finder 「位置」 (Locations) after it is attached.
- sshfs sub-mounts use `-o nobrowse` and never appear as separate volumes in the Finder sidebar.
- Finder can browse remote files inside the sub-mounts directly.
- SIGTERM unmount, parent-volume detach, and reconnect after disconnect were all verified.
- Key pitfall: FUSE-T sshfs hangs on auth failure/bad paths; the solution is to pre-authenticate with an SSH ControlMaster + pre-check the remote path first, then let sshfs reuse the connection.

**Phase 1 is complete**: the SwiftPM `RemoteDriveCore` library + `remotedrivectl` CLI cover the full mount lifecycle,
host-key validation, read-only mounts, reconnect after disconnect, and failure cleanup. All 35 integration tests pass in the VM.

**Phase 2 is complete and Phase 3 (robustness) is in progress**: the menu-bar app `RemoteDrive.app` (SwiftUI + AppKit) can already be built, installed, and run:
the connection list and editor, host-key confirmation, password/Keychain, first-launch detection, launch at login
(`SMAppService`), the preferences window (General / New Connection / Advanced pages, where launch behavior and
new-connection defaults can be set), using `~/.ssh/config` host aliases directly (including ProxyJump/Include), and
quit and crash-recovery cleanup are all implemented, and automated acceptance has been completed in the VM (automatic
mount on launch, add/delete connections, quit cleanup, immediate relaunch after quit, login-item toggle, ssh alias connections).
New connections default to the remote path `~/` (`~` is expanded by the app by querying the remote `$HOME` over SSH before being handed to sshfs).
The disconnect/wake supervisor reconnects automatically with exponential backoff (2–60 seconds, at most 6 attempts)
after sshfs exits, the ControlMaster dies, the network recovers, or the machine wakes from sleep; manually
disconnected connections are not restored automatically.
Ejecting `RemoteDrive` in Finder first warns that connections remain and automatically disconnects them all; ejecting
again then succeeds.
"Copy Diagnostics" in the menu and main window produces a redacted support report (versions, mount table, recent
logs) on the pasteboard and under `~/Library/Logs/RemoteDrive/`; `unmount.log` rotates at 256 KB. The UI follows
the system language (English / Simplified Chinese).
On quit the app only performs a quick cancellation (about 0.5 seconds, briefly waiting for sshfs to exit on each
connection before returning); the actual unmount/cleanup is done by the separate `remotedrive-unmount` process;
when `umount` is refused (EPERM on a dead mount) it falls back to DiskArbitration, and leftover mounts are cleaned up
precisely on the next connection.

```bash
swift build
swift test                                       # 82 swift-testing unit tests
swift run remotedrivectl doctor
swift run remotedrivectl mount --name dev --host example.com --user me \
    --path /home/me/project --key ~/.ssh/id_ed25519 --trust-host-key
# Or use a host alias from ~/.ssh/config directly (ProxyJump/Include/IdentityFile all take effect)
swift run remotedrivectl ssh-hosts
swift run remotedrivectl mount --name dev --ssh-config dev --path /home/me/project
swift run remotedrivectl list
swift run remotedrivectl unmount dev
```

See also:

- [Maintenance and Updates Guide](docs/maintenance.md) (daily commands, invariants, troubleshooting, dependency upgrades)
- [Phase 0 Validation Report](docs/phase-0-findings.md)
- [Phase 1 Core/CLI Report](docs/phase-1-cli.md)
- [Phase 2 Menu-Bar App](docs/phase-2-app.md)
- [Architecture](docs/architecture.md)
- [Phased Implementation Plan](docs/roadmap.md)

## Technology Choices (MVP)

| Layer | Choice |
|---|---|
| Finder volume | APFS sparsebundle, volume name `RemoteDrive` |
| Sub-mount | sshfs + `-o nobrowse` |
| FUSE backend | FUSE-T 1.2.9 |
| Authentication | SSH ControlMaster + askpass helper |
| UI | SwiftUI + AppKit (menu bar) |
| Distribution | Developer ID + notarization, non-sandboxed, distributed outside the App Store |
| Future direction | FSKit native filesystem |

## Repository Structure

```text
CLAUDE.md                # Repository conventions: build/verify commands, hard constraints
docs/
  maintenance.md         # Maintenance entry point: commands, invariants, troubleshooting, upgrades
  phase-0-findings.md
  phase-1-cli.md
  phase-2-app.md
  architecture.md
  roadmap.md
Sources/
  RemoteDriveCore/       # Core library: sparsebundle, SSH, sshfs, cleanup, state
  remotedrivectl/        # Phase 1 CLI validation tool
  RemoteDriveApp/        # Phase 2 SwiftUI menu-bar app
  remotedrive-askpass/   # askpass helper invoked by OpenSSH
  remotedrive-unmount/   # Standalone cleanup process for quit/repair
Tests/
  RemoteDriveCoreTests/  # swift-testing unit tests
Scripts/
  deploy-vm.sh           # Build and deploy the CLI + helpers to the test VM
  vm-phase1-test.sh      # In-VM integration tests (35)
  vm-quit-test.sh        # App quit-cleanup regression (mount → SIGTERM → check for leftovers)
  build-app.sh           # Build build/RemoteDrive.app
  install-vm-app.sh      # Build and install to the test VM
```

The app is a SwiftPM executable target + an assembly script (`Scripts/build-app.sh`); it does not depend on an Xcode project.

## Development Environment

- macOS 13+ (macOS 15/26 recommended)
- CommandLineTools + SwiftPM are enough to build Core/CLI/App; Xcode is only needed for XCTest or an Xcode project
- FUSE-T 1.2.9 + sshfs 1.0.2 (runtime dependency, requires admin installation)
- Mount/Finder integration testing is best done in a macOS VM

## Known Limitations

- The CLI's password authentication needs the password supplied externally (`--askpass-from-env` is for tests only); inside the app it is supplied through a password prompt sheet.
- Password storage: properly signed builds (Developer ID, with a Team ID) write to the login Keychain; **ad-hoc development builds**
  write to `Application Support/RemoteDrive/secrets/*.secret` (0600) instead. For the reason, see
  [phase-2-app.md §5.7](docs/phase-2-app.md): the ad-hoc signature changes on every build, causing repeated Keychain authorization prompts.
- Ejecting the `RemoteDrive` volume from Finder is coordinated through DiskArbitration: while
  sub-mounts exist the app refuses with an explanatory message and disconnects every connection,
  so the next eject succeeds. Ejecting an individual sub-mount is still not intercepted; use the
  app to disconnect that connection.
- Automatic reconnect only applies to connections with 「断线重连」 (Reconnect on disconnect)
  enabled; it stops after 6 attempts (~2 minutes), and the health check runs every 30 seconds,
  so a dead ControlMaster can take up to a minute to be rebuilt.
- The login item is wired to `SMAppService` (the toggle on the preferences 「通用」 (General) page); the preferences
  window already has three pages (see [phase-2-app.md §5.13](docs/phase-2-app.md)). "Actually auto-launching after
  login" needs verification by logging out/restarting on a real machine.
- For `~/.ssh/config` alias connections, the host key is left to the user's own `~/.ssh/known_hosts` (the first
  connection needs a one-time `ssh <alias>` in a terminal to accept it); no in-app fingerprint confirmation appears.
- The menu-bar status item has no name in the accessibility tree, and the Finder 「位置」 (Locations) sidebar is not
  exposed in the macOS 26 AX tree, so these two can only be accepted manually.
- Commercial distribution of FUSE-T requires a commercial license.
- The app cannot go on the Mac App Store (non-sandboxed, launches external binaries, mounts volumes).
- Admin permission is required to install FUSE-T/sshfs; the app does not need root at runtime.

## License

TBD (depends on the FUSE-T license and distribution model).
