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
    // MARK: - 文稿：缓存 / 句定位 / 切句 / 分段

    func testTranscriptStoreRoundTripAndDelete() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("juting-transcript-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = TranscriptStore(directory: dir)
        let doc = TranscriptDocument(
            source: "uitest", albumId: 990_401, chapterIndex: 3,
            chapterId: 40103, chapterTitle: "第3章", engine: "analyzer",
            createdAt: 1, durationMs: 600_000,
            sentences: [
                .init(id: 0, startMs: 0, endMs: 10_000, text: "第一句。"),
                .init(id: 1, startMs: 10_000, endMs: 20_000, text: "第二句。"),
            ])
        try store.save(doc)
        XCTAssertEqual(store.load(key: doc.key), doc, "文稿缓存应完整往返")
        XCTAssertNil(store.load(key: "uitest|990401|4"),
                     "不同章不得串文稿")
        // 源名带路径字符时文件名必须安全化，不越界写文件。
        let evil = store.fileURL(forKey: "../evil|1|2")
        XCTAssertEqual(evil.deletingLastPathComponent().standardizedFileURL.path,
                       dir.standardizedFileURL.path)
        store.delete(key: doc.key)
        XCTAssertNil(store.load(key: doc.key), "删下载连带删文稿后不得残留")
    }

    func testTranscriptSentenceIndexBoundariesAndGaps() {
        let sentences = [
            TranscriptSentence(id: 0, startMs: 5_000, endMs: 10_000, text: "一"),
            TranscriptSentence(id: 1, startMs: 20_000, endMs: 30_000, text: "二"),
            TranscriptSentence(id: 2, startMs: 40_000, endMs: 50_000, text: "三"),
        ]
        XCTAssertNil(TranscriptLogic.sentenceIndex(atMs: 0, sentences: sentences),
                     "首句之前不高亮")
        XCTAssertEqual(TranscriptLogic.sentenceIndex(atMs: 5_000, sentences: sentences), 0)
        XCTAssertEqual(TranscriptLogic.sentenceIndex(atMs: 15_000, sentences: sentences), 0,
                       "句间停顿保持上一句高亮")
        XCTAssertEqual(TranscriptLogic.sentenceIndex(atMs: 20_000, sentences: sentences), 1)
        XCTAssertEqual(TranscriptLogic.sentenceIndex(atMs: 999_000, sentences: sentences), 2,
                       "超过末句停在末句")
        XCTAssertNil(TranscriptLogic.sentenceIndex(atMs: 10_000, sentences: []))
    }

    func testTranscriptBuildSentencesPunctuationAndLongSplit() {
        let pieces = [
            TimedTranscriptText(text: "行医人为首，治病救人。", startMs: 0, endMs: 10_000),
            TimedTranscriptText(text: "为官德在先，公而忘私！", startMs: 10_000, endMs: 20_000),
            // 无标点长段：按最大字数兜底切分，时间单调。
            TimedTranscriptText(
                text: String(repeating: "长", count: 150),
                startMs: 20_000, endMs: 80_000),
        ]
        let sentences = TranscriptLogic.buildSentences(from: pieces)
        XCTAssertEqual(sentences[0].text, "行医人为首，治病救人。")
        XCTAssertEqual(sentences[1].text, "为官德在先，公而忘私！")
        XCTAssertGreaterThanOrEqual(sentences.count, 4, "无标点长段必须兜底切分")
        for sentence in sentences {
            XCTAssertLessThanOrEqual(sentence.text.count, 70)
            XCTAssertGreaterThan(sentence.endMs, sentence.startMs)
        }
        XCTAssertEqual(sentences.map(\.startMs),
                       sentences.map(\.startMs).sorted(), "句时间必须单调")
        XCTAssertEqual(sentences.map(\.id), Array(0..<sentences.count))
    }

    func testTranscriptSegmentRangesForSFSpeechFallback() {
        XCTAssertEqual(
            TranscriptLogic.segmentRanges(durationMs: 130_000)
                .map { [$0.startMs, $0.endMs] },
            [[0, 50_000], [50_000, 100_000], [100_000, 130_000]],
            "降级分段每段不超过 50 秒，末段截断")
        XCTAssertEqual(
            TranscriptLogic.segmentRanges(durationMs: 40_000)
                .map { [$0.startMs, $0.endMs] },
            [[0, 40_000]])
        XCTAssertTrue(TranscriptLogic.segmentRanges(durationMs: 0).isEmpty)
    }

    // MARK: - v1.3.0 连播模式与本章小结

    func testPlayModeChapterFinishedActions() {
        // 顺序连播：非末章进下一章，末章停
        XCTAssertEqual(PlaybackManager.chapterFinishedAction(
            playMode: .sequence, currentIdx: 2, chapterCount: 10), .advance)
        XCTAssertEqual(PlaybackManager.chapterFinishedAction(
            playMode: .sequence, currentIdx: 9, chapterCount: 10), .stop)
        // 单章循环：任何位置重播本章
        XCTAssertEqual(PlaybackManager.chapterFinishedAction(
            playMode: .repeatOne, currentIdx: 2, chapterCount: 10), .replayCurrent)
        // 播完本章停：任何位置都停，不进下一章
        XCTAssertEqual(PlaybackManager.chapterFinishedAction(
            playMode: .stopAfterChapter, currentIdx: 2, chapterCount: 10), .stop)
        XCTAssertEqual(PlaybackManager.chapterFinishedAction(
            playMode: .stopAfterChapter, currentIdx: 0, chapterCount: 1), .stop)
    }

    func testSummaryHeardTextExcludesUnheardSentences() {
        let sentences = [
            TranscriptSentence(id: 0, startMs: 0, endMs: 10_000, text: "已经听到的第一句。"),
            TranscriptSentence(id: 1, startMs: 10_000, endMs: 20_000, text: "已经听到的第二句。"),
            TranscriptSentence(id: 2, startMs: 20_000, endMs: 30_000, text: "还没听到的剧透句。"),
        ]
        let text = ChapterSummaryStore.heardText(
            sentences: sentences, positionMs: 15_000)
        XCTAssertTrue(text.contains("第一句"))
        XCTAssertTrue(text.contains("第二句"))
        XCTAssertFalse(text.contains("剧透"), "小结只总结听到此处，不剧透")
        // 位置在第一句之前：无已听文本
        XCTAssertTrue(ChapterSummaryStore.heardText(
            sentences: sentences, positionMs: -1).isEmpty)
        // 超长截断保留最近内容
        let long = ChapterSummaryStore.heardText(
            sentences: sentences, positionMs: 30_000, maxChars: 5)
        XCTAssertEqual(long.count, 5)
    }

    func testSummaryRequestConstructionAndCache() throws {
        // 请求构造：地址拼 /chat/completions，密钥只进 Authorization 头，
        // 正文含模型与已听文稿、不含密钥明文（不真联网）。
        let request = try ChapterSummaryStore.makeChatRequest(
            baseURL: "https://api.deepseek.com/", apiKey: "test-key",
            model: "deepseek-chat", bookTitle: "测试书",
            chapterTitle: "第1章", heardText: "已听内容")
        XCTAssertEqual(request.url?.absoluteString,
                       "https://api.deepseek.com/chat/completions")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"),
                       "Bearer test-key")
        let body = String(data: request.httpBody ?? Data(), encoding: .utf8) ?? ""
        XCTAssertTrue(body.contains("deepseek-chat"))
        XCTAssertTrue(body.contains("已听内容"))
        XCTAssertFalse(body.contains("test-key"), "密钥不得进请求正文/日志")
        XCTAssertTrue(body.contains("未提及"), "提示词须含无依据写未提及")
        XCTAssertTrue(body.contains("原文短引"), "提示词须含结论附原文短引")
        // 测试连接请求：GET /models
        let models = try ChapterSummaryStore.makeModelsRequest(
            baseURL: "https://api.deepseek.com", apiKey: "test-key")
        XCTAssertEqual(models.url?.absoluteString,
                       "https://api.deepseek.com/models")
        // 坏地址拒绝
        XCTAssertThrowsError(try ChapterSummaryStore.makeChatRequest(
            baseURL: "不是地址", apiKey: "k", model: "deepseek-chat",
            bookTitle: "b", chapterTitle: "c", heardText: "t"))
        // 未配置状态友好提示文案
        XCTAssertTrue(ChapterSummaryStore.SummaryError.noKey
            .errorDescription?.contains("AI 小结") ?? false)
        // 缓存键往返：按章键存取，位置随缓存记录（进度推进可重新生成覆盖）
        let key = "uitest|summary|\(UUID().uuidString)"
        XCTAssertNil(ChapterSummaryStore.cached(key: key))
        ChapterSummaryStore.save(.init(text: "小结一", positionMs: 60_000,
                                       generatedAt: 1), key: key)
        XCTAssertEqual(ChapterSummaryStore.cached(key: key)?.text, "小结一")
        ChapterSummaryStore.save(.init(text: "小结二", positionMs: 180_000,
                                       generatedAt: 2), key: key)
        XCTAssertEqual(ChapterSummaryStore.cached(key: key)?.text, "小结二")
        XCTAssertEqual(ChapterSummaryStore.cached(key: key)?.positionMs, 180_000)
    }
}
