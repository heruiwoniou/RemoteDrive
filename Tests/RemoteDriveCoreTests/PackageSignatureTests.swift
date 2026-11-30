import Foundation
import Testing
@testable import RemoteDriveCore

@Suite("Package signature")
struct PackageSignatureTests {
    @Test func parseFindsIdentityAndTeam() {
        let signature = PackageSignature.parse(signedOutput)

        #expect(signature?.description == "Developer ID Installer: alex fishman (6DY7Z4SVDZ)")
        #expect(signature?.teamIdentifier == "6DY7Z4SVDZ")
        #expect(signature?.isTrusted == true)
    }

    @Test func parseRejectsMissingDeveloperIDLine() {
        let output = """
        Package "fuse-t-1.2.9.pkg":
           Status: signed by a developer certificate issued by Apple for distribution
           Certificate Chain:
            1. Developer ID Application: alex fishman (6DY7Z4SVDZ)
               SHA1: 0123456789ABCDEF
        """

        #expect(PackageSignature.parse(output) == nil)
    }

    @Test func parseRejectsAdHocOutput() {
        let output = """
        Package "fuse-t-1.2.9.pkg":
           Status: no signature
        """

        #expect(PackageSignature.parse(output) == nil)
    }

    @Test func parseExtractsTeamFromParentheses() {
        let output = """
        Package "fuse-t-1.2.9.pkg":
           Status: signed by a developer certificate issued by Apple for distribution
           Certificate Chain:
            1. Developer ID Installer: alex fishman (Team) (ABCD123456)
               SHA1: 0123456789ABCDEF
        """

        #expect(PackageSignature.parse(output)?.teamIdentifier == "ABCD123456")
    }

    @Test func teamMismatchIsUntrusted() {
        let output = """
        Package "fuse-t-1.2.9.pkg":
           Status: signed by a developer certificate issued by Apple for distribution
           Certificate Chain:
            1. Developer ID Installer: someone else (ABCD123456)
               SHA1: 0123456789ABCDEF
        """

        let signature = PackageSignature.parse(output)

        #expect(signature?.teamIdentifier == "ABCD123456")
        #expect(signature?.isTrusted == false)
    }

    // MARK: - Fixture

    /// Trimmed from `pkgutil --check-signature` on FUSE-T 1.2.9.
    private var signedOutput: String {
        """
        Package "fuse-t-1.2.9.pkg":
           Status: signed by a developer certificate issued by Apple for distribution
           Notarization: trusted by the Apple notary service
           Certificate Chain:
            1. Developer ID Installer: alex fishman (6DY7Z4SVDZ)
               Timestamp: Nov 25, 2025 at 10:00:00
               SHA1: 0123456789ABCDEF
            2. Developer ID Certification Authority
               SHA1: FEDCBA9876543210
            3. Apple Root CA
        """
    }
}
