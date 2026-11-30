import Foundation
import Testing
@testable import RemoteDriveCore

@Suite("Update checker")
struct UpdateCheckerTests {
    private static let endpoint = URL(string: "https://api.github.com/test")!

    private final class RequestBox: @unchecked Sendable {
        var request: URLRequest?
    }

    private final class AttemptCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0

        var value: Int {
            lock.lock()
            defer { lock.unlock() }
            return count
        }

        func increment() -> Int {
            lock.lock()
            defer { lock.unlock() }
            count += 1
            return count
        }
    }

    private static func checker(
        json: String,
        status: Int = 200,
        box: RequestBox? = nil
    ) -> UpdateChecker {
        UpdateChecker(endpoint: endpoint) { request in
            box?.request = request
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: nil
            )!
            return (Data(json.utf8), response)
        }
    }

    private static func feed(_ releases: [(tag: String, draft: Bool, prerelease: Bool)]) -> String {
        let objects: [[String: Any]] = releases.map { release in
            [
                "tag_name": release.tag,
                "name": "RemoteDrive \(release.tag)",
                "html_url": "https://github.com/heruiwoniou/RemoteDrive/releases/tag/\(release.tag)",
                "draft": release.draft,
                "prerelease": release.prerelease
            ]
        }
        let data = try! JSONSerialization.data(withJSONObject: objects)
        return String(decoding: data, as: UTF8.self)
    }

    @Test func offersNewerPrerelease() async throws {
        let json = Self.feed([
            ("v0.3.0-alpha.2", false, true),
            ("v0.3.0-alpha.4", false, true),
            ("v0.3.0-alpha.3", false, true)
        ])
        let result = try await Self.checker(json: json).check(currentVersion: "0.3.0-alpha.3")
        #expect(result.isUpdateAvailable)
        #expect(result.latest.tag == "v0.3.0-alpha.4")
        #expect(result.latest.version == AppVersion("0.3.0-alpha.4"))
    }

    @Test func reportsUpToDate() async throws {
        let json = Self.feed([
            ("v0.3.0-alpha.2", false, true),
            ("v0.3.0-alpha.3", false, true)
        ])
        let result = try await Self.checker(json: json).check(currentVersion: "0.3.0-alpha.3")
        #expect(!result.isUpdateAvailable)
        #expect(result.latest.tag == "v0.3.0-alpha.3")
    }

    @Test func stableReleaseBeatsPrerelease() async throws {
        let json = Self.feed([
            ("v0.3.0-alpha.4", false, true),
            ("v0.3.0", false, false)
        ])
        let prereleaseResult = try await Self.checker(json: json)
            .check(currentVersion: "0.3.0-alpha.3")
        #expect(prereleaseResult.latest.tag == "v0.3.0")
        #expect(prereleaseResult.isUpdateAvailable)

        let stableResult = try await Self.checker(json: json)
            .check(currentVersion: "0.3.0")
        #expect(!stableResult.isUpdateAvailable)
    }

    @Test func ignoresDraftsAndInvalidEntries() async throws {
        let json = Self.feed([
            ("v9.9.9", true, true),
            ("not-a-version", false, true),
            ("v0.3.0-alpha.4", false, true)
        ])
        let result = try await Self.checker(json: json).check(currentVersion: "0.3.0-alpha.3")
        #expect(result.latest.tag == "v0.3.0-alpha.4")
    }

    @Test func rejectsNonGitHubReleasePages() async {
        let json = """
        [{"tag_name":"v0.4.0","name":"v0.4.0",
          "html_url":"https://example.com/v0.4.0",
          "draft":false,"prerelease":true}]
        """
        await #expect(throws: UpdateCheckError.malformedResponse) {
            try await Self.checker(json: json).check(currentVersion: "0.3.0")
        }
    }

    @Test func rejectsMalformedFeed() async {
        await #expect(throws: UpdateCheckError.malformedResponse) {
            try await Self.checker(json: "not json").check(currentVersion: "0.3.0")
        }
        await #expect(throws: UpdateCheckError.malformedResponse) {
            try await Self.checker(json: "[]").check(currentVersion: "0.3.0")
        }
    }

    @Test func surfacesHTTPStatus() async {
        await #expect(throws: UpdateCheckError.httpStatus(403)) {
            try await Self.checker(json: "[]", status: 403).check(currentVersion: "0.3.0")
        }
    }

    @Test func rejectsInvalidCurrentVersion() async {
        await #expect(throws: UpdateCheckError.invalidCurrentVersion("dev")) {
            try await Self.checker(json: "[]").check(currentVersion: "dev")
        }
    }

    @Test func sendsUserAgentAndGitHubHeaders() async throws {
        let box = RequestBox()
        let json = Self.feed([("v0.3.0-alpha.3", false, true)])
        _ = try await Self.checker(json: json, box: box).check(currentVersion: "0.3.0-alpha.2")
        let request = try #require(box.request)
        #expect(request.value(forHTTPHeaderField: "User-Agent") == "RemoteDrive/0.3.0-alpha.2")
        #expect(request.value(forHTTPHeaderField: "Accept") == "application/vnd.github+json")
        #expect(request.value(forHTTPHeaderField: "X-GitHub-Api-Version") == "2022-11-28")
    }

    @Test func retriesATransientTLSFailure() async throws {
        let attempts = AttemptCounter()
        let json = Self.feed([("v0.3.0-alpha.4", false, true)])
        let checker = UpdateChecker(endpoint: Self.endpoint, retryDelay: .zero) { request in
            if attempts.increment() == 1 {
                throw URLError(.secureConnectionFailed)
            }
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: nil
            )!
            return (Data(json.utf8), response)
        }
        let result = try await checker.check(currentVersion: "0.3.0-alpha.3")
        #expect(result.latest.tag == "v0.3.0-alpha.4")
        #expect(attempts.value == 2)
    }

    @Test func stopsRetryingAfterTheLastAttempt() async {
        let attempts = AttemptCounter()
        let checker = UpdateChecker(endpoint: Self.endpoint, retryDelay: .zero) { _ in
            _ = attempts.increment()
            throw URLError(.secureConnectionFailed)
        }
        let expected = UpdateCheckError.requestFailed(
            URLError(.secureConnectionFailed).localizedDescription
        )
        await #expect(throws: expected) {
            try await checker.check(currentVersion: "0.3.0")
        }
        #expect(attempts.value == UpdateChecker.maxAttempts)
    }

    @Test func doesNotRetryAnHTTPError() async {
        let attempts = AttemptCounter()
        let checker = UpdateChecker(endpoint: Self.endpoint, retryDelay: .zero) { request in
            _ = attempts.increment()
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 403,
                httpVersion: "HTTP/1.1",
                headerFields: nil
            )!
            return (Data("[]".utf8), response)
        }
        await #expect(throws: UpdateCheckError.httpStatus(403)) {
            try await checker.check(currentVersion: "0.3.0")
        }
        #expect(attempts.value == 1)
    }
}
