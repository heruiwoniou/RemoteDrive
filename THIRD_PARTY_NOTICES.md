# Third-Party Notices

RemoteDrive itself is licensed under the MIT License (see `LICENSE`). It uses
the following third-party software at runtime. None of these components are
bundled in this repository or in the release DMG; the app expects them to be
installed on the Mac separately.

## FUSE-T

- Purpose: userspace filesystem backend that lets `sshfs` mount without a
  kernel extension.
- License: commercial license from the FUSE-T authors. Free for personal,
  non-commercial use; commercial distribution requires a commercial license.
- Website: <https://www.fuse-t.org/>
- RemoteDrive does not link against or redistribute FUSE-T. The app only
  launches `sshfs` and passes FUSE-T mount options to it.

## sshfs

- Purpose: mounts a remote directory over SFTP.
- License: GNU General Public License v2.0 (GPL-2.0).
- Source: <https://github.com/libfuse/sshfs>
- RemoteDrive does not bundle or redistribute the `sshfs` binary. It executes
  the copy installed on the user's Mac (`/usr/local/bin/sshfs`). Distributing
  sshfs together with a proprietary application has GPL implications; keep it
  a separate, user-installed dependency unless the whole distribution is
  GPL-compatible.

## OpenSSH

- Purpose: authentication, `ControlMaster` connection sharing, and host-key
  verification.
- License: OpenSSH is provided by macOS (`/usr/bin/ssh`); see Apple's notices.
- RemoteDrive executes the system binary and does not redistribute it.

## Apple frameworks

AppKit, SwiftUI, DiskArbitration, Network, Security and related frameworks are
provided by macOS and are used under the macOS SDK license.
