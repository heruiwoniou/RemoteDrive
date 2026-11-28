import Foundation

public enum ConnectionStoreError: Error, CustomStringConvertible {
    case corruptFile(String)
    case duplicateName(String)
    case notFound(UUID)

    public var description: String {
        switch self {
        case .corruptFile(let detail): return "连接文件损坏: \(detail)"
        case .duplicateName(let name): return "连接名已存在: \(name)"
        case .notFound(let id): return "找不到连接: \(id.uuidString)"
        }
    }
}

public final class ConnectionStore {
    public let fileURL: URL

    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public init(fileURL: URL = RemoteDrivePaths.connectionsFile) {
        self.fileURL = fileURL
        encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
    }

    public func load() throws -> [Connection] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return []
        }
        let data = try Data(contentsOf: fileURL)
        do {
            return try decoder.decode([Connection].self, from: data)
        } catch {
            throw ConnectionStoreError.corruptFile(error.localizedDescription)
        }
    }

    public func save(_ connections: [Connection]) throws {
        let parent = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: parent,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let data = try encoder.encode(connections)
        try data.write(to: fileURL, options: .atomic)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: fileURL.path
        )
    }

    @discardableResult
    public func add(_ connection: Connection) throws -> Connection {
        var connections = try load()
        var newConnection = connection
        try newConnection.validate()
        newConnection.name = ConnectionName.unique(
            newConnection.name,
            existing: connections.map(\.name)
        )
        newConnection.createdAt = Date()
        newConnection.updatedAt = newConnection.createdAt
        connections.append(newConnection)
        try save(connections)
        return newConnection
    }

    @discardableResult
    public func update(_ connection: Connection) throws -> Connection {
        var connections = try load()
        guard let index = connections.firstIndex(where: { $0.id == connection.id }) else {
            throw ConnectionStoreError.notFound(connection.id)
        }
        var updated = connection
        try updated.validate()
        let otherNames = connections
            .filter { $0.id != connection.id }
            .map(\.name)
        updated.name = ConnectionName.unique(updated.name, existing: otherNames)
        updated.updatedAt = Date()
        connections[index] = updated
        try save(connections)
        return updated
    }

    public func remove(id: UUID) throws {
        var connections = try load()
        guard let index = connections.firstIndex(where: { $0.id == id }) else {
            throw ConnectionStoreError.notFound(id)
        }
        connections.remove(at: index)
        try save(connections)
    }

    public func connection(named name: String) throws -> Connection? {
        let sanitized = ConnectionName.sanitize(name)
        return try load().first {
            $0.displayName.caseInsensitiveCompare(sanitized) == .orderedSame
        }
    }
}
