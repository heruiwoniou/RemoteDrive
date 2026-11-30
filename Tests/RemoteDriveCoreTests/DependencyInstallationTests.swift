import Foundation
import Testing
@testable import RemoteDriveCore

@Suite("Dependency installation")
struct DependencyInstallationTests {
    @Test func highestCoreReceiptWins() {
        let install = DependencyInstallation.make(
            receipts: [
                PackageReceipt(identifier: "org.fuse-t.core.1.1.0", version: "1.1.0"),
                PackageReceipt(identifier: "org.fuse-t.core.1.2.9", version: "1.2.9")
            ],
            fuseTDirectoryExists: true,
            sshfsExecutable: true
        )
        #expect(install.fuseTInstalled)
        #expect(install.fuseTVersion == "1.2.9")
        #expect(install.fuseTNeedsUpgrade == false)
    }

    @Test func fskitReceiptIsIgnored() {
        let install = DependencyInstallation.make(
            receipts: [
                PackageReceipt(identifier: "org.fuse-t.fskit.1.2.9", version: "1.2.9")
            ],
            fuseTDirectoryExists: true,
            sshfsExecutable: true
        )
        #expect(install.fuseTVersion == nil)
        #expect(install.fuseTNeedsUpgrade == false)
    }

    @Test func olderReceiptNeedsUpgrade() {
        let install = DependencyInstallation.make(
            receipts: [
                PackageReceipt(identifier: "org.fuse-t.core.1.2.0", version: "1.2.0")
            ],
            fuseTDirectoryExists: true,
            sshfsExecutable: true
        )
        #expect(install.fuseTVersion == "1.2.0")
        #expect(install.fuseTNeedsUpgrade)
    }

    @Test func newerMinorComparesAbove() {
        let install = DependencyInstallation.make(
            receipts: [
                PackageReceipt(identifier: "org.fuse-t.core.1.2.10", version: "1.2.10")
            ],
            fuseTDirectoryExists: true,
            sshfsExecutable: true
        )
        #expect(install.fuseTNeedsUpgrade == false)
    }

    @Test func unparseableVersionDoesNotWarn() {
        let install = DependencyInstallation.make(
            receipts: [
                PackageReceipt(identifier: "org.fuse-t.core.1.2.x", version: "1.2.x")
            ],
            fuseTDirectoryExists: true,
            sshfsExecutable: true
        )
        #expect(install.fuseTVersion == "1.2.x")
        #expect(install.fuseTNeedsUpgrade == false)
    }

    @Test func sshfsReceiptWinsOverCommandLineFallback() {
        let install = DependencyInstallation.make(
            receipts: [
                PackageReceipt(identifier: "org.sshfs.1.0.2", version: "1.0.2")
            ],
            fuseTDirectoryExists: true,
            sshfsExecutable: true,
            sshfsCLIVersion: "2.9"
        )
        #expect(install.sshfsVersion == "1.0.2")
    }

    @Test func sshfsCommandLineFallbackIsUsedWithoutAReceipt() {
        let install = DependencyInstallation.make(
            receipts: [],
            fuseTDirectoryExists: true,
            sshfsExecutable: true,
            sshfsCLIVersion: "2.9"
        )
        #expect(install.sshfsVersion == "2.9")
    }

    @Test func missingEverything() {
        let install = DependencyInstallation.make(
            receipts: [],
            fuseTDirectoryExists: false,
            sshfsExecutable: false
        )
        #expect(install.fuseTInstalled == false)
        #expect(install.fuseTVersion == nil)
        #expect(install.sshfsInstalled == false)
        #expect(install.sshfsVersion == nil)
        #expect(install.fuseTNeedsUpgrade == false)
    }
}
