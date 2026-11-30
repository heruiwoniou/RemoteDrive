import Foundation

/// One installed package receipt, as reported by `pkgutil`.
public struct PackageReceipt: Equatable, Sendable {
    public let identifier: String
    public let version: String

    public init(identifier: String, version: String) {
        self.identifier = identifier
        self.version = version
    }
}

/// What the machine has installed of RemoteDrive's two runtime prerequisites.
///
/// Receipt identifiers are version-suffixed (`org.fuse-t.core.1.2.9`), and an
/// upgrade can leave an older receipt behind, so the version shown and
/// compared is the highest parseable one, never the first match.
public struct DependencyInstallation: Equatable, Sendable {
    public static let minimumFuseTVersion = "1.2.9"

    public let fuseTInstalled: Bool
    public let fuseTVersion: String?
    public let sshfsInstalled: Bool
    public let sshfsVersion: String?
    public var fuseTNeedsUpgrade: Bool

    public init(
        fuseTInstalled: Bool,
        fuseTVersion: String?,
        sshfsInstalled: Bool,
        sshfsVersion: String?,
        fuseTNeedsUpgrade: Bool
    ) {
        self.fuseTInstalled = fuseTInstalled
        self.fuseTVersion = fuseTVersion
        self.sshfsInstalled = sshfsInstalled
        self.sshfsVersion = sshfsVersion
        self.fuseTNeedsUpgrade = fuseTNeedsUpgrade
    }

    /// Pure constructor used by the tests and by `detect()`.
    public static func make(
        receipts: [PackageReceipt],
        fuseTDirectoryExists: Bool,
        sshfsExecutable: Bool,
        sshfsCLIVersion: String? = nil
    ) -> DependencyInstallation {
        let fuseTVersion = bestVersion(
            in: receipts.filter { $0.identifier.hasPrefix("org.fuse-t.core") }
        )
        let sshfsReceiptVersion = bestVersion(
            in: receipts.filter { $0.identifier.hasPrefix("org.sshfs") }
        )
        let sshfsVersion = sshfsReceiptVersion
            ?? (sshfsExecutable ? sshfsCLIVersion : nil)

        var needsUpgrade = false
        if fuseTDirectoryExists,
           let raw = fuseTVersion,
           let installed = AppVersion(raw),
           let minimum = AppVersion(minimumFuseTVersion) {
            needsUpgrade = installed < minimum
        }

        return DependencyInstallation(
            fuseTInstalled: fuseTDirectoryExists,
            fuseTVersion: fuseTVersion,
            sshfsInstalled: sshfsExecutable,
            sshfsVersion: sshfsVersion,
            fuseTNeedsUpgrade: needsUpgrade
        )
    }

    /// Reads the live system. Package inspection is best-effort: a failure to
    /// list receipts leaves the versions nil rather than blocking setup.
    public static func detect() -> DependencyInstallation {
        let receipts = installedReceipts()
        let fuseTDirectory = "/Library/Application Support/fuse-t"
        let sshfsPath = RemoteDrivePaths.sshfs
        let sshfsExecutable = FileManager.default.isExecutableFile(atPath: sshfsPath)

        var cliVersion: String?
        let hasSSHFSReceipt = receipts.contains { $0.identifier.hasPrefix("org.sshfs") }
        if sshfsExecutable, !hasSSHFSReceipt {
            cliVersion = sshfsCommandLineVersion(at: sshfsPath)
        }

        return make(
            receipts: receipts,
            fuseTDirectoryExists: FileManager.default.fileExists(atPath: fuseTDirectory),
            sshfsExecutable: sshfsExecutable,
            sshfsCLIVersion: cliVersion
        )
    }

    // MARK: - Package receipts

    private static let pkgutil = "/usr/sbin/pkgutil"

    private static func installedReceipts() -> [PackageReceipt] {
        guard let listing = try? ProcessRunner.run(
            executable: pkgutil,
            arguments: ["--pkgs"],
            timeout: 5
        ) else { return [] }

        var receipts: [PackageReceipt] = []
        for identifier in listing.stdout
            .split(whereSeparator: \.isNewline)
            .map({ $0.trimmingCharacters(in: .whitespaces) })
        where isDependencyReceipt(identifier) {
            guard let version = packageVersion(identifier) else { continue }
            receipts.append(PackageReceipt(identifier: identifier, version: version))
        }
        return receipts
    }

    private static func isDependencyReceipt(_ identifier: String) -> Bool {
        identifier.hasPrefix("org.fuse-t.core") || identifier.hasPrefix("org.sshfs")
    }

    private static func packageVersion(_ identifier: String) -> String? {
        guard let info = try? ProcessRunner.run(
            executable: pkgutil,
            arguments: ["--pkg-info", identifier],
            timeout: 5
        ) else { return nil }
        return info.stdout
            .split(whereSeparator: \.isNewline)
            .map({ $0.trimmingCharacters(in: .whitespaces) })
            .first { $0.hasPrefix("version:") }?
            .split(separator: ":", maxSplits: 1)
            .last?
            .trimmingCharacters(in: .whitespaces)
    }

    /// Whether the machine now runs at least `version` of a freshly installed
    /// package. Used by the post-install poll: FUSE-T is compared by version,
    /// while sshfs is satisfied by its executable because upstream's installer
    /// refuses to replace an existing installation, so presence is the only
    /// state it can reach.
    public func satisfies(_ package: DependencyPackage, version: AppVersion) -> Bool {
        switch package {
        case .fuseT:
            guard fuseTInstalled,
                  let raw = fuseTVersion,
                  let installed = AppVersion(raw)
            else { return false }
            return installed >= version
        case .sshfs:
            return sshfsInstalled
        }
    }

    // MARK: - Versions

    private static func bestVersion(in receipts: [PackageReceipt]) -> String? {
        guard !receipts.isEmpty else { return nil }
        let parsed = receipts.compactMap { receipt -> (AppVersion, String)? in
            guard let version = AppVersion(receipt.version) else { return nil }
            return (version, receipt.version)
        }
        if let best = parsed.max(by: { $0.0 < $1.0 }) {
            return best.1
        }
        // No receipt parses (an unusual build): show one as-is without
        // pretending to know whether it is out of date.
        return receipts.first?.version
    }

    private static func sshfsCommandLineVersion(at path: String) -> String? {
        guard let result = try? ProcessRunner.run(
            executable: path,
            arguments: ["--version"],
            timeout: 5
        ) else { return nil }
        for line in result.combinedOutput.split(whereSeparator: \.isNewline) {
            let text = line.trimmingCharacters(in: .whitespaces)
            guard text.lowercased().contains("version") else { continue }
            if let token = firstVersionToken(in: text) { return token }
            return text
        }
        return nil
    }

    private static func firstVersionToken(in text: String) -> String? {
        var current = ""
        for character in text {
            if character.isNumber || character == "." {
                current.append(character)
            } else if !current.isEmpty {
                if current.contains("."), AppVersion(current) != nil { return current }
                current = ""
            }
        }
        if current.contains("."), AppVersion(current) != nil { return current }
        return nil
    }
}
