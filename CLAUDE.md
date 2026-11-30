# RemoteDrive — Repository Conventions

A macOS menu-bar app: mount multiple SSH/SFTP remote directories under a single `RemoteDrive` volume
(sshfs + FUSE-T + sparsebundle). Read `docs/maintenance.md` first; it is the maintenance entry point.

## Build and Verification

```bash
swift build && swift test        # Unit tests must all pass (currently 106)
Scripts/build-app.sh             # Debug app bundle (host architecture)
Scripts/build-app.sh release     # Universal (arm64 + x86_64) release bundle
Scripts/build-dmg.sh             # Universal DMG + SHA-256 in build/
swift Scripts/make-icon.swift    # Regenerate Resources/AppIcon.icns
Scripts/changelog.sh             # CHANGELOG section from merged PRs and type/* labels
Scripts/release.sh               # Prepare/publish a release (tests, changelog, tag, verify)
Scripts/release-notes.sh         # Prepend the preview preamble to a GitHub release
Scripts/sign-and-notarize.sh     # Developer ID signing + notarization (needs a certificate)
Scripts/uninstall.sh             # Uninstall from this Mac (--purge deletes data too)
Scripts/install-vm-app.sh        # Install to the test VM (macvm.host)
Scripts/deploy-vm.sh             # Install the CLI + helpers to the VM's ~/bin
Scripts/vm-upgrade-test.sh       # Upgrade-preservation check inside the VM
```

`VERSION` is the single source for `CFBundleShortVersionString`; `CFBundleVersion` is the git commit
count. Do not hard-code version numbers in scripts or the plist. The update checker compares
`RemoteDriveVersion` (the exact `v*` tag when the commit is tagged, otherwise `VERSION`), never
`CFBundleShortVersionString`, because every 0.3.0 prerelease shares that marketing version.
Release steps: `docs/release.md`.

Changes that touch mounting/quit cleanup must be run through one "launch → quit → relaunch" round on the VM:
after quitting there must be no leftover sub-mounts under `/Volumes/RemoteDrive/`, and after relaunching the
autoConnect connections must reconnect automatically.
Read-only connections (the helper command line includes `-r`) must be verified separately; see
`docs/phase-2-app.md` §5.12.

## Hard Constraints

- **Any call that stats/readdirs on a dead mount is forbidden** (`FileManager.fileExists`, `contentsOfDirectory`,
  `URL(fileURLWithPath:)`, `standardizedFileURL`). Determine mounts only with `MountTable` (`getmntinfo`),
  delete empty mount-point directories with `rmdir(2)`, and pass paths to the system with `CFURLCreateWithFileSystemPath`.
- When the app quits, only kill sshfs and the FUSE-T helper; **do not `umount` inside the app**; hand unmounting to
  `remotedrive-unmount`. Keep the run state on unmount failure; after a force sweep, delete the `*.sock` files in
  the run directory.
- `CleanupService.findHelperPID` must token-match `--volname <name>` (read-only mounts have `-r` in the middle).
- In ssh config alias mode the alias is passed through as-is as the destination; do not also pass `-p` / `UserKnownHostsFile`.
- Runtime paths must not contain spaces.
- Do not ask for admin passwords and do not modify TCC; leave operations that need privileges for the user to perform manually.
- Commit messages must be in English, and **do not add `Co-Authored-By` or any generator signature**.

## Conventions

- Every pull request carries exactly one `type/*` label (`feature`, `fix`, `security`, `docs`, `internal`);
  `Scripts/changelog.sh` generates the CHANGELOG from merged PR titles grouped by it. Keep `[Unreleased]`
  empty and write PR titles as user-facing sentences. Release with `Scripts/release.sh` (see `docs/release.md`).
- Code comments, documentation, README, and commit messages are all in English; chatting with the user may be in Chinese.
- User-facing docs (README, CONTRIBUTING, Code of Conduct, SECURITY) are bilingual: English is canonical,
  `*.zh-CN.md` is the Chinese translation. Engineering docs under `docs/` stay English-only (see `docs/README.md`).
- When changing behavior, update the docs at the same time: feature status → `docs/phase-2-app.md` §3/§4,
  new pitfalls → §5.x, invariants/flows → `docs/maintenance.md` §3.
- Tests use swift-testing (`import Testing`), the deployment target is macOS 13,
  and the two-parameter `onChange(of:initial:_:)` must not be used.
