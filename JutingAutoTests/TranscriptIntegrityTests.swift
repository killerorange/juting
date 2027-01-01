import Foundation
import Observation
import XCTest
@testable import tingshu

private actor TranscriptTestLatch {
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false
    func wait() async {
        if released { return }
        await withCheckedContinuation { continuation = $0 }
    }
    func release() { released = true; continuation?.resume(); continuation = nil }
}

private actor TranscriptTestAttempts {
    private(set) var counts: [Int64: Int] = [:]
    func advance(_ key: Int64) -> Int {
        counts[key, default: 0] += 1
        return counts[key, default: 0]
    }
}

final class TranscriptIntegrityTests: XCTestCase {
    private func piece(_ text: String, _ start: Int64 = 0, _ end: Int64 = 1000) -> TimedTranscriptText {
        TimedTranscriptText(text: text, startMs: start, endMs: end)
    }

    func testUntimedAnalyzerRunKeepsSuffixAndOrder() {
        let pieces = TranscriptLogic.resolveTimings([
            TranscriptTextRun(text: "培养", startMs: 1000, endMs: 1400),
            TranscriptTextRun(text: "嫡系"),
            TranscriptTextRun(text: "。", startMs: 1800, endMs: 1900)
        ], startMs: 0, endMs: 2000)
        XCTAssertEqual(pieces.map(\.text).joined(), "培养嫡系。")
        XCTAssertEqual(pieces[1].startMs, 1400)
        XCTAssertEqual(pieces[1].endMs, 1800)
        XCTAssertEqual(TranscriptLogic.buildSentences(from: pieces).map(\.text).joined(), "培养嫡系。")
    }

    func testInvalidAndOverlappingTimesNeverReorderOrDeleteWords() {
        let pieces = TranscriptLogic.resolveTimings([
            TranscriptTextRun(text: "培养", startMs: 1000, endMs: 1600),
            TranscriptTextRun(text: "嫡系", startMs: -1, endMs: -10),
            TranscriptTextRun(text: "培养", startMs: 500, endMs: 900),
            TranscriptTextRun(text: "嫡系")
        ], startMs: 0, endMs: 3000)
        XCTAssertEqual(pieces.map(\.text).joined(), "培养嫡系培养嫡系")
        let sentences = TranscriptLogic.buildSentences(from: pieces)
        XCTAssertEqual(sentences.map(\.text).joined(), "培养嫡系培养嫡系")
        let times = sentences.flatMap { $0.characterTimings ?? [] }
        XCTAssertEqual(times.count, 8)
        for (a, b) in zip(times, times.dropFirst()) { XCTAssertLessThanOrEqual(a.endMs, b.startMs) }
    }

    func testFormattedTextPreservesUnanchoredWordsPunctuationAndEmoji() {
        let text = "培养嫡系，继续👨‍👩‍👧。"
        let pieces = TranscriptLogic.timedPieces(text: text, anchors: [
            TranscriptTextAnchor(range: NSRange(location: 0, length: 2), startMs: 0, endMs: 500),
            TranscriptTextAnchor(range: NSRange(location: 5, length: 2), startMs: 1500, endMs: 1900),
            TranscriptTextAnchor(range: NSRange(location: NSNotFound, length: 8), startMs: 0, endMs: 1)
        ], startMs: 0, endMs: 3000)
        XCTAssertEqual(pieces.map(\.text).joined(), text)
        XCTAssertEqual(TranscriptLogic.buildSentences(from: pieces).map(\.text).joined(), text)
    }

    func testLongTextAndRepeatedWordsAreNotDeduplicatedOrTruncated() {
        let text = String(repeating: "培养嫡系，嫡系培养。", count: 1500)
        let sentences = TranscriptLogic.buildSentences(from: [piece(text, 0, 1_500_000)])
        XCTAssertEqual(sentences.map(\.text).joined(), text)
        XCTAssertEqual(sentences.flatMap { $0.characterTimings ?? [] }.count, text.count)
    }

    func testFirstSegmentOfLongChapterNeverUsesWholeFile() {
        let ranges = TranscriptLogic.segmentRanges(durationMs: 120_000)
        XCTAssertEqual(ranges.count, 3)
        for range in ranges { XCTAssertFalse(TranscriptLogic.usesWholeFile(range: range, durationMs: 120_000)) }
        XCTAssertTrue(TranscriptLogic.usesWholeFile(range: (0, 49_000), durationMs: 49_000))
        XCTAssertTrue(TranscriptLogic.usesWholeFile(range: (0, 50_000), durationMs: 50_000))
    }

    func testFailedMiddleSegmentCannotReturnSuccessfulShortenedChapter() async {
        let attempts = TranscriptTestAttempts()
        do {
            _ = try await TranscriptEngine.transcribeSegments(durationMs: 120_000, progress: { _, _, _ in }) { range in
                _ = await attempts.advance(range.startMs)
                if range.startMs == 50_000 { throw TranscriptError.message("模拟分段失败") }
                return [self.piece("培养嫡系", range.startMs, range.endMs)]
            }
            XCTFail("不得把第一段当作完整章节返回")
        } catch {
            let counts = await attempts.counts
            XCTAssertEqual(counts[0], 1)
            XCTAssertEqual(counts[50_000], 2)
            XCTAssertNil(counts[100_000])
        }
    }

    func testSegmentRetryAndFinalSilencePreserveAllSuccessfulText() async throws {
        let attempts = TranscriptTestAttempts()
        let pieces = try await TranscriptEngine.transcribeSegments(durationMs: 120_000, progress: { _, _, _ in }) { range in
            let count = await attempts.advance(range.startMs)
            if range.startMs == 50_000 && count == 1 { throw TranscriptError.unavailable }
            if range.startMs == 100_000 { return [] } // A successful FINAL silence.
            return [self.piece(range.startMs == 0 ? "培养" : "嫡系", range.startMs, range.endMs)]
        }
        XCTAssertEqual(pieces.map(\.text).joined(), "培养嫡系")
        let counts = await attempts.counts
        XCTAssertEqual(counts[50_000], 2)
    }

    func testPartialThenTimeoutIsFailureRatherThanSuccessfulHalfSentence() async {
        let box = SegmentRecognitionBox()
        do {
            let _: [TimedTranscriptText] = try await withCheckedThrowingContinuation { continuation in
                box.start(continuation: continuation)
                box.receive(pieces: [piece("培养")], isFinal: false, error: nil)
                box.timeout()
                box.receive(pieces: [piece("培养嫡系")], isFinal: true, error: nil)
            }
            XCTFail("半句超时必须失败，迟到回调不得第二次 resume")
        } catch { XCTAssertTrue(error is TranscriptError) }
    }

    func testPartialThenErrorIsFailureEvenWhenSomeTextExists() async {
        let box = SegmentRecognitionBox()
        do {
            let _: [TimedTranscriptText] = try await withCheckedThrowingContinuation { continuation in
                box.start(continuation: continuation)
                box.receive(pieces: [piece("培养")], isFinal: false, error: nil)
                box.receive(pieces: [], isFinal: false, error: TranscriptError.unavailable)
            }
            XCTFail("部分结果不能吞掉识别错误")
        } catch { XCTAssertTrue(error is TranscriptError) }
    }

    func testCumulativePartialSnapshotsAreReplacedByFinalWithoutDuplication() async throws {
        let box = SegmentRecognitionBox()
        let result: [TimedTranscriptText] = try await withCheckedThrowingContinuation { continuation in
            box.start(continuation: continuation)
            box.receive(pieces: [piece("培养")], isFinal: false, error: nil)
            box.receive(pieces: [piece("培养嫡")], isFinal: false, error: nil)
            box.receive(pieces: [piece("培养嫡系")], isFinal: true, error: nil)
            box.timeout()
        }
        XCTAssertEqual(result.map(\.text).joined(), "培养嫡系")
    }

    func testThrottlePublishesLastSameSentenceGrowthWithoutAnotherCallback() async {
        let first = expectation(description: "first preview")
        let tail = expectation(description: "trailing preview")
        let gate = TranscriptProgressGate(interval: 0.1) { _, _, _, pieces in
            switch pieces?.map(\.text).joined() {
            case "培养": first.fulfill()
            case "培养嫡系": tail.fulfill()
            default: break
            }
        }
        defer { gate.close() }
        gate.submit(progress: 0.1, message: "生成中", pieces: [piece("培养")])
        gate.submit(progress: 0.2, message: "生成中", pieces: [piece("培养嫡系")])
        await fulfillment(of: [first, tail], timeout: 2)
    }

    func testStatusOnlyUpdatePreservesPendingTextAndCloseSuppressesLatePreview() async {
        let tail = expectation(description: "pending text survives status update")
        let gate = TranscriptProgressGate(interval: 0.1) { _, _, _, pieces in
            if pieces?.map(\.text).joined() == "培养嫡系" { tail.fulfill() }
        }
        gate.submit(progress: 0.1, message: "生成中", pieces: [piece("培养")])
        gate.submit(progress: 0.2, message: "生成中", pieces: [piece("培养嫡系")])
        gate.submit(progress: 0.3, message: "生成中", pieces: nil)
        await fulfillment(of: [tail], timeout: 2)
        gate.close()
        let late = expectation(description: "closed gate cannot publish"); late.isInverted = true
        let closed = TranscriptProgressGate(interval: 0.1) { _, _, _, _ in late.fulfill() }
        closed.close()
        closed.submit(progress: 1, message: "完成", pieces: [piece("迟到")])
        await fulfillment(of: [late], timeout: 0.2)
    }

    func testCancellationBeforeContinuationAndLateCallbacksCompleteOnlyOnce() async {
        let box = SegmentRecognitionBox()
        box.cancel()
        do {
            let _: [TimedTranscriptText] = try await withCheckedThrowingContinuation { continuation in
                box.start(continuation: continuation)
                box.receive(pieces: [piece("培养嫡系")], isFinal: true, error: nil)
                box.timeout()
            }
            XCTFail("已取消的任务不能成功")
        } catch { XCTAssertTrue(error is CancellationError) }
    }
}

@MainActor
final class TranscriptManagerIntegrityTests: XCTestCase {
    private var album: Album { FavoriteModel(src: "transcript-integrity", albumId: 1, title: "培养嫡系").toAlbum() }
    private var chapter: Chapter { Chapter(chapterId: 1, index: 0, title: "第一章", durationSec: 3) }
    private func temporaryStore() -> TranscriptStore {
        TranscriptStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    }
    private func waitUntil(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !condition() && Date() < deadline { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(condition(), file: file, line: line)
    }
    private func document(revision: Int? = nil) -> TranscriptDocument {
        TranscriptDocument(pipelineRevision: revision, source: album.source, albumId: album.albumId,
            chapterIndex: chapter.index, chapterId: chapter.chapterId, chapterTitle: chapter.title,
            engine: "dictation-contextual", createdAt: 0, durationMs: 3000,
            sentences: [TranscriptSentence(id: 0, startMs: 0, endMs: 1000, text: "培养")])
    }

    func testSameSentencePreviewGrowsAndLateWorkCannotOverwriteFinal() async throws {
        let store = temporaryStore(), latch = TranscriptTestLatch()
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let manager = ChapterTranscriptManager(store: store, transcriber: { _, progress in
            progress(0.1, "生成中", [TimedTranscriptText(text: "培养", startMs: 0, endMs: 500)])
            try await Task.sleep(nanoseconds: 300_000_000)
            progress(0.2, "生成中", [TimedTranscriptText(text: "培养嫡系", startMs: 0, endMs: 1000)])
            await latch.wait()
            return TranscriptEngine.Result(sentences: [
                TranscriptSentence(id: 0, startMs: 0, endMs: 2000, text: "培养嫡系。")
            ], engine: "test", durationMs: 3000)
        }, audioFile: { _, _ in URL(fileURLWithPath: "/test-audio") }, authorization: { _ in })
        manager.request(album: album, chapter: chapter, position: 0, userInitiated: true)
        do {
            try await waitUntil { manager.partialDocument(album: self.album, chapter: self.chapter)?.sentences.first?.text == "培养嫡系" }
        } catch { await latch.release(); throw error }
        await latch.release()
        try await waitUntil { manager.phase(album: self.album, chapter: self.chapter) == .ready }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(manager.phase(album: album, chapter: chapter), .ready)
        XCTAssertNil(manager.partialDocument(album: album, chapter: chapter))
        XCTAssertEqual(store.load(key: document().key)?.sentences.first?.text, "培养嫡系。")
    }

    func testLegacyCacheRemainsVisibleUntilReplacementAndRebuildsOnlyOnce() async throws {
        let store = temporaryStore(), latch = TranscriptTestLatch(), attempts = TranscriptTestAttempts()
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let old = document()
        // Exercise actual legacy decoding, not just a nil field in memory.
        let encoded = try JSONEncoder().encode(old)
        let decoded = try JSONDecoder().decode(TranscriptDocument.self, from: encoded)
        XCTAssertNil(decoded.pipelineRevision)
        try store.save(decoded)
        let manager = ChapterTranscriptManager(store: store, transcriber: { _, _ in
            _ = await attempts.advance(0)
            await latch.wait()
            return TranscriptEngine.Result(sentences: [
                TranscriptSentence(id: 0, startMs: 0, endMs: 2000, text: "培养嫡系")
            ], engine: "analyzer", durationMs: 3000)
        }, audioFile: { _, _ in URL(fileURLWithPath: "/test-audio") }, authorization: { _ in })
        XCTAssertEqual(manager.document(album: album, chapter: chapter), old)
        let changed = expectation(description: "cached document replacement is observable while paused")
        withObservationTracking {
            _ = manager.document(album: album, chapter: chapter)
        } onChange: { changed.fulfill() }
        manager.request(album: album, chapter: chapter, position: 0, userInitiated: true)
        XCTAssertEqual(manager.document(album: album, chapter: chapter), old)
        XCTAssertEqual(store.load(key: old.key), old)
        await latch.release()
        try await waitUntil { manager.phase(album: self.album, chapter: self.chapter) == .ready }
        await fulfillment(of: [changed], timeout: 2)
        XCTAssertEqual(store.load(key: old.key)?.isCurrentPipeline, true)
        manager.request(album: album, chapter: chapter, position: 0, userInitiated: true)
        try await Task.sleep(nanoseconds: 30_000_000)
        let counts = await attempts.counts
        XCTAssertEqual(counts[0], 1)
        XCTAssertEqual(store.load(key: old.key)?.sentences.first?.text, "培养嫡系")
    }

    func testFailedReplacementKeepsOldDiskDataAndStopsAfterOneAutomaticRetry() async throws {
        let store = temporaryStore(), attempts = TranscriptTestAttempts()
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let old = document(); try store.save(old)
        let manager = ChapterTranscriptManager(store: store, transcriber: { _, progress in
            _ = await attempts.advance(0)
            progress(0.2, "生成中", [TimedTranscriptText(text: "新的半句", startMs: 0, endMs: 1000)])
            throw TranscriptError.message("识别超时")
        }, audioFile: { _, _ in URL(fileURLWithPath: "/test-audio") }, authorization: { _ in })
        manager.request(album: album, chapter: chapter, position: 0, userInitiated: true)
        try await waitUntil {
            if case .failed = manager.phase(album: self.album, chapter: self.chapter) { return true }
            return false
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(store.load(key: old.key), old)
        XCTAssertNil(manager.partialDocument(album: album, chapter: chapter))
        if case .failed = manager.phase(album: album, chapter: chapter) {} else { XCTFail("迟到预览覆盖了失败状态") }
        let counts = await attempts.counts
        XCTAssertEqual(counts[0], 2)
    }
}
