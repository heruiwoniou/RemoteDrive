import Foundation
import os

/// A downloaded, verified installer waiting for `Installer` to run it.
public struct PreparedPackage: Equatable, Sendable {
    public let release: DependencyRelease
    public let fileURL: URL
    public let signature: PackageSignature
    public let sha256: String

    public init(
        release: DependencyRelease,
        fileURL: URL,
        signature: PackageSignature,
        sha256: String
    ) {
        self.release = release
        self.fileURL = fileURL
        self.signature = signature
        self.sha256 = sha256
    }
}

public enum PackageInstallError: Error, Equatable, CustomStringConvertible {
    case downloadFailed(String)
    case notPrepared

    public var description: String {
        switch self {
        case let .downloadFailed(detail):
            return localized("下载安装包失败：%@", detail)
        case .notPrepared:
            return localized("安装包尚未准备好")
        }
    }
}

/// `FileManager` is documented as thread-safe for the operations used here
/// (create, move, remove), and every other dependency is `Sendable`, so the
/// installer can be handed to a background task as-is.
extension PackageInstaller: @unchecked Sendable {}

/// Fetches, verifies, and stages an upstream installer.
///
/// Nothing here runs with privileges: the prepared `.pkg` is handed to
/// `Installer`, which asks the user for authorization itself. That keeps the
/// app free of admin prompts and TCC changes.
public struct PackageInstaller {
    private static let log = Logger(subsystem: "com.remotedrive", category: "supervisor")

    public let package: DependencyPackage
    private let releases: DependencyReleaseService
    private let downloader: any PackageDownloading
    private let signatures: any PackageSignatureChecking
    private let cacheDirectory: URL
    private let fileManager: FileManager

    public init(
        package: DependencyPackage,
        releases: DependencyReleaseService,
        downloader: any PackageDownloading,
        signatures: any PackageSignatureChecking,
        cacheDirectory: URL = RemoteDrivePaths.dependencyCacheDirectory,
        fileManager: FileManager = .default
    ) {
        self.package = package
        self.releases = releases
        self.downloader = downloader
        self.signatures = signatures
        self.cacheDirectory = cacheDirectory
        self.fileManager = fileManager
    }

    /// Downloads the latest release, checks its size and digest, checks the
    /// Developer ID signature, and moves it to its final cache path.
    ///
    /// Any failure removes the attempt's own partial file, and cancellation
    /// before the move publishes nothing: a later attempt starts from a clean
    /// slate instead of trusting a half-written download.
    public func prepare(
        progress: @Sendable (Double) -> Void
    ) async throws -> PreparedPackage {
        let release = try await releases.latest(for: package)
        try fileManager.createDirectory(
            at: cacheDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let finalURL = cacheDirectory.appendingPathComponent(
            "\(package.cacheFilePrefix)\(release.version.raw).pkg",
            isDirectory: false
        )
        // Each attempt downloads into its own partial: a cancelled or retried
        // attempt can then only ever delete its own bytes, never the file a
        // newer attempt is writing to the same deterministic final path.
        let partialURL = cacheDirectory.appendingPathComponent(
            "\(package.cacheFilePrefix)\(release.version.raw).\(UUID().uuidString).pkg.partial",
            isDirectory: false
        )

        do {
            do {
                try await downloader.download(
                    from: release.downloadURL,
                    to: partialURL,
                    expectedSize: release.byteCount,
                    progress: progress
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw PackageInstallError.downloadFailed(Self.detail(of: error))
            }

            try PackageVerification.verify(
                fileAt: partialURL,
                expectedSize: release.byteCount,
                digest: release.sha256Digest
            )
            let sha256 = try PackageVerification.sha256(ofFileAt: partialURL)
            let signature = try signatures.check(partialURL)

            // Digest and signature checks are not cancellation-aware, so a
            // quit can land while they run. Publishing a package nobody waits
            // for any more would leave it behind with no owner.
            try Task.checkCancellation()

            if fileManager.fileExists(atPath: finalURL.path) {
                try fileManager.removeItem(at: finalURL)
            }
            try fileManager.moveItem(at: partialURL, to: finalURL)

            Self.log.info(
                "Prepared \(self.package.displayName, privacy: .public) \(release.version.raw, privacy: .public) sha256=\(sha256, privacy: .public)"
            )
            return PreparedPackage(
                release: release,
                fileURL: finalURL,
                signature: signature,
                sha256: sha256
            )
        } catch {
            try? fileManager.removeItem(at: partialURL)
            throw error
        }
    }

    /// Deletes the partial downloads this package left behind. A partial is
    /// never handed to `Installer`, so removing one cannot abort an install.
    public func removePartialDownloads() {
        Self.removePartials(in: cacheDirectory, matching: package.cacheFilePrefix, fileManager: fileManager)
    }

    /// Launch-time sweep: a crash or a quit mid-download can leave a partial
    /// in the cache, and nothing will ever read it again.
    public static func sweepPartialDownloads(
        cacheDirectory: URL = RemoteDrivePaths.dependencyCacheDirectory,
        fileManager: FileManager = .default
    ) {
        removePartials(in: cacheDirectory, matching: "", fileManager: fileManager)
    }

    private static func removePartials(
        in directory: URL,
        matching prefix: String,
        fileManager: FileManager
    ) {
        let names = (try? fileManager.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names
        where name.hasPrefix(prefix) && name.hasSuffix(".pkg.partial") {
            try? fileManager.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    /// Keeps the user-facing text in the app's own words instead of the
    /// generic bridged `localizedDescription` for custom error types.
    private static func detail(of error: Error) -> String {
        if let described = error as? any CustomStringConvertible {
            return described.description
        }
        return error.localizedDescription
    }
}
