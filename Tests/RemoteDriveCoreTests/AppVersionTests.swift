import Testing
@testable import RemoteDriveCore

@Suite("App version")
struct AppVersionTests {
    @Test func parsesReleaseAndPrereleaseForms() {
        #expect(AppVersion("0.3.0")?.raw == "0.3.0")
        #expect(AppVersion("v0.3.0-alpha.3")?.raw == "0.3.0-alpha.3")
        #expect(AppVersion("V1.2")?.core == [1, 2])
        #expect(AppVersion("1.2.3+build.5")?.raw == "1.2.3")
        #expect(AppVersion(" 1.2.3-rc.1+build.5 ")?.raw == "1.2.3-rc.1")
        #expect(AppVersion("1.2.3-alpha.3")?.isPrerelease == true)
        #expect(AppVersion("1.2.3")?.isPrerelease == false)
    }

    @Test func rejectsMalformedVersions() {
        for value in ["", "v", "abc", "1..2", "1.2.3.4", "1.a.0", "1.0.0-", "1.0.0-al pha"] {
            #expect(AppVersion(value) == nil, "\(value) should be rejected")
        }
    }

    @Test func ordersPrereleasesBeforeRelease() {
        let ordered = [
            "0.3.0-alpha.3",
            "0.3.0-alpha.4",
            "0.3.0-alpha.10",
            "0.3.0-beta",
            "0.3.0-rc.1",
            "0.3.0",
            "0.3.1",
            "0.4.0"
        ]
        for (index, value) in ordered.enumerated() {
            guard let version = AppVersion(value) else {
                Issue.record("could not parse \(value)")
                return
            }
            if index > 0 {
                let previous = AppVersion(ordered[index - 1])!
                #expect(previous < version, "\(ordered[index - 1]) < \(value)")
            }
        }
    }

    @Test func comparesNumericPrereleaseIdentifiersNumerically() {
        #expect(AppVersion("1.0.0-alpha.9")! < AppVersion("1.0.0-alpha.10")!)
        #expect(AppVersion("1.0.0-2")! < AppVersion("1.0.0-10")!)
        #expect(AppVersion("1.0.0-1")! < AppVersion("1.0.0-alpha")!)
    }

    @Test func shorterPrereleaseSortsFirst() {
        #expect(AppVersion("1.0.0-alpha")! < AppVersion("1.0.0-alpha.1")!)
        #expect(AppVersion("1.0.0-alpha.1")! < AppVersion("1.0.0-alpha.1.1")!)
    }

    @Test func missingComponentsAreZero() {
        #expect(AppVersion("1.0")! == AppVersion("1.0.0")!)
        #expect(AppVersion("1.0")! < AppVersion("1.0.1")!)
        #expect(AppVersion("1")! == AppVersion("1.0.0")!)
    }
}
