import Foundation

/// Fixed-size aggregate diagnostics, available from the debugger without logging URLs,
/// retaining covers, publishing Observable changes or doing work on every body evaluation.
final class CoverImageDiagnostics: @unchecked Sendable {
    static let shared = CoverImageDiagnostics()
    enum Phase: String, CaseIterable { case load, localRead, queue, firstByte, transfer, decode }
    struct Snapshot: Codable {
        var logicalDemands = 0
        var memoryHits = 0
        var localResponseHits = 0
        var joinedLoads = 0
        var networkAttempts = 0
        var networkTransactions = 0
        var localTransactions = 0
        var receivedBytes: Int64 = 0
        var failures = 0
        /// Latest 256 observations per phase (milliseconds), not unbounded event history.
        var milliseconds: [String: [Double]] = [:]
        var memoryHitRate: Double? {
            logicalDemands == 0 ? nil : Double(memoryHits) / Double(logicalDemands)
        }
    }
    private let lock = NSLock()
    private var values = Snapshot()
    func snapshot() -> Snapshot { lock.withLock { values } }
    func reset() { lock.withLock { values = Snapshot() } }
    func demand(memoryHit: Bool) {
        lock.withLock {
            values.logicalDemands += 1
            if memoryHit { values.memoryHits += 1 }
        }
    }
    func localHit() { lock.withLock { values.localResponseHits += 1 } }
    func coalesced() { lock.withLock { values.joinedLoads += 1 } }
    func networkAttempt() { lock.withLock { values.networkAttempts += 1 } }
    func failure() { lock.withLock { values.failures += 1 } }
    func timing(_ phase: Phase, seconds: Double) {
        guard seconds.isFinite, seconds >= 0 else { return }
        lock.withLock {
            var samples = values.milliseconds[phase.rawValue] ?? []
            if samples.count == 256 { samples.removeFirst() }
            samples.append(seconds * 1000)
            values.milliseconds[phase.rawValue] = samples
        }
    }
    func collect(_ metrics: URLSessionTaskMetrics) {
        for item in metrics.transactionMetrics {
            lock.withLock {
                if item.resourceFetchType == .localCache { values.localTransactions += 1 }
                if item.resourceFetchType == .networkLoad { values.networkTransactions += 1 }
                values.receivedBytes += max(0, item.countOfResponseBodyBytesReceived)
            }
            if let start = item.requestStartDate, let first = item.responseStartDate {
                let seconds = first.timeIntervalSince(start)
                timing(.firstByte, seconds: seconds)
                if seconds > 3 { CoverImagePrefetchPolicy.shared.backOff() }
            }
            if let first = item.responseStartDate, let end = item.responseEndDate {
                let seconds = end.timeIntervalSince(first)
                timing(.transfer, seconds: seconds)
                if seconds > 3 { CoverImagePrefetchPolicy.shared.backOff() }
            }
        }
    }
}
