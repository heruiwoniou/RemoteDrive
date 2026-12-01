import DiskArbitration
import Foundation

/// Unmounts a volume through DiskArbitration.
///
/// A dead FUSE-T mount (its sshfs and helper are gone) refuses a user-level
/// `umount -f` with `EPERM` from inside the app, while the same command from a
/// terminal succeeds. DiskArbitration performs the unmount in
/// `diskarbitrationd`, which has the privileges the app lacks, and it is the
/// same mechanism the Finder uses to eject a volume.
///
/// Nothing here may touch the mount point with a filesystem call: `lstat` on a
/// dead FUSE mount blocks forever. The work therefore runs on its own thread
/// and the caller waits with a timeout.
enum DiskArbitrationUnmount {
    struct Attempt {
        let cleared: Bool
        let detail: String
    }

    private static let lock = NSLock()
    /// Mount points whose unmount thread is still blocked in the kernel. A
    /// second attempt would only leak another stuck thread.
    private static var pending: Set<String> = []

    static func unmount(_ mountPoint: String, timeout: TimeInterval = 8) -> Attempt {
        guard MountTable.isMounted(mountPoint) else {
            return Attempt(cleared: true, detail: "not mounted")
        }

        lock.lock()
        if pending.contains(mountPoint) {
            lock.unlock()
            return Attempt(cleared: false, detail: "previous attempt still blocked")
        }
        pending.insert(mountPoint)
        lock.unlock()

        let context = UnmountContext()
        let thread = Thread {
            performUnmount(mountPoint, context: context)
            Self.lock.lock()
            Self.pending.remove(mountPoint)
            Self.lock.unlock()
            context.finished.signal()
        }
        thread.stackSize = 512 * 1024
        thread.start()

        let finished = context.finished.wait(timeout: .now() + timeout) == .success
        let cleared = !MountTable.isMounted(mountPoint)
        guard finished else {
            return Attempt(cleared: cleared, detail: "timeout after \(Int(timeout))s")
        }
        if let failure = context.failure {
            return Attempt(cleared: cleared, detail: failure)
        }
        return Attempt(
            cleared: cleared,
            detail: context.status == 0
                ? "status 0"
                : "status \(statusText(context.status))"
        )
    }

    /// Runs on a dedicated thread; may block in the kernel forever.
    private static func performUnmount(_ mountPoint: String, context: UnmountContext) {
        guard let session = DASessionCreate(kCFAllocatorDefault) else {
            context.failure = "no DASession"
            return
        }
        // Build the URL without Foundation's `URL(fileURLWithPath:)`: it calls
        // `lstat` on the path, and on a dead FUSE mount that syscall blocks
        // forever.
        guard let url = CFURLCreateWithFileSystemPath(
            kCFAllocatorDefault,
            mountPoint as CFString,
            .cfurlposixPathStyle,
            false
        ) else {
            context.failure = "no CFURL for \(mountPoint)"
            return
        }
        DASessionSetDispatchQueue(session, DispatchQueue(label: "com.remotedrive.da"))

        guard let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, url) else {
            context.failure = "no DADisk for \(mountPoint)"
            return
        }
        DADiskUnmount(
            disk,
            DADiskUnmountOptions(kDADiskUnmountOptionForce),
            { _, dissenter, rawContext in
                guard let rawContext else { return }
                // The callback can arrive long after `unmount` returned (a
                // NetFS unmount waited ~90 s on the VM), so the context is
                // passed retained and released here. Passing it unretained
                // crashed the helper with EXC_BAD_ACCESS when the callback
                // outlived the 8 s caller timeout.
                let context = Unmanaged<UnmountContext>
                    .fromOpaque(rawContext)
                    .takeRetainedValue()
                context.status = dissenter.map { DADissenterGetStatus($0) } ?? 0
                context.callbackDone.signal()
            },
            Unmanaged.passRetained(context).toOpaque()
        )
        // The thread (and the DA session) must outlive the request.
        _ = context.callbackDone.wait(timeout: .now() + 30)
    }

    private static func statusText(_ status: DAReturn) -> String {
        let raw = UInt32(bitPattern: status)
        let code = raw >> 16
        let subcode = raw & 0xFFFF
        return String(format: "0x%08x (0x%04x/0x%04x)", raw, code, subcode)
    }
}

/// Carries the DiskArbitration callback result back to the calling thread.
private final class UnmountContext: @unchecked Sendable {
    /// Signalled by the DiskArbitration callback.
    let callbackDone = DispatchSemaphore(value: 0)
    /// Signalled when the worker thread is done with everything.
    let finished = DispatchSemaphore(value: 0)
    var status: DAReturn = 0
    var failure: String?
}
