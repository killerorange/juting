import Foundation
import SwiftData

/// 生命周期跟随应用容器，不随各个标签页的创建、销毁而重置。
@MainActor
final class ShelfUpdates {
    private var started = false
    private var lastCheckAt: Date? {
        get {
            let ts = UserDefaults.standard.double(forKey: "shelf_updates_last_check")
            return ts > 0 ? Date(timeIntervalSince1970: ts) : nil
        }
        set {
            UserDefaults.standard.set(newValue?.timeIntervalSince1970 ?? 0,
                                      forKey: "shelf_updates_last_check")
        }
    }
    static let maxNewChapters = 5

    /// 追更提醒开关（按书）：默认开启，关掉后不再检查/标注该书更新。
    static func followReminderEnabled(key: String, defaults: UserDefaults = .standard) -> Bool {
        !defaults.bool(forKey: "follow_reminder_off_" + key)
    }

    static func setFollowReminder(enabled: Bool, key: String, defaults: UserDefaults = .standard) {
        defaults.set(!enabled, forKey: "follow_reminder_off_" + key)
        if !enabled { defaults.set(0, forKey: "new_" + key) }
    }
    /// 追更检查节流：启动查一次，之后进书架至少间隔 6 小时才再查。
    static let minCheckInterval: TimeInterval = 6 * 3600

    /// 节流判定纯函数：从未查过可查；距上次满 6 小时可查；
    /// 时间戳在未来（时钟回拨）不查。自动测试与生产共用。
    static func shouldCheck(lastCheckAt: Date?, now: Date = Date()) -> Bool {
        guard let lastCheckAt else { return true }
        return now.timeIntervalSince(lastCheckAt) >= minCheckInterval
    }

    func startIfNeeded(container: AppContainer) {
        guard !started else { return }
        started = true
        // 节流时间戳持久化：6 小时内重启也不重复查。
        guard Self.shouldCheck(lastCheckAt: lastCheckAt) else { return }
        run(container: container)
    }

    /// 进书架时调用：距上次检查不足 6 小时直接跳过，不频繁请求。
    func refreshIfStale(container: AppContainer) {
        guard Self.shouldCheck(lastCheckAt: lastCheckAt) else { return }
        started = true
        run(container: container)
    }

    private func run(container: AppContainer) {
        lastCheckAt = Date()
        Task(priority: .utility) {
            let context = container.modelContainer.mainContext
            guard let favorites = try? context.fetch(FetchDescriptor<FavoriteModel>()) else { return }
            var descriptor = FetchDescriptor<HistoryModel>(
                sortBy: [SortDescriptor(\.updatedAt, order: .reverse)])
            descriptor.fetchLimit = 1
            var preferred = container.playbackManager.currentAlbum?.listeningKey
            if preferred == nil, let latest = try? context.fetch(descriptor).first {
                preferred = "\(latest.src):\(latest.albumId)"
                ChapterAudioCache.shared.prioritize(source: latest.src, albumId: latest.albumId,
                                                   chapters: [latest.chapterIdx])
            }
            await Self.refresh(
                books: favorites.map { $0.toAlbum() },
                preferred: preferred,
                eligible: { book in
                    guard container.sourceEnabledStore.enabledSearchSources().contains(book.source) else { return false }
                    return await container.albumRepository.isFavorite(src: book.source, albumId: book.albumId)
                },
                load: { book in
                    try await container.sourceRouter.chapters(
                        src: book.source, albumId: book.albumId,
                        detailPath: book.detailPath, forceRefresh: true)
                },
                cache: { book, chapter in
                    await container.playbackManager.cacheUpdate(book, chapter: chapter)
                },
                changed: { ListeningLibrary.shared.revision += 1 }
            )
        }
    }

    static func refresh(
        books: [Album],
        preferred: String? = nil,
        defaults: UserDefaults = .standard,
        eligible: @escaping @MainActor (Album) async -> Bool,
        load: @MainActor (Album) async throws -> [Chapter],
        cache: @escaping @MainActor (Album, Chapter) async -> Void,
        changed: () -> Void = {}
    ) async {
        var checked = Set<String>()
        var downloads: Task<Void, Never>?
        let ordered = books.filter { $0.listeningKey == preferred }
            + books.filter { $0.listeningKey != preferred }
        let snapshot = ordered.map { book in
            (book, defaults.object(forKey: "total_" + book.listeningKey) as? Int ?? book.chapterCount ?? 0)
        }
        for (book, prior) in snapshot {
            if Task.isCancelled { break }
            let key = book.listeningKey
            guard book.source != "import", followReminderEnabled(key: key, defaults: defaults),
                  checked.insert(key).inserted,
                  await eligible(book),
                  let list = try? await load(book), !list.isEmpty,
                  await eligible(book) else { continue }

            // 详情页可能已读到本次更新。只标注尚未看到的章节，不因短目录回退。
            let seen = defaults.object(forKey: "total_" + key) as? Int ?? prior
            if list.count > seen {
                defaults.set(list.count, forKey: "total_" + key)
                if seen > 0 {
                    let added = defaults.integer(forKey: "new_" + key) + list.count - seen
                    defaults.set(added, forKey: "new_" + key)
                }
                changed()
            }

            // 没有可信基线时只记录总数。目录和音频各自串行，慢下载不阻塞追更。
            guard prior > 0, list.count > prior else { continue }
            let fresh = Array(list.dropFirst(prior).lazy.filter { !$0.isPaid }.prefix(maxNewChapters))
            let previous = downloads
            downloads = Task(priority: .utility) {
                await previous?.value
                for chapter in fresh {
                    guard !Task.isCancelled, await eligible(book) else { return }
                    await cache(book, chapter)
                }
            }
        }
        await downloads?.value
    }
}
