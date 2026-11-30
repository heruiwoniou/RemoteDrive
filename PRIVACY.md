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
- **Update check state**: `update.lastCheck` (the time of the last successful
  check) and `update.notifiedTag` (the last version announced) in
  `UserDefaults`. Neither contains host or connection data.

Nothing above leaves the Mac unless you copy it yourself (for example by
sharing a diagnostics report or a log).

## Network access

RemoteDrive connects only to:

- the SSH hosts you configure, using the system `ssh` and FUSE-T's `sshfs`;
- `~/.ssh/config` aliases you choose;
- the GitHub Releases API (`api.github.com`) when it checks for updates, and
  when the setup page looks up the latest FUSE-T or sshfs installer;
- the hosts GitHub redirects installer downloads to (`github.com`,
  `release-assets.githubusercontent.com`, `objects.githubusercontent.com`),
  only when you click **Download and Install** on the setup page.

Automatic update checks run at most once a day when enabled (the default), and
also whenever you choose **Check for Updates**. The request carries a
`User-Agent` with the app version and your IP address, which GitHub sees for any
HTTPS request. It contains no account, device identifier, connection data or
usage data. The answer only lists release tags and page links; RemoteDrive opens
the release page in your browser, and it never downloads or installs an update
by itself. Turn automatic checks off in Settings → General.

The guided install downloads an official installer only when you ask for it. The
request carries the same `User-Agent` and your IP address, and nothing else;
RemoteDrive does not upload the package anywhere and runs it only through
Apple's Installer, which asks for the administrator password.

No other outbound traffic exists in this version.

## Diagnostics

"Copy Diagnostics" builds a plain-text support report (versions, mount table,
connection metadata, recent log tails) and redacts credential-looking values.
It does **not** remove host names, user names, paths, or `ssh -v` output. Review
a report before sharing it publicly.

## Your controls

- Delete a connection in the app to remove its settings; delete the Keychain
  item (or the `secrets/` file for ad-hoc builds) to remove its password.
- Quit the app to stop all mounts; the sparsebundle stays on disk.
- Turn off **Automatically check for updates** in Settings → General to stop
  the daily GitHub request.
- The uninstaller (`Uninstall RemoteDrive.command` in the DMG,
  `Scripts/uninstall.sh` in a checkout) removes the app, login item, logs and
  runtime sockets; `--purge` also deletes connections, secrets, host keys and
  the sparsebundle.

## Contact

Privacy questions: open an issue at
<https://github.com/heruiwoniou/RemoteDrive/issues> (do not include secrets) or
use the security contact in [SECURITY.md](SECURITY.md).
