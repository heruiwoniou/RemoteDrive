import Foundation

public struct RunState: Codable, Sendable {
    public var name: String
    public var host: String
    public var port: Int
    public var username: String
    public var remotePath: String
    public var mountPoint: String
    public var socketPath: String
    public var sshfsPID: Int32?
    public var supervisorPID: Int32?
    public var startedAt: Date

    public init(
        name: String,
        host: String,
        port: Int,
        username: String,
        remotePath: String,
        mountPoint: String,
        socketPath: String,
        sshfsPID: Int32?,
        supervisorPID: Int32?,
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
