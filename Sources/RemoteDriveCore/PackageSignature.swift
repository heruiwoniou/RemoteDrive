import Foundation

/// The Developer ID signature reported for an installer package.
///
/// Upstream signs every FUSE-T and sshfs release with the same Developer ID
/// Installer certificate, so the team identifier is pinned: a package signed
/// by anyone else is never handed to Installer, even if it downloaded from the
/// expected GitHub URL.
public struct PackageSignature: Equatable, Sendable {
    public static let pinnedTeamIdentifier = "6DY7Z4SVDZ"

    public let description: String
    public let teamIdentifier: String

    public var isTrusted: Bool {
        teamIdentifier == Self.pinnedTeamIdentifier
    }

    public static func parse(_ output: String) -> PackageSignature? {
        var signedByDeveloperCertificate = false
        var identity: String?
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.contains("signed by a developer certificate issued by Apple") {
                signedByDeveloperCertificate = true
            }
            if let text = developerIDInstallerIdentity(in: line) {
                identity = text
            }
        }
        guard signedByDeveloperCertificate,
              let description = identity,
              let team = lastParenthesizedGroup(in: description)
        else { return nil }
        return PackageSignature(description: description, teamIdentifier: team)
    }

    /// `pkgutil` prints the chain as `   1. Developer ID Installer: name (TEAM)`;
    /// the index prefix is dropped so the description reads as the identity.
    private static func developerIDInstallerIdentity(in line: String) -> String? {
        var text = line
        if let range = text.range(of: ". ") {
            let prefix = text[text.startIndex..<range.lowerBound]
            if !prefix.isEmpty, prefix.allSatisfy({ $0.isASCII && $0.isNumber }) {
                text = String(text[range.upperBound...])
            }
        }
        guard text.hasPrefix("Developer ID Installer:") else { return nil }
        return text.trimmingCharacters(in: .whitespaces)
    }

    private static func lastParenthesizedGroup(in text: String) -> String? {
        guard let open = text.lastIndex(of: "("),
              let close = text.lastIndex(of: ")"),
              open < close
        else { return nil }
        let team = text[text.index(after: open)..<close]
            .trimmingCharacters(in: .whitespaces)
        return team.isEmpty ? nil : team
    }
}

public protocol PackageSignatureChecking: Sendable {
    func check(_ packageURL: URL) throws -> PackageSignature
}

public enum PackageSignatureError: Error, Equatable, CustomStringConvertible {
    case checkFailed(String)
    case untrustedSigner(String)
    case notANotarizedDeveloperID

    public var description: String {
        switch self {
        case let .checkFailed(detail):
            return localized("无法校验安装包签名：%@", detail)
        case let .untrustedSigner(signer):
            return localized(
                "安装包签名者不受信任：%@（期望团队 %@）",
                signer,
                PackageSignature.pinnedTeamIdentifier
            )
        case .notANotarizedDeveloperID:
            return localized("安装包没有经过 Apple 公证的 Developer ID 签名")
        }
    }
}

public struct PkgutilSignatureChecker: PackageSignatureChecking {
    public init() {}

    public func check(_ packageURL: URL) throws -> PackageSignature {
        let result: ProcessResult
        do {
            result = try ProcessRunner.run(
                executable: "/usr/sbin/pkgutil",
                arguments: ["--check-signature", packageURL.path],
                timeout: 15
            )
        } catch {
            throw PackageSignatureError.checkFailed(error.localizedDescription)
        }
        guard result.succeeded else {
            throw PackageSignatureError.checkFailed(
                result.combinedOutput.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
        guard let signature = PackageSignature.parse(result.combinedOutput) else {
            throw PackageSignatureError.notANotarizedDeveloperID
        }
        guard signature.isTrusted else {
            throw PackageSignatureError.untrustedSigner(signature.description)
        }
        return signature
    }
}
