import Foundation
import Testing
@testable import RemoteDriveCore

@Suite("Dependency release")
struct DependencyReleaseTests {
    // MARK: - Parsing

    @Test func parsesFuseTRelease() throws {
        let data = releaseJSON(
            tag: "v1.2.9",
            assets: [
                asset(
                    name: "fuse-t-macos-installer-1.2.9.pkg",
                    url: "https://github.com/macos-fuse-t/fuse-t/releases/download/v1.2.9/fuse-t-macos-installer-1.2.9.pkg",
                    size: 25_723_456,
                    digest: "sha256:" + String(repeating: "ab", count: 32)
                )
            ]
        )

        let release = try DependencyReleaseService.parse(data, for: .fuseT)

        #expect(release.package == .fuseT)
        #expect(release.version == AppVersion("1.2.9"))
        #expect(release.assetName == "fuse-t-macos-installer-1.2.9.pkg")
        #expect(release.byteCount == 25_723_456)
        #expect(release.sha256Digest == String(repeating: "ab", count: 32))
        #expect(release.downloadURL.host == "github.com")
    }

    @Test func parsesSSHFSReleaseWithoutDigest() throws {
        let data = releaseJSON(
            tag: "v1.0.2",
            assets: [
                asset(
                    name: "sshfs-macos-installer-1.0.2.pkg",
                    url: "https://github.com/macos-fuse-t/sshfs/releases/download/v1.0.2/sshfs-macos-installer-1.0.2.pkg",
                    size: 844_000,
                    digest: nil
                )
            ]
        )

        let release = try DependencyReleaseService.parse(data, for: .sshfs)

        #expect(release.package == .sshfs)
        #expect(release.version == AppVersion("1.0.2"))
        #expect(release.sha256Digest == nil)
        #expect(release.byteCount == 844_000)
    }

    @Test func picksTheMatchingAssetOnly() throws {
        let data = releaseJSON(
            tag: "v1.0.2",
            assets: [
                asset(name: "source.zip", url: "https://github.com/macos-fuse-t/sshfs/archive/source.zip"),
                asset(
                    name: "sshfs-macos-installer-1.0.2.pkg",
                    url: "https://github.com/macos-fuse-t/sshfs/releases/download/v1.0.2/sshfs-macos-installer-1.0.2.pkg",
                    size: 844_000
                ),
                asset(
                    name: "fuse-t-macos-installer-1.2.9.pkg",
                    url: "https://github.com/macos-fuse-t/fuse-t/releases/download/v1.2.9/fuse-t-macos-installer-1.2.9.pkg",
                    size: 25_723_456
                )
            ]
        )

        let release = try DependencyReleaseService.parse(data, for: .sshfs)

        #expect(release.assetName == "sshfs-macos-installer-1.0.2.pkg")
    }

    @Test func acceptsReleaseAssetsHost() throws {
        let data = releaseJSON(
            tag: "v1.2.9",
            assets: [
                asset(
                    name: "fuse-t-macos-installer-1.2.9.pkg",
                    url: "https://release-assets.githubusercontent.com/github-production-release-asset/123/fuse-t.pkg",
                    size: 25_723_456
                )
            ]
        )

        let release = try DependencyReleaseService.parse(data, for: .fuseT)

        #expect(release.downloadURL.host == "release-assets.githubusercontent.com")
    }

    @Test func rejectsHTTPDownloadURL() {
        let data = releaseJSON(
            tag: "v1.2.9",
            assets: [
                asset(
                    name: "fuse-t-macos-installer-1.2.9.pkg",
                    url: "http://github.com/macos-fuse-t/fuse-t/releases/download/v1.2.9/fuse-t.pkg",
                    size: 25_723_456
                )
            ]
        )

        #expect(throws: DependencyReleaseError.untrustedDownloadURL) {
            try DependencyReleaseService.parse(data, for: .fuseT)
        }
    }

    @Test func rejectsForeignHost() {
        let data = releaseJSON(
            tag: "v1.2.9",
            assets: [
                asset(
                    name: "fuse-t-macos-installer-1.2.9.pkg",
                    url: "https://evil.example.com/fuse-t.pkg",
                    size: 25_723_456
                )
            ]
        )

        #expect(throws: DependencyReleaseError.untrustedDownloadURL) {
            try DependencyReleaseService.parse(data, for: .fuseT)
        }
    }

    @Test func rejectsZeroSizedAsset() {
        let data = releaseJSON(
            tag: "v1.2.9",
            assets: [
                asset(
                    name: "fuse-t-macos-installer-1.2.9.pkg",
                    url: "https://github.com/macos-fuse-t/fuse-t/releases/download/v1.2.9/fuse-t.pkg",
                    size: 0
                )
            ]
        )

        #expect(throws: DependencyReleaseError.assetTooLarge(0)) {
            try DependencyReleaseService.parse(data, for: .fuseT)
        }
    }

    @Test func rejectsOversizedAsset() {
        let oversized = DependencyReleaseService.maximumBytes + 1
        let data = releaseJSON(
            tag: "v1.2.9",
            assets: [
                asset(
                    name: "fuse-t-macos-installer-1.2.9.pkg",
                    url: "https://github.com/macos-fuse-t/fuse-t/releases/download/v1.2.9/fuse-t.pkg",
                    size: oversized
                )
            ]
        )

        #expect(throws: DependencyReleaseError.assetTooLarge(oversized)) {
            try DependencyReleaseService.parse(data, for: .fuseT)
        }
    }

    @Test func rejectsMalformedDigest() throws {
        let digests = [
            "sha256:xyz",
            "sha256:" + String(repeating: "ab", count: 31),
            String(repeating: "ab", count: 32)
        ]
        for digest in digests {
            let data = try releaseJSON(
                tag: "v1.2.9",
                assets: [
                    asset(
                        name: "fuse-t-macos-installer-1.2.9.pkg",
                        url: "https://github.com/macos-fuse-t/fuse-t/releases/download/v1.2.9/fuse-t.pkg",
                        size: 25_723_456,
                        digest: digest
                    )
                ]
            )
            #expect(throws: DependencyReleaseError.invalidDigest) {
                try DependencyReleaseService.parse(data, for: .fuseT)
            }
        }
    }

    @Test func rejectsBadTag() {
        let data = releaseJSON(
            tag: "latest",
            assets: [
                asset(
                    name: "fuse-t-macos-installer-1.2.9.pkg",
                    url: "https://github.com/macos-fuse-t/fuse-t/releases/download/v1.2.9/fuse-t.pkg",
                    size: 25_723_456
                )
            ]
        )

        #expect(throws: DependencyReleaseError.invalidTag("latest")) {
            try DependencyReleaseService.parse(data, for: .fuseT)
        }
    }

    @Test func rejectsResponseWithoutPkg() {
        let data = releaseJSON(
            tag: "v1.2.9",
            assets: [asset(name: "source.zip", url: "https://github.com/macos-fuse-t/fuse-t/archive/source.zip")]
        )

        #expect(throws: DependencyReleaseError.missingAsset) {
            try DependencyReleaseService.parse(data, for: .fuseT)
        }
    }

    // MARK: - Service

    @Test func latestRequestsThePackageRepository() async throws {
        let valid = releaseJSON(
            tag: "v1.2.9",
            assets: [
                asset(
                    name: "fuse-t-macos-installer-1.2.9.pkg",
                    url: "https://github.com/macos-fuse-t/fuse-t/releases/download/v1.2.9/fuse-t.pkg",
                    size: 25_723_456
                )
            ]
        )
        let recorder = RequestRecorder()
        let service = DependencyReleaseService { request in
            await recorder.record(request)
            return (valid, httpResponse(200))
        }

        let release = try await service.latest(for: .fuseT)
        let request = await recorder.last

        #expect(release.version == AppVersion("1.2.9"))
        #expect(request?.url?.absoluteString == "https://api.github.com/repos/macos-fuse-t/fuse-t/releases/latest")
        #expect(request?.value(forHTTPHeaderField: "Accept") == "application/vnd.github+json")
        #expect(request?.value(forHTTPHeaderField: "User-Agent")?.hasPrefix("RemoteDrive/") == true)
    }

    @Test func cancellationIsNotAnError() async throws {
        let service = DependencyReleaseService { _ in
            throw URLError(.cancelled)
        }

        await #expect(throws: CancellationError.self) {
            try await service.latest(for: .fuseT)
        }
    }

    @Test func taskCancellationPropagates() async throws {
        let service = DependencyReleaseService { _ in
            throw CancellationError()
        }

        await #expect(throws: CancellationError.self) {
            try await service.latest(for: .fuseT)
        }
    }

    @Test func latestMapsHTTPErrors() async throws {
        let service = DependencyReleaseService { _ in
            (Data(), httpResponse(403))
        }

        await #expect(throws: DependencyReleaseError.httpStatus(403)) {
            try await service.latest(for: .sshfs)
        }
    }

    // MARK: - Fixtures

    private func asset(
        name: String,
        url: String,
        size: Int64 = 0,
        digest: String? = nil
    ) -> [String: Any] {
        var asset: [String: Any] = [
            "name": name,
            "size": size,
            "browser_download_url": url
        ]
        if let digest {
            asset["digest"] = digest
        } else {
            asset["digest"] = NSNull()
        }
        return asset
    }

    private func releaseJSON(tag: String, assets: [[String: Any]]) -> Data {
        let object: [String: Any] = [
            "tag_name": tag,
            "assets": assets
        ]
        return try! JSONSerialization.data(withJSONObject: object)
    }

    private func httpResponse(_ status: Int) -> HTTPURLResponse {
        HTTPURLResponse(
            url: URL(string: "https://api.github.com/")!,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: nil
        )!
    }
}

private actor RequestRecorder {
    private(set) var last: URLRequest?

    func record(_ request: URLRequest) {
        last = request
    }
}
