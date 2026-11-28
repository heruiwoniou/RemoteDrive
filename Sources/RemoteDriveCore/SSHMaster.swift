import Foundation

public struct AskpassConfiguration: Sendable {
    public let helperPath: String
    public let socketPath: String
    public let token: String

    public init(helperPath: String, socketPath: String, token: String) {
        self.helperPath = helperPath
        self.socketPath = socketPath
        self.token = token
    }
}

public struct SSHMasterConfiguration: Sendable {
    public var host: String
    public var port: Int
    public var username: String
    /// Host alias from `~/.ssh/config`. When set it replaces
    /// `user@host` as the destination and the config file supplies the real
    /// host, port, identity and proxy settings.
    public var sshConfigAlias: String?
    public var socketPath: String
    public var knownHostsPath: String
    public var auth: ConnectionAuth
    public var connectTimeout: Int
    public var serverAliveInterval: Int
    public var serverAliveCountMax: Int
    public var controlPersist: String
    public var askpass: AskpassConfiguration?
    public var extraOptions: [String]
    public var masterLogPath: String?

    public init(
        host: String,
        port: Int = 22,
        username: String,
        sshConfigAlias: String? = nil,
        socketPath: String,
        knownHostsPath: String,
        auth: ConnectionAuth,
        connectTimeout: Int = 10,
        serverAliveInterval: Int = 15,
        serverAliveCountMax: Int = 3,
        controlPersist: String = "yes",
        askpass: AskpassConfiguration? = nil,
        extraOptions: [String] = [],
        masterLogPath: String? = nil
    ) {
        self.host = host
        self.port = port
        self.username = username
        self.sshConfigAlias = sshConfigAlias
        self.socketPath = socketPath
        self.knownHostsPath = knownHostsPath
        self.auth = auth
        self.connectTimeout = connectTimeout
        self.serverAliveInterval = serverAliveInterval
        self.serverAliveCountMax = serverAliveCountMax
        self.controlPersist = controlPersist
        self.askpass = askpass
        self.extraOptions = extraOptions
        self.masterLogPath = masterLogPath
    }
}

public enum SSHMasterError: Error, CustomStringConvertible {
    case askpassRequired
    case startFailed(String)
    case masterNotRunning(String)
    case remotePathMissing(String)
    case remotePathNotWritable(String)
    case preflightFailed(String)

    public var description: String {
        switch self {
        case .askpassRequired:
            return "密码认证需要 askpass helper"
        case .startFailed(let detail):
            return "SSH 连接失败: \(detail)"
        case .masterNotRunning(let detail):
            return "SSH ControlMaster 没有运行: \(detail)"
        case .remotePathMissing(let path):
            return "远端目录不存在或不可访问: \(path)"
        case .remotePathNotWritable(let path):
            return "远端目录不可写: \(path)"
        case .preflightFailed(let detail):
            return "远端路径检查失败: \(detail)"
        }
    }
}

/// Establishes an authenticated SSH ControlMaster. sshfs later reuses this
/// connection via ControlPath, so sshfs never has to prompt for credentials.
public final class SSHMaster {
    public let configuration: SSHMasterConfiguration

    public init(configuration: SSHMasterConfiguration) {
        self.configuration = configuration
    }

    public var destination: String {
        configuration.sshConfigAlias ?? "\(configuration.username)@\(configuration.host)"
    }

    public func start() throws {
        if configuration.auth.kind == .password
            || configuration.auth.kind == .keyboardInteractive {
            guard configuration.askpass != nil else {
                throw SSHMasterError.askpassRequired
            }
        }

        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: configuration.socketPath).deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        // A master left over from an earlier run still holds the socket.
        // Ask it to exit first; deleting the socket file alone would orphan
        // the process with no way to reach it later.
        if check() {
            stop()
        }
        // A master whose socket file was deleted is unreachable via `-O exit`.
        CleanupService.terminateStaleMasters(socketPath: configuration.socketPath)
        try? FileManager.default.removeItem(atPath: configuration.socketPath)
        if let masterLogPath = configuration.masterLogPath {
            let logURL = URL(fileURLWithPath: masterLogPath)
            try? FileManager.default.createDirectory(
                at: logURL.deletingLastPathComponent(),
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try? FileManager.default.removeItem(at: logURL)
        }

        let result = try ProcessRunner.run(
            executable: RemoteDrivePaths.ssh,
            arguments: baseArguments(includingFork: true),
            environment: askpassEnvironment(),
            timeout: TimeInterval(configuration.connectTimeout + 20)
        )
        guard result.succeeded else {
            // With -E, ssh writes errors to the log file instead of stderr,
            // so combinedOutput alone would be empty.
            let detail = [result.combinedOutput, readLogTail()]
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            throw SSHMasterError.startFailed(
                detail.isEmpty ? "ssh 退出码 \(result.status)" : detail
            )
        }

        // `ssh -f` can return before the control socket is ready. Poll briefly
        // instead of failing on a race.
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if check() {
                return
            }
            Thread.sleep(forTimeInterval: 0.1)
        }

        stop()
        let detail = [result.combinedOutput, readLogTail()]
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        throw SSHMasterError.masterNotRunning(detail)
    }

    /// Returns true when `ssh -O check` reports a running master.
    public func check() -> Bool {
        guard let result = try? ProcessRunner.run(
            executable: RemoteDrivePaths.ssh,
            arguments: [
                "-S", configuration.socketPath,
                "-O", "check",
                destination
            ],
            timeout: 10
        ) else {
            return false
        }
        return result.succeeded
            && (result.stdout + result.stderr).contains("Master running")
    }

    /// Verifies that the remote directory exists (and optionally is writable)
    /// before sshfs is started. This avoids FUSE-T's hang on invalid paths.
    public func preflightDirectory(_ path: String, requireWritable: Bool) throws {
        let quoted = Self.shellQuote(path)
        // Distinguish "missing" from "not writable" so the UI can show an
        // accurate message instead of always blaming permissions.
        var command = "if [ ! -d \(quoted) ]; then echo RD_PATH_MISSING; "
        if requireWritable {
            command += "elif [ ! -w \(quoted) ]; then echo RD_PATH_NOT_WRITABLE; "
        }
        command += "else echo RD_PATH_OK; fi"

        let result = try ProcessRunner.run(
            executable: RemoteDrivePaths.ssh,
            arguments: [
                "-S", configuration.socketPath,
                "-o", "BatchMode=yes",
                destination,
                command
            ],
            timeout: 20
        )
        if result.stdout.contains("RD_PATH_OK") {
            return
        }
        if result.stdout.contains("RD_PATH_NOT_WRITABLE") {
            throw SSHMasterError.remotePathNotWritable(path)
        }
        if result.stdout.contains("RD_PATH_MISSING") {
            throw SSHMasterError.remotePathMissing(path)
        }
        throw SSHMasterError.preflightFailed(result.combinedOutput)
    }

    /// Returns the remote login's home directory. Used to expand `~/…` remote
    /// paths: sftp-server and our quoted preflight command do not expand `~`.
    public func remoteHomeDirectory() throws -> String {
        let result = try ProcessRunner.run(
            executable: RemoteDrivePaths.ssh,
            arguments: [
                "-S", configuration.socketPath,
                "-o", "BatchMode=yes",
                destination,
                "printf '%s' \"$HOME\""
            ],
            timeout: 20
        )
        let home = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard result.succeeded, home.hasPrefix("/") else {
            throw SSHMasterError.preflightFailed(
                result.combinedOutput.isEmpty ? "无法读取远端 $HOME" : result.combinedOutput
            )
        }
        return home
    }

    public func stop() {
        _ = try? ProcessRunner.run(
            executable: RemoteDrivePaths.ssh,
            arguments: [
                "-S", configuration.socketPath,
                "-O", "exit",
                destination
            ],
            timeout: 10
        )
        try? FileManager.default.removeItem(atPath: configuration.socketPath)
        CleanupService.terminateStaleMasters(socketPath: configuration.socketPath)
    }

    // MARK: - Command construction

    private func baseArguments(includingFork: Bool) -> [String] {
        let usingConfig = configuration.sshConfigAlias != nil
        var arguments: [String] = []
        if includingFork {
            arguments += ["-M", "-S", configuration.socketPath, "-N", "-f"]
        } else {
            arguments += ["-S", configuration.socketPath]
        }
        // With an ssh_config alias, host/port/user come from the config file;
        // passing them again would override it (and break ProxyJump, whose
        // target host is not the user@host we show in the UI).
        if !usingConfig {
            arguments += ["-p", String(configuration.port)]
        }
        arguments += ["-o", "ConnectTimeout=\(configuration.connectTimeout)"]
        arguments += ["-o", "ServerAliveInterval=\(configuration.serverAliveInterval)"]
        arguments += ["-o", "ServerAliveCountMax=\(configuration.serverAliveCountMax)"]
        arguments += ["-o", "ControlPersist=\(configuration.controlPersist)"]
        arguments += ["-o", "StrictHostKeyChecking=yes"]
        if !usingConfig {
            arguments += ["-o", "UserKnownHostsFile=\(Self.sshConfigValue(configuration.knownHostsPath))"]
        }
        arguments += ["-o", "LogLevel=\(configuration.masterLogPath == nil ? "ERROR" : "DEBUG")"]
        if let masterLogPath = configuration.masterLogPath {
            arguments += ["-E", masterLogPath]
        }

        switch configuration.auth.kind {
        case .sshConfig:
            // Keep ssh's own auth order (IdentitiesOnly, IdentityFile,
            // PreferredAuthentications, ProxyJump). A missing agent/key is
            // reported by ssh itself; without askpass fail fast instead of
            // waiting on a terminal prompt.
            arguments += ["-o", "NumberOfPasswordPrompts=1"]
            if configuration.askpass == nil {
                arguments += ["-o", "BatchMode=yes"]
            }
        case .key:
            if let keyPath = configuration.auth.keyPath, !keyPath.isEmpty {
                arguments += ["-i", keyPath]
                arguments += ["-o", "IdentitiesOnly=yes"]
            }
            arguments += ["-o", "PreferredAuthentications=publickey"]
            if configuration.askpass == nil {
                arguments += ["-o", "BatchMode=yes"]
            }
        case .agent:
            arguments += ["-o", "PreferredAuthentications=publickey"]
            if configuration.askpass == nil {
                arguments += ["-o", "BatchMode=yes"]
            }
        case .password:
            arguments += ["-o", "PubkeyAuthentication=no"]
            arguments += ["-o", "PreferredAuthentications=password"]
            arguments += ["-o", "NumberOfPasswordPrompts=1"]
        case .keyboardInteractive:
            arguments += ["-o", "PubkeyAuthentication=no"]
            arguments += ["-o", "PreferredAuthentications=keyboard-interactive"]
            arguments += ["-o", "NumberOfPasswordPrompts=1"]
        }

        for option in configuration.extraOptions {
            arguments += ["-o", option]
        }
        arguments.append(destination)
        return arguments
    }

    private func askpassEnvironment() -> [String: String]? {
        guard let askpass = configuration.askpass else { return nil }
        return [
            "DISPLAY": "NONE",
            "SSH_ASKPASS": askpass.helperPath,
            "SSH_ASKPASS_REQUIRE": "force",
            "REMOTEDRIVE_ASKPASS_TOKEN": askpass.token,
            "REMOTEDRIVE_ASKPASS_SOCKET": askpass.socketPath
        ]
    }

    private func readLogTail() -> String {
        guard let path = configuration.masterLogPath,
              let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              !data.isEmpty
        else {
            return ""
        }
        let text = String(decoding: data, as: UTF8.self)
        return text.count > 4000 ? String(text.suffix(4000)) : text
    }

    /// Quotes a value for OpenSSH's -o parser when it contains whitespace.
    private static func sshConfigValue(_ value: String) -> String {
        guard value.contains(where: { $0.isWhitespace }) || value.contains("\"") else {
            return value
        }
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    /// POSIX single-quote escaping for a remote shell command.
    public static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
