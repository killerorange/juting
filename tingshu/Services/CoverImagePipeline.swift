import Foundation
import UIKit

enum CoverLoadPriority: Int, Sendable {
    case prefetch = 0, visible = 1, playback = 2
}

/// A visible request can promote the same queued/in-flight prefetch, without a duplicate.
final class CoverRequestTicket: @unchecked Sendable {
    let id = UUID()
    private let lock = NSLock()
    private var importance: CoverLoadPriority
    private var started = false
    private var wanted = true
    init(priority: CoverLoadPriority) { importance = priority }
    var priority: CoverLoadPriority { lock.withLock { importance } }
    var hasStarted: Bool { lock.withLock { started } }
    var hasDemand: Bool { lock.withLock { wanted } }
    func setWanted(_ value: Bool) { lock.withLock { wanted = value } }
    func promote(_ priority: CoverLoadPriority) {
        lock.withLock { if priority.rawValue > importance.rawValue { importance = priority } }
    }
    func markStarted() { lock.withLock { started = true } }
    func markStopped() { lock.withLock { started = false } }
}

/// Six TOTAL HTTP jobs, at most one speculative job. Foreground requests get the
/// next permit; aging stops continuous scrolling from starving older visible rows.
actor CoverRequestGate {
    private struct Waiter {
        let ticket: CoverRequestTicket
        let enqueued: TimeInterval
        let continuation: CheckedContinuation<Void, Error>
    }
    private let limit: Int
    private let prefetchLimit: Int
    private var running: [UUID: CoverLoadPriority] = [:]
    private var queue: [Waiter] = []

    init(limit: Int = 6, prefetchLimit: Int = 1) {
        self.limit = max(1, limit)
        self.prefetchLimit = max(0, min(prefetchLimit, limit))
    }

    func acquire(_ ticket: CoverRequestTicket) async throws {
        try Task.checkCancellation()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                guard !Task.isCancelled else { continuation.resume(throwing: CancellationError()); return }
                queue.append(Waiter(ticket: ticket, enqueued: ProcessInfo.processInfo.systemUptime,
                                    continuation: continuation))
                drain()
            }
        } onCancel: {
            Task { await self.drop(ticket.id) }
        }
    }

    func release(_ ticket: CoverRequestTicket) {
        running[ticket.id] = nil
        drain()
    }

    func promoted(_ ticket: CoverRequestTicket) {
        // An in-flight speculative job promoted to visible no longer occupies
        // the speculative quota; the total quota always remains six.
        if running[ticket.id] != nil { running[ticket.id] = ticket.priority }
        drain()
    }

    private func drain() {
        while running.count < limit {
            let prefetches = running.values.filter { $0 == .prefetch }.count
            let candidates = queue.indices.filter {
                queue[$0].ticket.priority != .prefetch || prefetches < prefetchLimit
            }
            guard let topPriority = candidates.map({ queue[$0].ticket.priority.rawValue }).max() else { return }
            let top = candidates.filter { queue[$0].ticket.priority.rawValue == topPriority }
            let now = ProcessInfo.processInfo.systemUptime
            let aged = top.first { now - queue[$0].enqueued >= 2 }
            guard let index = aged ?? (topPriority == 0 ? top.first : top.last) else { return }
            let next = queue.remove(at: index)
            running[next.ticket.id] = next.ticket.priority
            next.ticket.markStarted()
            next.continuation.resume()
        }
    }

    private func drop(_ id: UUID) {
        if let index = queue.firstIndex(where: { $0.ticket.id == id }) {
            queue.remove(at: index).continuation.resume(throwing: CancellationError())
        }
        drain()
    }

    // Deterministic state inspection for tests, without timing-dependent sleeps.
    var counts: (running: Int, prefetch: Int, waiting: Int) {
        (running.count, running.values.filter { $0 == .prefetch }.count, queue.count)
    }
}

actor CoverLoadCoordinator {
    private struct RawJob {
        let ticket: CoverRequestTicket
        let task: Task<Data?, Never>
        var waiters: Int
    }
    private struct DecodeJob {
        let id: UUID
        let task: Task<UIImage?, Never>
        var waiters: Int
    }
    nonisolated let gate = CoverRequestGate()
    private var raw: [String: RawJob] = [:]
    private var decodes: [String: DecodeJob] = [:]

    func data(key: String, priority: CoverLoadPriority,
              work: @escaping @Sendable (CoverRequestTicket) async -> Data?) async -> Data? {
        guard !Task.isCancelled else { return nil }
        let job: RawJob
        if var existing = raw[key] {
            if existing.task.isCancelled {
                // The old queued task is still unwinding. Do not start a second
                // transfer under its key, and do not pass cancellation to a new row.
                _ = await existing.task.value
                guard !Task.isCancelled else { return nil }
                return await data(key: key, priority: priority, work: work)
            }
            existing.waiters += 1
            existing.ticket.setWanted(true)
            existing.ticket.promote(priority)
            raw[key] = existing
            job = existing
            CoverImageDiagnostics.shared.coalesced()
            await gate.promoted(existing.ticket)
        } else {
            let ticket = CoverRequestTicket(priority: priority)
            let task = Task.detached(priority: priority == .prefetch ? .utility : .userInitiated) {
                let result = await work(ticket)
                await self.finished(key: key, id: ticket.id)
                return result
            }
            job = RawJob(ticket: ticket, task: task, waiters: 1)
            raw[key] = job
        }
        return await withTaskCancellationHandler {
            await job.task.value
        } onCancel: {
            Task { await self.leave(key: key, id: job.ticket.id) }
        }
    }

    private func leave(key: String, id: UUID) {
        guard var job = raw[key], job.ticket.id == id else { return }
        job.waiters -= 1
        if job.waiters == 0 {
            job.ticket.setWanted(false)
            if !job.ticket.hasStarted { job.task.cancel() }
        }
        // Retain the entry until the worker really finishes. A disappearing row
        // must not remove a live transfer and permit a second download.
        raw[key] = job
    }

    private func finished(key: String, id: UUID) {
        if raw[key]?.ticket.id == id { raw[key] = nil }
    }

    func decoded(key: String, work: @escaping @Sendable () async -> UIImage?) async -> UIImage? {
        guard !Task.isCancelled else { return nil }
        let job: DecodeJob
        if var existing = decodes[key] {
            if existing.task.isCancelled {
                _ = await existing.task.value
                guard !Task.isCancelled else { return nil }
                return await decoded(key: key, work: work)
            }
            existing.waiters += 1
            decodes[key] = existing
            job = existing
        } else {
            let id = UUID()
            let task = Task.detached(priority: .userInitiated) {
                let result = await work()
                await self.finishedDecode(key: key, id: id)
                return result
            }
            job = DecodeJob(id: id, task: task, waiters: 1)
            decodes[key] = job
        }
        return await withTaskCancellationHandler {
            await job.task.value
        } onCancel: {
            Task { await self.leaveDecode(key: key, id: job.id) }
        }
    }

    private func finishedDecode(key: String, id: UUID) {
        if decodes[key]?.id == id { decodes[key] = nil }
    }

    private func leaveDecode(key: String, id: UUID) {
        guard var job = decodes[key], job.id == id else { return }
        job.waiters -= 1
        if job.waiters == 0 { job.task.cancel() }
        decodes[key] = job
    }
}

/// Separate from HTTP permits: no more than TWO disk/decode operations at once.
final class CoverImageWorkQueue: @unchecked Sendable {
    private let operations: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "juting.cover.disk-and-decode"
        queue.maxConcurrentOperationCount = 2
        queue.qualityOfService = .userInitiated
        return queue
    }()
    func run<T>(priority: CoverLoadPriority, _ work: @escaping @Sendable () -> T) async throws -> T {
        let operation = CoverImageOperation(work: work)
        operation.queuePriority = priority == .prefetch ? .low : .high
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                operation.install(continuation)
                operations.addOperation(operation)
            }
        } onCancel: {
            operation.cancel()
        }
    }
}

/// Cancellation must resume even an operation which never starts. Work already
/// running can finish under the two-worker budget, but its caller is released.
private final class CoverImageOperation<Value>: Operation, @unchecked Sendable {
    private let work: @Sendable () -> Value
    private let resultLock = NSLock()
    private var continuation: CheckedContinuation<Value, Error>?
    private var result: Result<Value, Error>?
    init(work: @escaping @Sendable () -> Value) { self.work = work; super.init() }

    func install(_ value: CheckedContinuation<Value, Error>) {
        let ready: Result<Value, Error>? = resultLock.withLock {
            if let result { return result }
            continuation = value
            return nil
        }
        if let ready { value.resume(with: ready) }
    }
    override func main() {
        guard !isCancelled else { complete(.failure(CancellationError())); return }
        autoreleasepool { complete(.success(work())) }
    }
    override func cancel() {
        super.cancel()
        complete(.failure(CancellationError()))
    }
    private func complete(_ value: Result<Value, Error>) {
        let waiter: CheckedContinuation<Value, Error>? = resultLock.withLock {
            guard result == nil else { return nil }
            result = value
            let waiter = continuation
            continuation = nil
            return waiter
        }
        waiter?.resume(with: value)
    }
}
