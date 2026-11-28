import Foundation
import os

public struct SSHFSSessionConfiguration: Sendable {
    public var connectionName: String
    public var host: String
    public var port: Int
    public var username: String
    /// Host alias from `~/.ssh/config`; replaces `user@host` as the sshfs
    /// destination so the config file supplies host, user, port and proxy.
    public var sshConfigAlias: String?
    public var remotePath: String
    public var mountPoint: String
    public var controlPath: String
    public var knownHostsPath: String
    public var sshfsPath: String
    public var readOnly: Bool
    public var reconnect: Bool
    public var serverAliveInterval: Int
    public var serverAliveCountMax: Int
    public var logPath: String
    public var extraOptions: [String]

    public init(
        connectionName: String,
        host: String,
        port: Int = 22,
        username: String,
        sshConfigAlias: String? = nil,
        remotePath: String,
        mountPoint: String,
        controlPath: String,
        knownHostsPath: String,
        sshfsPath: String = RemoteDrivePaths.sshfs,
        readOnly: Bool = false,
        reconnect: Bool = true,
        serverAliveInterval: Int = 15,
        serverAliveCountMax: Int = 3,
        logPath: String,
        extraOptions: [String] = []
    ) {
        self.connectionName = connectionName
        self.host = host
        self.port = port
        self.username = username
        self.sshConfigAlias = sshConfigAlias
        self.remotePath = remotePath
        self.mountPoint = mountPoint
        self.controlPath = controlPath
        self.knownHostsPath = knownHostsPath
        self.sshfsPath = sshfsPath
        self.readOnly = readOnly
        self.reconnect = reconnect
        self.serverAliveInterval = serverAliveInterval
        self.serverAliveCountMax = serverAliveCountMax
        self.logPath = logPath
        self.extraOptions = extraOptions
    }
}

public enum SSHFSSessionError: Error, CustomStringConvertible {
    case sshfsMissing(String)
    case mountPointNotDirectory(String)
    case mountPointNotEmpty(String)
    case launchFailed(String)
    case invalidRuntimePath(String)
    case exitedBeforeMount(status: Int32, output: String)
    case mountTimeout(String)

    public var description: String {
        switch self {
        case .sshfsMissing(let path):
            return "找不到 sshfs: \(path)。请先安装 FUSE-T 和 fuse-t-sshfs。"
        case .mountPointNotDirectory(let path):
            return "挂载点不是目录: \(path)"
        case .mountPointNotEmpty(let path):
            return "挂载点非空，拒绝覆盖: \(path)"
        case .launchFailed(let detail):
            return "启动 sshfs 失败: \(detail)"
        case .invalidRuntimePath(let path):
            return "运行时路径不能包含空格（OpenSSH/FUSE 选项解析限制）: \(path)"
        case .exitedBeforeMount(let status, let output):
            return "sshfs 在挂载完成前退出（status \(status)）: \(output)"
        case .mountTimeout(let path):
            return "sshfs 在超时时间内没有挂载到 \(path)"
        }
    }
}

public final class SSHFSSession {
    public let configuration: SSHFSSessionConfiguration

    private var process: Process?
    private var logHandle: FileHandle?

    public init(configuration: SSHFSSessionConfiguration) {
        self.configuration = configuration
    }

    public var pid: Int32? {
        process?.processIdentifier
    }

    public var isRunning: Bool {
        process?.isRunning ?? false
    }

    public func mount(timeout: TimeInterval = 10) throws {
        guard FileManager.default.isExecutableFile(atPath: configuration.sshfsPath) else {
            throw SSHFSSessionError.sshfsMissing(configuration.sshfsPath)
        }
        for path in [configuration.controlPath, configuration.knownHostsPath] {
            if path.contains(where: { $0.isWhitespace }) {
                throw SSHFSSessionError.invalidRuntimePath(path)
            }
        }
        try prepareMountPoint()

        let logURL = URL(fileURLWithPath: configuration.logPath)
        try FileManager.default.createDirectory(
            at: logURL.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        FileManager.default.createFile(
            atPath: logURL.path,
            contents: nil,
            attributes: [.posixPermissions: 0o600]
        )
        let handle = try FileHandle(forWritingTo: logURL)
        try handle.truncate(atOffset: 0)
        logHandle = handle

        let process = Process()
        process.executableURL = URL(fileURLWithPath: configuration.sshfsPath)
        process.arguments = arguments()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = handle
        process.standardError = handle

        do {
            try process.run()
        } catch {
            throw SSHFSSessionError.launchFailed(error.localizedDescription)
        }
        self.process = process

        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if MountTable.isMounted(configuration.mountPoint) {
                return
            }
            if !process.isRunning {
                let output = readLog()
                throw SSHFSSessionError.exitedBeforeMount(
                    status: process.terminationStatus,
                    output: output
                )
            }
            Thread.sleep(forTimeInterval: 0.1)
        }

        let output = readLog()
        unmount()
        throw SSHFSSessionError.mountTimeout(
            "\(configuration.mountPoint)\n\(output)"
        )
    }

    /// Blocks until sshfs exits. Returns its termination status, or nil if no
    /// process was started.
    @discardableResult
    public func waitUntilExit() -> Int32? {
        guard let process else { return nil }
        process.waitUntilExit()
        return process.terminationStatus
    }

    private static let log = Logger(subsystem: "com.remotedrive", category: "mount")

    public func unmount(wait seconds: TimeInterval = 3) {
        let started = Date()
        Self.log.info("unmount start \(self.configuration.connectionName, privacy: .public)")
        defer {
            Self.log.info("unmount end \(self.configuration.connectionName, privacy: .public) in \(Date().timeIntervalSince(started), privacy: .public)s")
        }
        if let process, process.isRunning {
            Self.log.info("terminate sshfs \(process.processIdentifier, privacy: .public)")
            _ = CleanupService.terminateSSHFS(
                pid: process.processIdentifier,
                wait: seconds
            )
            // Do not wait on a process that survived SIGKILL: it is blocked in
            // an uninterruptible syscall and `waitUntilExit()` would hang.
            if !process.isRunning {
                process.waitUntilExit()
            }
        }

        Self.log.info("sshfs gone, stillMounted=\(MountTable.isMounted(self.configuration.mountPoint), privacy: .public)")
        CleanupService.terminateHelper(volname: configuration.connectionName)

        // FUSE-T occasionally leaves a dead mount behind right after sshfs
        // exits; a second `umount -f` usually clears it.
        if MountTable.isMounted(configuration.mountPoint) {
            for attempt in 0..<3 {
                let umountStarted = Date()
                if CleanupService.forceUnmountAndWait(configuration.mountPoint, timeout: 6) {
                    Self.log.info("umount attempt \(attempt, privacy: .public) cleared the mount in \(Date().timeIntervalSince(umountStarted), privacy: .public)s")
                    break
                }
                Self.log.error("umount attempt \(attempt, privacy: .public) failed after \(Date().timeIntervalSince(umountStarted), privacy: .public)s")
                if attempt < 2 {
                    Thread.sleep(forTimeInterval: 1)
                }
            }
        }

        try? logHandle?.close()
        logHandle = nil
        process = nil

        CleanupService.removeMountPointIfEmpty(configuration.mountPoint)
    }

    /// Quit path: stop sshfs and wait briefly for the mount to disappear, but
    /// never call `umount` here. Killing sshfs while the app is still alive
    /// makes FUSE-T drop the mount by itself within a few hundred milliseconds;
    /// once the app is gone the same mount can end up wedged.
    ///
    /// The FUSE-T helper is stopped explicitly: if it outlives sshfs it keeps
    /// the dead mount around, and a mount whose server is gone refuses
    /// `umount` with EPERM afterwards (see docs/phase-2-app.md §5.6).
    public func terminateForQuit(wait seconds: TimeInterval = 2) {
        if let process, process.isRunning {
            _ = CleanupService.terminateSSHFS(
                pid: process.processIdentifier,
                wait: seconds
            )
            if !process.isRunning {
                process.waitUntilExit()
            }
        }
        CleanupService.terminateHelper(volname: configuration.connectionName)
        _ = CleanupService.waitForUnmount(configuration.mountPoint, timeout: 2)

        try? logHandle?.close()
        logHandle = nil
        process = nil
    }

    // MARK: - Private

    private func arguments() -> [String] {
        let usingConfig = configuration.sshConfigAlias != nil
        var arguments: [String] = ["-f"]
        arguments += ["-o", "ControlPath=\(configuration.controlPath)"]
        arguments += ["-o", "ControlMaster=no"]
        arguments += ["-o", "BatchMode=yes"]
        arguments += ["-o", "StrictHostKeyChecking=yes"]
        // With an alias, ssh must read ~/.ssh/config and the user's own
        // known_hosts: ProxyJump targets and identities live there.
        if !usingConfig {
            arguments += ["-o", "UserKnownHostsFile=\(configuration.knownHostsPath)"]
        }
        arguments += ["-o", "nobrowse"]
        arguments += ["-o", "volname=\(configuration.connectionName)"]
        if configuration.reconnect {
            arguments += ["-o", "reconnect"]
        }
        arguments += ["-o", "ServerAliveInterval=\(configuration.serverAliveInterval)"]
        arguments += ["-o", "ServerAliveCountMax=\(configuration.serverAliveCountMax)"]
        if configuration.readOnly {
            arguments += ["-o", "ro"]
        }
        for option in configuration.extraOptions {
            arguments += ["-o", option]
        }
        let destination = configuration.sshConfigAlias
            ?? "\(configuration.username)@\(configuration.host)"
        arguments.append("\(destination):\(configuration.remotePath)")
        arguments.append(configuration.mountPoint)
        return arguments
    }

    private func prepareMountPoint() throws {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        if fm.fileExists(atPath: configuration.mountPoint, isDirectory: &isDirectory) {
            guard isDirectory.boolValue else {
                throw SSHFSSessionError.mountPointNotDirectory(configuration.mountPoint)
            }
            let contents = try fm.contentsOfDirectory(atPath: configuration.mountPoint)
            let meaningful = contents.filter {
                $0 != ".DS_Store" && $0 != ".fseventsd"
            }
            guard meaningful.isEmpty else {
                throw SSHFSSessionError.mountPointNotEmpty(configuration.mountPoint)
            }
        } else {
            try fm.createDirectory(
                atPath: configuration.mountPoint,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
    }

    private func readLog() -> String {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: configuration.logPath)),
              !data.isEmpty
        else {
            return ""
        }
        let text = String(decoding: data, as: UTF8.self)
        if text.count > 4000 {
            return String(text.suffix(4000))
        }
        return text
    }
}
