import Foundation
import Testing
@testable import RemoteDriveCore

@Suite("Stale mount cleanup")
struct StaleStateReconcilerTests {
    /// A path that is not mounted is already "cleared": the targeted cleanup
    /// must return right away instead of blocking in `umount`.
    @Test func unmountedPathNeedsNoCleanup() {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("remotedrive-not-mounted-\(UUID().uuidString)")
            .path
        #expect(
            StaleStateReconciler.clearLeftoverMount(
                path,
                retrySeconds: 0,
                protectSupervisorPID: getpid()
            )
        )
    }
}
