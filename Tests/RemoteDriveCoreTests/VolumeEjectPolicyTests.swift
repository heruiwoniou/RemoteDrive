import Testing
@testable import RemoteDriveCore

@Suite("Volume eject coordination")
struct VolumeEjectPolicyTests {
    private let root = "/Volumes/RemoteDrive"

    @Test func approvesOtherVolumes() {
        #expect(
            VolumeEjectPolicy.decide(
                requestedPath: "/Volumes/Backup",
                volumeRoot: root,
                submountCount: 3
            ) == .approve
        )
    }

    @Test func approvesWhenNothingIsMountedInside() {
        #expect(
            VolumeEjectPolicy.decide(
                requestedPath: root,
                volumeRoot: root,
                submountCount: 0
            ) == .approve
        )
    }

    @Test func approvesWhenNoPathIsKnown() {
        #expect(
            VolumeEjectPolicy.decide(
                requestedPath: nil,
                volumeRoot: root,
                submountCount: 2
            ) == .approve
        )
    }

    @Test func deniesWhileSubmountsExist() {
        let decision = VolumeEjectPolicy.decide(
            requestedPath: root,
            volumeRoot: root,
            submountCount: 2
        )
        guard case .dissent(let message) = decision else {
            Issue.record("expected dissent, got \(decision)")
            return
        }
        #expect(message.contains("2"))
        #expect(message.contains("弹出"))
    }

    @Test func ignoresTrailingSlash() {
        let decision = VolumeEjectPolicy.decide(
            requestedPath: root + "/",
            volumeRoot: root,
            submountCount: 1
        )
        guard case .dissent = decision else {
            Issue.record("expected dissent, got \(decision)")
            return
        }
    }

    @Test func doesNotMatchSubmounts() {
        #expect(
            VolumeEjectPolicy.decide(
                requestedPath: root + "/dev",
                volumeRoot: root,
                submountCount: 1
            ) == .approve
        )
    }
}
