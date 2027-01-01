import XCTest
import UIKit
@testable import tingshu

@MainActor
final class PlayerFix6Tests: XCTestCase {
    private func timing(start: Double = 1, end: Double = 1.6) -> LyricTimingTextAttribute {
        LyricTimingTextAttribute(startTime: start, endTime: end,
            syllableStartTime: start, syllableEndTime: end, characterIndex: 0, characterCount: 1,
            wordStartTime: start, wordEndTime: end, wordCharacterIndex: 0, wordCharacterCount: 1,
            usesWordTimingForLongTone: false, isWhitespace: false)
    }

    func testGlyphAnimationUsesPlaybackTimeAndRewindsOnSeek() {
        let item = timing()
        let before = KaraokeGlyphVisualState.state(timing: item, at: 0.5)
        let middle = KaraokeGlyphVisualState.state(timing: item, at: 1.3)
        let after = KaraokeGlyphVisualState.state(timing: item, at: 3)
        XCTAssertEqual(before.reveal, 0)
        XCTAssertEqual(before.lift, 0)
        XCTAssertGreaterThan(middle.reveal, 0)
        XCTAssertLessThan(middle.reveal, 1)
        XCTAssertGreaterThan(middle.lift, 0)
        XCTAssertGreaterThan(middle.glow, 0)
        XCTAssertEqual(after.reveal, 1)
        XCTAssertEqual(after.glow, 0)
        let rewound = KaraokeGlyphVisualState.state(timing: item, at: 0.5)
        XCTAssertEqual(rewound.reveal, before.reveal)
        XCTAssertEqual(rewound.glow, before.glow)
    }

    func testLongGlyphFrontAdvancesWithoutLeavingUnitInterval() {
        let item = timing(end: 4)
        var previous = 0.0
        for step in 0...500 {
            let progress = LyricHighlightRevealProgress.progress(playbackTime: Double(step) / 100,
                timing: item, detectionMode: .character, durationThreshold: 0.95)
            XCTAssertTrue(progress.isFinite)
            XCTAssertGreaterThanOrEqual(progress, previous)
            XCTAssertLessThanOrEqual(progress, 1)
            previous = progress
        }
        XCTAssertEqual(previous, 1, accuracy: 0.000001)
    }

    func testRendererDoesNotInvalidateSettledOrPausedGlyphs() {
        var renderer = KaraokeGlyphRenderer()
        renderer.update(attributed: NSAttributedString(string: "文", attributes: [
            .font: UIFont.systemFont(ofSize: 36, weight: .bold), .foregroundColor: UIColor.white
        ]), timings: [timing()], size: 36)
        let bounds = CGRect(x: 8, y: 8, width: 100, height: 60)
        _ = UIGraphicsImageRenderer(size: CGSize(width: 116, height: 76)).image { image in
            renderer.draw(in: bounds, context: image.cgContext, at: 0, scale: 2)
        }
        XCTAssertNotNil(renderer.invalidatedRect(at: 0))
        XCTAssertNil(renderer.invalidatedRect(at: 0))
        XCTAssertNotNil(renderer.invalidatedRect(at: 1.3))
        XCTAssertNil(renderer.invalidatedRect(at: 1.3))
        XCTAssertNotNil(renderer.invalidatedRect(at: 5))
        XCTAssertNil(renderer.invalidatedRect(at: 6))
        XCTAssertNotNil(renderer.invalidatedRect(at: 0))
    }
}
