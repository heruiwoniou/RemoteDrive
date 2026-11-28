import Foundation

public enum RemotePathError: Error, Equatable, CustomStringConvertible {
    case unsupportedTildeUser(String)
    case invalidHome(String)

    public var description: String {
        switch self {
        case .unsupportedTildeUser(let path):
            return "不支持 \(path) 这种 ~用户名 形式，请写绝对路径或 ~/…"
        case .invalidHome(let home):
            return "远端 home 目录无效: \(home)"
        }
    }
}

/// Remote paths are used by ssh's remote shell (preflight) and by sshfs
/// (SFTP). Neither expands `~` for us: the preflight command quotes the path,
/// and sftp-server has no shell. So a leading `~` is expanded here with the
/// `$HOME` reported over the already-authenticated connection.
public enum RemotePath {
    public static func requiresExpansion(_ path: String) -> Bool {
        path.hasPrefix("~")
    }

    /// Expands `~`, `~/` and `~/sub/path`. `~otheruser` is rejected rather
    /// than guessed: it needs a different login and a different home lookup.
    public static func expand(_ path: String, home remoteHome: String) throws -> String {
        guard path.hasPrefix("~") else { return normalize(path) }
        let rest = String(path.dropFirst())
        guard rest.isEmpty || rest.hasPrefix("/") else {
            throw RemotePathError.unsupportedTildeUser(path)
        }
        guard remoteHome.hasPrefix("/") else {
            throw RemotePathError.invalidHome(remoteHome)
        }
        var base = remoteHome
        while base.count > 1 && base.hasSuffix("/") {
            base.removeLast()
        }
        return normalize(rest.isEmpty ? base : base + rest)
    }

    /// Drops trailing slashes (but keeps "/") so mount points and log lines
    /// do not show "/Users/me/" next to "/Users/me".
    public static func normalize(_ path: String) -> String {
        var value = path
        while value.count > 1 && value.hasSuffix("/") {
            value.removeLast()
        }
        return value
    }
}
