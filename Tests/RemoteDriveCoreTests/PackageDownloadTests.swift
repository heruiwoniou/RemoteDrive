import Foundation
import Testing
@testable import RemoteDriveCore

@Suite("Package download and verification")
struct PackageDownloadTests {
    @Test func sha256MatchesKnownBytes() throws {
        let url = try temporaryFile(Data("abc".utf8))
        defer { removeTemporaryFile(url) }
        #expect(
            try PackageVerification.sha256(ofFileAt: url)
                == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        )
    }

    @Test func verifyAcceptsMatchingDigest() throws {
        let data = Data("installer".utf8)
        let url = try temporaryFile(data)
        defer { removeTemporaryFile(url) }
        let digest = try PackageVerification.sha256(ofFileAt: url)

        try PackageVerification.verify(
            fileAt: url,
            expectedSize: Int64(data.count),
            digest: digest
        )
    }

    @Test func verifyRejectsMismatch() throws {
        let data = Data("installer".utf8)
        let url = try temporaryFile(data)
        defer { removeTemporaryFile(url) }
        let expected = String(repeating: "0", count: 64)
        let actual = try PackageVerification.sha256(ofFileAt: url)

        #expect(
            throws: PackageVerificationError.digestMismatch(expected: expected, actual: actual)
        ) {
            try PackageVerification.verify(
                fileAt: url,
                expectedSize: Int64(data.count),
                digest: expected
            )
        }
    }

    @Test func verifyRejectsWrongSize() throws {
        let data = Data("installer".utf8)
        let url = try temporaryFile(data)
        defer { removeTemporaryFile(url) }

        #expect(
            throws: PackageVerificationError.sizeMismatch(
                expected: Int64(data.count) + 1,
                actual: Int64(data.count)
            )
        ) {
            try PackageVerification.verify(
                fileAt: url,
                expectedSize: Int64(data.count) + 1,
                digest: nil
            )
        }
    }

    @Test func verifyAllowsMissingDigest() throws {
        let data = Data("installer".utf8)
        let url = try temporaryFile(data)
        defer { removeTemporaryFile(url) }

        try PackageVerification.verify(
            fileAt: url,
            expectedSize: Int64(data.count),
            digest: nil
        )
    }

    @Test func verifyRejectsOversizedFile() throws {
        let url = try temporaryFile(Data())
        defer { removeTemporaryFile(url) }
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(PackageVerification.maximumBytes + 1))
        try handle.close()
        let actual = PackageVerification.maximumBytes + 1

        #expect(throws: PackageVerificationError.fileTooLarge(actual)) {
            try PackageVerification.verify(fileAt: url, expectedSize: actual, digest: nil)
        }
    }

    @Test func verifyMissingFileIsUnreadable() {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("missing-\(UUID().uuidString).pkg", isDirectory: false)

        #expect(throws: PackageVerificationError.unreadableFile(url.path)) {
            try PackageVerification.verify(fileAt: url, expectedSize: 1, digest: nil)
        }
    }

    // MARK: - Fixtures

    private func temporaryFile(_ data: Data) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PackageDownloadTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("package.pkg", isDirectory: false)
        try data.write(to: url)
        return url
    }

    private func removeTemporaryFile(_ url: URL) {
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }
}
