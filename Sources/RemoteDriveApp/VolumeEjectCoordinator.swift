import DiskArbitration
import Foundation
import RemoteDriveCore

/// Answers DiskArbitration's unmount/eject approval questions for the
/// RemoteDrive volume.
///
/// Without this, ejecting the volume from the Finder fails with the generic
/// "the disk couldn't be ejected because it is in use" error: the parent volume
/// cannot unmount while sshfs sub-mounts live inside it. Instead the request is
/// denied with a message the Finder displays, and the app is asked to
/// disconnect everything, so the user's second attempt succeeds.
///
/// The coordinator never touches the mount point with a filesystem call: it
/// only reads the mount table (`getmntinfo`) and the disk description.
final class VolumeEjectCoordinator {
    private let queue = DispatchQueue(label: "com.remotedrive.eject-approval")
    private let lock = NSLock()
    private var session: DASession?
    private var active = false
    private var lastRequest = Date.distantPast

    /// Called on the main queue when an eject request found live mounts.
    var onEjectRequested: (() -> Void)?

    func start() {
        lock.lock()
        defer { lock.unlock() }
        guard session == nil else {
            active = true
            return
        }
        guard let session = DASessionCreate(kCFAllocatorDefault) else { return }
        self.session = session
        DASessionSetDispatchQueue(session, queue)

        // The coordinator lives as long as the app, so an unretained context is
        // safe. The callbacks are never unregistered; `stop()` disables them
        // instead, which also keeps the quit helper's own detach approval
        // unaffected.
        let context = Unmanaged.passUnretained(self).toOpaque()
        DARegisterDiskUnmountApprovalCallback(
            session,
            nil,
            volumeEjectUnmountApproval,
            context
        )
        DARegisterDiskEjectApprovalCallback(
            session,
            nil,
            volumeEjectEjectApproval,
            context
        )
        // Deliberately no description-changed callback: it would run on the
        // same serial queue as the approvals, and calling into
        // diskarbitrationd from it while an approval is waiting on this queue
        // deadlocks the unmount (observed as a `diskutil unmount` that never
        // returns). The volume-ready flag is refreshed from the mount table in
        // the app's health loop instead.
        active = true
    }

    /// Stops answering requests. Must run before the quit helper tries to
    /// detach the volume, otherwise the helper's own detach would be denied
    /// while the last sub-mounts are still going away.
    func stop() {
        lock.lock()
        active = false
        onEjectRequested = nil
        lock.unlock()
    }

    fileprivate func decide(_ disk: DADisk) -> Unmanaged<DADissenter>? {
        lock.lock()
        let isActive = active
        lock.unlock()
        guard isActive, let path = Self.volumePath(disk) else { return nil }

        let root = RemoteDrivePaths.volumeRoot.path
        let submounts = MountTable.mountedPaths(under: root).count
        switch VolumeEjectPolicy.decide(
            requestedPath: path,
            volumeRoot: root,
            submountCount: submounts
        ) {
        case .approve:
            return nil
        case .dissent(let message):
            // A single Finder eject can produce several approval questions;
            // disconnect once, not once per callback.
            lock.lock()
            let shouldNotify = Date().timeIntervalSince(lastRequest) > 3
            if shouldNotify {
                lastRequest = Date()
            }
            let handler = onEjectRequested
            lock.unlock()
            if shouldNotify, let handler {
                DispatchQueue.main.async { handler() }
            }
            let dissenter = DADissenterCreate(
                kCFAllocatorDefault,
                DAReturn(kDAReturnBusy),
                message as CFString
            )
            return Unmanaged.passRetained(dissenter)
        }
    }

    /// Reads the volume path out of the disk description. Uses
    /// `CFURLCopyFileSystemPath` because `URL(fileURLWithPath:)` would `stat`
    /// the path.
    private static func volumePath(_ disk: DADisk) -> String? {
        guard let description = DADiskCopyDescription(disk) as? [String: Any],
              let value = description[kDADiskDescriptionVolumePathKey as String]
        else { return nil }
        let url = value as! CFURL
        guard let path = CFURLCopyFileSystemPath(url, .cfurlposixPathStyle) else {
            return nil
        }
        return path as String
    }
}

private func volumeEjectUnmountApproval(
    disk: DADisk,
    context: UnsafeMutableRawPointer?
) -> Unmanaged<DADissenter>? {
    guard let context else { return nil }
    return Unmanaged<VolumeEjectCoordinator>
        .fromOpaque(context)
        .takeUnretainedValue()
        .decide(disk)
}

private func volumeEjectEjectApproval(
    disk: DADisk,
    context: UnsafeMutableRawPointer?
) -> Unmanaged<DADissenter>? {
    guard let context else { return nil }
    return Unmanaged<VolumeEjectCoordinator>
        .fromOpaque(context)
        .takeUnretainedValue()
        .decide(disk)
}
