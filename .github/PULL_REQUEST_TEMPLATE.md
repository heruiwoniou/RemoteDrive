## Summary

<!-- What changed and why. -->

## Linked issue

<!-- Fixes #... -->

## Checklist

- [ ] `swift build && swift test` passes.
- [ ] Behavior changes come with tests.
- [ ] Mount/quit-cleanup changes passed one launch → quit → relaunch round on a
      macOS VM: no leftover sub-mounts, no stray `sshfs`/FUSE-T helper, autoConnect
      reconnects after relaunch.
- [ ] Read-only connections were verified separately (helper command line has `-r`).
- [ ] Documentation updated: `docs/phase-2-app.md` §3/§4 status and §5.x pitfalls,
      `docs/maintenance.md` §3 invariants.
- [ ] New UI strings added to both `Resources/en.lproj` and
      `Resources/zh-Hans.lproj`.
- [ ] Exactly one `type/*` label is set, and the PR title reads as a
      user-facing sentence (it becomes the CHANGELOG entry at release time).
- [ ] Commit messages are in English and contain no `Co-Authored-By` or generator
      signature.

## Verification output

<!-- Paste the relevant test/VM output. Do not include passwords or private keys. -->
