import AppKit
import Foundation
import Network

/// Turns "the network is back" and "the Mac woke up" into one callback.
///
/// `NWPathMonitor` reports path changes on its own queue; the wake notification
/// arrives on the main thread. Both are funnelled into `onReachable`, which the
/// app model uses to restore the connections the user asked for.
@MainActor
final class ReachabilityMonitor {
    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "com.remotedrive.reachability")
    private var lastStatus: NWPath.Status?
    private var wakeObserver: NSObjectProtocol?
    private var started = false

    /// Called on the main actor when the path goes to `.satisfied` (including
    /// the first update) or when the Mac wakes from sleep.
    var onReachable: (() -> Void)?

    func start() {
        guard !started else { return }
        started = true

        monitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let previous = self.lastStatus
                self.lastStatus = path.status
                if path.status == .satisfied, previous != .satisfied {
                    self.onReachable?()
                }
            }
        }
        monitor.start(queue: queue)

        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.onReachable?()
            }
        }
    }

    func stop() {
        guard started else { return }
        started = false
        monitor.cancel()
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
        wakeObserver = nil
        onReachable = nil
    }
}
