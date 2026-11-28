import Foundation

/// Brings the on-disk run state back in line with the kernel after a crash,
/// and performs the actual unmount work when the app quits.
///
/// Only the mount table and process table are consulted: touching a stale
/// FUSE mount with filesystem APIs blocks forever, so reconciliation never
/// stats a mount point.
public enum StaleStateReconciler {
    public struct Report: Sendable {
        public var removedStates: [String] = []
        public var unmounted: [String] = []
        public var kept: [String] = []
        public var failures: [String] = []
        public var masterSweeps = 0
        public var detachedVolume = false

        public var isEmpty: Bool {
            removedStates.isEmpty && unmounted.isEmpty && failures.isEmpty
        }
    }

    /// - Parameters:
    ///   - force: also tear down states whose sshfs process is still alive
    ///     (used when the app quits with connections mounted).
    ///   - detachVolume: detach the sparsebundle once no sub-mounts remain.
    ///   - retrySeconds: how long to keep retrying `umount -f` per mount.
    ///   - protectSupervisorPID: pid of a *newer* app instance. Its connections
    ///     and mounts are left alone, so quitting and immediately relaunching
    ///     does not kill the fresh instance's mounts.
    @discardableResult
    public static func reconcile(
        force: Bool = false,
        detachVolume: Bool = false,
        retrySeconds: TimeInterval = 12,
        protectSupervisorPID: Int32? = nil
    ) -> Report {
        var report = Report()
        let states = (try? RunStateStore.loadAll()) ?? []

        for state in states {
            if let protected = protectSupervisorPID, state.supervisorPID == protected {
                report.kept.append(state.name)
                continue
            }
            let alive = state.sshfsPID.map(CleanupService.isProcessRunning) ?? false
            if alive, !force {
                report.kept.append(state.name)
                continue
            }

            if alive, let pid = state.sshfsPID {
                _ = CleanupService.terminateSSHFS(pid: pid, wait: 3)
            }
            CleanupService.terminateHelper(volname: state.name)
            CleanupService.terminateStaleMasters(socketPath: state.socketPath)
            try? FileManager.default.removeItem(atPath: state.socketPath)
            try? FileManager.default.removeItem(
                atPath: RemoteDrivePaths.askpassSocket(for: state.name).path
            )

            if MountTable.isMounted(state.mountPoint) {
                if unmountWithRetries(state.mountPoint, seconds: retrySeconds) {
                    report.unmounted.append(state.mountPoint)
                } else {
                    report.failures.append(
                        "无法卸载残留挂载: \(state.mountPoint)（\(CleanupService.lastUnmountOutput)）"
                    )
                }
            }

            RunStateStore.remove(name: state.name)
            CleanupService.removeMountPointIfEmpty(state.mountPoint)
            report.removedStates.append(state.name)
        }

        // Mounts under the volume that no state file claims are leftovers from
        // an earlier crash, an app that quit mid-mount, or an older build.
        // A state still owned by a live app (either because we are not forcing,
        // or because it belongs to a newer instance) is not a leftover.
        let known = Set(
            states
                .filter { state in
                    if let protected = protectSupervisorPID,
                       state.supervisorPID == protected {
                        return true
                    }
                    return !force && (state.sshfsPID.map(CleanupService.isProcessRunning) ?? false)
                }
                .map { MountTable.standardizedPath($0.mountPoint) }
        )
        let volume = MountTable.standardizedPath(RemoteDrivePaths.volumeRoot.path) + "/"
        for entry in MountTable.entries() {
            let path = MountTable.standardizedPath(entry.mountPoint)
            guard path.hasPrefix(volume), !known.contains(path) else { continue }
            let owner = CleanupService.findSSHFSPID(mountPoint: entry.mountPoint)
            if let protected = protectSupervisorPID, let owner,
               CleanupService.parentPID(of: owner) == protected {
                // sshfs spawned by the newer instance: it may not have written
                // its run state yet.
                report.kept.append(entry.mountPoint)
                continue
            }
            if force, let owner {
                _ = CleanupService.terminateSSHFS(pid: owner, wait: 3)
            }
            if unmountWithRetries(entry.mountPoint, seconds: retrySeconds) {
                report.unmounted.append(entry.mountPoint)
            } else {
                report.failures.append(
                    "无法卸载孤儿挂载: \(entry.mountPoint)（\(CleanupService.lastUnmountOutput)）"
                )
            }
        }

        // A mount that never reached its run-state file can still have started
        // its ControlMaster. Skip the sweep when a newer instance shares the
        // run directory: its masters live there too.
        if force, protectSupervisorPID == nil {
            let removedMasters = CleanupService.terminateMasters(
                under: RemoteDrivePaths.runDirectory.path
            )
            if removedMasters > 0 {
                report.masterSweeps = removedMasters
            }
        }

        if detachVolume {
            let remaining = MountTable.mountedPaths(under: RemoteDrivePaths.volumeRoot.path)
            if remaining.isEmpty {
                report.detachedVolume = (try? SparsebundleManager().detach()) != nil
            } else {
                report.failures.append("仍有挂载，未 detach 卷: \(remaining.joined(separator: ", "))")
            }
        }

        return report
    }

    private static func unmountWithRetries(
        _ mountPoint: String,
        seconds: TimeInterval
    ) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if !MountTable.isMounted(mountPoint) {
                return true
            }
            if CleanupService.forceUnmountAndWait(mountPoint, timeout: 5) {
                return true
            }
            Thread.sleep(forTimeInterval: 1)
        }
        return !MountTable.isMounted(mountPoint)
    }
}
