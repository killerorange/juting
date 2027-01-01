import Foundation
import XCTest
@testable import tingshu

final class PlayerFix5Tests: XCTestCase {
    func testBuild26SentenceOnlyCacheStillDecodes() throws {
        let object: [String: Any] = ["id": 0, "startMs": 100, "endMs": 900, "text": "旧文稿"]
        let data = try JSONSerialization.data(withJSONObject: object)
        let sentence = try JSONDecoder().decode(TranscriptSentence.self, from: data)
        XCTAssertNil(sentence.characterTimings)
        XCTAssertEqual(TranscriptLogic.timings(for: sentence).count, 3)
    }

    func testRecognizerWordGapSurvivesAssemblyAndCacheRoundTrip() throws {
        let sentences = TranscriptLogic.buildSentences(from: [
            TimedTranscriptText(text: "甲", startMs: 100, endMs: 300),
            TimedTranscriptText(text: "乙", startMs: 900, endMs: 1100)
        ])
        let sentence = try XCTUnwrap(sentences.first)
        let timings = try XCTUnwrap(sentence.characterTimings)
        XCTAssertEqual(timings.map { $0.startMs }, [100, 900])
        XCTAssertEqual(timings.map { $0.endMs }, [300, 1100])
        let decoded = try JSONDecoder().decode(TranscriptSentence.self, from: JSONEncoder().encode(sentence))
        XCTAssertEqual(decoded, sentence)
        XCTAssertEqual(TranscriptLogic.timings(for: decoded), timings)
    }

    func testMalformedOptionalTimingFallsBackForEveryGrapheme() {
        let sentence = TranscriptSentence(id: 0, startMs: 0, endMs: 8000, text: "甲👨‍👩‍👧‍👦乙，丙。",
            characterTimings: [TranscriptCharacterTiming(startMs: 0, endMs: 100)])
        let timings = TranscriptLogic.timings(for: sentence)
        XCTAssertEqual(timings.count, sentence.text.count)
        XCTAssertEqual(timings.first?.startMs, 0)
        XCTAssertEqual(timings.last?.endMs, 8000)
    }

    func testContinuousLongTextIsNotSplitOrTruncatedByTimingLookup() {
        let text = String(repeating: "长文稿有空格 和标点，", count: 100)
        let sentence = TranscriptSentence(id: 0, startMs: 1000, endMs: 300000, text: text)
        let times = TranscriptLogic.timings(for: sentence)
        XCTAssertEqual(times.count, text.count)
        XCTAssertEqual(sentence.text, text)
        XCTAssertEqual(TranscriptLogic.sentenceIndex(atMs: 299999, sentences: [sentence]), 0)
    }

    func testRetiredAutoDownloadCannotBeReenabledByOldSavedPreference() {
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: AutoDownloadSettings.enabledKey)
        defer {
            if let previous { defaults.set(previous, forKey: AutoDownloadSettings.enabledKey) }
            else { defaults.removeObject(forKey: AutoDownloadSettings.enabledKey) }
        }
        defaults.set(true, forKey: AutoDownloadSettings.enabledKey)
        XCTAssertFalse(AutoDownloadSettings.isEnabled)
    }
}
