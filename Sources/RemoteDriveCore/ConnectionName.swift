import Foundation

/// Rules for turning a user-facing connection name into a safe single path
/// component under `/Volumes/RemoteDrive`.
public enum ConnectionName {
    public static let maxLength = 64

    public static func sanitize(_ raw: String) -> String {
        var value = raw.precomposedStringWithCanonicalMapping

        // ":" is the legacy HFS path separator; "/" would create a subpath.
        // "," and "\\" are special to FUSE's comma-separated option parser.
        value = value.replacingOccurrences(of: "/", with: "-")
        value = value.replacingOccurrences(of: ":", with: "-")
        value = value.replacingOccurrences(of: ",", with: "-")
        value = value.replacingOccurrences(of: "\\", with: "-")

        // Drop control characters, including newlines and NUL.
        value = String(value.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0)
        })

        value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        // Runtime paths (ControlPath, run state, log names) must not contain
        // whitespace: OpenSSH's `-o Option=value` parser and FUSE-T's option
        // parser both break on it.
        value = value.replacingOccurrences(
            of: "\\s+",
            with: "-",
            options: .regularExpression
        )
        value = value.trimmingCharacters(in: CharacterSet(charactersIn: "."))

        if value.count > maxLength {
            value = String(value.prefix(maxLength))
            value = value.trimmingCharacters(in: .whitespacesAndNewlines)
            value = value.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        }

        if value.isEmpty || value == "." || value == ".." {
            return "Connection"
        }
        return value
    }

    /// Returns a sanitized name that does not collide with `existing`.
    /// Comparison is case-insensitive because APFS is case-insensitive by
    /// default on macOS.
    public static func unique(_ raw: String, existing: some Sequence<String>) -> String {
        let base = sanitize(raw)
        let taken = Set(existing.map { $0.lowercased() })
        if !taken.contains(base.lowercased()) {
            return base
        }
        for index in 2...999 {
            let candidate = "\(base) (\(index))"
            if !taken.contains(candidate.lowercased()) {
                return candidate
            }
        }
        return "\(base) (\(UUID().uuidString.prefix(8)))"
    }

    /// True when `name` is already a safe single path component.
    public static func isSafe(_ name: String) -> Bool {
        name == sanitize(name)
            && !name.isEmpty
            && name != "."
            && name != ".."
            && !name.contains("/")
            && !name.contains(":")
            && !name.contains(where: \.isWhitespace)
    }
}
