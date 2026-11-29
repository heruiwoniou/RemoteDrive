# Contributing to RemoteDrive

[English](CONTRIBUTING.md) | [简体中文](CONTRIBUTING.zh-CN.md)

Thanks for helping. This document describes how to build, test and submit
changes. The English version is canonical; the Chinese translation may lag.

By participating you agree to follow the [Code of Conduct](CODE_OF_CONDUCT.md).
Report security issues privately as described in [SECURITY.md](SECURITY.md).

## Good first steps

- Read [docs/maintenance.md](docs/maintenance.md) first. It is the maintenance
  entry point and lists invariants that are easy to break.
- [docs/architecture.md](docs/architecture.md) explains the sparsebundle +
  sshfs design.
- [docs/roadmap.md](docs/roadmap.md) shows what is planned.

## Development setup

Requirements:

- macOS 13 or later.
- CommandLineTools or Xcode with Swift 6 (`swift --version`).
- FUSE-T and `sshfs` for anything that mounts (`/usr/local/bin/sshfs`).
- Optional: a macOS VM for mount and quit-cleanup testing. The repository
  scripts assume the SSH alias `macvm.host`.

```bash
git clone git@github.com:heruiwoniou/RemoteDrive.git
cd RemoteDrive
swift build && swift test        # 103 tests
swift run remotedrivectl doctor
```

## Testing expectations

- Unit tests use [swift-testing](https://github.com/swiftlang/swift-testing)
  (`import Testing`). Add tests for behavior changes where practical.
- Changes that affect mounting or quit cleanup must also pass a VM round:
  launch the app, confirm every `autoConnect` connection mounts, quit, then
  confirm there are no leftover sub-mounts under `/Volumes/RemoteDrive/`, no
  `sshfs`/FUSE-T helper processes, and that relaunching reconnects. Run:

  ```bash
  Scripts/install-vm-app.sh
  Scripts/vm-quit-test.sh 3
  ```

- Read-only connections (`-r` in the helper command line) must be verified
  separately; see `docs/phase-2-app.md` §5.12.
- Do not claim a fix without the command output that proves it.

## Hard constraints

These exist because violating them hangs the app or breaks user data. Read the
full list in [CLAUDE.md](CLAUDE.md); the essentials:

- Never `stat`/`readdir` a mount that may be dead: no
  `FileManager.fileExists`, `contentsOfDirectory`,
  `URL(fileURLWithPath:)` or `standardizedFileURL` on mount paths. Use
  `MountTable` (`getmntinfo`), `rmdir(2)` for empty mount-point directories,
  and `CFURLCreateWithFileSystemPath` when handing paths to the system.
- On quit, only kill `sshfs` and the FUSE-T helper; never `umount` inside the
  app. `remotedrive-unmount` owns unmounting and is the only process allowed to
  detach the volume.
- Keep run state when unmounting fails; after a force sweep, delete `*.sock`
  in the run directory.
- `CleanupService.findHelperPID` must token-match `--volname <name>`
  (read-only mounts carry `-r` in the middle).
- In `~/.ssh/config` alias mode, pass the alias through unchanged; do not add
  `-p` or `UserKnownHostsFile`.
- Runtime paths must not contain spaces.
- Do not ask for admin passwords and do not modify TCC; privileged operations
  are performed by the user manually.

## Style and documentation

- Code comments, documentation, README files, commit messages and release
  notes are in English. User-facing docs also have Chinese translations.
- Deployment target is macOS 13. Do not use APIs that require a newer system
  without an availability check.
- The two-parameter `onChange(of:initial:_:)` requires macOS 14; do not use it.
- When behavior changes, update the docs in the same PR:
  feature status → `docs/phase-2-app.md` §3/§4, pitfalls → §5.x,
  invariants/flows → `docs/maintenance.md` §3.
- Localization keys are the Chinese source strings in
  `Resources/en.lproj/Localizable.strings` (key) and
  `Resources/zh-Hans.lproj/Localizable.strings` (key = key). Add every new UI
  string to both; otherwise the English UI falls back to Chinese.

## Commits and pull requests

- Write commit messages in English, imperative mood, and explain the *why*.
- Do not add `Co-Authored-By` lines or generator signatures.
- Keep commits focused; separate refactors from behavior changes.
- Branch from `main`, push your branch, and open a pull request.
- Fill in the pull-request template and link the issue it fixes.
- Add exactly one `type/*` label to the pull request (`feature`, `fix`,
  `security`, `docs` or `internal`). CI enforces it, and `Scripts/changelog.sh`
  turns merged PR titles into the release changelog, so write the title as a
  user-facing sentence.
- CI must pass (`swift build && swift test`). VM-only checks are listed in the
  template; paste the relevant output in the PR description.

## Releases

Maintainers follow [docs/release.md](docs/release.md): `Scripts/release.sh`
runs the tests, generates the CHANGELOG from the labelled pull requests,
commits and tags the release, and can push, wait for the workflow and verify
the published DMG with `--push`.
