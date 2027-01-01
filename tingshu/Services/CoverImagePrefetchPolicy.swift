import Foundation
import Network

/// Speculative traffic only. Visible covers still work on cellular/low-data mode.
final class CoverImagePrefetchPolicy: @unchecked Sendable {
    static let shared = CoverImagePrefetchPolicy()
    private let lock = NSLock()
    private let monitor = NWPathMonitor()
    private var unmeteredOnline = false
    private var playbackActive = false
    private var foreground = true
    private var blockedUntil: TimeInterval = 0

    init() {
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            self.lock.withLock {
                self.unmeteredOnline = path.status == .satisfied && !path.isConstrained && !path.isExpensive
            }
        }
        monitor.start(queue: DispatchQueue(label: "juting.cover.network-policy", qos: .utility))
    }
    deinit { monitor.cancel() }
    var allowsNetwork: Bool {
        lock.withLock {
            unmeteredOnline && !playbackActive && foreground &&
            !ProcessInfo.processInfo.isLowPowerModeEnabled &&
            ProcessInfo.processInfo.systemUptime >= blockedUntil
        }
    }
    func setPlaybackActive(_ active: Bool) { lock.withLock { playbackActive = active } }
    func setForeground(_ active: Bool) { lock.withLock { foreground = active } }
    func backOff() { lock.withLock { blockedUntil = ProcessInfo.processInfo.systemUptime + 30 } }
}
