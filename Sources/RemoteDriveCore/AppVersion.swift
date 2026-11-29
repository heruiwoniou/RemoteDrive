import Foundation

/// A release version such as `0.3.0`, `0.3.0-alpha.3` or `v0.3.1-rc.1`.
///
/// Release tags carry a prerelease suffix, but `CFBundleShortVersionString`
/// stays `0.3.0` for every 0.3.0 alpha. The app therefore embeds the exact tag
/// in `RemoteDriveVersion` and compares that string; see `docs/release.md`.
///
/// Ordering follows SemVer 2.0.0: numeric components are compared left to
/// right (missing components are zero), a prerelease sorts before its release,
/// numeric prerelease identifiers compare numerically, and a shorter set of
/// otherwise equal identifiers sorts first.
public struct AppVersion: Comparable, Sendable, CustomStringConvertible {
    public enum PrereleaseIdentifier: Equatable, Sendable {
        case numeric(Int)
        case text(String)
    }

    /// Numeric components without the prerelease suffix, e.g. `[0, 3, 0]`.
    public let core: [Int]
    public let prerelease: [PrereleaseIdentifier]
    /// Normalized string used for display and the HTTP User-Agent.
    public let raw: String

    public var isPrerelease: Bool { !prerelease.isEmpty }

    public init?(_ value: String) {
        var text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if text.first == "v" || text.first == "V" {
            text.removeFirst()
        }
        // Build metadata never affects ordering.
        if let plus = text.firstIndex(of: "+") {
            text = String(text[..<plus])
        }

        var prereleaseText: String?
        if let dash = text.firstIndex(of: "-") {
            prereleaseText = String(text[text.index(after: dash)...])
            text = String(text[..<dash])
        }

        let coreParts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard !coreParts.isEmpty, coreParts.count <= 3 else { return nil }
        var core: [Int] = []
        for part in coreParts {
            guard !part.isEmpty,
                  part.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let number = Int(part)
            else { return nil }
            core.append(number)
        }

        var prerelease: [PrereleaseIdentifier] = []
        if let prereleaseText {
            guard !prereleaseText.isEmpty else { return nil }
            let identifiers = prereleaseText.split(
                separator: ".",
                omittingEmptySubsequences: false
            )
            for identifier in identifiers {
                guard !identifier.isEmpty else { return nil }
                let text = String(identifier)
                guard text.allSatisfy({
                    $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-")
                }) else { return nil }
                if text.allSatisfy(\.isNumber), let number = Int(text) {
                    prerelease.append(.numeric(number))
                } else {
                    prerelease.append(.text(text))
                }
            }
        }

        self.core = core
        self.prerelease = prerelease
        if let prereleaseText {
            self.raw = "\(text)-\(prereleaseText)"
        } else {
            self.raw = text
        }
    }

    public var description: String { raw }

    /// `1.0` and `1.0.0` are the same version; the original spelling is only
    /// kept for display.
    public static func == (lhs: AppVersion, rhs: AppVersion) -> Bool {
        !(lhs < rhs) && !(rhs < lhs)
    }

    public static func < (lhs: AppVersion, rhs: AppVersion) -> Bool {
        let count = max(lhs.core.count, rhs.core.count)
        for index in 0..<count {
            let left = index < lhs.core.count ? lhs.core[index] : 0
            let right = index < rhs.core.count ? rhs.core[index] : 0
            if left != right { return left < right }
        }

        // A prerelease is older than the release with the same core.
        if lhs.prerelease.isEmpty != rhs.prerelease.isEmpty {
            return !lhs.prerelease.isEmpty
        }

        for (left, right) in zip(lhs.prerelease, rhs.prerelease) {
            switch (left, right) {
            case let (.numeric(a), .numeric(b)):
                if a != b { return a < b }
            case (.numeric, .text):
                return true
            case (.text, .numeric):
                return false
            case let (.text(a), .text(b)):
                if a != b { return a < b }
            }
        }
        return lhs.prerelease.count < rhs.prerelease.count
    }
}
