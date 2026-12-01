import Foundation

/// Brings the on-disk run state back in line with the kernel after a crash,
/// and performs the actual unmount work when the app quits.
///
/// Only the mount table and process table are consulted: touching a stale
/// FUSE mount with filesystem APIs blocks forever, so reconciliation never
/// stats a mount point.
public enum StaleStateReconciler {
    /// How long a native NetFS mount gets before teardown gives up.
    ///
    /// `NetFSMountURLAsync`'s completion can lag a usable mount by ~90 s
    /// (docs/phase-4-spike.md), and until it arrives `umount -f` reports EBUSY.
    /// A quit right after a native mount appears must therefore keep retrying
    /// well past the short SSH/FUSE-T budget, or it leaves the sub-mount and
    /// the volume behind.
    static let nativeUnmountRetrySeconds: TimeInterval = 120

    /// The watchdog `remotedrive-unmount` runs under. Native states are
    /// unmounted one after another, each with `nativeUnmountRetrySeconds`, so a
    /// fixed budget would kill the helper mid-sweep when two native mounts turn
    /// unmountable at staggered times (issue #27). The base covers the SSH/FUSE
    /// work plus the first native budget; every additional native state adds
    /// its own budget.
    public static func helperWatchdogSeconds(nativeStateCount: Int) -> TimeInterval {
        let extraNative = max(0, nativeStateCount - 1)
        return 180 + nativeUnmountRetrySeconds * Double(extraNative)
    }

    public struct Report: Sendable {
        public var removedStates: [String] = []
        public var unmounted: [String] = []
        public var kept: [String] = []
        public var failures: [String] = []
        public var masterSweeps = 0
        public var detachedVolume = false
        /// A callback asked us to stop (a newer app instance took over).
        public var aborted = false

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
    ///   - abortCheck: polled before every destructive step. The quit helper
    ///     uses it to stop as soon as a newer app instance starts, otherwise the
    ///     teardown would unmount the mounts that instance just created and
    ///     detach the volume under it.
    @discardableResult
    public static func reconcile(
        force: Bool = false,
        detachVolume: Bool = false,
        retrySeconds: TimeInterval = 12,
        protectSupervisorPID: Int32? = nil,
        abortCheck: (() -> Bool)? = nil
    ) -> Report {
        var report = Report()
        let states = (try? RunStateStore.loadAll()) ?? []
        var unresolved: Set<String> = []

        for state in states {
            if abortCheck?() == true {
                report.aborted = true
                break
            }
            if let protected = protectSupervisorPID, state.supervisorPID == protected {
                report.kept.append(state.name)
                continue
            }
            let alive = isStateAlive(state)
            if alive, !force {
                report.kept.append(state.name)
                continue
            }

            if alive, let pid = state.sshfsPID {
                _ = CleanupService.terminateSSHFS(pid: pid, wait: 3)
            }
            if isSSHFamily(state) {
                CleanupService.terminateHelper(volname: state.name)
                if let socketPath = state.socketPath {
                    CleanupService.terminateStaleMasters(socketPath: socketPath)
                    try? FileManager.default.removeItem(atPath: socketPath)
                }
                try? FileManager.default.removeItem(
                    atPath: RemoteDrivePaths.askpassSocket(for: state.name).path
                )
            }

            var cleared = true
            if MountTable.isMounted(state.mountPoint) {
                if unmountWithRetries(
                    state.mountPoint,
                    seconds: unmountRetrySeconds(
                        for: state,
                        requested: retrySeconds
                    )
                ) {
                    report.unmounted.append(state.mountPoint)
                } else {
                    // Keep the state file: it is the only record that ties this
                    // mount point to a connection, and the next launch must try
                    // again instead of treating the mount as an orphan.
                    cleared = false
                    unresolved.insert(MountTable.standardizedPath(state.mountPoint))
                    report.failures.append(
                        "无法卸载残留挂载: \(state.mountPoint)（\(CleanupService.lastUnmountOutput)）"
                    )
                }
            }

            if cleared {
                RunStateStore.remove(name: state.name)
                CleanupService.removeMountPointIfEmpty(state.mountPoint)
                report.removedStates.append(state.name)
            } else {
                report.kept.append(state.name)
            }
        }

        // Mounts under the volume that no state file claims are leftovers from
        // an earlier crash, an app that quit mid-mount, or an older build.
        // A state still owned by a live app (either because we are not forcing,
        // or because it belongs to a newer instance) is not a leftover.
        let known = protectedMountPaths(
            entryStates: states,
            protectedSupervisorPID: protectSupervisorPID,
            force: force
        )
        let volume = MountTable.standardizedPath(RemoteDrivePaths.volumeRoot.path) + "/"
        for entry in MountTable.entries() {
            if abortCheck?() == true {
                report.aborted = true
                break
            }
            let path = MountTable.standardizedPath(entry.mountPoint)
            guard path.hasPrefix(volume),
                  !known.contains(path),
                  !unresolved.contains(path)
            else { continue }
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
            // A FUSE-T helper that outlived its sshfs keeps the dead mount
            // around, and `umount` on such a mount fails with EPERM. The
            // helper's volume name is the mount point's last component.
            CleanupService.terminateHelper(
                volname: (path as NSString).lastPathComponent
            )
            if unmountWithRetries(
                entry.mountPoint,
                seconds: unmountRetrySeconds(
                    forFileSystemType: entry.fileSystemType,
                    mountedFrom: entry.mountedFrom,
                    hasSSHFSOwner: owner != nil,
                    requested: retrySeconds
                )
            ) {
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
            if abortCheck?() == true {
                report.aborted = true
            } else {
                let removedMasters = CleanupService.terminateMasters(
                    under: RemoteDrivePaths.runDirectory.path
                )
                if removedMasters > 0 {
                    report.masterSweeps = removedMasters
                }
                // Their sockets are dead now. A quit in the middle of a mount can
                // leave one behind, and the next launch would otherwise report a
                // leftover socket in the run directory.
                removeStaleSockets()
            }
        }

        if detachVolume {
            if report.aborted || abortCheck?() == true {
                report.aborted = true
            } else {
                let remaining = MountTable.mountedPaths(
                    under: RemoteDrivePaths.volumeRoot.path
                )
                if remaining.isEmpty {
                    report.detachedVolume = (try? SparsebundleManager().detach()) != nil
                } else {
                    report.failures.append(
                        "仍有挂载，未 detach 卷: \(remaining.joined(separator: ", "))"
                    )
                }
            }
        }

        return report
    }

    /// Clears one leftover mount point without touching any other connection.
    /// Used by the app when a connect fails with `staleMount`, so the user does
    /// not have to run a cleanup command by hand.
    ///
    /// - Parameter protectSupervisorPID: pid of the calling app. Its own states,
    ///   and states owned by another live app instance, are left alone.
    /// - Returns: `true` when the mount point is free afterwards.
    @discardableResult
    public static func clearLeftoverMount(
        _ mountPoint: String,
        retrySeconds: TimeInterval = 20,
        protectSupervisorPID: Int32? = nil
    ) -> Bool {
        let target = MountTable.standardizedPath(mountPoint)
        var matched: [RunState] = []

        for state in (try? RunStateStore.loadAll()) ?? [] {
            guard MountTable.standardizedPath(state.mountPoint) == target else { continue }
            if let supervisor = state.supervisorPID,
               supervisor != protectSupervisorPID,
               CleanupService.isProcessRunning(supervisor) {
                // Another live instance still owns this mount (quit and
                // relaunch overlapped); its teardown will handle it.
                return !MountTable.isMounted(mountPoint)
            }
            matched.append(state)
            if let pid = state.sshfsPID, CleanupService.isProcessRunning(pid) {
                _ = CleanupService.terminateSSHFS(pid: pid, wait: 3)
            }
            if isSSHFamily(state) {
                if let socketPath = state.socketPath {
                    CleanupService.terminateStaleMasters(socketPath: socketPath)
                    try? FileManager.default.removeItem(atPath: socketPath)
                }
                try? FileManager.default.removeItem(
                    atPath: RemoteDrivePaths.askpassSocket(for: state.name).path
                )
            }
        }

        if let pid = CleanupService.findSSHFSPID(mountPoint: mountPoint) {
            _ = CleanupService.terminateSSHFS(pid: pid, wait: 3)
        }
        CleanupService.terminateHelper(
            volname: (target as NSString).lastPathComponent
        )

        // A native run state means the mount can still be inside NetFS's
        // ~90-second window where `umount` is refused; give the retry the same
        // budget `reconcile` uses, or the targeted recovery gives up while the
        // mount is still coming up.
        let budget = matched.reduce(retrySeconds) { current, state in
            max(current, unmountRetrySeconds(for: state, requested: retrySeconds))
        }
        let cleared = !MountTable.isMounted(mountPoint)
            || unmountWithRetries(mountPoint, seconds: budget)
        if cleared {
            for state in matched {
                RunStateStore.remove(name: state.name)
            }
            CleanupService.removeMountPointIfEmpty(mountPoint)
        }
        return cleared
    }

    /// Mount points the orphan sweep must leave alone. Starts from the states
    /// read at `reconcile` entry, then re-reads the run-state directory
    /// immediately before the sweep: a mount created while reconciliation was
    /// running has no sshfs owner to find, so only its fresh state file proves
    /// it is not an orphan.
    static func protectedMountPaths(
        entryStates: [RunState],
        protectedSupervisorPID: Int32?,
        force: Bool
    ) -> Set<String> {
        var paths = Set(
            entryStates
                .filter { state in
                    if let protected = protectedSupervisorPID,
                       state.supervisorPID == protected {
                        return true
                    }
                    return !force && isStateAlive(state)
                }
                .map { MountTable.standardizedPath($0.mountPoint) }
        )

        // Re-read rather than extending the entry snapshot: a newer state may
        // have appeared after the loop above started. Native states have no
        // sshfs pid, so a live supervisor (or a live owner backed by a mount
        // table entry) is the evidence that protects them.
        for state in (try? RunStateStore.loadAll()) ?? [] {
            if let protected = protectedSupervisorPID,
               state.supervisorPID == protected {
                paths.insert(MountTable.standardizedPath(state.mountPoint))
                continue
            }
            if let supervisor = state.supervisorPID,
               CleanupService.isProcessRunning(supervisor) {
                paths.insert(MountTable.standardizedPath(state.mountPoint))
                continue
            }
            if MountTable.isMounted(state.mountPoint),
               let pid = state.sshfsPID,
               CleanupService.isProcessRunning(pid) {
                paths.insert(MountTable.standardizedPath(state.mountPoint))
            }
        }
        return paths
    }

    /// The retry budget for one mount. Native NetFS mounts get a longer one:
    /// until the async mount request completes (~90 s after the mount appears)
    /// the kernel refuses `umount` with EBUSY.
    static func unmountRetrySeconds(
        for state: RunState,
        requested: TimeInterval
    ) -> TimeInterval {
        isSSHFamily(state) ? requested : max(requested, nativeUnmountRetrySeconds)
    }

    /// Same budget for an orphan mount, which has no state file to name its
    /// protocol. NetFS WebDAV reports fstype `webdav`, but NetFS FTP reports
    /// `nfs` — the same type FUSE-T's sshfs sub-mounts use (see
    /// `docs/phase-4-spike.md` §4.2). So the mount source discriminates FTP:
    /// it is mounted from an `ftp://` URL, and it is only treated as native
    /// when no sshfs owner claims it.
    static func unmountRetrySeconds(
        forFileSystemType fileSystemType: String,
        mountedFrom: String,
        hasSSHFSOwner: Bool,
        requested: TimeInterval
    ) -> TimeInterval {
        let isNative = fileSystemType == "webdav"
            || (!hasSSHFSOwner && mountedFrom.hasPrefix("ftp://"))
        return isNative ? max(requested, nativeUnmountRetrySeconds) : requested
    }

    /// Only SSH-family mounts start sshfs, a ControlMaster and an askpass
    /// socket. Native mounts have no FUSE-T helper or control socket to clean.
    private static func isSSHFamily(_ state: RunState) -> Bool {
        state.protocolKind == .ssh || state.protocolKind == .sftp
    }

    /// Whether the state still describes a live mount. SSH-family mounts have
    /// an sshfs process; native mounts have none, so their supervisor process
    /// and the mount table are the evidence. Without this a live WebDAV mount
    /// would look stale, and `cleanup` or a relaunch would tear it down.
    private static func isStateAlive(_ state: RunState) -> Bool {
        if let pid = state.sshfsPID {
            return CleanupService.isProcessRunning(pid)
        }
        let supervisorAlive = state.supervisorPID.map(CleanupService.isProcessRunning) ?? false
        return supervisorAlive && MountTable.isMounted(state.mountPoint)
    }

    /// Removes `.sock` files (ControlMaster and askpass sockets) left in the run
    /// directory. Only safe when no newer app instance is running, because its
    /// live sockets live there too.
    private static func removeStaleSockets() {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(
            atPath: RemoteDrivePaths.runDirectory.path
        ) else { return }
        for name in names where name.hasSuffix(".sock") {
            try? fm.removeItem(
                atPath: RemoteDrivePaths.runDirectory
                    .appendingPathComponent(name)
                    .path
            )
        }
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
