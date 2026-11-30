import Foundation
import Testing
@testable import RemoteDriveCore

/// A failed mount is explained by what sshfs printed, and the only copy of
/// that output is the session log. The retry that follows a failure used to
/// truncate it, so by the time the user could send a diagnostics export the
/// evidence was gone (the 2026-11-30 first-mount report had nothing).
@Suite("sshfs session log")
struct SSHFSSessionLogTests {
    @Test func thePreviousAttemptsOutputSurvivesTheNextAttempt() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let logURL = directory.appendingPathComponent("agentrys-sshfs.log")
        try Data("ssh: connect to host: Connection refused\n".utf8).write(to: logURL)

        let handle = try SSHFSSession.prepareLog(at: logURL)
        defer { try? handle.close() }

        #expect(
            try String(contentsOfFile: logURL.path + ".1", encoding: .utf8)
                == "ssh: connect to host: Connection refused\n"
        )
        #expect(try String(contentsOf: logURL, encoding: .utf8).isEmpty)
    }

    /// A mount that failed before sshfs wrote anything must not leave an
    /// empty archive behind; it would only look like evidence.
    @Test func anEmptyLogIsNotKept() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let logURL = directory.appendingPathComponent("agentrys-sshfs.log")
        FileManager.default.createFile(atPath: logURL.path, contents: nil)

        let handle = try SSHFSSession.prepareLog(at: logURL)
        defer { try? handle.close() }

        #expect(!FileManager.default.fileExists(atPath: logURL.path + ".1"))
        #expect(FileManager.default.fileExists(atPath: logURL.path))
    }

    @Test func onlyTheMostRecentPreviousAttemptIsKept() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let logURL = directory.appendingPathComponent("agentrys-sshfs.log")
        try Data("older\n".utf8).write(to: URL(fileURLWithPath: logURL.path + ".1"))
        try Data("newer\n".utf8).write(to: logURL)

        let handle = try SSHFSSession.prepareLog(at: logURL)
        defer { try? handle.close() }

        #expect(
            try String(contentsOfFile: logURL.path + ".1", encoding: .utf8) == "newer\n"
        )
        #expect(!FileManager.default.fileExists(atPath: logURL.path + ".2"))
    }

    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("SSHFSSessionLog-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true
        )
        return url
    }
}
