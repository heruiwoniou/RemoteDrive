import Foundation
import Testing
@testable import RemoteDriveCore

@Suite("Stale mount cleanup")
struct StaleStateReconcilerTests {
    /// A path that is not mounted is already "cleared": the targeted cleanup
    /// must return right away instead of blocking in `umount`.
    @Test func unmountedPathNeedsNoCleanup() {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("remotedrive-not-mounted-\(UUID().uuidString)")
            .path
        #expect(
            StaleStateReconciler.clearLeftoverMount(
                path,
                retrySeconds: 0,
                protectSupervisorPID: getpid()
            )
        )
    }

    /// A native mount created while the orphan sweep is running has no sshfs
    /// owner to protect it. Its fresh run-state file, written after the entry
    /// snapshot, is the only evidence it is not an orphan.
    @Test func aNativeStateCreatedAfterTheEntrySnapshotSurvivesTheSweep() throws {
        try RemoteDriveTestEnvironment.withTemporaryHome { _ in
            try RemoteDrivePaths.ensureDirectories()
            // The snapshot `reconcile` takes at entry knows about nothing.
            let entryStates = try RunStateStore.loadAll()
            #expect(entryStates.isEmpty)

            let fresh = RunState(
                name: "fresh-dav",
                host: "example.com",
                port: 443,
                username: "me",
                remotePath: "/dav",
                mountPoint: RemoteDrivePaths.mountPoint(for: "fresh-dav").path,
                socketPath: nil,
                sshfsPID: nil,
                supervisorPID: getpid(),
                protocolKind: .webdav
            )
            try RunStateStore.save(fresh)

            let known = StaleStateReconciler.protectedMountPaths(
                entryStates: entryStates,
                protectedSupervisorPID: nil,
                force: true
            )
            #expect(
                known.contains(
                    MountTable.standardizedPath(fresh.mountPoint)
                )
            )
        }
    }

    /// NetFS can take about 90 seconds after the mount appears before its
    /// async request finishes, and until then `umount -f` reports EBUSY. A
    /// forced quit right after a native mount must keep retrying past the
    /// short SSH/FUSE-T budget.
    @Test func nativeMountsGetALongerUnmountBudget() {
        func state(_ kind: ConnectionProtocol) -> RunState {
            RunState(
                name: "budget-\(kind.rawValue)",
                host: "example.com",
                port: 443,
                username: "me",
                remotePath: "/",
                mountPoint: "/Volumes/RemoteDrive/budget-\(kind.rawValue)",
                socketPath: nil,
                sshfsPID: nil,
                supervisorPID: getpid(),
                protocolKind: kind
            )
        }

        for kind in [ConnectionProtocol.webdav, .ftp] {
            #expect(
                StaleStateReconciler.unmountRetrySeconds(
                    for: state(kind),
                    requested: 20
                ) == StaleStateReconciler.nativeUnmountRetrySeconds
            )
        }
        #expect(
            StaleStateReconciler.unmountRetrySeconds(
                for: state(.ssh),
                requested: 20
            ) == 20
        )
        #expect(
            StaleStateReconciler.unmountRetrySeconds(
                forFileSystemType: "webdav",
                mountedFrom: "http://127.0.0.1:8080/",
                hasSSHFSOwner: false,
                requested: 20
            ) == StaleStateReconciler.nativeUnmountRetrySeconds
        )
        // NetFS FTP reports fstype `nfs` (the same type as a FUSE-T sshfs
        // sub-mount), so the `ftp://` mount source with no sshfs owner is the
        // discriminator — not a literal "ftp" fstype, which macOS never emits.
        #expect(
            StaleStateReconciler.unmountRetrySeconds(
                forFileSystemType: "nfs",
                mountedFrom: "ftp://127.0.0.1:2121/",
                hasSSHFSOwner: false,
                requested: 20
            ) == StaleStateReconciler.nativeUnmountRetrySeconds
        )
        // FUSE-T's sshfs sub-mount is also nfs and must keep the short budget.
        #expect(
            StaleStateReconciler.unmountRetrySeconds(
                forFileSystemType: "nfs",
                mountedFrom: "fuse-t:/budget",
                hasSSHFSOwner: false,
                requested: 20
            ) == 20
        )
        // An sshfs owner means it is not an orphan native mount.
        #expect(
            StaleStateReconciler.unmountRetrySeconds(
                forFileSystemType: "nfs",
                mountedFrom: "ftp://127.0.0.1:2121/",
                hasSSHFSOwner: true,
                requested: 20
            ) == 20
        )
    }

    /// Native mounts are unmounted one after another, each with its own
    /// 120-second budget, while the helper's watchdog is fixed. Two native
    /// mounts that turn unmountable at staggered times could outlive it
    /// (issue #27), so the watchdog must grow with the number of native states.
    @Test func theHelperWatchdogCoversEveryNativeUnmountBudget() {
        #expect(StaleStateReconciler.helperWatchdogSeconds(nativeStateCount: 0) == 180)
        #expect(StaleStateReconciler.helperWatchdogSeconds(nativeStateCount: 1) == 180)
        #expect(
            StaleStateReconciler.helperWatchdogSeconds(nativeStateCount: 2)
                == 180 + StaleStateReconciler.nativeUnmountRetrySeconds
        )
        #expect(
            StaleStateReconciler.helperWatchdogSeconds(nativeStateCount: 3)
                == 180 + 2 * StaleStateReconciler.nativeUnmountRetrySeconds
        )
    }
}
