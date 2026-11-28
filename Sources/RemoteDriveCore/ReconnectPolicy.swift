import Foundation

/// Backoff used when a mounted connection drops and has to come back on its
/// own (sshfs exited, network returned, Mac woke up).
///
/// The first retry is quick because most drops are momentary; later attempts
/// back off so a server that is really gone does not keep spawning ssh/sshfs.
/// The budget is bounded: once it is spent the status keeps the last error and
/// waits for the user to press Connect again.
public enum ReconnectPolicy {
    /// Delay before attempt N (0-based): 2, 4, 8, 16, 32, 60 seconds.
    public static let delays: [TimeInterval] = [2, 4, 8, 16, 32, 60]

    public static var maxAttempts: Int { delays.count }

    public static func delay(forAttempt attempt: Int) -> TimeInterval {
        guard attempt > 0 else { return delays[0] }
        return delays[min(attempt, delays.count - 1)]
    }

    public static func shouldRetry(afterAttempts attempts: Int) -> Bool {
        attempts < maxAttempts
    }
}
