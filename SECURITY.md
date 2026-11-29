# Security Policy

## Supported versions

RemoteDrive is currently a developer preview. Only the latest release and the
`main` branch receive security fixes.

| Version | Supported |
|---|---|
| 0.3.x (preview) | Yes |
| Older | No |

## Reporting a vulnerability

Please do **not** open a public issue for a security problem.

- Use GitHub private vulnerability reporting:
  <https://github.com/heruiwoniou/RemoteDrive/security/advisories/new>
- Include the affected version (`RemoteDrive` → Settings, or the DMG name), the
  macOS version, reproduction steps, and the impact you expect.
- If the report involves logs, review them first. RemoteDrive's Copy
  Diagnostics report redacts credential-looking values, but it still contains
  host names, paths and recent `ssh -v` output. Never attach real passwords or
  private keys.

You will get an acknowledgement as soon as possible; this is a volunteer
project, so response times are best effort.

## Scope

In scope:

- Credential handling (Keychain, askpass helper, `0600` secret files) and any
  path that could leak a password into logs or diagnostics.
- Privilege boundaries: the app must never request root or change TCC.
- Command/option injection through connection names, hosts, remote paths or
  `~/.ssh/config` aliases.
- Unsafe handling of mount paths (operations that could hang on a dead mount
  or touch a foreign volume).

Out of scope:

- Vulnerabilities in FUSE-T, `sshfs`, OpenSSH or macOS itself; report those
  upstream.
- Attacks that require an already-compromised local account or physical access.
- The absence of notarization in preview builds (a known limitation, not a
  vulnerability).

## Security-relevant design notes

- Passwords for signed builds live in the login Keychain; ad-hoc builds use
  `0600` files under `~/Library/Application Support/RemoteDrive/secrets/`.
- No telemetry, no network access except SSH to the configured hosts.
- Host keys are verified against `~/.remotedrive/known_hosts`; in
  `~/.ssh/config` alias mode the user's own `known_hosts` applies.
- Diagnostics redact `<key>=<value>` pairs for password/secret/token-like keys
  and strip `ssh://user:password@` URLs.
