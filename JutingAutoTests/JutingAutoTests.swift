import XCTest
import SwiftData
@testable import tingshu

/// 橘听自动测试首批逻辑用例（推广接入）。
/// 独立测试目标，只进模拟器测试包，不进正式 IPA。
/// 全部用隔离 UserDefaults / 内存 SwiftData / nil 播放仓库，不绑实时网络。
@MainActor
final class JutingAutoTests: XCTestCase {

    private func isolatedDefaults() -> (UserDefaults, String) {
        let suite = "juting-auto-\(UUID().uuidString)"
        return (UserDefaults(suiteName: suite)!, suite)
    }

    private func album(id: Int64, title: String = "自动测试书") -> Album {
        Album(albumId: id, title: title, author: "测试作者", teller: "测试播音",
              coverUrl: nil, intro: nil, category: nil, categoryId: nil,
              type: nil, typeId: nil, status: nil, chapterCount: 12,
              updatedAt: nil, playCount: nil, available: true,
              source: "uitest", detailPath: nil)
    }

    private func chapters(_ count: Int = 8, base: Int64 = 100) -> [Chapter] {
        (0..<count).map {
            Chapter(chapterId: base + Int64($0 + 1), index: $0 + 1,
                    title: "第\($0 + 1)章", durationSec: 600)
        }
    }

    // MARK: - 已听口径：跳过算已听

    func testForwardSkipMarksCurrentAndSkippedButNotTarget() {
        let book = album(id: 990_101)
        let list = chapters()
        ListeningLibrary.shared.clear(book.listeningKey)
        defer { ListeningLibrary.shared.clear(book.listeningKey) }
        let (defaults, suite) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let pm = PlaybackManager(playbackRepository: nil,
                                 listeningTimeStore: ListeningTimeStore(defaults: defaults))

        pm.prepareQueue(album: book, chapters: list,
                        start: .arrayPosition(0), silentWrite: true)
        // 第 1 章向前跳到第 4 章：记 1、2、3，不记目标第 4 章。
        pm.playQueue(album: book, chapters: list,
                     startArrayPosition: 3, markingSkippedChapters: true)
        XCTAssertEqual(ListeningLibrary.shared.completed(book.listeningKey),
                       [101, 102, 103])

        // 向后跳回第 2 章：不撤销已有标记，也不新增。
        pm.prepareQueue(album: book, chapters: list,
                        start: .arrayPosition(3), silentWrite: true)
        pm.playQueue(album: book, chapters: list,
                     startArrayPosition: 1, markingSkippedChapters: true)
        XCTAssertEqual(ListeningLibrary.shared.completed(book.listeningKey),
                       [101, 102, 103])
    }

    func testBackwardSkipDoesNotMarkIntermediateChapters() {
        let book = album(id: 990_102)
        let list = chapters(base: 200)
        ListeningLibrary.shared.clear(book.listeningKey)
        defer { ListeningLibrary.shared.clear(book.listeningKey) }
        ListeningLibrary.shared.setFinished([201], key: book.listeningKey, value: true)
        let (defaults, suite) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let pm = PlaybackManager(playbackRepository: nil,
                                 listeningTimeStore: ListeningTimeStore(defaults: defaults))

        pm.prepareQueue(album: book, chapters: list,
                        start: .arrayPosition(4), silentWrite: true)
        pm.playQueue(album: book, chapters: list,
                     startArrayPosition: 0, markingSkippedChapters: true)
        XCTAssertEqual(ListeningLibrary.shared.completed(book.listeningKey), [201],
                       "向后跳不得把中间章误记已听，也不得撤销原标记")
    }

    // MARK: - 统计累计与删除全量扣减

    func testListeningStatsAccumulateAndDeleteDeductsEverywhere() {
        let (defaults, suite) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ListeningTimeStore(defaults: defaults)
        let today = ListeningTimeStore.todayKey()
        let hour = ListeningTimeStore.hourKey()

        store.addSession(60_000, bookKey: "uitest:1", bookTitle: "甲书")
        store.addSession(30_000, bookKey: "uitest:2", bookTitle: "乙书")
        store.addSession(15_000, bookKey: "uitest:1", bookTitle: "甲书")

        XCTAssertEqual(store.totalMs, 105_000)
        XCTAssertEqual(store.todayMs, 105_000)
        XCTAssertEqual(store.dailyMs[today], 105_000)
        XCTAssertEqual(store.hourlyMs[hour], 105_000)
        XCTAssertEqual(store.bookMs["uitest:1"], 75_000)
        XCTAssertEqual(store.bookMs["uitest:2"], 30_000)
        XCTAssertEqual(store.bookDailyMs["uitest:1|\(today)"], 75_000)
        let revisionBeforeDelete = store.revision

        store.removeBookStat("uitest:1")
        XCTAssertEqual(store.totalMs, 30_000, "删单书后总时长必须同步扣减")
        XCTAssertEqual(store.todayMs, 30_000)
        XCTAssertEqual(store.dailyMs[today], 30_000)
        XCTAssertEqual(store.hourlyMs[hour], 30_000)
        XCTAssertNil(store.bookMs["uitest:1"])
        XCTAssertEqual(store.bookMs["uitest:2"], 30_000)
        XCTAssertNil(store.bookDailyMs["uitest:1|\(today)"])
        XCTAssertNil(store.bookTitles["uitest:1"])
        XCTAssertTrue(store.hiddenBookKeys.contains("uitest:1"))
        XCTAssertGreaterThan(store.revision, revisionBeforeDelete,
                             "删除必须发刷新信号，统计页/资料卡即时更新")

        // 重复删除不存在的记录不得扣成负数。
        store.removeBookStat("uitest:1")
        XCTAssertEqual(store.totalMs, 30_000)
    }

    // MARK: - 备份校验 / 合并取较大 / 坏包拒绝

    private func makeArchive(stats: LibraryArchive.Stats? = nil) -> LibraryArchive {
        LibraryArchive(
            version: 2,
            favorites: [.init(source: "uitest", albumId: 990_201, title: "备份测试书",
                              author: nil, teller: nil, coverUrl: nil,
                              chapterCount: 12, detailPath: nil, createdAt: 1)],
            histories: [],
            books: [.init(key: "uitest:990201", group: "", pinned: false,
                          rate: 1.25, done: ["1", "2"], marks: [])],
            stats: stats, profile: nil,
            preferences: .init(themeMode: nil, shelfGrid: nil, shelfByName: nil,
                               autoRewind: nil, rewindSeconds: nil, seekStep: nil,
                               autoDownloadNext: nil, autoDownloadCount: 10))
    }

    func testBackupValidationRejectsBadPackages() throws {
        XCTAssertNoThrow(try makeArchive().validate())

        var wrongVersion = makeArchive()
        wrongVersion.version = 3
        XCTAssertThrowsError(try wrongVersion.validate())

        let negativeStats = LibraryArchive.Stats(
            totalMs: -1, dailyMs: [:], hourlyMs: [:], bookMs: [:],
            bookDailyMs: [:], bookHourlyMs: [:], bookTitles: [:],
            streakDays: 0, lastListenDay: nil)
        XCTAssertThrowsError(try makeArchive(stats: negativeStats).validate())

        var badCount = makeArchive()
        badCount.preferences?.autoDownloadCount = 7
        XCTAssertThrowsError(try badCount.validate(),
                             "自动下载章数只接受 5/10/20，坏包整包拒绝")

        XCTAssertThrowsError(
            try JSONDecoder().decode(LibraryArchive.self, from: Data("not json".utf8)))
    }

    func testBackupMergeTakesLargerPerKeyAndIsIdempotent() throws {
        let schema = Schema([FavoriteModel.self, HistoryModel.self,
                             ImportedBookModel.self, ImportedChapterModel.self])
        let container = try ModelContainer(
            for: schema,
            configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
        let context = container.mainContext
        let defaults = UserDefaults.standard
        let keys = ["listening_total_ms", "listening_daily_ms", "listening_hourly_ms",
                    "listening_book_ms", "listening_book_daily_ms",
                    "listening_book_hourly_ms", "listening_book_title",
                    "listening_streak_days", "listening_last_day",
                    AutoDownloadSettings.enabledKey, AutoDownloadSettings.countKey,
                    "group_uitest:990201", "pin_uitest:990201", "speed_uitest:990201"]
        let saved = keys.map { ($0, defaults.object(forKey: $0)) }
        defer {
            for (key, value) in saved {
                if let value { defaults.set(value, forKey: key) }
                else { defaults.removeObject(forKey: key) }
            }
            ListeningLibrary.shared.clear("uitest:990201")
        }
        ListeningLibrary.shared.clear("uitest:990201")

        // 本地已有：总量 80、同日 100（比备份大，应保留）、同书 40（比备份小，应取备份）。
        defaults.set(80, forKey: "listening_total_ms")
        defaults.set(["2026-12-31": NSNumber(value: 100)], forKey: "listening_daily_ms")
        defaults.set(["uitest:990201": NSNumber(value: 40)], forKey: "listening_book_ms")

        let stats = LibraryArchive.Stats(
            totalMs: 90,
            dailyMs: ["2026-12-31": 60, "2026-12-30": 50],
            hourlyMs: ["2026-12-31-10": 70],
            bookMs: ["uitest:990201": 65],
            bookDailyMs: ["uitest:990201|2026-12-31": 65],
            bookHourlyMs: ["uitest:990201|2026-12-31-10": 65],
            bookTitles: ["uitest:990201": "备份测试书"],
            streakDays: 2, lastListenDay: "2026-12-31")
        let archive = makeArchive(stats: stats)

        try archive.merge(context)
        try archive.merge(context) // 重复导入不翻倍、不重复上架

        XCTAssertEqual(try context.fetchCount(FetchDescriptor<FavoriteModel>()), 1)
        XCTAssertEqual(defaults.integer(forKey: "listening_total_ms"), 90)
        let daily = defaults.dictionary(forKey: "listening_daily_ms") as? [String: NSNumber]
        XCTAssertEqual(daily?["2026-12-31"]?.int64Value, 100, "逐键取较大，不覆盖本地较大值")
        XCTAssertEqual(daily?["2026-12-30"]?.int64Value, 50)
        let bookMs = defaults.dictionary(forKey: "listening_book_ms") as? [String: NSNumber]
        XCTAssertEqual(bookMs?["uitest:990201"]?.int64Value, 65)
        XCTAssertEqual(ListeningLibrary.shared.completed("uitest:990201"), [1, 2])
        XCTAssertEqual(defaults.integer(forKey: AutoDownloadSettings.countKey), 10)

        // 坏包 merge 在动数据前抛错，现有书架不动。
        var bad = archive
        bad.version = 99
        XCTAssertThrowsError(try bad.merge(context))
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<FavoriteModel>()), 1)
    }

    // MARK: - 自动下载：默认关 / 5·10·20 / 队列范围

    func testAutoDownloadDefaultsOffAndQueueRange() {
        let defaults = UserDefaults.standard
        let savedEnabled = defaults.object(forKey: AutoDownloadSettings.enabledKey)
        let savedCount = defaults.object(forKey: AutoDownloadSettings.countKey)
        defer {
            if let savedEnabled { defaults.set(savedEnabled, forKey: AutoDownloadSettings.enabledKey) }
            else { defaults.removeObject(forKey: AutoDownloadSettings.enabledKey) }
            if let savedCount { defaults.set(savedCount, forKey: AutoDownloadSettings.countKey) }
            else { defaults.removeObject(forKey: AutoDownloadSettings.countKey) }
        }

        defaults.removeObject(forKey: AutoDownloadSettings.enabledKey)
        defaults.removeObject(forKey: AutoDownloadSettings.countKey)
        XCTAssertFalse(AutoDownloadSettings.isEnabled, "自动下载默认必须关")
        XCTAssertEqual(AutoDownloadSettings.count, 5)
        XCTAssertEqual(AutoDownloadSettings.allowedCounts, [5, 10, 20])

        for count in [5, 10, 20] {
            defaults.set(count, forKey: AutoDownloadSettings.countKey)
            XCTAssertEqual(AutoDownloadSettings.count, count)
        }
        defaults.set(7, forKey: AutoDownloadSettings.countKey)
        XCTAssertEqual(AutoDownloadSettings.count, 5, "非法章数回落默认 5")

        let list = chapters(30, base: 300)
        XCTAssertEqual(
            AutoDownloadSettings.queueItems(chapters: list, currentIndex: 2, count: 5)
                .map(\.position),
            [3, 4, 5, 6, 7], "队列从当前章下一章起，共 N 章")
        XCTAssertEqual(
            AutoDownloadSettings.queueItems(chapters: list, currentIndex: 27, count: 20)
                .map(\.position),
            [28, 29], "接近书尾按剩余章数截断")
        XCTAssertTrue(
            AutoDownloadSettings.queueItems(chapters: list, currentIndex: 29, count: 5)
                .isEmpty, "最后一章无后续队列")

        var paid = chapters(10, base: 400)
        paid[3].isPaid = true
        XCTAssertEqual(
            AutoDownloadSettings.queueItems(chapters: paid, currentIndex: 0, count: 5)
                .map(\.position),
            [1, 2, 4, 5], "付费章不入队且不向后补位（与现行口径一致）")
    }

    // MARK: - 追更：6 小时节流 / 新增章数累计 / 缓存上限

    func testShelfUpdateThrottleWindow() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertTrue(ShelfUpdates.shouldCheck(lastCheckAt: nil, now: now))
        XCTAssertFalse(ShelfUpdates.shouldCheck(
            lastCheckAt: now.addingTimeInterval(-6 * 3600 + 60), now: now),
            "不足 6 小时不重复查")
        XCTAssertTrue(ShelfUpdates.shouldCheck(
            lastCheckAt: now.addingTimeInterval(-6 * 3600), now: now),
            "满 6 小时可再查")
        XCTAssertFalse(ShelfUpdates.shouldCheck(
            lastCheckAt: now.addingTimeInterval(3600), now: now),
            "时间戳在未来（时钟回拨）不查")
    }

    func testShelfUpdateCountsNewChaptersAndCapsCache() async {
        let (defaults, suite) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let book = album(id: 990_301)
        let key = book.listeningKey
        var total = 12
        var cached: [Int] = []

        func run() async {
            await ShelfUpdates.refresh(
                books: [book], defaults: defaults,
                eligible: { _ in true },
                load: { _ in chapters(total, base: 500) },
                cache: { _, chapter in cached.append(chapter.index) })
        }

        await run() // 基线 12（chapterCount）→ 目录 12，无更新
        XCTAssertEqual(defaults.integer(forKey: "new_" + key), 0)
        XCTAssertTrue(cached.isEmpty)

        total = 15
        await run()
        XCTAssertEqual(defaults.integer(forKey: "total_" + key), 15)
        XCTAssertEqual(defaults.integer(forKey: "new_" + key), 3, "更新标签累计新增章数")
        XCTAssertEqual(cached, [13, 14, 15])

        cached.removeAll()
        total = 40
        await run()
        XCTAssertEqual(defaults.integer(forKey: "new_" + key), 28)
        XCTAssertEqual(cached.count, ShelfUpdates.maxNewChapters,
                       "单次自动缓存最多 5 章，不因爆更整本下载")
    }
}
