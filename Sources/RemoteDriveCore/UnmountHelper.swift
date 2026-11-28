import Darwin
import Foundation

/// Quit-time teardown.
///
/// Unmounting a FUSE-T sshfs mount from inside the app is not reliable:
/// `umount -f` issued by the app can sit in the kernel for tens of seconds,
/// while the same command issued by another process clears the mount in under
/// a second. So on quit the app stops its own work and hands the teardown to a
/// detached `remotedrive-unmount` process, which also outlives it.
public enum UnmountHelper {
    /// Starts the helper in its own session. Returns false if it could not be
    /// started, in which case the caller should clean up in-process.
    @discardableResult
    public static func launchDetached(
        parentPID: Int32 = getpid(),
        detachVolume: Bool = true
    ) -> Bool {
        let path = RemoteDrivePaths.unmountHelper
        guard FileManager.default.isExecutableFile(atPath: path) else {
            return false
        }
        var arguments = ["--all", "--parent-pid", "\(parentPID)", "--delay", "0.2"]
        if detachVolume {
            arguments.append("--detach")
        }
        return spawnDetached(path: path, arguments: arguments)
    }

    static func spawnDetached(path: String, arguments: [String]) -> Bool {
        var fileActions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&fileActions) == 0 else { return false }
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        posix_spawn_file_actions_addopen(&fileActions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&fileActions, 1, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addopen(&fileActions, 2, "/dev/null", O_WRONLY, 0)

        // Deliberately *not* POSIX_SPAWN_SETSID: a process that leaves the
        // app's session loses the ability to unmount the app's FUSE-T mounts
        // (`umount -f` then fails with EPERM). The helper is still an
        // independent process, so it outlives the app.
        var attributes: posix_spawnattr_t?
        guard posix_spawnattr_init(&attributes) == 0 else { return false }
        defer { posix_spawnattr_destroy(&attributes) }

        var argv: [UnsafeMutablePointer<CChar>?] = ([path] + arguments).map { strdup($0) }
        argv.append(nil)
        defer {
            for pointer in argv where pointer != nil {
                free(pointer)
            }
        }

        var pid = pid_t()
        let result = posix_spawn(
            &pid,
            path,
            &fileActions,
            &attributes,
            argv,
            environ
        )
        return result == 0
    }
}

/// The app records its pid so the quit-time helper can avoid tearing down a
/// volume that a newly launched instance already owns.
public enum AppInstance {
    public static func recordCurrentPID() {
        try? RemoteDrivePaths.ensureDirectories()
        let data = Data("\(getpid())\n".utf8)
        try? data.write(to: RemoteDrivePaths.appPIDFile, options: .atomic)
    }

    public static func recordedPID() -> Int32? {
        guard let data = try? Data(contentsOf: RemoteDrivePaths.appPIDFile),
              let text = String(data: data, encoding: .utf8)
        else {
            return nil
        }
        return Int32(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    public static func clearPID(ifMatching pid: Int32) {
        guard recordedPID() == pid else { return }
        try? FileManager.default.removeItem(atPath: RemoteDrivePaths.appPIDFile.path)
    }
}
