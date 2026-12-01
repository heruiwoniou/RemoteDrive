import Foundation

public struct RunState: Codable, Sendable {
    public var name: String
    public var host: String
    public var port: Int
    public var username: String
    public var remotePath: String
    public var mountPoint: String
    /// ControlMaster socket for the SSH family; nil for native mounts.
    public var socketPath: String?
    /// The backend process pid: sshfs for SSH/SFTP. Native protocols have no
    /// process we own (NetFS owns the filesystem agent), so it stays nil.
    public var sshfsPID: Int32?
    public var supervisorPID: Int32?
    public var startedAt: Date
    /// The protocol that produced this state. Older files predate the field and
    /// decode as `.ssh`.
    public var protocolKind: ConnectionProtocol

    public init(
        name: String,
        host: String,
        port: Int,
        username: String,
        remotePath: String,
        mountPoint: String,
        socketPath: String?,
        sshfsPID: Int32?,
        supervisorPID: Int32?,
        protocolKind: ConnectionProtocol = .ssh,
        startedAt: Date = Date()
    ) {
        self.name = name
        self.host = host
        self.port = port
        self.username = username
        self.remotePath = remotePath
        self.mountPoint = mountPoint
        self.socketPath = socketPath
        self.sshfsPID = sshfsPID
        self.supervisorPID = supervisorPID
        self.startedAt = startedAt
        self.protocolKind = protocolKind
    }

    private enum CodingKeys: String, CodingKey {
        case name
        case host
        case port
        case username
        case remotePath
        case mountPoint
        case socketPath
        case sshfsPID
        case supervisorPID
        case startedAt
        case protocolKind
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        host = try container.decode(String.self, forKey: .host)
        port = try container.decode(Int.self, forKey: .port)
        username = try container.decode(String.self, forKey: .username)
        remotePath = try container.decode(String.self, forKey: .remotePath)
        mountPoint = try container.decode(String.self, forKey: .mountPoint)
        socketPath = try container.decodeIfPresent(String.self, forKey: .socketPath)
        sshfsPID = try container.decodeIfPresent(Int32.self, forKey: .sshfsPID)
        supervisorPID = try container.decodeIfPresent(Int32.self, forKey: .supervisorPID)
        startedAt = try container.decode(Date.self, forKey: .startedAt)
        protocolKind = try container.decodeIfPresent(
            ConnectionProtocol.self,
            forKey: .protocolKind
        ) ?? .ssh
    }

    public var destination: String {
        "\(username)@\(host)"
    }
}

public enum RunStateStore {
    public static func save(_ state: RunState) throws {
        try RemoteDrivePaths.ensureDirectories()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(state)
        let url = RemoteDrivePaths.runStateFile(for: state.name)
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: url.path
        )
    }

    public static func load(name: String) throws -> RunState? {
        let url = RemoteDrivePaths.runStateFile(for: name)
        guard FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        let data = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(RunState.self, from: data)
    }

    public static func loadAll() throws -> [RunState] {
        let directory = RemoteDrivePaths.runDirectory
        guard FileManager.default.fileExists(atPath: directory.path) else {
            return []
        }
        let urls = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        ).filter { $0.pathExtension == "json" }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return urls.compactMap { url in
            guard let data = try? Data(contentsOf: url) else { return nil }
            return try? decoder.decode(RunState.self, from: data)
        }
    }

    public static func remove(name: String) {
        try? FileManager.default.removeItem(
            at: RemoteDrivePaths.runStateFile(for: name)
        )
    }
}
