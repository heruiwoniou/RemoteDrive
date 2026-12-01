import Foundation

/// Protocol-aware lifecycle decisions for a mounted connection.
///
/// The app's periodic health check and exit monitor need the same answer for
/// every protocol, but the evidence differs: the SSH family has an sshfs
/// process and a ControlMaster, while native WebDAV/FTP mounts are only a
/// mount-table entry. Keeping the decision here makes it testable without the
/// UI, and keeps `ssh -O check` out of the native path.
public enum MountHealth {
    public enum Decision: Equatable {
        /// The backend is still there. Only the SSH family may probe its
        /// ControlMaster after this point.
        case healthy
        /// The backend process (SSH family) or the mount-table entry (native)
        /// disappeared. Report `reason` and schedule a reconnect.
        case reconnect(reason: String)
    }

    /// `backendRunning` is `MountEngine.isRunning`: the sshfs process for the
    /// SSH family, the mount-table entry for WebDAV/FTP. A native mount has no
    /// master to check, so a healthy verdict ends the check for it.
    public static func evaluate(
        connection: Connection,
        backendRunning: Bool
    ) -> Decision {
        guard backendRunning else {
            return .reconnect(reason: disconnectReason(for: connection))
        }
        return .healthy
    }

    /// Status text for a mounted connection whose backend disappeared while
    /// the app was running.
    public static func disconnectReason(for connection: Connection) -> String {
        if connection.protocolKind.isNative {
            return localized(
                "连接已断开（%@ 挂载已消失）",
                connection.protocolKind.displayName
            )
        }
        return localized("连接已断开（sshfs 已退出）")
    }

    /// Status text after `MountEngine.waitUntilExit()` reports the end of a
    /// session. Native backends poll the mount table, so their reason names
    /// the protocol instead of an sshfs exit code.
    public static func sessionEndReason(
        connection: Connection,
        status: Int32,
        log: String
    ) -> String {
        let base: String
        if connection.protocolKind.isNative {
            base = localized(
                "连接已断开（%@ 挂载已消失）",
                connection.protocolKind.displayName
            )
        } else {
            base = localized("连接已断开（sshfs 退出码 %lld）", status)
        }
        let line = log
            .split(whereSeparator: \.isNewline)
            .map { String($0).trimmingCharacters(in: .whitespaces) }
            .last { !$0.isEmpty }
        guard let line, !line.isEmpty, line.count <= 160 else { return base }
        return "\(base)：\(line)"
    }
}
