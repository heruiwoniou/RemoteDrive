import Darwin
import Foundation

/// A host whose settings come from the user's `~/.ssh/config` rather than
/// from fields typed into the app.
///
/// RemoteDrive does not re-implement ssh_config parsing for connecting: it
/// keeps using the alias as the ssh destination, so OpenSSH itself applies
/// `HostName`, `User`, `Port`, `IdentityFile`, `ProxyJump`, `Include` and
/// anything else. `ssh -G` is only used to show a summary and to know which
/// address the connection really targets.
public struct SSHConfigHost: Equatable, Sendable {
    public let alias: String
    public let hostname: String
    public let user: String
    public let port: Int
    public let identityFiles: [String]
    public let proxyJump: String?
    public let proxyCommand: String?

    public init(
        alias: String,
        hostname: String,
        user: String,
        port: Int,
        identityFiles: [String] = [],
        proxyJump: String? = nil,
        proxyCommand: String? = nil
    ) {
        self.alias = alias
        self.hostname = hostname
        self.user = user
        self.port = port
        self.identityFiles = identityFiles
        self.proxyJump = proxyJump
        self.proxyCommand = proxyCommand
    }

    /// True when ssh reaches the host through another host. Host keys then
    /// belong to the final host and are checked by ssh, not by ssh-keyscan.
    public var usesProxy: Bool {
        proxyJump != nil || proxyCommand != nil
    }

    /// "user@host:port", for status text and logs.
    public var destination: String {
        port == 22 ? "\(user)@\(hostname)" : "\(user)@\(hostname):\(port)"
    }

    public var description: String {
        var text = destination
        if let proxyJump {
            text += " · ProxyJump \(proxyJump)"
        } else if proxyCommand != nil {
            text += " · ProxyCommand"
        }
        return text
    }
}

public enum SSHConfigError: Error, CustomStringConvertible {
    case invalidAlias(String)
    case resolveFailed(alias: String, detail: String)

    public var description: String {
        switch self {
        case .invalidAlias(let alias):
            return "SSH 主机名无效: \(alias)（不能为空、不能含空格、@、: 或 /）"
        case .resolveFailed(let alias, let detail):
            return "无法解析 ~/.ssh/config 中的 \(alias): \(detail)"
        }
    }
}

public enum SSHConfig {
    /// Where OpenSSH looks for the user configuration by default.
    public static var userConfigURL: URL {
        URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            .appendingPathComponent(".ssh/config", isDirectory: false)
    }

    /// An alias is used verbatim as the ssh destination, so it must not carry
    /// anything ssh would parse as user, port, or path.
    public static func isValidAlias(_ alias: String) -> Bool {
        let trimmed = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed == alias else { return false }
        guard !alias.contains(where: { $0.isWhitespace }) else { return false }
        for forbidden: Character in ["@", ":", "/", "\\"] where alias.contains(forbidden) {
            return false
        }
        return !alias.hasPrefix("-")
    }

    /// Runs `ssh -G <alias>` and returns the settings ssh would really use.
    /// This reads the same files (including `Include`) as the connection
    /// itself, so the summary cannot drift from reality.
    public static func resolve(
        alias: String,
        sshPath: String = RemoteDrivePaths.ssh
    ) throws -> SSHConfigHost {
        let trimmed = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValidAlias(trimmed) else {
            throw SSHConfigError.invalidAlias(alias)
        }

        let result: ProcessResult
        do {
            result = try ProcessRunner.run(
                executable: sshPath,
                arguments: ["-G", trimmed],
                timeout: 10
            )
        } catch {
            throw SSHConfigError.resolveFailed(
                alias: trimmed,
                detail: error.localizedDescription
            )
        }
        guard result.succeeded,
              let host = parseGOutput(result.stdout, alias: trimmed)
        else {
            let detail = result.combinedOutput.trimmingCharacters(in: .whitespacesAndNewlines)
            throw SSHConfigError.resolveFailed(
                alias: trimmed,
                detail: detail.isEmpty ? "ssh -G 没有返回有效配置" : detail
            )
        }
        return host
    }

    /// Parses `ssh -G` output. Exposed for tests; returns nil when the text is
    /// not ssh -G output (no `hostname` line).
    public static func parseGOutput(_ text: String, alias: String) -> SSHConfigHost? {
        var hostname: String?
        var user: String?
        var port = 22
        var identityFiles: [String] = []
        var proxyJump: String?
        var proxyCommand: String?

        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            let parts = line.split(
                maxSplits: 1,
                whereSeparator: { $0 == " " || $0 == "\t" }
            )
            guard parts.count == 2 else { continue }
            let key = parts[0].lowercased()
            let value = parts[1].trimmingCharacters(in: .whitespaces)

            switch key {
            case "hostname":
                hostname = value
            case "user":
                user = value
            case "port":
                port = Int(value) ?? port
            case "identityfile":
                identityFiles.append(value)
            case "proxyjump":
                proxyJump = value.lowercased() == "none" ? nil : value
            case "proxycommand":
                proxyCommand = value.lowercased() == "none" ? nil : value
            default:
                break
            }
        }

        guard let hostname, !hostname.isEmpty else { return nil }
        return SSHConfigHost(
            alias: alias,
            hostname: hostname,
            user: user ?? NSUserName(),
            port: port,
            identityFiles: identityFiles,
            proxyJump: proxyJump,
            proxyCommand: proxyCommand
        )
    }

    /// Concrete host aliases declared in a config file, in file order.
    /// Wildcard and negated patterns are not connectable on their own, so they
    /// are left out of the list.
    public static func aliases(in contents: String) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        for rawLine in contents.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            let fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard fields.count >= 2, fields[0].lowercased() == "host" else { continue }
            for pattern in fields.dropFirst() {
                let value = String(pattern)
                guard !value.contains("*"),
                      !value.contains("?"),
                      !value.hasPrefix("!"),
                      isValidAlias(value)
                else { continue }
                if seen.insert(value).inserted {
                    result.append(value)
                }
            }
        }
        return result
    }

    /// Aliases from `configURL` and from files it `Include`s.
    public static func aliases(configURL: URL = userConfigURL) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        var visited = Set<String>()
        collectAliases(
            configURL: configURL,
            depth: 0,
            result: &result,
            seen: &seen,
            visited: &visited
        )
        return result
    }

    // MARK: - Private

    private static func collectAliases(
        configURL: URL,
        depth: Int,
        result: inout [String],
        seen: inout Set<String>,
        visited: inout Set<String>
    ) {
        guard depth < 8 else { return }
        let path = configURL.standardizedFileURL.path
        guard visited.insert(path).inserted,
              let contents = try? String(contentsOf: configURL, encoding: .utf8)
        else { return }

        for alias in aliases(in: contents) where seen.insert(alias).inserted {
            result.append(alias)
        }

        for pattern in includePatterns(in: contents) {
            for file in expand(pattern: pattern, relativeTo: configURL.deletingLastPathComponent()) {
                collectAliases(
                    configURL: file,
                    depth: depth + 1,
                    result: &result,
                    seen: &seen,
                    visited: &visited
                )
            }
        }
    }

    private static func includePatterns(in contents: String) -> [String] {
        var patterns: [String] = []
        for rawLine in contents.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            let fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard fields.count >= 2, fields[0].lowercased() == "include" else { continue }
            for pattern in fields.dropFirst() {
                patterns.append(String(pattern))
            }
        }
        return patterns
    }

    /// Resolves `~`, relative paths (relative to the including file's
    /// directory, like OpenSSH) and shell-style globs.
    private static func expand(pattern: String, relativeTo base: URL) -> [URL] {
        var path = (pattern as NSString).expandingTildeInPath
        if !path.hasPrefix("/") {
            path = base.appendingPathComponent(path).path
        }
        guard path.contains("*") || path.contains("?") || path.contains("[") else {
            return FileManager.default.fileExists(atPath: path)
                ? [URL(fileURLWithPath: path)]
                : []
        }

        var globResult = glob_t()
        defer { globfree(&globResult) }
        guard Darwin.glob(path, 0, nil, &globResult) == 0 else { return [] }

        var urls: [URL] = []
        if let paths = globResult.gl_pathv {
            for index in 0..<globResult.gl_pathc {
                guard let entry = paths[index] else { continue }
                urls.append(URL(fileURLWithPath: String(cString: entry)))
            }
        }
        return urls.sorted { $0.path < $1.path }
    }
}
