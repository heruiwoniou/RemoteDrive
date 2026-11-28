import CryptoKit
import Foundation

public struct HostKey: Equatable, Sendable, CustomStringConvertible {
    public let host: String
    public let port: Int
    public let keyType: String
    public let base64Key: String

    public init(host: String, port: Int, keyType: String, base64Key: String) {
        self.host = host
        self.port = port
        self.keyType = keyType
        self.base64Key = base64Key
    }

    /// The host field as it appears in an OpenSSH known_hosts file.
    public var knownHostsHost: String {
        if port == 22 && !host.contains(":") {
            return host
        }
        return "[\(host)]:\(port)"
    }

    public var fingerprint: String? {
        guard let blob = Data(base64Encoded: base64Key) else { return nil }
        let digest = SHA256.hash(data: blob)
        let encoded = Data(digest).base64EncodedString()
            .trimmingCharacters(in: CharacterSet(charactersIn: "="))
        return "SHA256:\(encoded)"
    }

    public var knownHostsLine: String {
        "\(knownHostsHost) \(keyType) \(base64Key)"
    }

    public var description: String {
        "\(host):\(port) \(keyType) \(fingerprint ?? "<invalid key>")"
    }
}

public enum HostKeyError: Error, CustomStringConvertible {
    case scanFailed(String)
    case noKeysFound(String)
    case unknown([HostKey])
    case changed(old: HostKey, new: HostKey)

    public var description: String {
        switch self {
        case .scanFailed(let detail):
            // ssh-keyscan reports transport problems as noisy per-connection
            // "Broken pipe"/"Connection refused" lines; surface the cause
            // instead of the raw dump.
            let lower = detail.lowercased()
            if lower.contains("connection refused")
                || lower.contains("broken pipe")
                || lower.contains("operation timed out")
                || lower.contains("no route to host") {
                return "无法连接主机：SSH 端口不可达（主机离线、端口未开放或被防火墙拦截）"
            }
            return "ssh-keyscan 失败: \(detail)"
        case .noKeysFound(let host):
            return "没有从 \(host) 获取到主机密钥"
        case .unknown(let keys):
            let list = keys.map(\.description).joined(separator: ", ")
            return "主机密钥未信任: \(list)"
        case .changed(let old, let new):
            return "主机密钥已变化（可能是中间人攻击）: 旧 \(old.fingerprint ?? "?")，新 \(new.fingerprint ?? "?")"
        }
    }
}

public enum KnownHosts {
    public static func parseKeyscan(
        _ output: String,
        host: String,
        port: Int
    ) -> [HostKey] {
        var keys: [HostKey] = []
        var seen = Set<String>()

        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            let fields = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard fields.count >= 3 else { continue }

            let hostField = fields[0]
            guard hostFieldMatches(hostField, host: host, port: port) else { continue }

            let keyType = fields[1]
            let base64Key = fields[2]
            let identifier = "\(keyType)|\(base64Key)"
            guard seen.insert(identifier).inserted else { continue }
            keys.append(
                HostKey(host: host, port: port, keyType: keyType, base64Key: base64Key)
            )
        }
        return keys
    }

    public static func parseFile(_ contents: String) -> [HostKey] {
        var keys: [HostKey] = []
        for rawLine in contents.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty,
                  !line.hasPrefix("#"),
                  !line.hasPrefix("@")
            else { continue }

            let fields = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard fields.count >= 3 else { continue }
            let keyType = fields[1]
            let base64Key = fields[2]

            for hostPattern in fields[0].split(separator: ",") {
                guard !hostPattern.hasPrefix("|") else { continue } // hashed host
                guard let parsed = parseKnownHostsHost(String(hostPattern)) else { continue }
                keys.append(
                    HostKey(
                        host: parsed.host,
                        port: parsed.port,
                        keyType: keyType,
                        base64Key: base64Key
                    )
                )
            }
        }
        return keys
    }

    public static func lookup(
        keyType: String,
        host: String,
        port: Int,
        in keys: [HostKey]
    ) -> HostKey? {
        keys.first {
            $0.keyType == keyType
                && $0.port == port
                && $0.host.caseInsensitiveCompare(host) == .orderedSame
        }
    }

    public static func keys(
        forHost host: String,
        port: Int,
        in keys: [HostKey]
    ) -> [HostKey] {
        keys.filter {
            $0.port == port
                && $0.host.caseInsensitiveCompare(host) == .orderedSame
        }
    }

    // MARK: - Parsing helpers

    private static func hostFieldMatches(
        _ field: String,
        host: String,
        port: Int
    ) -> Bool {
        let bare = host.lowercased()
        let bracketed = "[\(bare)]:\(port)"
        return field.split(separator: ",").contains { pattern in
            let value = normalizeHostPattern(String(pattern))
            if value == bracketed { return true }
            return port == 22 && value == bare
        }
    }

    private static func normalizeHostPattern(_ pattern: String) -> String {
        pattern.lowercased()
    }

    private static func parseKnownHostsHost(_ field: String) -> (host: String, port: Int)? {
        if field.hasPrefix("["),
           let closing = field.firstIndex(of: "]") {
            let host = String(field[field.index(after: field.startIndex)..<closing])
            let remainder = field[field.index(after: closing)...]
            if remainder.hasPrefix(":"), let port = Int(remainder.dropFirst()) {
                return (host, port)
            }
            return (host, 22)
        }
        guard !field.isEmpty else { return nil }
        return (field, 22)
    }
}

/// Manages the app-owned known_hosts file. It deliberately does not read or
/// write the user's ~/.ssh/known_hosts.
public final class HostKeyStore {
    public let fileURL: URL

    public init(fileURL: URL = RemoteDrivePaths.knownHosts) {
        self.fileURL = fileURL
    }

    public func load() throws -> [HostKey] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return []
        }
        let contents = try String(contentsOf: fileURL, encoding: .utf8)
        return KnownHosts.parseFile(contents)
    }

    public func scan(host: String, port: Int, timeout: Int = 5) throws -> [HostKey] {
        let result = try ProcessRunner.run(
            executable: RemoteDrivePaths.sshKeyscan,
            arguments: [
                "-T", String(timeout),
                "-p", String(port),
                host
            ],
            timeout: TimeInterval(timeout + 5)
        )
        guard result.succeeded else {
            throw HostKeyError.scanFailed(result.stderr.isEmpty ? result.stdout : result.stderr)
        }
        let keys = KnownHosts.parseKeyscan(result.stdout, host: host, port: port)
        guard !keys.isEmpty else {
            throw HostKeyError.noKeysFound("\(host):\(port)")
        }
        return keys
    }

    /// Scans the host and verifies the keys against the app-owned known_hosts.
    /// If `trustNew` is true, unknown keys are appended; if false, unknown keys
    /// produce `HostKeyError.unknown`. A changed key always fails.
    @discardableResult
    public func verify(
        host: String,
        port: Int,
        trustNew: Bool,
        timeout: Int = 5
    ) throws -> [HostKey] {
        let scanned = try scan(host: host, port: port, timeout: timeout)
        let known = try load()

        var unknown: [HostKey] = []
        for key in scanned {
            if let existing = KnownHosts.lookup(
                keyType: key.keyType,
                host: host,
                port: port,
                in: known
            ) {
                if existing.base64Key != key.base64Key {
                    throw HostKeyError.changed(old: existing, new: key)
                }
            } else {
                unknown.append(key)
            }
        }

        if !unknown.isEmpty {
            guard trustNew else {
                throw HostKeyError.unknown(unknown)
            }
            try append(unknown)
        }

        return scanned
    }

    public func append(_ keys: [HostKey]) throws {
        guard !keys.isEmpty else { return }
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        var existing = ""
        if FileManager.default.fileExists(atPath: fileURL.path) {
            existing = try String(contentsOf: fileURL, encoding: .utf8)
        }
        if !existing.isEmpty, !existing.hasSuffix("\n") {
            existing += "\n"
        }
        for key in keys {
            existing += key.knownHostsLine + "\n"
        }
        try existing.write(to: fileURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: fileURL.path
        )
    }
}
