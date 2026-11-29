import Foundation

/// Answer to diskarbitrationd's "may I unmount this volume?" question.
public enum EjectDecision: Equatable, Sendable {
    case approve
    case dissent(message: String)
}

/// Decides whether an unmount/eject request for the RemoteDrive volume can be
/// approved.
///
/// The parent volume cannot unmount while sshfs sub-mounts live inside it, and
/// the Finder only reports "the disk couldn't be ejected because it is in
/// use". Instead, the app denies the request with an explanation and
/// disconnects every connection; the user's next eject attempt then succeeds.
public enum VolumeEjectPolicy {
    public static func decide(
        requestedPath: String?,
        volumeRoot: String,
        submountCount: Int
    ) -> EjectDecision {
        guard let requestedPath, !requestedPath.isEmpty,
              MountTable.standardizedPath(requestedPath)
                  == MountTable.standardizedPath(volumeRoot)
        else { return .approve }

        guard submountCount > 0 else { return .approve }

        return .dissent(
            message: localized(
                "RemoteDrive 还有 %lld 个连接，正在自动断开；请几秒后再次弹出。",
                submountCount
            )
        )
    }
}
