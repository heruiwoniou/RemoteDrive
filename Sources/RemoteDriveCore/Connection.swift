import Foundation

public enum ConnectionAuthKind: String, Codable, Sendable {
    case password
    case keyboardInteractive
    case key
    case agent
    /// Let `~/.ssh/config` and the ssh agent decide (IdentityFile,
    /// PreferredAuthentications, ProxyJump, ...). Used by connections that
    /// reference a config host alias.
    case sshConfig
}

public struct ConnectionAuth: Codable, Equatable, Sendable {
    public var kind: ConnectionAuthKind
    /// Absolute path to the private key when `kind == .key`.
    public var keyPath: String?

    public init(kind: ConnectionAuthKind, keyPath: String? = nil) {
        self.kind = kind
        self.keyPath = keyPath
    }

    public static let password = ConnectionAuth(kind: .password)
    public static let keyboardInteractive = ConnectionAuth(kind: .keyboardInteractive)
    public static let agent = ConnectionAuth(kind: .agent)
    public static let sshConfig = ConnectionAuth(kind: .sshConfig)

    public static func key(path: String) -> ConnectionAuth {
        ConnectionAuth(kind: .key, keyPath: path)
    }
}

public enum ConnectionProtocol: String, Codable, CaseIterable, Sendable {
    case ssh, sftp, webdav, ftp

    /// sshfs + OpenSSH own these; they need FUSE-T, sshfs, and the SSH
    /// ControlMaster.
    public var isSSHFamily: Bool {
        self == .ssh || self == .sftp
    }

    /// System NetFS owns these mounts; they have no helper process and no
    /// ControlMaster.
    public var isNative: Bool {
        self == .webdav || self == .ftp
    }

    /// Localized protocol name used in status text and diagnostics.
    public var displayName: String {
        switch self {
        case .ssh: return localized("SSH")
        case .sftp: return localized("SFTP")
        case .webdav: return localized("WebDAV")
        case .ftp: return localized("FTP")
        }
    }
}

public struct Connection: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var name: String
    public var host: String
    /// When set, the connection is defined by this host alias from the user's
    /// `~/.ssh/config`. ssh and sshfs then get the alias as the destination, so
    /// HostName/User/Port/IdentityFile/ProxyJump/Include all apply.
    public var sshConfigAlias: String?
    public var port: Int
    public var username: String
    public var remotePath: String
    public var auth: ConnectionAuth
    public var protocolKind: ConnectionProtocol
    /// Whether WebDAV mounts use `https` instead of `http`.
    public var webdavSecure: Bool
    public var readOnly: Bool
    public var autoConnect: Bool
    public var reconnect: Bool
    public var serverAliveInterval: Int
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        name: String,
        host: String,
        sshConfigAlias: String? = nil,
        port: Int = 22,
        username: String,
        remotePath: String,
        auth: ConnectionAuth,
        protocolKind: ConnectionProtocol = .ssh,
        webdavSecure: Bool = true,
        readOnly: Bool = false,
        autoConnect: Bool = false,
        reconnect: Bool = true,
        serverAliveInterval: Int = 15,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.host = host
        self.sshConfigAlias = sshConfigAlias
        self.port = port
        self.username = username
        self.remotePath = remotePath
        self.auth = auth
        self.protocolKind = protocolKind
        self.webdavSecure = webdavSecure
        self.readOnly = readOnly
        self.autoConnect = autoConnect
        self.reconnect = reconnect
        self.serverAliveInterval = serverAliveInterval
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case host
        case sshConfigAlias
        case port
        case username
        case remotePath
        case auth
        case protocolKind
        case webdavSecure
        case readOnly
        case autoConnect
        case reconnect
        case serverAliveInterval
        case createdAt
        case updatedAt
    }

    /// Decodes old `connections.json` files that predate `protocolKind` and
    /// `webdavSecure`; both fall back to their defaults.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        host = try container.decode(String.self, forKey: .host)
        sshConfigAlias = try container.decodeIfPresent(String.self, forKey: .sshConfigAlias)
        port = try container.decode(Int.self, forKey: .port)
        username = try container.decode(String.self, forKey: .username)
        remotePath = try container.decode(String.self, forKey: .remotePath)
        auth = try container.decode(ConnectionAuth.self, forKey: .auth)
        protocolKind = try container.decodeIfPresent(ConnectionProtocol.self, forKey: .protocolKind) ?? .ssh
        webdavSecure = try container.decodeIfPresent(Bool.self, forKey: .webdavSecure) ?? true
        readOnly = try container.decode(Bool.self, forKey: .readOnly)
        autoConnect = try container.decode(Bool.self, forKey: .autoConnect)
        reconnect = try container.decode(Bool.self, forKey: .reconnect)
        serverAliveInterval = try container.decode(Int.self, forKey: .serverAliveInterval)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
    }

    public var displayName: String {
        ConnectionName.sanitize(name)
    }

    /// The host alias when the connection comes from `~/.ssh/config`.
    public var configAlias: String? {
        guard let alias = sshConfigAlias?.trimmingCharacters(in: .whitespacesAndNewlines),
              !alias.isEmpty
        else { return nil }
        return alias
    }

    /// The argument ssh/sshfs get as the destination (without the path).
    public var destination: String {
        configAlias ?? "\(username)@\(host)"
    }

    /// How the connection is shown to the user: an `ssh` destination or a
    /// protocol URL.
    public var displayDestination: String {
        switch protocolKind {
        case .ssh, .sftp:
            return destination
        case .webdav:
            return "\(webdavSecure ? "https" : "http")://\(host):\(port)\(normalizedPath)"
        case .ftp:
            return "ftp://\(host):\(port)\(normalizedPath)"
        }
    }

    private var normalizedPath: String {
        if remotePath.isEmpty { return "/" }
        return remotePath.hasPrefix("/") ? remotePath : "/" + remotePath
    }

    public var mountPoint: URL {
        RemoteDrivePaths.mountPoint(for: displayName)
    }

    public func validate() throws {
        if ConnectionName.sanitize(name).isEmpty {
            throw ConnectionValidationError.invalidName
        }
        let sshFamily = protocolKind.isSSHFamily
        if let alias = configAlias {
            // Only the SSH-family protocols get to use a `~/.ssh/config` alias.
            guard sshFamily, SSHConfig.isValidAlias(alias) else {
                throw ConnectionValidationError.invalidSSHConfigAlias(alias)
            }
        } else {
            guard !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !host.contains(where: { $0.isWhitespace }),
                  !host.contains("/")
            else {
                throw ConnectionValidationError.invalidHost
            }
            guard (1...65535).contains(port) else {
                throw ConnectionValidationError.invalidPort
            }
            guard !username.isEmpty,
                  !username.contains(where: { $0.isWhitespace }),
                  !username.contains("@")
            else {
                throw ConnectionValidationError.invalidUsername
            }
        }
        switch protocolKind {
        case .ssh, .sftp:
            guard !remotePath.isEmpty, !remotePath.contains("\0") else {
                throw ConnectionValidationError.invalidRemotePath
            }
        case .webdav:
            guard remotePath.hasPrefix("/"),
                  !remotePath.contains(where: { $0.isWhitespace }),
                  !remotePath.contains("\0")
            else {
                throw ConnectionValidationError.invalidWebDAVPath
            }
        case .ftp:
            guard readOnly else {
                throw ConnectionValidationError.ftpRequiresReadOnly
            }
            let pathIsValid = remotePath.isEmpty
                || (remotePath.hasPrefix("/")
                    && !remotePath.contains(where: { $0.isWhitespace })
                    && !remotePath.contains("\0"))
            guard pathIsValid else {
                throw ConnectionValidationError.invalidRemotePath
            }
        }
        if sshFamily, auth.kind == .key {
            guard let keyPath = auth.keyPath, !keyPath.isEmpty else {
                throw ConnectionValidationError.missingKeyPath
            }
        }
        if serverAliveInterval < 0 {
            throw ConnectionValidationError.invalidServerAliveInterval
        }
    }
}

public enum ConnectionValidationError: Error, Equatable, CustomStringConvertible {
    case invalidName
    case invalidHost
    case invalidSSHConfigAlias(String)
    case invalidPort
    case invalidUsername
    case invalidRemotePath
    case missingKeyPath
    case invalidServerAliveInterval
    case ftpRequiresReadOnly
    case invalidWebDAVPath

    public var description: String {
        switch self {
        case .invalidName: return "连接名无效"
        case .invalidHost: return "主机名无效"
        case .invalidSSHConfigAlias(let alias):
            return "SSH 主机名无效: \(alias)（不能含空格、@、: 或 /，也不能以 - 开头）"
        case .invalidPort: return "端口必须在 1...65535 之间"
        case .invalidUsername: return "用户名无效"
        case .invalidRemotePath: return "远端路径无效"
        case .missingKeyPath: return "key 认证缺少私钥路径"
        case .invalidServerAliveInterval: return "ServerAliveInterval 不能为负数"
        case .ftpRequiresReadOnly: return "FTP 目前只支持只读挂载"
        case .invalidWebDAVPath: return "WebDAV 路径必须以 / 开头"
        }
    }
}
