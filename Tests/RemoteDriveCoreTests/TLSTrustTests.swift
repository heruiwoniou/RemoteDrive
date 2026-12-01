import Foundation
import Testing
@testable import RemoteDriveCore

@Suite("TLS trust preflight")
struct TLSTrustTests {
    /// The URLError codes macOS reports when a server's certificate chain
    /// fails the system trust store. These must never reach NetFS: it would
    /// spawn `webdav_cert_ui` and let the user accept the certificate by
    /// accident (issue #24).
    @Test func certificateFailuresAreRecognized() {
        let certificateCodes: [URLError.Code] = [
            .serverCertificateUntrusted,
            .serverCertificateHasBadDate,
            .serverCertificateNotYetValid,
            .serverCertificateHasUnknownRoot
        ]
        for code in certificateCodes {
            #expect(TLSTrust.isCertificateError(URLError(code)), "\(code) must be a certificate error")
        }
    }

    /// Everything else is NetFS's business: a refused connection, a timeout or
    /// a server that answers 401 all mean the certificate was fine, and
    /// blocking them here would refuse mounts that would have worked.
    @Test func otherFailuresAreNotCertificateErrors() {
        #expect(!TLSTrust.isCertificateError(URLError(.cannotConnectToHost)))
        #expect(!TLSTrust.isCertificateError(URLError(.timedOut)))
        #expect(!TLSTrust.isCertificateError(URLError(.badServerResponse)))
        #expect(!TLSTrust.isCertificateError(CocoaError(.fileNoSuchFile)))
    }

    /// `http` has no certificate to check, so the preflight must return
    /// without touching the network.
    @Test func plainHTTPIsNotChecked() throws {
        let url = try #require(URL(string: "http://example.com/dav"))
        try TLSTrust.verifySystemTrust(for: url, timeout: 0.1)
    }

    /// A certificate failure carries the host so the error can name it.
    @Test func anUntrustedCertificateNamesTheHost() throws {
        let error = TLSTrust.Failure.untrusted(host: "dav.example.com")
        #expect(error.description.contains("dav.example.com"))
        #expect(error.description.contains("证书"))
    }
}
