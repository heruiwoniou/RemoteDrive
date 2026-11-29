import Darwin
import Foundation

/// Inspects a mount-point directory without ever reading it.
///
/// A FUSE-T mount that has died can disappear from `getmntinfo` while the
/// kernel still routes lookups for its directory to the dead filesystem. The
/// first `open`/`readdir` on that path then blocks forever, which used to wedge
/// the mount thread at "Preparing disk image…" until the app was killed.
/// `rmdir(2)` does not take that path and still reports `ENOTEMPTY` for a
/// non-empty directory, so it is the only probe used here. It also removes the
/// dead, empty directory, so the caller can recreate a fresh one.
///
/// Every probe runs on a background queue with a timeout: a blocked kernel
/// call leaks that worker but can never wedge the mounting thread, and a
/// second probe for the same path is refused while the first is still stuck.
public enum MountPointProbe {
    public enum Outcome: Equatable, Sendable {
        /// The directory is absent, or was empty and has been removed. The
        /// caller must create it (mode 0700) before mounting.
        case ready
        /// The directory still contains entries other than Finder droppings.
        case nonEmpty
        /// The path is still mounted, or the probe could not complete.
        case blocked
    }

    private static let lock = NSLock()
    private static var inFlight: Set<String> = []

    public static func inspect(_ path: String, timeout: TimeInterval = 3) -> Outcome {
        // Mounted means the path is in use, even if it is a stale mount the
        // caller should clean up; do not touch it from this process.
        if MountTable.isMounted(path) { return .blocked }

        lock.lock()
        let isNew = inFlight.insert(path).inserted
        lock.unlock()
        guard isNew else { return .blocked }

        let box = OutcomeBox()
        let finished = DispatchSemaphore(value: 0)
        // A dedicated thread rather than the global queue: under heavy load
        // (CI runners, a busy app) a `.utility` worker can be scheduled later
        // than the timeout, which turns a healthy mount point into a false
        // "blocked" and strands the connection.
        let worker = Thread {
            let result = probe(path)
            box.outcome = result
            Self.lock.lock()
            Self.inFlight.remove(path)
            Self.lock.unlock()
            finished.signal()
        }
        worker.name = "RemoteDrive.mountPointProbe"
        worker.stackSize = 128 * 1024
        worker.start()
        guard finished.wait(timeout: .now() + timeout) == .success else {
            return .blocked
        }
        return box.outcome
    }

    private final class OutcomeBox: @unchecked Sendable {
        var outcome: Outcome = .blocked
    }

    private static func probe(_ path: String) -> Outcome {
        if rmdir(path) == 0 { return .ready }
        switch errno {
        case ENOENT:
            return .ready
        case ENOTEMPTY:
            // Finder can drop these into an otherwise empty mount point; the
            // previous readdir-based check ignored them, so keep doing that.
            _ = unlink(path + "/.DS_Store")
            _ = rmdir(path + "/.fseventsd")
            if rmdir(path) == 0 { return .ready }
            return errno == ENOENT ? .ready : .nonEmpty
        default:
            return .blocked
        }
    }
}
