import SwiftUI

private struct CoverPrefetchEnabledKey: EnvironmentKey { static let defaultValue = true }
extension EnvironmentValues {
    var coverPrefetchEnabled: Bool {
        get { self[CoverPrefetchEnabledKey.self] }
        set { self[CoverPrefetchEnabledKey.self] = newValue }
    }
}

struct CoverPrefetchItem: Hashable, Sendable {
    let id: String
    let url: String?
    let source: String?
    init(_ album: Album) {
        id = album.listeningKey; url = album.coverUrl; source = album.source
    }
}

/// Pure window calculation, independently testable. Ahead one viewport, behind
/// half; reverse with scroll direction. Clamp speculative candidates to 24.
enum CoverPrefetchPlan {
    static func indices(count: Int, first: Int, last: Int, forward: Bool) -> [Int] {
        guard count > 0, first >= 0, last >= first, last < count else { return [] }
        let screen = min(16, last - first + 1)
        let ahead = screen
        let behind = max(1, screen / 2)
        let lower = max(0, first - (forward ? behind : ahead))
        let upper = min(count - 1, last + (forward ? ahead : behind))
        let before = Array(lower..<first).reversed()
        let after = last < upper ? Array((last + 1)...upper) : []
        return Array((forward ? after + Array(before) : Array(before) + after).prefix(24))
    }
}

/// No @Published state: scroll visibility callbacks cannot redraw the whole list.
@MainActor
final class CoverPrefetchWindow: ObservableObject {
    struct Configuration: Hashable {
        let items: [CoverPrefetchItem]
        let pixels: Int
        let enabled: Bool
    }
    private var configuration = Configuration(items: [], pixels: 640, enabled: false)
    private var indices: [String: Int] = [:]
    private var visible = Set<String>()
    private var lastCenter: Int?
    private var forward = true
    private var scheduleTask: Task<Void, Never>?
    private var warmTask: Task<Void, Never>?
    private struct Pending {
        let id: UUID
        let task: Task<Void, Never>
    }
    private var pending: [String: Pending] = [:]

    func configure(_ value: Configuration) {
        guard configuration != value else { return }
        let changedItems = configuration.items != value.items || configuration.pixels != value.pixels
        let changedFirst = configuration.items.first?.id != value.items.first?.id
        configuration = value
        if changedItems {
            if changedFirst { forward = true }
            indices = Dictionary(value.items.enumerated().map { ($0.element.id, $0.offset) },
                                 uniquingKeysWith: { first, _ in first })
            visible.formIntersection(indices.keys)
            lastCenter = nil
        }
        stopJobs()
        guard value.enabled else { return }
        // Launched by the mounted shelf/list, after its first frame. Local only:
        // do not fetch discovery metadata merely to get warmup cover URLs.
        warmTask = Task {
            await Task.yield()
            for item in value.items.prefix(8) {
                guard !Task.isCancelled else { return }
                guard let text = item.url, let url = URL(string: text) else { continue }
                _ = await CoverImageCache.shared.image(for: url, source: item.source,
                    pixelSize: value.pixels, priority: .prefetch, allowsNetwork: false)
            }
        }
        schedule()
    }

    func visibility(id: String, isVisible: Bool) {
        let changed: Bool
        if isVisible { changed = visible.insert(id).inserted } else { changed = visible.remove(id) != nil }
        guard changed else { return }
        // Cancel stale waiting/decode work immediately during a fling, rather
        // than letting the previous window drain while the new one is debounced.
        for entry in pending.values { entry.task.cancel() }
        pending.removeAll()
        schedule()
    }

    func suspend() {
        stopJobs()
        configuration = Configuration(items: configuration.items, pixels: configuration.pixels, enabled: false)
    }

    private func stopJobs() {
        scheduleTask?.cancel(); scheduleTask = nil
        warmTask?.cancel(); warmTask = nil
        for entry in pending.values { entry.task.cancel() }
        pending.removeAll()
    }

    private func schedule() {
        scheduleTask?.cancel()
        guard configuration.enabled else { return }
        // A fast fling should not start one prefetch batch for every crossed row.
        scheduleTask = Task {
            do { try await Task.sleep(nanoseconds: 120_000_000) } catch { return }
            guard !Task.isCancelled else { return }
            updateWindow()
        }
    }

    private func updateWindow() {
        let positions = visible.compactMap { indices[$0] }
        guard let first = positions.min(), let last = positions.max() else {
            for entry in pending.values { entry.task.cancel() }
            pending.removeAll()
            return
        }
        let center = (first + last) / 2
        if let previous = lastCenter, previous != center { forward = center > previous }
        lastCenter = center
        let selected = CoverPrefetchPlan.indices(count: configuration.items.count, first: first, last: last, forward: forward)
        let wanted = Set(selected.map { configuration.items[$0].id })
        for key in Array(pending.keys) where !wanted.contains(key) {
            pending.removeValue(forKey: key)?.task.cancel()
        }
        for index in selected {
            let item = configuration.items[index]
            guard pending[item.id] == nil, let text = item.url, let url = URL(string: text),
                  CoverImageCache.shared.cached(for: url, source: item.source, pixelSize: configuration.pixels) == nil else { continue }
            let id = UUID(), pixels = configuration.pixels
            let task = Task { [weak self] in
                _ = await CoverImageCache.shared.image(for: url, source: item.source,
                    pixelSize: pixels, priority: .prefetch)
                if self?.pending[item.id]?.id == id { self?.pending[item.id] = nil }
            }
            pending[item.id] = Pending(id: id, task: task)
        }
    }

    deinit {
        scheduleTask?.cancel(); warmTask?.cancel()
        for entry in pending.values { entry.task.cancel() }
    }
}
