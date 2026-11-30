import Foundation
import Testing
@testable import RemoteDriveApp
import RemoteDriveCore

@Suite("Dependency install coordinator")
@MainActor
struct DependencyInstallModelTests {
    @Test func installsThroughReadyWaitingAndCompletion() async throws {
        let prepared = try makePrepared(version: "1.2.9")
        defer { cleanup(prepared) }
        let detection = DetectionBox(installed: false)
        let installed = Counter()
        let installer = FakePreparer { _, progress in
            progress(1)
            return prepared
        }
        let model = makeModel(
            installer: installer,
            detection: detection,
            openSucceeds: true,
            onInstalled: { installed.increment() }
        )

        model.start()
        try await expectPhase(.ready, of: model)
        #expect(FileManager.default.fileExists(atPath: prepared.fileURL.path))

        detection.set(fuseTInstalled: true)
        model.openInstaller()
        #expect(model.phase == .waiting)

        try await expectPhase(.completed("1.2.9"), of: model)
        #expect(installed.value == 1)
        #expect(!FileManager.default.fileExists(atPath: prepared.fileURL.path))
    }

    @Test func closingTheInstallerTimesOutAndKeepsThePackage() async throws {
        let prepared = try makePrepared(version: "1.2.9")
        defer { cleanup(prepared) }
        let detection = DetectionBox(installed: false)
        let model = makeModel(
            installer: FakePreparer { _, progress in
                progress(1)
                return prepared
            },
            detection: detection,
            openSucceeds: true,
            pollDeadline: .milliseconds(120)
        )

        model.start()
        try await expectPhase(.ready, of: model)
        model.openInstaller()

        try await expectPhase(.timedOut, of: model)
        #expect(FileManager.default.fileExists(atPath: prepared.fileURL.path))

        // The spec's "重新打开安装器": the same prepared package is reused.
        model.openInstaller()
        #expect(model.phase == .waiting)
        detection.set(fuseTInstalled: true)
        try await expectPhase(.completed("1.2.9"), of: model)
    }

    /// Both VM installs outlived the old 15-minute window while a human read
    /// the licence and typed the admin password, so the row fell into
    /// `.timedOut` even though the install then succeeded. The default must
    /// cover a slow authorization, not just an unattended one.
    @Test func theDefaultWaitCoversASlowManualAuthorization() {
        #expect(DependencyInstallModel.defaultPollDeadline == .seconds(60 * 60))
    }

    @Test func cancelDuringDownloadReturnsToIdle() async throws {
        let gate = Gate()
        let prepared = try makePrepared(version: "1.2.9")
        defer { cleanup(prepared) }
        let model = makeModel(
            installer: FakePreparer { _, progress in
                progress(0.5)
                await gate.wait()
                return prepared
            },
            detection: DetectionBox(installed: false)
        )

        model.start()
        try await expectPhase(.downloading(0.5), of: model)
        model.cancel()
        #expect(model.phase == .idle)

        await gate.open()
        try await Task.sleep(for: .milliseconds(100))
        #expect(model.phase == .idle)
        #expect(!FileManager.default.fileExists(atPath: prepared.fileURL.path))
    }

    @Test func aCancelledAttemptCannotClobberARestartedOne() async throws {
        let firstGate = Gate()
        let secondGate = Gate()
        let first = try makePrepared(version: "1.2.9")
        let second = try makePrepared(version: "1.2.10")
        defer {
            cleanup(first)
            cleanup(second)
        }
        let installer = FakePreparer { invocation, progress in
            if invocation == 1 {
                progress(0.5)
                await firstGate.wait()
                return first
            }
            await secondGate.wait()
            return second
        }
        let model = makeModel(
            installer: installer,
            detection: DetectionBox(installed: false)
        )

        model.start()
        try await expectPhase(.downloading(0.5), of: model)
        model.cancel()
        model.start()
        #expect(model.phase == .checking)

        // The old attempt finishes late; the new one is still downloading.
        await firstGate.open()
        try await Task.sleep(for: .milliseconds(100))
        #expect(model.phase == .checking)
        #expect(!FileManager.default.fileExists(atPath: first.fileURL.path))

        await secondGate.open()
        try await expectPhase(.ready, of: model)
        #expect(model.preparedVersion == "1.2.10")
    }

    @Test func shutdownSweepsPartialDownloadsAndPublishesNothing() async throws {
        let gate = Gate()
        let prepared = try makePrepared(version: "1.2.9")
        defer { cleanup(prepared) }
        let installer = FakePreparer { _, progress in
            progress(0.5)
            await gate.wait()
            return prepared
        }
        let model = makeModel(
            installer: installer,
            detection: DetectionBox(installed: false)
        )

        model.start()
        try await expectPhase(.downloading(0.5), of: model)
        model.shutdown()
        #expect(installer.sweeps == 1)
        #expect(model.phase == .downloading(0.5))

        await gate.open()
        try await Task.sleep(for: .milliseconds(100))
        #expect(model.phase == .downloading(0.5))
        #expect(!FileManager.default.fileExists(atPath: prepared.fileURL.path))
    }

    @Test func shutdownKeepsThePackageInstallerIsReading() async throws {
        let prepared = try makePrepared(version: "1.2.9")
        defer { cleanup(prepared) }
        let installer = FakePreparer { _, progress in
            progress(1)
            return prepared
        }
        let model = makeModel(
            installer: installer,
            detection: DetectionBox(installed: false)
        )

        model.start()
        try await expectPhase(.ready, of: model)
        model.openInstaller()
        #expect(model.phase == .waiting)

        model.shutdown()
        #expect(installer.sweeps == 1)
        #expect(FileManager.default.fileExists(atPath: prepared.fileURL.path))
    }

    // MARK: - Helpers

    private func makeModel(
        installer: FakePreparer,
        detection: DetectionBox,
        openSucceeds: Bool = true,
        pollDeadline: Duration = .seconds(2),
        onInstalled: @escaping @MainActor () -> Void = {}
    ) -> DependencyInstallModel {
        DependencyInstallModel(
            package: .fuseT,
            installer: installer,
            detect: { detection.current },
            openPackage: { _ in openSucceeds },
            pollInterval: .milliseconds(20),
            pollDeadline: pollDeadline,
            onInstalled: onInstalled
        )
    }

    private func makePrepared(version: String) throws -> PreparedPackage {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("Prepared-\(UUID().uuidString).pkg")
        try Data("installer".utf8).write(to: url)
        let release = DependencyRelease(
            package: .fuseT,
            version: AppVersion(version)!,
            assetName: "fuse-t-macos-installer-\(version).pkg",
            downloadURL: URL(string: "https://github.com/macos-fuse-t/fuse-t/releases/download/v\(version)/fuse-t-macos-installer-\(version).pkg")!,
            byteCount: 9,
            sha256Digest: nil
        )
        return PreparedPackage(
            release: release,
            fileURL: url,
            signature: PackageSignature.parse(
                """
                Package "x.pkg":
                   Status: signed by a developer certificate issued by Apple for distribution
                   Certificate Chain:
                    1. Developer ID Installer: alex fishman (6DY7Z4SVDZ)
                   Notarization: trusted by the Apple notary service
                """
            )!,
            sha256: "0000"
        )
    }

    private func cleanup(_ prepared: PreparedPackage) {
        try? FileManager.default.removeItem(at: prepared.fileURL)
    }

    private func expectPhase(
        _ expected: DependencyInstallModel.Phase,
        of model: DependencyInstallModel,
        timeout: Duration = .seconds(3)
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if model.phase == expected { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("phase was \(model.phase), expected \(expected)")
    }
}

/// A value the model's `detect` closure reads; the test flips it.
private final class DetectionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: DependencyInstallation

    init(installed: Bool) {
        value = DependencyInstallation.make(
            receipts: installed
                ? [PackageReceipt(identifier: "org.fuse-t.core.1.2.9", version: "1.2.9")]
                : [],
            fuseTDirectoryExists: installed,
            sshfsExecutable: installed
        )
    }

    var current: DependencyInstallation {
        lock.withLock { value }
    }

    func set(fuseTInstalled: Bool) {
        lock.withLock {
            value = DependencyInstallation.make(
                receipts: fuseTInstalled
                    ? [PackageReceipt(identifier: "org.fuse-t.core.1.2.9", version: "1.2.9")]
                    : [],
                fuseTDirectoryExists: fuseTInstalled,
                sshfsExecutable: false
            )
        }
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int { lock.withLock { count } }

    func increment() {
        lock.withLock { count += 1 }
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

private struct FakePreparer: DependencyPreparing {
    private let body: @Sendable (Int, @Sendable (Double) -> Void) async throws -> PreparedPackage
    private let state = State()

    init(
        _ body: @escaping @Sendable (Int, @Sendable (Double) -> Void) async throws -> PreparedPackage
    ) {
        self.body = body
    }

    var sweeps: Int { state.sweeps }

    func prepare(progress: @Sendable (Double) -> Void) async throws -> PreparedPackage {
        try await body(state.nextInvocation(), progress)
    }

    func removePartialDownloads() {
        state.recordSweep()
    }

    private final class State: @unchecked Sendable {
        private let lock = NSLock()
        private var invocations = 0
        private var sweepCount = 0

        var sweeps: Int { lock.withLock { sweepCount } }

        func nextInvocation() -> Int {
            lock.withLock {
                invocations += 1
                return invocations
            }
        }

        func recordSweep() {
            lock.withLock { sweepCount += 1 }
        }
    }
}

@Suite("Dependency row state")
struct DependencyRowStateTests {
    @Test func aWorkingInstallWithoutAReceiptDoesNotOfferAReinstall() {
        let state = DependencyRowState(isPresent: true, version: nil)

        #expect(state.isInstalled)
        #expect(state.installedLine == "已安装")
        #expect(!state.offersInstall)
    }

    @Test func aStaleReceiptWithoutTheFilesStillOffersTheInstall() {
        let state = DependencyRowState(isPresent: false, version: "1.2.9")

        #expect(!state.isInstalled)
        #expect(state.installedLine == nil)
        #expect(state.offersInstall)
    }

    @Test func aTimedOutAttemptDoesNotHideAnInstalledPackage() {
        let state = DependencyRowState(isPresent: true, version: "1.2.9")

        #expect(
            state.status(phase: .timedOut)
                == .installed("已安装 1.2.9")
        )
        #expect(
            state.status(phase: .failed("下载失败"))
                == .installed("已安装 1.2.9")
        )
    }

    @Test func aMissingPackageStillShowsTheCoordinatorPhase() {
        let state = DependencyRowState(isPresent: false, version: nil)

        #expect(state.status(phase: .timedOut) == .phase(.timedOut))
        #expect(state.status(phase: .failed("x")) == .phase(.failed("x")))
    }

    @Test func anOutdatedInstallKeepsTheUpgradeWarning() {
        let state = DependencyRowState(
            isPresent: true,
            version: "1.2.0",
            needsUpgrade: true,
            minimumVersion: "1.2.9"
        )

        #expect(
            state.status(phase: .idle)
                == .upgradeNeeded(installed: "1.2.0", minimum: "1.2.9")
        )
    }

    @Test func preferencesReadPresenceNotVersion() {
        #expect(dependencyVersionText(present: true, version: "1.2.9") == "1.2.9")
        #expect(dependencyVersionText(present: true, version: nil) == "版本未知")
        #expect(dependencyVersionText(present: false, version: "1.2.9") == "未安装")
    }
}
