import CryptoKit
import Foundation
import Testing
@testable import RemoteDriveCore

@Suite("Package installer")
struct PackageInstallerTests {
    @Test func happyPathWritesFinalFile() async throws {
        let bytes = Data("fuse-t installer payload".utf8)
        let directory = try makeCacheDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let digest = hexDigest(bytes)
        let installer = makeInstaller(
            package: .fuseT,
            release: releaseJSON(
                tag: "v1.2.9",
                package: .fuseT,
                assetName: "fuse-t-macos-installer-1.2.9.pkg",
                size: Int64(bytes.count),
                digest: digest
            ),
            downloader: FakeDownloader(outcome: .write(bytes)),
            cacheDirectory: directory
        )

        let prepared = try await installer.prepare(progress: { _ in })

        #expect(prepared.release.package == .fuseT)
        #expect(prepared.release.version == AppVersion("1.2.9"))
        #expect(prepared.fileURL.lastPathComponent == "fuse-t-installer-1.2.9.pkg")
        #expect(prepared.sha256 == digest)
        #expect(prepared.signature.isTrusted)
        #expect(try Data(contentsOf: prepared.fileURL) == bytes)
        #expect(cacheContents(directory) == ["fuse-t-installer-1.2.9.pkg"])
    }

    @Test func digestMismatchRemovesFile() async throws {
        let bytes = Data("tampered payload".utf8)
        let directory = try makeCacheDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let expected = String(repeating: "0", count: 64)
        let actual = hexDigest(bytes)
        let installer = makeInstaller(
            package: .fuseT,
            release: releaseJSON(
                tag: "v1.2.9",
                package: .fuseT,
                assetName: "fuse-t-macos-installer-1.2.9.pkg",
                size: Int64(bytes.count),
                digest: expected
            ),
            downloader: FakeDownloader(outcome: .write(bytes)),
            cacheDirectory: directory
        )

        await #expect(
            throws: PackageVerificationError.digestMismatch(expected: expected, actual: actual)
        ) {
            try await installer.prepare(progress: { _ in })
        }
        #expect(cacheContents(directory).isEmpty)
    }

    @Test func absentDigestIsAcceptedWithSignature() async throws {
        let bytes = Data("sshfs installer payload".utf8)
        let directory = try makeCacheDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let installer = makeInstaller(
            package: .sshfs,
            release: releaseJSON(
                tag: "v1.0.2",
                package: .sshfs,
                assetName: "sshfs-macos-installer-1.0.2.pkg",
                size: Int64(bytes.count),
                digest: nil
            ),
            downloader: FakeDownloader(outcome: .write(bytes)),
            cacheDirectory: directory
        )

        let prepared = try await installer.prepare(progress: { _ in })

        #expect(prepared.fileURL.lastPathComponent == "sshfs-installer-1.0.2.pkg")
        #expect(prepared.sha256 == hexDigest(bytes))
    }

    @Test func untrustedSignatureRemovesFile() async throws {
        let bytes = Data("signed by someone else".utf8)
        let directory = try makeCacheDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let installer = makeInstaller(
            package: .fuseT,
            release: releaseJSON(
                tag: "v1.2.9",
                package: .fuseT,
                assetName: "fuse-t-macos-installer-1.2.9.pkg",
                size: Int64(bytes.count),
                digest: hexDigest(bytes)
            ),
            downloader: FakeDownloader(outcome: .write(bytes)),
            signatures: FakeSignatureChecker(outcome: .untrusted),
            cacheDirectory: directory
        )

        await #expect(throws: PackageSignatureError.untrustedSigner("someone else (ABCD123456)")) {
            try await installer.prepare(progress: { _ in })
        }
        #expect(cacheContents(directory).isEmpty)
    }

    @Test func downloadFailureRemovesPartial() async throws {
        let bytes = Data("half a package".utf8)
        let directory = try makeCacheDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let installer = makeInstaller(
            package: .fuseT,
            release: releaseJSON(
                tag: "v1.2.9",
                package: .fuseT,
                assetName: "fuse-t-macos-installer-1.2.9.pkg",
                size: Int64(bytes.count) * 2,
                digest: nil
            ),
            downloader: FakeDownloader(outcome: .partialThenFail(bytes, .transport)),
            cacheDirectory: directory
        )

        await #expect(throws: PackageInstallError.self) {
            try await installer.prepare(progress: { _ in })
        }
        #expect(cacheContents(directory).isEmpty)
    }

    @Test func cancellationRemovesPartial() async throws {
        let bytes = Data("half a package".utf8)
        let directory = try makeCacheDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let installer = makeInstaller(
            package: .fuseT,
            release: releaseJSON(
                tag: "v1.2.9",
                package: .fuseT,
                assetName: "fuse-t-macos-installer-1.2.9.pkg",
                size: Int64(bytes.count) * 2,
                digest: nil
            ),
            downloader: FakeDownloader(outcome: .partialThenFail(bytes, .cancelled)),
            cacheDirectory: directory
        )

        await #expect(throws: CancellationError.self) {
            try await installer.prepare(progress: { _ in })
        }
        #expect(cacheContents(directory).isEmpty)
    }

    @Test func replacingAnOlderFileSucceeds() async throws {
        let old = Data("previous version".utf8)
        let bytes = Data("fuse-t installer payload".utf8)
        let directory = try makeCacheDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let finalURL = directory.appendingPathComponent(
            "fuse-t-installer-1.2.9.pkg",
            isDirectory: false
        )
        try old.write(to: finalURL)
        let installer = makeInstaller(
            package: .fuseT,
            release: releaseJSON(
                tag: "v1.2.9",
                package: .fuseT,
                assetName: "fuse-t-macos-installer-1.2.9.pkg",
                size: Int64(bytes.count),
                digest: hexDigest(bytes)
            ),
            downloader: FakeDownloader(outcome: .write(bytes)),
            cacheDirectory: directory
        )

        let prepared = try await installer.prepare(progress: { _ in })

        #expect(try Data(contentsOf: prepared.fileURL) == bytes)
        #expect(cacheContents(directory) == ["fuse-t-installer-1.2.9.pkg"])
    }

    @Test func cancellationBeforePublishLeavesNoPackage() async throws {
        let bytes = Data("fuse-t installer payload".utf8)
        let directory = try makeCacheDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let gate = Gate()
        let installer = makeInstaller(
            package: .fuseT,
            release: releaseJSON(
                tag: "v1.2.9",
                package: .fuseT,
                assetName: "fuse-t-macos-installer-1.2.9.pkg",
                size: Int64(bytes.count),
                digest: hexDigest(bytes)
            ),
            downloader: FakeDownloader(outcome: .writeThenWait(bytes, gate)),
            cacheDirectory: directory
        )

        let task = Task { try await installer.prepare(progress: { _ in }) }
        // Wait until the download has written its partial and is parked.
        var spins = 0
        while cacheContents(directory).isEmpty, spins < 500 {
            try await Task.sleep(for: .milliseconds(10))
            spins += 1
        }
        task.cancel()
        await gate.open()

        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(cacheContents(directory).isEmpty)
    }

    @Test func removePartialDownloadsDeletesOnlyItsOwnPartials() throws {
        let directory = try makeCacheDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let leftovers = [
            "fuse-t-installer-1.2.9.pkg.partial",
            "fuse-t-installer-1.2.8.9E2F.pkg.partial",
            "fuse-t-installer-1.2.9.pkg",
            "sshfs-installer-1.0.2.pkg.partial",
            "notes.txt"
        ]
        for name in leftovers {
            try Data("x".utf8).write(to: directory.appendingPathComponent(name))
        }
        let installer = makeInstaller(
            package: .fuseT,
            release: releaseJSON(
                tag: "v1.2.9",
                package: .fuseT,
                assetName: "fuse-t-macos-installer-1.2.9.pkg",
                size: 1,
                digest: nil
            ),
            downloader: FakeDownloader(outcome: .write(Data())),
            cacheDirectory: directory
        )

        installer.removePartialDownloads()

        #expect(
            cacheContents(directory) == [
                "fuse-t-installer-1.2.9.pkg",
                "notes.txt",
                "sshfs-installer-1.0.2.pkg.partial"
            ]
        )
    }

    @Test func sweepRemovesEveryPartial() throws {
        let directory = try makeCacheDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        for name in [
            "fuse-t-installer-1.2.9.pkg.partial",
            "sshfs-installer-1.0.2.A1B2.pkg.partial",
            "sshfs-installer-1.0.2.pkg"
        ] {
            try Data("x".utf8).write(to: directory.appendingPathComponent(name))
        }

        PackageInstaller.sweepPartialDownloads(cacheDirectory: directory)

        #expect(cacheContents(directory) == ["sshfs-installer-1.0.2.pkg"])
    }

    // MARK: - Fixtures

    private func makeInstaller(
        package: DependencyPackage,
        release: Data,
        downloader: FakeDownloader,
        signatures: FakeSignatureChecker = FakeSignatureChecker(
            outcome: .trusted(
                PackageSignature(
                    description: "Developer ID Installer: alex fishman (6DY7Z4SVDZ)",
                    teamIdentifier: "6DY7Z4SVDZ"
                )
            )
        ),
        cacheDirectory: URL
    ) -> PackageInstaller {
        PackageInstaller(
            package: package,
            releases: DependencyReleaseService(retryDelay: .zero) { _ in
                (release, Self.okResponse())
            },
            downloader: downloader,
            signatures: signatures,
            cacheDirectory: cacheDirectory
        )
    }

    private func releaseJSON(
        tag: String,
        package: DependencyPackage,
        assetName: String,
        size: Int64,
        digest: String?
    ) -> Data {
        var asset: [String: Any] = [
            "name": assetName,
            "size": size,
            "browser_download_url": "https://github.com/\(package.repository)/releases/download/\(tag)/\(assetName)"
        ]
        asset["digest"] = digest.map { "sha256:\($0)" } ?? NSNull()
        let object: [String: Any] = ["tag_name": tag, "assets": [asset]]
        return try! JSONSerialization.data(withJSONObject: object)
    }

    private func makeCacheDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("PackageInstallerTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func cacheContents(_ directory: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).sorted()
    }

    private func hexDigest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func okResponse() -> HTTPURLResponse {
        HTTPURLResponse(
            url: URL(string: "https://api.github.com/")!,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: nil
        )!
    }
}

private actor Gate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        for waiter in waiters { waiter.resume() }
        waiters.removeAll()
    }
}

private struct FakeDownloader: PackageDownloading {
    enum Failure: Sendable {
        case transport
        case cancelled
    }

    enum Outcome {
        case write(Data)
        case writeThenWait(Data, Gate)
        case partialThenFail(Data, Failure)
    }

    let outcome: Outcome

    func download(
        from url: URL,
        to destination: URL,
        expectedSize: Int64,
        progress: @Sendable (Double) -> Void
    ) async throws {
        switch outcome {
        case let .write(data):
            try data.write(to: destination)
            progress(1)
        case let .writeThenWait(data, gate):
            try data.write(to: destination)
            progress(0.5)
            // Cancellation must not abort this step: the point is that the
            // surrounding task is cancelled while the download is finishing.
            await gate.wait()
        case let .partialThenFail(data, failure):
            try data.write(to: destination)
            progress(0.5)
            switch failure {
            case .transport:
                throw URLError(.networkConnectionLost)
            case .cancelled:
                throw CancellationError()
            }
        }
    }
}

private struct FakeSignatureChecker: PackageSignatureChecking {
    enum Outcome: Sendable {
        case trusted(PackageSignature)
        case untrusted
    }

    let outcome: Outcome

    func check(_ packageURL: URL) throws -> PackageSignature {
        switch outcome {
        case let .trusted(signature):
            return signature
        case .untrusted:
            throw PackageSignatureError.untrustedSigner("someone else (ABCD123456)")
        }
    }
}
