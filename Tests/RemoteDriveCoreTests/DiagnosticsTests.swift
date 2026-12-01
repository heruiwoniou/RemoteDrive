import Foundation
import Testing
@testable import RemoteDriveCore

@Suite("Diagnostics")
struct DiagnosticsTests {
    @Test func redactsCredentialLookingValues() {
        let input = """
        \u{5BC6}\u{7801}=hunter2
        REMOTEDRIVE_ASKPASS_TOKEN=abc123
        ssh://me:secretpw@example.com/path
        passphrase: topsecret
        ordinary line: tokenization is fine
        """
        let output = Diagnostics.redact(input)
        #expect(!output.contains("hunter2"))
        #expect(!output.contains("abc123"))
        #expect(!output.contains("secretpw"))
        #expect(!output.contains("topsecret"))
        #expect(output.contains("<redacted>"))
        #expect(output.contains("tokenization is fine"))
    }

    @Test func reportHasSectionsAndConnectionSummary() {
        let connection = Connection(
            name: "diag-test",
            host: "example.com",
            port: 2222,
            username: "tester",
            remotePath: "~/data",
            auth: .agent,
            readOnly: true,
            autoConnect: true
        )
        let report = Diagnostics.makeReport(connections: [connection])
        #expect(report.contains("RemoteDrive diagnostics"))
        #expect(report.contains("== Mount table ("))
        #expect(report.contains("== Connections (1) =="))
        #expect(report.contains("- diag-test: tester@example.com:2222 ~/data"))
        #expect(report.contains("read-only"))
        #expect(report.contains("autoConnect"))
        #expect(report.contains("== Logs =="))
        // The attempt that failed is archived as `.1` by the next attempt, so
        // a report made after a retry still carries the failure.
        #expect(report.contains("diag-test-sshfs.log.1"))
        #expect(report.hasSuffix("\n"))
    }

    @Test func redactsHTTPAndFTPUserInfo() {
        let output = Diagnostics.redact(
            "https://me:s3cret@example.com/dav\n"
                + "ftp://me:s3cret@example.com/"
        )
        #expect(!output.contains("s3cret"))
        #expect(output.contains("https://me:<redacted>@example.com/dav"))
        #expect(output.contains("ftp://me:<redacted>@example.com/"))
    }

    /// A URL without userinfo can still have a port and a later `@` (an icon
    /// variant, a query value). The redaction must not mistake the port for a
    /// credential just because it sits before that `@`.
    @Test func redactionLeavesPortsAndLaterAtSignsAlone() {
        let input = "https://example.com:8443/icons/star@2x.png\n"
            + "ftp://mirror.example.com:21/pub/file@2026.tar.gz"
        #expect(Diagnostics.redact(input) == input)
    }

    @Test func diagnosticsIncludesWebDAVAndFTPLogs() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("remotedrive-logs-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let webdav = Connection(
            name: "dav",
            host: "example.com",
            port: 443,
            username: "me",
            remotePath: "/dav",
            auth: .password,
            protocolKind: .webdav
        )
        let ftp = Connection(
            name: "files",
            host: "example.com",
            port: 21,
            username: "me",
            remotePath: "/",
            auth: .password,
            protocolKind: .ftp,
            readOnly: true
        )
        try Data("webdav mount ready\n".utf8)
            .write(to: directory.appendingPathComponent("dav-webdav.log"))
        try Data("ftp mount ready\n".utf8)
            .write(to: directory.appendingPathComponent("files-ftp.log"))

        let report = Diagnostics.makeReport(
            connections: [webdav, ftp],
            logsDirectory: directory
        )
        #expect(report.contains("-- dav webdav ("))
        #expect(report.contains("-- files ftp ("))
        #expect(report.contains("webdav mount ready"))
        #expect(report.contains("ftp mount ready"))
    }

    @Test func reportNamesTheConnectionProtocol() {
        let connection = Connection(
            name: "dav-diag",
            host: "example.com",
            port: 443,
            username: "me",
            remotePath: "/dav",
            auth: .agent,
            protocolKind: .webdav
        )
        let report = Diagnostics.makeReport(connections: [connection])
        #expect(report.contains("protocol=webdav"))
    }

    @Test func writeCreatesPrivateFile() throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("remotedrive-diagnostics-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }

        let url = try Diagnostics.write("secret=value\n", to: directory)
        let contents = try String(contentsOf: url, encoding: .utf8)
        #expect(contents == "secret=value\n")

        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect(attributes[.posixPermissions] as? Int == 0o600)
    }
}

@Suite("Log rotation")
struct LogRotationTests {
    private func makeDirectory() throws -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("remotedrive-log-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true
        )
        return url
    }

    private func write(_ text: String, to url: URL) throws {
        try Data(text.utf8).write(to: url)
    }

    @Test func smallFileIsLeftAlone() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("unmount.log")
        try write("small", to: url)

        LogRotation.rotateIfNeeded(url, maxBytes: 100, keep: 2)
        #expect(FileManager.default.fileExists(atPath: url.path))
        #expect(!FileManager.default.fileExists(atPath: url.path + ".1"))
    }

    /// The sshfs log is truncated when an attempt starts, so the attempt that
    /// just failed has to be archived first — whatever its size.
    @Test func rotateArchivesASmallFileToo() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("agentrys-sshfs.log")
        try write("boom", to: url)

        LogRotation.rotate(url, keep: 1)

        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(
            try String(contentsOfFile: url.path + ".1", encoding: .utf8) == "boom"
        )
    }

    @Test func rotateLeavesAnEmptyFileAlone() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("agentrys-sshfs.log")
        FileManager.default.createFile(atPath: url.path, contents: nil)

        LogRotation.rotate(url, keep: 1)

        #expect(FileManager.default.fileExists(atPath: url.path))
        #expect(!FileManager.default.fileExists(atPath: url.path + ".1"))
    }

    @Test func largeFileBecomesFirstArchive() throws {        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("unmount.log")
        try write(String(repeating: "a", count: 200), to: url)

        LogRotation.rotateIfNeeded(url, maxBytes: 100, keep: 2)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        let archived = try String(contentsOfFile: url.path + ".1", encoding: .utf8)
        #expect(archived.count == 200)
    }

    @Test func archivesShiftAndOldestIsDropped() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("unmount.log")

        try write(String(repeating: "old", count: 80), to: url)
        LogRotation.rotateIfNeeded(url, maxBytes: 100, keep: 2)
        try write(String(repeating: "new", count: 80), to: url)
        LogRotation.rotateIfNeeded(url, maxBytes: 100, keep: 2)

        let first = try String(contentsOfFile: url.path + ".1", encoding: .utf8)
        let second = try String(contentsOfFile: url.path + ".2", encoding: .utf8)
        #expect(first.hasPrefix("new"))
        #expect(second.hasPrefix("old"))
        #expect(!FileManager.default.fileExists(atPath: url.path + ".3"))
    }
}
