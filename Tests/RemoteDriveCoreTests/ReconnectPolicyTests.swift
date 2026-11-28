import Testing
@testable import RemoteDriveCore

@Suite("Reconnect backoff")
struct ReconnectPolicyTests {
    @Test func delaysGrowThenCap() {
        #expect(ReconnectPolicy.delay(forAttempt: 0) == 2)
        #expect(ReconnectPolicy.delay(forAttempt: 1) == 4)
        #expect(ReconnectPolicy.delay(forAttempt: 2) == 8)
        #expect(ReconnectPolicy.delay(forAttempt: 3) == 16)
        #expect(ReconnectPolicy.delay(forAttempt: 4) == 32)
        #expect(ReconnectPolicy.delay(forAttempt: 5) == 60)
        #expect(ReconnectPolicy.delay(forAttempt: 8) == 60)
        #expect(ReconnectPolicy.delay(forAttempt: -1) == 2)
    }

    @Test func retryBudgetIsBounded() {
        #expect(ReconnectPolicy.shouldRetry(afterAttempts: 0))
        #expect(ReconnectPolicy.shouldRetry(afterAttempts: ReconnectPolicy.maxAttempts - 1))
        #expect(!ReconnectPolicy.shouldRetry(afterAttempts: ReconnectPolicy.maxAttempts))
        #expect(!ReconnectPolicy.shouldRetry(afterAttempts: 99))
    }
}
