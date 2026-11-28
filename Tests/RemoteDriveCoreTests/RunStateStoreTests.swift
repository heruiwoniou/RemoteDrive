import Foundation
import Testing
@testable import RemoteDriveCore

/// Exercises the on-disk run state against a throwaway HOME.
///
/// Serialized: `RemoteDrivePaths` reads the environment on every access, so two
/// tests pointing it at different directories must not overlap.
@Suite("Run state and secret storage", .serialized)
struct RunStateStoreTests {
    private func withTemporaryHome<T>(_ body: (URL) throws -> T) rethrows -> T {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("remotedrive-tests-\(UUID().uuidString)", isDirectory: true)
        let previousHome = ProcessInfo.processInfo.environment["REMOTEDRIVE_HOME"]
        let previousRuntime = ProcessInfo.processInfo.environment["REMOTEDRIVE_RUNTIME"]
        setenv("REMOTEDRIVE_HOME", root.path, 1)
        setenv("REMOTEDRIVE_RUNTIME", root.appendingPathComponent("runtime").path, 1)
        defer {
            if let previousHome {
                setenv("REMOTEDRIVE_HOME", previousHome, 1)
            } else {
                unsetenv("REMOTEDRIVE_HOME")
            }
            if let previousRuntime {
                setenv("REMOTEDRIVE_RUNTIME", previousRuntime, 1)
            } else {
                unsetenv("REMOTEDRIVE_RUNTIME")
            }
            try? FileManager.default.removeItem(at: root)
        }
        return try body(root)
    }

    @Test func saveLoadRemoveRoundTrip() throws {
        try withTemporaryHome { _ in
            let state = RunState(
                name: "dev",
                host: "example.com",
                port: 22,
                username: "me",
                remotePath: "/home/me",
                mountPoint: "/Volumes/RemoteDrive/dev",
                socketPath: "/tmp/dev.sock",
                sshfsPID: 4242,
                supervisorPID: 4343
            )
            try RunStateStore.save(state)

            let loaded = try #require(try RunStateStore.load(name: "dev"))
            #expect(loaded.name == "dev")
            #expect(loaded.sshfsPID == 4242)
            #expect(loaded.mountPoint == "/Volumes/RemoteDrive/dev")

            let all = try RunStateStore.loadAll()
            #expect(all.count == 1)

            RunStateStore.remove(name: "dev")
            #expect(try RunStateStore.load(name: "dev") == nil)
            #expect(try RunStateStore.loadAll().isEmpty)
        }
    }

    @Test func stateFileIsPrivate() throws {
        try withTemporaryHome { _ in
            try RunStateStore.save(
                RunState(
                    name: "dev",
                    host: "h",
                    port: 22,
                    username: "u",
                    remotePath: "/",
                    mountPoint: "/Volumes/RemoteDrive/dev",
                    socketPath: "/tmp/dev.sock",
                    sshfsPID: 1,
                    supervisorPID: 2
                )
            )
            let attributes = try FileManager.default.attributesOfItem(
                atPath: RemoteDrivePaths.runStateFile(for: "dev").path
            )
            #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        }
    }

    @Test func secretFileStoreRoundTrip() throws {
        try withTemporaryHome { _ in
            let id = UUID()
            #expect(SecretFileStore.password(for: id) == nil)

            try SecretFileStore.setPassword("s3cret", for: id)
            #expect(SecretFileStore.password(for: id) == "s3cret")

            let attributes = try FileManager.default.attributesOfItem(
                atPath: SecretFileStore.fileURL(for: id).path
            )
            #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)

            SecretFileStore.deletePassword(for: id)
            #expect(SecretFileStore.password(for: id) == nil)
        }
    }

    @Test func stateFileDoesNotContainSecrets() throws {
        try withTemporaryHome { _ in
            try RunStateStore.save(
                RunState(
                    name: "dev",
                    host: "h",
                    port: 22,
                    username: "u",
                    remotePath: "/",
                    mountPoint: "/Volumes/RemoteDrive/dev",
                    socketPath: "/tmp/dev.sock",
                    sshfsPID: 1,
                    supervisorPID: 2
                )
            )
            let text = try String(
                contentsOf: RemoteDrivePaths.runStateFile(for: "dev"),
                encoding: .utf8
            )
            #expect(!text.lowercased().contains("password"))
            #expect(!text.lowercased().contains("secret"))
        }
    }
}
