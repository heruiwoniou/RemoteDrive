# Privacy Policy

[English](PRIVACY.md) | [简体中文](PRIVACY.zh-CN.md)

RemoteDrive is a local macOS app. It has no account system, no analytics and no
telemetry, and it does not send data to the project maintainers.

## What RemoteDrive stores on your Mac

- **Connection settings**: `~/Library/Application Support/RemoteDrive/connections.json`
  (name, host, port, user, remote path, options). No passwords.
- **Passwords**: the login Keychain (`com.remotedrive.password`) for signed builds. Ad-hoc
  development builds use `0600` files under
  `~/Library/Application Support/RemoteDrive/secrets/`, because their signature
  changes on every build.
- **Host keys**: `~/.remotedrive/known_hosts`, used to detect changed host keys.
- **Runtime state**: `~/.remotedrive/run/` (sockets, per-connection JSON, app
  PID) while connections are active.
- **Logs**: `~/Library/Logs/RemoteDrive/` (ssh/sshfs output, `unmount.log`,
  diagnostics reports). Rotated; diagnostics are `0600`.
- **Preferences**: `UserDefaults` for `com.remotedrive.app` (launch behavior,
  default connection options).

Nothing above leaves the Mac unless you copy it yourself (for example by
sharing a diagnostics report or a log).

## Network access

RemoteDrive connects only to:

- the SSH hosts you configure, using the system `ssh` and FUSE-T's `sshfs`;
- `~/.ssh/config` aliases you choose.

There is no update check and no other outbound traffic in this version. If a
manual update check is added later, it will be documented here before release.

## Diagnostics

"Copy Diagnostics" builds a plain-text support report (versions, mount table,
connection metadata, recent log tails) and redacts credential-looking values.
It does **not** remove host names, user names, paths, or `ssh -v` output. Review
a report before sharing it publicly.

## Your controls

- Delete a connection in the app to remove its settings; delete the Keychain
  item (or the `secrets/` file for ad-hoc builds) to remove its password.
- Quit the app to stop all mounts; the sparsebundle stays on disk.
- The uninstaller (`Uninstall RemoteDrive.command` in the DMG,
  `Scripts/uninstall.sh` in a checkout) removes the app, login item, logs and
  runtime sockets; `--purge` also deletes connections, secrets, host keys and
  the sparsebundle.

## Contact

Privacy questions: open an issue at
<https://github.com/heruiwoniou/RemoteDrive/issues> (do not include secrets) or
use the security contact in [SECURITY.md](SECURITY.md).
