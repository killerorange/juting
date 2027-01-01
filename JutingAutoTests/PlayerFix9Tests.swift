import Foundation
import SwiftData
import XCTest
@testable import tingshu

@MainActor
final class PlayerFix9Tests: XCTestCase {
    private var book: Album {
        Album(albumId: 9, title: "长安夜行录", author: "林舟", teller: "青禾",
              coverUrl: nil, intro: "林舟来到长安，寻找《青霄剑诀》，与「沈清秋」同行。",
              category: nil, categoryId: nil, type: nil, typeId: nil, status: nil,
              chapterCount: nil, updatedAt: nil, playCount: nil, available: true,
              source: "fix9", detailPath: nil)
    }

    func testContextHintsContainMetadataAndQuotedFictionalNames() {
        let hints = TranscriptRecognitionContext.phrases(for: book,
            chapter: Chapter(chapterId: 1, index: 0, title: "初到长安", durationSec: nil))
        for expected in ["长安夜行录", "林舟", "青禾", "青霄剑诀", "沈清秋"] {
            XCTAssertTrue(hints.contains(expected), expected)
        }
        XCTAssertLessThanOrEqual(hints.count, 64)
        XCTAssertEqual(hints.count, Set(hints).count)
        XCTAssertTrue(hints.allSatisfy { (2...24).contains($0.count) })
    }

    func testPausePunctuationPreservesRecognizedCharactersAndTimingCount() {
        let pieces = [
            TimedTranscriptText(text: "他来到长安", startMs: 0, endMs: 1000),
            TimedTranscriptText(text: "发现城门紧闭", startMs: 2400, endMs: 4000)
        ]
        let sentences = TranscriptLogic.buildSentences(from: pieces)
        let text = sentences.map(\.text).joined()
        XCTAssertTrue(text.contains("。"))
        XCTAssertEqual(text.filter { !$0.isPunctuation }, "他来到长安发现城门紧闭")
        for sentence in sentences {
            XCTAssertEqual(sentence.text.count, sentence.characterTimings?.count)
            XCTAssertTrue((sentence.characterTimings ?? []).allSatisfy { $0.endMs >= $0.startMs })
        }
    }

    func testExistingQuestionPunctuationDoesNotGetAnotherComma() {
        let sentences = TranscriptLogic.buildSentences(from: [
            TimedTranscriptText(text: "你去哪里？", startMs: 0, endMs: 1000),
            TimedTranscriptText(text: "我去长安。", startMs: 2500, endMs: 4000)
        ])
        XCTAssertEqual(sentences.map(\.text).joined(), "你去哪里？我去长安。")
    }

    func testNewCheckpointRestoresAndOlderCheckpointNeverRegressesProgress() throws {
        let schema = Schema([FavoriteModel.self, HistoryModel.self])
        let model = try ModelContainer(for: schema,
            configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
        let context = model.mainContext
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("checkpoint.json")
        try PlaybackCheckpoint(album: book, chapterIndex: 5, chapterTitle: "第五章",
            positionMs: 42_000, durationMs: 100_000, updatedAt: 2000).save(to: url)
        try PlaybackCheckpoint.restore(into: context, from: url)
        let rows = try context.fetch(FetchDescriptor<HistoryModel>())
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.positionMs, 42_000)
        try PlaybackCheckpoint(album: book, chapterIndex: 0, chapterTitle: "旧章",
            positionMs: 1000, durationMs: 100_000, updatedAt: 1000).save(to: url)
        try PlaybackCheckpoint.restore(into: context, from: url)
        XCTAssertEqual(rows.first?.chapterIdx, 5)
        XCTAssertEqual(rows.first?.positionMs, 42_000)
    }

    func testBackupRejectsNegativeHourlyStatsAndDuplicateIdentities() throws {
        var archive = LibraryArchive(version: 2, favorites: [], histories: [], books: [])
        archive.stats = LibraryArchive.Stats(totalMs: 0, dailyMs: [:], hourlyMs: [:], bookMs: [:],
            bookDailyMs: [:], bookHourlyMs: ["fix9:9|2027-01-01-00": -1],
            bookTitles: [:], streakDays: 0, lastListenDay: nil)
        XCTAssertThrowsError(try archive.validate())
        let favorite = LibraryArchive.Favorite(source: "fix9", albumId: 9, title: "书",
            author: nil, teller: nil, coverUrl: nil, chapterCount: nil, detailPath: nil, createdAt: 0)
        archive = LibraryArchive(version: 2, favorites: [favorite, favorite], histories: [], books: [])
        XCTAssertThrowsError(try archive.validate())
    }

    func testLegacyBackupStillDecodesWithoutNewOptionalFields() throws {
        let json = Data(#"{"version":1,"favorites":[],"histories":[],"books":[]}"#.utf8)
        let archive = try JSONDecoder().decode(LibraryArchive.self, from: json)
        XCTAssertNoThrow(try archive.validate())
    }

    func testBackupMergeKeepsNewerHistoryAndIsIdempotent() throws {
        let schema = Schema([FavoriteModel.self, HistoryModel.self])
        let model = try ModelContainer(for: schema,
            configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
        let context = model.mainContext
        let row = HistoryModel(src: "fix9", albumId: 9, albumTitle: "书", chapterIdx: 4,
            chapterTitle: "新章", positionMs: 50_000, durationMs: 100_000, updatedAt: 3000)
        context.insert(row)
        try context.save()
        let favorite = LibraryArchive.Favorite(source: "fix9", albumId: 9, title: "书",
            author: nil, teller: nil, coverUrl: nil, chapterCount: nil, detailPath: nil, createdAt: 0)
        let old = LibraryArchive.History(source: "fix9", albumId: 9, albumTitle: "书", coverUrl: nil,
            chapterIdx: 0, chapterTitle: "旧章", positionMs: 1000, durationMs: 100_000,
            detailPath: nil, updatedAt: 1000, hiddenFromHistory: nil)
        let archive = LibraryArchive(version: 2, favorites: [favorite], histories: [old], books: [])
        try archive.merge(context)
        try archive.merge(context)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<FavoriteModel>()), 1)
        XCTAssertEqual(row.chapterIdx, 4)
        XCTAssertEqual(row.positionMs, 50_000)
        XCTAssertEqual(row.updatedAt, 3000)
    }

    func testLargeLifetimeStatDeletionDoesNotOverflowIntermediateProduct() {
        var values: [String: Int64] = ["a": 6_000_000_000_000, "b": 6_000_000_000_000]
        let removed = ListeningTimeStore.deductProportionally(&values, amount: 8_000_000_000_000)
        XCTAssertEqual(removed, 8_000_000_000_000)
        XCTAssertEqual(values.values.reduce(0, +), 4_000_000_000_000)
        XCTAssertTrue(values.values.allSatisfy { $0 >= 0 })
    }

    func testSearchHistoryIsBoundedNormalizedAndDeduplicated() throws {
        let suite = "fix9-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = SearchHistoryStore(defaults: defaults)
        for i in 0..<100 { store.add("书籍 \(i)") }
        store.add("  书籍 99\n")
        XCTAssertEqual(store.all.count, 20)
        XCTAssertEqual(store.all.first, "书籍 99")
        XCTAssertEqual(Set(store.all).count, store.all.count)
    }
}
