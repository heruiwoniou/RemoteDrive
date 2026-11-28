import Foundation

public enum ConnectionAuthKind: String, Codable, Sendable {
    case password
    case keyboardInteractive
    case key
    case agent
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

    public static func key(path: String) -> ConnectionAuth {
        ConnectionAuth(kind: .key, keyPath: path)
    }
}

public struct Connection: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var name: String
    public var host: String
    public var port: Int
    public var username: String
    public var remotePath: String
    public var auth: ConnectionAuth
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
        port: Int = 22,
        username: String,
        remotePath: String,
        auth: ConnectionAuth,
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
        self.port = port
        self.username = username
        self.remotePath = remotePath
        self.auth = auth
        self.readOnly = readOnly
        self.autoConnect = autoConnect
        self.reconnect = reconnect
        self.serverAliveInterval = serverAliveInterval
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    public var displayName: String {
        ConnectionName.sanitize(name)
    }

    public var destination: String {
        "\(username)@\(host)"
    }

    public var mountPoint: URL {
        RemoteDrivePaths.mountPoint(for: displayName)
    }

    public func validate() throws {
        if ConnectionName.sanitize(name).isEmpty {
            throw ConnectionValidationError.invalidName
        }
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
        guard !remotePath.isEmpty, !remotePath.contains("\0") else {
            throw ConnectionValidationError.invalidRemotePath
        }
        if auth.kind == .key {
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
    case invalidPort
    case invalidUsername
    case invalidRemotePath
    case missingKeyPath
    case invalidServerAliveInterval

    public var description: String {
        switch self {
        case .invalidName: return "连接名无效"
        case .invalidHost: return "主机名无效"
        case .invalidPort: return "端口必须在 1...65535 之间"
        case .invalidUsername: return "用户名无效"
        case .invalidRemotePath: return "远端路径无效"
        case .missingKeyPath: return "key 认证缺少私钥路径"
        case .invalidServerAliveInterval: return "ServerAliveInterval 不能为负数"
        }
    }
}
