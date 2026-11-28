import Darwin
import Foundation

public enum CleanupService {
    public static func isProcessRunning(_ pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        if kill(pid, 0) == 0 {
            return true
        }
        return errno == EPERM
    }

    @discardableResult
    public static func terminate(
        pid: Int32,
        signal: Int32 = SIGTERM,
        wait seconds: TimeInterval
    ) -> Bool {
        guard isProcessRunning(pid) else { return true }
        _ = kill(pid, signal)
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if !isProcessRunning(pid) {
                return true
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return !isProcessRunning(pid)
    }

    /// SIGTERM first; only use SIGKILL if sshfs does not exit. Never SIGKILL
    /// the go-nfsv4 helper directly: that leaves a stale NFS mount.
    @discardableResult
    public static func terminateSSHFS(pid: Int32, wait seconds: TimeInterval = 5) -> Bool {
        if terminate(pid: pid, signal: SIGTERM, wait: seconds) {
            return true
        }
        return terminate(pid: pid, signal: SIGKILL, wait: 2)
    }

    /// Finds the go-nfsv4 helper belonging to a FUSE-T sshfs volume.
    public static func findHelperPID(volname: String) -> Int32? {
        guard let result = try? ProcessRunner.run(
            executable: RemoteDrivePaths.ps,
            arguments: ["-axo", "pid=,command="],
            timeout: 10
        ), result.succeeded else {
            return nil
        }

        for line in result.stdout.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let parts = trimmed.split(
                maxSplits: 1,
                whereSeparator: \.isWhitespace
            )
            guard parts.count == 2,
                  let pid = Int32(parts[0])
            else { continue }
            let command = String(parts[1])
            guard isHelperCommand(command, volname: volname) else { continue }
            return pid
        }
        return nil
    }

    /// True when `command` is the FUSE-T helper process for `volname`.
    /// The helper takes `--volname <name>` plus per-mount flags such as `-r`
    /// (read-only) before `--dontbrowse=true`, so the volume name must be
    /// matched as a token, not as part of a fixed substring.
    static func isHelperCommand(_ command: String, volname: String) -> Bool {
        command.contains("go-nfsv4")
            && command.contains("--dontbrowse=true")
            && hasArgument(command, name: "--volname", value: volname)
    }

    /// True when `command` contains `--option value` with `value` as a whole
    /// token (`--volname home` must not match `--volname home.host`).
    private static func hasArgument(_ command: String, name: String, value: String) -> Bool {
        let needle = "\(name) \(value)"
        var searchRange = command.startIndex..<command.endIndex
        while let found = command.range(of: needle, range: searchRange) {
            let end = found.upperBound
            if end == command.endIndex || command[end].isWhitespace {
                return true
            }
            searchRange = end..<command.endIndex
        }
        return false
    }

    public static func terminateHelper(volname: String) {
        guard let pid = findHelperPID(volname: volname) else { return }
        if !terminate(pid: pid, signal: SIGTERM, wait: 2) {
            _ = terminate(pid: pid, signal: SIGKILL, wait: 1)
        }
    }

    /// Terminates a ControlMaster that still runs for `socketPath` even when
    /// its socket file is gone. Such a master is otherwise unreachable: the
    /// socket was the only way to send it `-O exit`.
    @discardableResult
    public static func terminateStaleMasters(socketPath: String) -> Int {
        terminateMasters { $0.contains(socketPath) }
    }

    /// Sweeps every ControlMaster whose socket lives under `directory`. Used at
    /// quit, where a mount may have started a master without reaching the point
    /// where a run-state file exists.
    @discardableResult
    public static func terminateMasters(under directory: String) -> Int {
        terminateMasters { $0.contains(directory) }
    }

    private static func terminateMasters(matching predicate: (String) -> Bool) -> Int {
        guard let result = try? ProcessRunner.run(
            executable: RemoteDrivePaths.ps,
            arguments: ["-axo", "pid=,command="],
            timeout: 10
        ), result.succeeded else {
            return 0
        }

        var terminated = 0
        for line in result.stdout.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let parts = trimmed.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard parts.count == 2,
                  let pid = Int32(parts[0]),
                  pid != getpid()
            else { continue }
            let command = String(parts[1])
            guard command.hasPrefix("/usr/bin/ssh "),
                  command.contains(" -M "),
                  predicate(command)
            else { continue }
            if terminate(pid: pid, signal: SIGTERM, wait: 2) {
                terminated += 1
            } else if terminate(pid: pid, signal: SIGKILL, wait: 1) {
                terminated += 1
            }
        }
        return terminated
    }

    /// Parent pid of `pid`, used to tell an app's own sshfs (still parented by
    /// that app) from one whose app has exited (reparented to launchd).
    public static func parentPID(of pid: Int32) -> Int32? {
        guard let result = try? ProcessRunner.run(
            executable: RemoteDrivePaths.ps,
            arguments: ["-o", "ppid=", "-p", "\(pid)"],
            timeout: 10
        ), result.succeeded else {
            return nil
        }
        return Int32(result.stdout.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Finds the sshfs process mounted at `mountPoint`, for mounts that have no
    /// run-state file (an app that quit mid-mount leaves one).
    public static func findSSHFSPID(mountPoint: String) -> Int32? {
        guard let result = try? ProcessRunner.run(
            executable: RemoteDrivePaths.ps,
            arguments: ["-axo", "pid=,command="],
            timeout: 10
        ), result.succeeded else {
            return nil
        }
        for line in result.stdout.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let parts = trimmed.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard parts.count == 2,
                  let pid = Int32(parts[0]),
                  pid != getpid()
            else { continue }
            let command = String(parts[1])
            guard command.contains("sshfs"),
                  command.contains(mountPoint)
            else { continue }
            return pid
        }
        return nil
    }

    /// Last-resort unmount for a stale FUSE-T NFS mount. In Phase 0 this
    /// succeeded as the logged-in user, while `diskutil unmount force` could
    /// block in an uninterruptible wait.
    @discardableResult
    public static func forceUnmount(
        _ mountPoint: String,
        timeout: TimeInterval = 15
    ) -> Bool {
        guard let result = try? ProcessRunner.run(
            executable: RemoteDrivePaths.umount,
            arguments: ["-f", mountPoint],
            timeout: timeout
        ) else {
            return false
        }
        return result.succeeded || !MountTable.isMounted(mountPoint)
    }

    /// Last error text produced by a failed `umount`, for diagnostics.
    /// Written on the calling thread; read after the call returns.
    public private(set) nonisolated(unsafe) static var lastUnmountOutput = ""

    /// Starts `umount -f` without waiting for it, then polls the mount table.
    /// A synchronous wait is unreliable here: FUSE-T's umount can sit in the
    /// kernel for a long time even though the unmount completes shortly after,
    /// and killing it on timeout leaves the mount behind.
    ///
    /// When `umount` refuses (a dead FUSE-T mount answers `EPERM` to this
    /// process while the same command works from a terminal), the unmount is
    /// retried through DiskArbitration.
    @discardableResult
    public static func forceUnmountAndWait(
        _ mountPoint: String,
        timeout: TimeInterval = 6
    ) -> Bool {
        if userForceUnmountAndWait(mountPoint, timeout: timeout) {
            return true
        }
        let attempt = DiskArbitrationUnmount.unmount(mountPoint, timeout: 8)
        if attempt.cleared {
            lastUnmountOutput = ""
        } else if !attempt.detail.isEmpty {
            lastUnmountOutput += "；DiskArbitration: \(attempt.detail)"
        }
        return attempt.cleared
    }

    @discardableResult
    private static func userForceUnmountAndWait(
        _ mountPoint: String,
        timeout: TimeInterval
    ) -> Bool {
        if !MountTable.isMounted(mountPoint) {
            return true
        }
        lastUnmountOutput = ""

        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "remotedrive-umount-\(getpid())-\(UUID().uuidString).log",
                isDirectory: false
            )
        FileManager.default.createFile(atPath: outputURL.path, contents: nil)
        let outputHandle = try? FileHandle(forWritingTo: outputURL)
        defer {
            try? outputHandle?.close()
            try? FileManager.default.removeItem(at: outputURL)
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: RemoteDrivePaths.umount)
        process.arguments = ["-f", mountPoint]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = outputHandle ?? FileHandle.nullDevice
        process.standardError = outputHandle ?? FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            lastUnmountOutput = "无法启动 umount: \(error.localizedDescription)"
            return false
        }

        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if !MountTable.isMounted(mountPoint) {
                return true
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        let stillRunning = process.isRunning
        if stillRunning {
            kill(process.processIdentifier, SIGKILL)
        } else {
            lastUnmountOutput = "umount 退出码 \(process.terminationStatus)"
        }
        if MountTable.isMounted(mountPoint) {
            var detail = stillRunning
                ? "umount 在 \(Int(timeout))s 内未返回"
                : lastUnmountOutput
            if let data = try? Data(contentsOf: outputURL), !data.isEmpty {
                detail += ": " + String(decoding: data, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
            lastUnmountOutput = detail
            return false
        }
        return true
    }

    public static func removeMountPointIfEmpty(_ mountPoint: String) {
        guard !MountTable.isMounted(mountPoint) else { return }
        // `rmdir(2)` reports ENOTEMPTY without reading the directory. Listing a
        // dead FUSE mount with FileManager blocks forever, which used to hang
        // the teardown helper (a leftover `.DS_Store` can keep the directory;
        // that is harmless, the directory is reused on the next mount).
        rmdir(mountPoint)
    }

    public static func waitForUnmount(
        _ mountPoint: String,
        timeout: TimeInterval
    ) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if !MountTable.isMounted(mountPoint) {
                return true
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return !MountTable.isMounted(mountPoint)
    }
}
