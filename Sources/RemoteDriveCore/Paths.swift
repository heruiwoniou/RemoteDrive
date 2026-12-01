import Foundation

/// Filesystem locations and external tool paths used by RemoteDrive.
///
/// `REMOTEDRIVE_HOME` and `REMOTEDRIVE_VOLUME_ROOT` exist so integration tests
/// can run without touching the real Application Support directory or the real
/// `/Volumes/RemoteDrive` mount point.
public enum RemoteDrivePaths {
    public static var appSupport: URL {
        if let override = ProcessInfo.processInfo.environment["REMOTEDRIVE_HOME"],
           !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        let base = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Library/Application Support", isDirectory: true)
        return base.appendingPathComponent("RemoteDrive", isDirectory: true)
    }

    public static var volumeRoot: URL {
        if let override = ProcessInfo.processInfo.environment["REMOTEDRIVE_VOLUME_ROOT"],
           !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return URL(fileURLWithPath: "/Volumes/RemoteDrive", isDirectory: true)
    }

    /// Runtime files (sockets, known_hosts, pid/state files) live in a path
    /// without spaces. OpenSSH's `-o Option=value` parser and FUSE-T's option
    /// parser both mishandle values containing spaces, so putting these under
    /// "Application Support" is not safe.
    public static var runtimeRoot: URL {
        if let override = ProcessInfo.processInfo.environment["REMOTEDRIVE_RUNTIME"],
           !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            .appendingPathComponent(".remotedrive", isDirectory: true)
    }

    public static var sparsebundle: URL {
        appSupport.appendingPathComponent("RemoteDrive.sparsebundle", isDirectory: true)
    }

    public static var connectionsFile: URL {
        appSupport.appendingPathComponent("connections.json", isDirectory: false)
    }

    public static var knownHosts: URL {
        runtimeRoot.appendingPathComponent("known_hosts", isDirectory: false)
    }

    public static var runDirectory: URL {
        runtimeRoot.appendingPathComponent("run", isDirectory: true)
    }

    public static var logsDirectory: URL {
        URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            .appendingPathComponent("Library/Logs/RemoteDrive", isDirectory: true)
    }

    /// Downloaded installer packages waiting to be handed to `Installer`.
    /// It is a cache: the app may delete older files at any time, and a failed
    /// install never leaves anything behind.
    public static var dependencyCacheDirectory: URL {
        URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            .appendingPathComponent(
                "Library/Caches/com.remotedrive.app/fuse-t",
                isDirectory: true
            )
    }

    public static var askpassSocket: URL {
        runDirectory.appendingPathComponent("askpass.sock", isDirectory: false)
    }

    /// One socket per connection: ssh may ask for a secret again after a
    /// reconnect, and a shared socket would let a stale helper answer with a
    /// different connection's secret.
    public static func askpassSocket(for name: String) -> URL {
        runDirectory.appendingPathComponent(
            "askpass-\(ConnectionName.sanitize(name)).sock",
            isDirectory: false
        )
    }

    /// Path to the RemoteDriveAskpass helper that OpenSSH execs.
    /// Inside an app bundle it sits next to the main executable; for the CLI
    /// it is the sibling SwiftPM build product.
    public static var askpassHelper: String {
        if let override = ProcessInfo.processInfo.environment["REMOTEDRIVE_ASKPASS_HELPER"],
           !override.isEmpty {
            return override
        }
        let bundleURL = Bundle.main.bundleURL
        if bundleURL.pathExtension == "app" {
            return bundleURL
                .appendingPathComponent("Contents/MacOS/remotedrive-askpass")
                .path
        }
        if let executable = Bundle.main.executableURL?.resolvingSymlinksInPath() {
            let sibling = executable
                .deletingLastPathComponent()
                .appendingPathComponent("remotedrive-askpass")
                .path
            if FileManager.default.isExecutableFile(atPath: sibling) {
                return sibling
            }
        }
        return "/usr/local/bin/remotedrive-askpass"
    }

    /// Records the running app's pid so the quit-time helper can tell whether a
    /// newer instance has already taken over the volume.
    public static var appPIDFile: URL {
        runDirectory.appendingPathComponent("app.pid", isDirectory: false)
    }

    /// Path to the `remotedrive-unmount` helper that finishes teardown after
    /// the app quits. Resolved the same way as the askpass helper.
    public static var unmountHelper: String {
        if let override = ProcessInfo.processInfo.environment["REMOTEDRIVE_UNMOUNT_HELPER"],
           !override.isEmpty {
            return override
        }
        let bundleURL = Bundle.main.bundleURL
        if bundleURL.pathExtension == "app" {
            return bundleURL
                .appendingPathComponent("Contents/MacOS/remotedrive-unmount")
                .path
        }
        if let executable = Bundle.main.executableURL?.resolvingSymlinksInPath() {
            let sibling = executable
                .deletingLastPathComponent()
                .appendingPathComponent("remotedrive-unmount")
                .path
            if FileManager.default.isExecutableFile(atPath: sibling) {
                return sibling
            }
        }
        return "/usr/local/bin/remotedrive-unmount"
    }

    public static func mountPoint(for name: String) -> URL {
        volumeRoot.appendingPathComponent(ConnectionName.sanitize(name), isDirectory: true)
    }

    public static func runStateFile(for name: String) -> URL {
        runDirectory.appendingPathComponent(
            "\(ConnectionName.sanitize(name)).json",
            isDirectory: false
        )
    }

    public static func masterSocket(for name: String) -> URL {
        runDirectory.appendingPathComponent(
            "\(ConnectionName.sanitize(name)).sock",
            isDirectory: false
        )
    }

    public static func sshfsLog(for name: String) -> URL {
        logsDirectory.appendingPathComponent(
            "\(ConnectionName.sanitize(name))-sshfs.log",
            isDirectory: false
        )
    }

    /// Log of the native WebDAV mount attempt (NetFS status, never credentials).
    /// `directory` lets Diagnostics read a test fixture instead of the real
    /// log directory.
    public static func webdavLog(
        for name: String,
        directory: URL = logsDirectory
    ) -> URL {
        directory.appendingPathComponent(
            "\(ConnectionName.sanitize(name))-webdav.log",
            isDirectory: false
        )
    }

    /// Log of the native FTP mount attempt (NetFS status, never credentials).
    public static func ftpLog(
        for name: String,
        directory: URL = logsDirectory
    ) -> URL {
        directory.appendingPathComponent(
            "\(ConnectionName.sanitize(name))-ftp.log",
            isDirectory: false
        )
    }

    public static func masterLog(for name: String) -> URL {
        logsDirectory.appendingPathComponent(
            "\(ConnectionName.sanitize(name))-master.log",
            isDirectory: false
        )
    }

    // External tools. FUSE-T's installer puts sshfs in /usr/local/bin.
    public static var sshfs: String {
        ProcessInfo.processInfo.environment["REMOTEDRIVE_SSHFS"] ?? "/usr/local/bin/sshfs"
    }

    public static let ssh = "/usr/bin/ssh"
    public static let sshKeyscan = "/usr/bin/ssh-keyscan"
    public static let sshKeygen = "/usr/bin/ssh-keygen"
    public static let hdiutil = "/usr/bin/hdiutil"
    public static let umount = "/sbin/umount"
    public static let pgrep = "/usr/bin/pgrep"
    public static let ps = "/bin/ps"

    /// Creates Application Support, run, and log directories with 0700.
    public static func ensureDirectories() throws {
        let fm = FileManager.default
        for directory in [appSupport, runtimeRoot, runDirectory, logsDirectory] {
            try fm.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
    }
}
