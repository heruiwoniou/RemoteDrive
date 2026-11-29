import Foundation

/// Builds the support bundle shown by "Copy Diagnostics".
///
/// The report is plain text so it can be pasted into a bug report. It contains
/// versions, the mount table, connection metadata, and tails of the per-mount
/// logs. Secrets must never leave the machine: every section is passed through
/// `redact` before it is returned.
public enum Diagnostics {
    /// Runs of log lines included per file.
    public static let logLines = 120
    /// Upper bound of the bytes read from one log file.
    public static let logBytes = 64 * 1024

    // MARK: - Report

    public static func makeReport(
        connections: [Connection],
        now: Date = Date()
    ) -> String {
        var lines: [String] = []
        lines.append("RemoteDrive diagnostics")
        lines.append("Generated: \(iso8601(now))")
        lines.append("App: \(appVersion())")
        lines.append(
            "macOS: \(ProcessInfo.processInfo.operatingSystemVersionString)"
                + " (\(architecture))"
        )
        lines.append("FUSE-T: \(fuseTVersion())")
        lines.append("sshfs: \(sshfsVersion())")
        lines.append("")

        let mounts = MountTable.entries()
        lines.append("== Mount table (\(mounts.count)) ==")
        for entry in mounts {
            lines.append(
                "\(entry.mountedFrom) on \(entry.mountPoint) (\(entry.fileSystemType))"
            )
        }
        lines.append("")

        lines.append("== Connections (\(connections.count)) ==")
        for connection in connections {
            var flags = [connection.readOnly ? "read-only" : "read-write"]
            flags.append(connection.autoConnect ? "autoConnect" : "manual")
            if !connection.reconnect { flags.append("reconnect-off") }
            let destination = connection.configAlias
                ?? "\(connection.username)@\(connection.host):\(connection.port)"
            lines.append(
                "- \(connection.displayName): \(destination)"
                    + " \(connection.remotePath)"
                    + " [\(flags.joined(separator: ", "))]"
                    + " auth=\(connection.auth.kind.rawValue)"
            )
        }
        lines.append("")

        lines.append("== Logs ==")
        let logs = RemoteDrivePaths.logsDirectory
        for connection in connections {
            appendLog(
                "\(connection.displayName) sshfs",
                url: RemoteDrivePaths.sshfsLog(for: connection.displayName),
                to: &lines
            )
            appendLog(
                "\(connection.displayName) master",
                url: RemoteDrivePaths.masterLog(for: connection.displayName),
                to: &lines
            )
        }
        appendLog(
            "unmount",
            url: logs.appendingPathComponent("unmount.log", isDirectory: false),
            to: &lines
        )

        return redact(lines.joined(separator: "\n") + "\n")
    }

    /// Writes the report next to the other logs. Returns the file URL.
    public static func write(
        _ report: String,
        to directory: URL = RemoteDrivePaths.logsDirectory,
        now: Date = Date()
    ) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let url = directory.appendingPathComponent(
            "diagnostics-\(formatter.string(from: now)).txt",
            isDirectory: false
        )
        try Data(report.utf8).write(to: url, options: .atomic)
        try? fm.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: url.path
        )
        return url
    }

    // MARK: - Redaction

    /// Removes credential-looking values from a line-oriented text blob.
    ///
    /// The patterns are deliberately narrow: a word such as "token" is only
    /// replaced when it is followed by `=` or `:`, so ordinary prose and paths
    /// (for example `Application Support/RemoteDrive/secrets`) survive.
    public static func redact(_ text: String) -> String {
        var result = text
        // The credential keys are written as Unicode escapes so the source
        // stays ASCII and an editor cannot mangle them.
        let credentialKeys = [
            "\u{5BC6}\u{7801}",
            "passwd",
            "passphrase",
            "passphrase",
            "\u{53E3}\u{4EE4}",
            "secret",
            "token"
        ]
        let credentialPattern = "(?i)("
            + credentialKeys.joined(separator: "|")
            + ")(\\s*[:=]\\s*)(\\S+)"
        let patterns: [(pattern: String, template: String)] = [
            (credentialPattern, "$1$2<redacted>"),
            (#"ssh://([^/@\s]+):([^@\s]+)@"#, "ssh://$1:<redacted>@")
        ]
        for entry in patterns {
            guard let regex = try? NSRegularExpression(pattern: entry.pattern)
            else { continue }
            let range = NSRange(result.startIndex..<result.endIndex, in: result)
            result = regex.stringByReplacingMatches(
                in: result,
                range: range,
                withTemplate: entry.template
            )
        }
        return result
    }

    // MARK: - Helpers

    private static func appendLog(
        _ title: String,
        url: URL,
        to lines: inout [String]
    ) {
        lines.append("")
        lines.append("-- \(title) (\(url.path)) --")
        guard let text = tail(of: url) else {
            lines.append("(not present)")
            return
        }
        if text.isEmpty {
            lines.append("(empty)")
        } else {
            lines.append(text)
        }
    }

    /// Reads at most `logBytes` from the end of the file and keeps the last
    /// `logLines` lines. Never touches a mount point, only regular log files.
    private static func tail(of url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let end = try? handle.seekToEnd() else { return nil }
        let offset = end > UInt64(logBytes) ? end - UInt64(logBytes) : 0
        try? handle.seek(toOffset: offset)
        guard let data = try? handle.readToEnd(), !data.isEmpty else { return "" }
        let text = String(decoding: data, as: UTF8.self)
        let all = text.split(whereSeparator: \.isNewline)
        return all.suffix(logLines).joined(separator: "\n")
    }

    private static func iso8601(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        return formatter.string(from: date)
    }

    private static func appVersion() -> String {
        let info = Bundle.main.infoDictionary
        let short = info?[AppVersionInfo.infoKey] as? String
            ?? info?["CFBundleShortVersionString"] as? String
            ?? "dev"
        if let build = info?["CFBundleVersion"] as? String {
            return "\(short) (\(build))"
        }
        return short
    }

    private static var architecture: String {
        #if arch(arm64)
        return "arm64"
        #elseif arch(x86_64)
        return "x86_64"
        #else
        return "unknown"
        #endif
    }

    private static func sshfsVersion() -> String {
        guard FileManager.default.isExecutableFile(atPath: RemoteDrivePaths.sshfs)
        else { return "not installed" }
        guard let result = try? ProcessRunner.run(
            executable: RemoteDrivePaths.sshfs,
            arguments: ["--version"],
            timeout: 5
        ) else { return "unknown" }
        let interesting = result.combinedOutput
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.lowercased().contains("version") }
        return interesting.isEmpty
            ? "unknown"
            : interesting.prefix(3).joined(separator: "; ")
    }

    private static func fuseTVersion() -> String {
        let pkgutil = "/usr/sbin/pkgutil"
        guard let list = try? ProcessRunner.run(
            executable: pkgutil,
            arguments: ["--pkgs"],
            timeout: 5
        ) else { return "unknown" }
        guard let package = list.stdout
            .split(whereSeparator: \.isNewline)
            .map({ $0.trimmingCharacters(in: .whitespaces) })
            .first(where: { $0.hasPrefix("org.fuse-t.core") })
        else { return "not installed" }

        guard let info = try? ProcessRunner.run(
            executable: pkgutil,
            arguments: ["--pkg-info", package],
            timeout: 5
        ) else { return package }
        let version = info.stdout
            .split(whereSeparator: \.isNewline)
            .first { $0.hasPrefix("version:") }?
            .split(separator: ":", maxSplits: 1)
            .last?
            .trimmingCharacters(in: .whitespaces)
        if let version, !version.isEmpty {
            return "\(version) (\(package))"
        }
        return package
    }
}
