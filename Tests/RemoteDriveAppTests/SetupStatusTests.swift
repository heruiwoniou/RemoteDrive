import Foundation
import Testing
@testable import RemoteDriveApp
import RemoteDriveCore

@Suite("Setup readiness")
struct SetupStatusTests {
    private func status(
        volume: Bool = true,
        issue: String? = nil,
        fuseT: Bool = false,
        sshfs: Bool = false
    ) -> SetupStatus {
        var status = SetupStatus()
        status.volumeReady = volume
        status.volumeIssue = issue
        status.fuseTInstalled = fuseT
        status.sshfsInstalled = sshfs
        status.checked = true
        return status
    }

    private func connection(_ kind: ConnectionProtocol) -> Connection {
        Connection(
            name: "setup-\(kind.rawValue)",
            host: "example.com",
            port: kind == .webdav ? 443 : 22,
            username: "me",
            remotePath: kind == .webdav ? "/dav" : "/home/me",
            auth: .agent,
            protocolKind: kind
        )
    }

    @Test func nativeOnlyConnectionsDoNotNeedFUSEOrSSHFS() {
        let webdav = connection(.webdav)

        #expect(status(volume: true).isReady(for: [webdav]))
        #expect(status(volume: true, fuseT: true).isReady(for: [webdav]))
        #expect(!status(volume: false, fuseT: true, sshfs: true).isReady(for: [webdav]))
        #expect(!status(volume: true, issue: "name conflict").isReady(for: [webdav]))
    }

    @Test func sshOrSFTPConnectionsStillRequireBothDependencies() {
        for kind in [ConnectionProtocol.ssh, .sftp] {
            let ssh = connection(kind)
            #expect(!status(volume: true).isReady(for: [ssh]))
            #expect(!status(volume: true, fuseT: true).isReady(for: [ssh]))
            #expect(!status(volume: true, sshfs: true).isReady(for: [ssh]))
            #expect(status(volume: true, fuseT: true, sshfs: true).isReady(for: [ssh]))
        }
    }

    @Test func theVolumeIsAlwaysRequired() {
        #expect(!status(volume: false, fuseT: true, sshfs: true).isReady(for: []))
        #expect(!status(volume: false).isReady(for: [connection(.webdav)]))
        #expect(status(volume: true, fuseT: true, sshfs: true).isReady(for: []))
        // First launch keeps the wizard: with no connections at all, the
        // FUSE-T and sshfs prerequisites are still part of readiness.
        #expect(!status(volume: true).isReady(for: []))
    }
}
