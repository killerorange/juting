import Foundation
import XCTest
@testable import tingshu

private actor Fix7Attempts {
    private(set) var count = 0
    func advance() -> Int { count += 1; return count }
}

private actor Fix7PagingSource: DiscoverDataLoading {
    let oldBook: Album
    let newBook: Album
    let entered: XCTestExpectation
    private var continuation: CheckedContinuation<PagedResult<Album>, Error>?

    init(oldBook: Album, newBook: Album, entered: XCTestExpectation) {
        self.oldBook = oldBook; self.newBook = newBook; self.entered = entered
    }
    func loadRank(section: String, page: Int) async throws -> PagedResult<Album> {
        if section == "new" { return PagedResult(items: [newBook], hasMore: false) }
        if page == 1 { return PagedResult(items: [oldBook], hasMore: true) }
        return try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            entered.fulfill()
        }
    }
    func discoverCategory(src: String, categoryId: String, page: Int) async throws -> (albums: [Album], hasMore: Bool) {
        ([], false)
    }
    func finishPage() {
        continuation?.resume(returning: PagedResult(items: [oldBook], hasMore: false))
        continuation = nil
    }
}

@MainActor
final class PlayerFix7Tests: XCTestCase {
    private var album: Album {
        FavoriteModel(src: "fix7-test", albumId: 7, title: "重试测试").toAlbum()
    }
    private var chapter: Chapter {
        Chapter(chapterId: 1, index: 1, title: "第一章", durationSec: 1)
    }
    private func temporaryStore() -> TranscriptStore {
        TranscriptStore(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("fix7-" + UUID().uuidString, isDirectory: true))
    }
    private func waitUntil(_ predicate: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = Date().addingTimeInterval(3)
        while !predicate(), Date() < deadline { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(predicate(), file: file, line: line)
    }

    func testTransientRecognitionFailureAutomaticallySucceedsOnSecondAttempt() async throws {
        let store = temporaryStore(), attempts = Fix7Attempts()
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let manager = ChapterTranscriptManager(store: store, transcriber: { _, _ in
            if await attempts.advance() == 1 { throw TranscriptError.message("临时识别失败") }
            return TranscriptEngine.Result(
                sentences: [TranscriptSentence(id: 0, startMs: 0, endMs: 1000, text: "重试成功")],
                engine: "test", durationMs: 1000)
        }, audioFile: { _, _ in URL(fileURLWithPath: "/test-audio") }, authorization: { _ in })
        manager.request(album: album, chapter: chapter, position: 0, userInitiated: true)
        try await waitUntil { manager.phase(album: self.album, chapter: self.chapter) == .ready }
        let count = await attempts.count
        XCTAssertEqual(count, 2)
        XCTAssertEqual(manager.document(album: album, chapter: chapter)?.sentences.first?.text, "重试成功")
    }

    func testSecondFailureIsTerminalAndReappearanceDoesNotResetBudget() async throws {
        let store = temporaryStore(), attempts = Fix7Attempts()
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let manager = ChapterTranscriptManager(store: store, transcriber: { _, _ in
            _ = await attempts.advance()
            throw TranscriptError.message("持续失败")
        }, audioFile: { _, _ in URL(fileURLWithPath: "/test-audio") }, authorization: { _ in })
        manager.request(album: album, chapter: chapter, position: 0, userInitiated: true)
        try await waitUntil {
            if case .failed = manager.phase(album: self.album, chapter: self.chapter) { return true }
            return false
        }
        for _ in 0..<5 { manager.request(album: album, chapter: chapter, position: 0, userInitiated: true) }
        // Any accidentally scheduled third attempt would run while yielding here.
        try await Task.sleep(nanoseconds: 20_000_000)
        let count = await attempts.count
        XCTAssertEqual(count, 2)
    }

    func testCancellationDoesNotRetry() async throws {
        let store = temporaryStore(), attempts = Fix7Attempts()
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let manager = ChapterTranscriptManager(store: store, transcriber: { _, _ in
            _ = await attempts.advance()
            throw CancellationError()
        }, audioFile: { _, _ in URL(fileURLWithPath: "/test-audio") }, authorization: { _ in })
        manager.request(album: album, chapter: chapter, position: 0, userInitiated: true)
        try await waitUntil { manager.phase(album: self.album, chapter: self.chapter) == .idle }
        let count = await attempts.count
        XCTAssertEqual(count, 1)
    }

    func testPermissionDenialDoesNotRetryOrInvokeRecognizer() async throws {
        let store = temporaryStore(), attempts = Fix7Attempts()
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let manager = ChapterTranscriptManager(store: store, transcriber: { _, _ in
            _ = await attempts.advance()
            throw TranscriptError.message("不应调用识别")
        }, audioFile: { _, _ in URL(fileURLWithPath: "/test-audio") },
           authorization: { _ in throw TranscriptError.needsPermission })
        manager.request(album: album, chapter: chapter, position: 0, userInitiated: true)
        try await waitUntil { manager.phase(album: self.album, chapter: self.chapter) == .needsPermission }
        let count = await attempts.count
        XCTAssertEqual(count, 0)
    }

    func testCodaVisibilityTrackerRevealsOnceAndRequiresFullUpwardThreshold() {
        var tracker = LyricsScrollInterfaceVisibilityTracker()
        tracker.begin(isInterfaceVisible: false)
        XCTAssertEqual(tracker.update(offsetDelta: -1, hideThreshold: 200), true)
        XCTAssertNil(tracker.update(offsetDelta: -1, hideThreshold: 200))
        XCTAssertNil(tracker.update(offsetDelta: 199, hideThreshold: 200))
        XCTAssertEqual(tracker.update(offsetDelta: 1, hideThreshold: 200), false)
        XCTAssertNil(tracker.update(offsetDelta: .nan, hideThreshold: 200))
        tracker.end()
        tracker.begin(isInterfaceVisible: true)
        XCTAssertNil(tracker.update(offsetDelta: 199, hideThreshold: 200))
    }

    func testChangingCategoryDuringPagingDiscardsOldPageAndDrainsNewTarget() async {
        let entered = expectation(description: "Second page is waiting")
        let fresh = FavoriteModel(src: "fix7-test", albumId: 8, title: "新分类").toAlbum()
        let source = Fix7PagingSource(oldBook: album, newBook: fresh, entered: entered)
        let model = DiscoverViewModel()
        model.attach(loader: source, cache: nil)
        await model.load(target: .tingyouRank(section: "hot"))
        let paging = Task { await model.loadMore() }
        await fulfillment(of: [entered], timeout: 3)
        XCTAssertTrue(model.isLoadingMore)
        XCTAssertEqual(model.albums.map(\.albumId), [7])
        await model.load(target: .tingyouRank(section: "new"))
        await source.finishPage()
        await paging.value
        XCTAssertFalse(model.isLoadingMore)
        XCTAssertEqual(model.albums.map(\.albumId), [8])
    }
}
