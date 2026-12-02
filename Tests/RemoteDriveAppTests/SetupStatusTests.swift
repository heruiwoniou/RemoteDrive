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

    /// A first launch that only wants WebDAV/FTP must not be trapped on the
    /// setup page: the SSH dependency rows are what block readiness, so the
    /// view can offer a non-blocking continue action.
    @Test func canContinueWhileOnlySSHDependenciesAreMissing() {
        // First launch: no connections yet, so the SSH pair is assumed needed.
        #expect(status(volume: true).canContinueWithoutSSHDependencies(for: []))
        #expect(status(volume: true, fuseT: true).canContinueWithoutSSHDependencies(for: []))
        #expect(status(volume: true, sshfs: true).canContinueWithoutSSHDependencies(for: []))
        // An SSH/SFTP connection exists and the pair is incomplete.
        #expect(
            status(volume: true).canContinueWithoutSSHDependencies(
                for: [connection(.sftp)]
            )
        )
        // Nothing is missing (or the native-only profile is already ready).
        #expect(
            !status(volume: true, fuseT: true, sshfs: true)
                .canContinueWithoutSSHDependencies(for: [])
        )
        #expect(
            !status(volume: true)
                .canContinueWithoutSSHDependencies(for: [connection(.webdav)])
        )
        // The volume is not optional: without it there is nothing to continue.
        #expect(
            !status(volume: false, issue: "name conflict")
                .canContinueWithoutSSHDependencies(for: [])
        )
    }

    /// The "Setup…" menu item must reach the setup page even when the current
    /// connections no longer need the SSH dependencies. With only WebDAV/FTP
    /// connections `isReady` is true, so readiness alone cannot decide it.
    @Test func theMenuRequestShowsTheSetupPageEvenWhenReady() {
        #expect(
            status(volume: true).showsSetupPage(
                for: [connection(.webdav)],
                deferred: false,
                requested: true
            )
        )
        #expect(
            status(volume: true, fuseT: true, sshfs: true).showsSetupPage(
                for: [connection(.ssh)],
                deferred: false,
                requested: true
            )
        )
    }

    @Test func aReadyNativeOnlyProfileShowsTheList() {
        #expect(
            !status(volume: true).showsSetupPage(
                for: [connection(.webdav)],
                deferred: false,
                requested: false
            )
        )
    }

    @Test func missingSSHDependenciesShowTheSetupPageUntilDeferred() {
        #expect(
            status(volume: true).showsSetupPage(
                for: [],
                deferred: false,
                requested: false
            )
        )
        #expect(
            !status(volume: true).showsSetupPage(
                for: [],
                deferred: true,
                requested: false
            )
        )
    }

    @Test func deferringDoesNotHideARealBlocker() {
        // Deferring only skips the SSH dependency pair; an unattached volume
        // still keeps the setup page in front of the user.
        #expect(
            status(volume: false).showsSetupPage(
                for: [connection(.webdav)],
                deferred: true,
                requested: false
            )
        )
    }
}
