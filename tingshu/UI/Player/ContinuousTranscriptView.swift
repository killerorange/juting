import QuartzCore
import SwiftUI
import UIKit

/// 单个连续正文，不为句子另起大字行；时间和点击范围仍按原句保存。
struct ContinuousTranscriptView: UIViewRepresentable {
    let sentences: [TranscriptSentence]
    let positionMs: Int64
    let playing: Bool
    let bottomOverlayHeight: CGFloat
    let position: () -> Double
    let onSeek: (Int64) -> Void
    let onBlankTap: () -> Void

    func makeUIView(context: Context) -> ContinuousTranscriptTextView {
        ContinuousTranscriptTextView()
    }

    func updateUIView(_ view: ContinuousTranscriptTextView, context: Context) {
        view.update(sentences: sentences, positionMs: positionMs, playing: playing,
                    overlayHeight: bottomOverlayHeight, position: position,
                    onSeek: onSeek, onBlankTap: onBlankTap)
    }

    static func dismantleUIView(_ view: ContinuousTranscriptTextView, coordinator: ()) {
        view.stop()
    }
}

final class ContinuousTranscriptTextView: UITextView, UITextViewDelegate {
    private struct SentenceRange {
        let range: NSRange
        let startMs: Int64
    }
    private struct CharacterRange {
        let range: NSRange
        let time: TranscriptCharacterTiming
    }
    private final class Clock: NSObject {
        weak var view: ContinuousTranscriptTextView?
        @objc func tick() { view?.refresh() }
    }

    private var sentences: [TranscriptSentence] = []
    private var sentenceRanges: [SentenceRange] = []
    private var characters: [CharacterRange] = []
    private var sampledPositionMs: Int64 = 0
    private var playing = false
    private var overlayHeight: CGFloat = 0
    private var position: (() -> Double)?
    private var seek: ((Int64) -> Void)?
    private var blankTap: (() -> Void)?
    private var link: CADisplayLink?
    private let clock = Clock()
    private var front = -1
    private var frontOpacity = -1.0
    private var followedSentence: Int?
    private var browsing = false
    private var resumeFollow: DispatchWorkItem?
    private var lastSize = CGSize.zero
    private var needsFollow = true
    private var refreshing = false

    init() {
        // 显式使用 TextKit 1 的 UTF-16 range / glyph 几何，避免不同系统排版后端切换。
        let storage = NSTextStorage()
        let manager = NSLayoutManager()
        storage.addLayoutManager(manager)
        let container = NSTextContainer(size: CGSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        container.heightTracksTextView = false
        manager.addTextContainer(container)
        super.init(frame: .zero, textContainer: container)
        backgroundColor = .clear
        isEditable = false
        isSelectable = false
        isScrollEnabled = true
        showsVerticalScrollIndicator = false
        contentInsetAdjustmentBehavior = .never
        textContainer.lineFragmentPadding = 0
        delegate = self
        accessibilityIdentifier = "transcript_continuous_text"
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped(_:))))
        clock.view = self
        let displayLink = CADisplayLink(target: clock, selector: #selector(Clock.tick))
        displayLink.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 30, preferred: 30)
        displayLink.add(to: .main, forMode: .common)
        displayLink.isPaused = true
        link = displayLink
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(sentences: [TranscriptSentence], positionMs: Int64, playing: Bool,
                overlayHeight: CGFloat, position: @escaping () -> Double,
                onSeek: @escaping (Int64) -> Void, onBlankTap: @escaping () -> Void) {
        self.position = position
        self.seek = onSeek
        self.blankTap = onBlankTap
        sampledPositionMs = positionMs
        self.playing = playing
        if self.overlayHeight != overlayHeight {
            self.overlayHeight = overlayHeight
            needsFollow = true
            setNeedsLayout()
        }
        if self.sentences != sentences {
            self.sentences = sentences
            rebuildText()
        }
        link?.isPaused = !playing || window == nil
        refresh()
    }

    private func rebuildText() {
        let font = UIFontMetrics(forTextStyle: .body).scaledFont(for: .systemFont(ofSize: 20))
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 7
        paragraph.paragraphSpacing = 0
        let text = NSMutableAttributedString(string: "")
        sentenceRanges = []
        characters = []
        for sentence in sentences {
            let start = text.length
            let times = TranscriptLogic.timings(for: sentence)
            for (character, time) in zip(sentence.text, times) {
                let part = String(character)
                let range = NSRange(location: text.length, length: part.utf16.count)
                text.append(NSAttributedString(string: part))
                characters.append(CharacterRange(range: range, time: time))
            }
            sentenceRanges.append(SentenceRange(
                range: NSRange(location: start, length: text.length - start), startMs: sentence.startMs))
        }
        text.addAttributes([.font: font, .paragraphStyle: paragraph,
                            .foregroundColor: UIColor.white.withAlphaComponent(0.35)],
                           range: NSRange(location: 0, length: text.length))
        textStorage.setAttributedString(text)
        front = -1
        frontOpacity = -1
        needsFollow = true
        setNeedsLayout()
    }

    private var visibleHeight: CGFloat { max(44, bounds.height - overlayHeight) }

    override func layoutSubviews() {
        let insets = UIEdgeInsets(top: visibleHeight * 0.36, left: 0,
                                 bottom: max(0, bounds.height - visibleHeight * 0.36), right: 0)
        if textContainerInset != insets { textContainerInset = insets }
        super.layoutSubviews()
        if lastSize != bounds.size { lastSize = bounds.size; needsFollow = true }
        refresh()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        link?.isPaused = !playing || window == nil
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if previousTraitCollection?.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory {
            rebuildText()
        }
    }

    private func refresh() {
        // TextKit layout / setContentOffset may synchronously reenter layoutSubviews.
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        let time = playing ? (position?() ?? Double(sampledPositionMs)) : Double(sampledPositionMs)
        guard time.isFinite else { return }
        updateFill(at: time)
        let index = TranscriptLogic.sentenceIndex(atMs: Int64(max(0, time)), sentences: sentences)
        if !browsing, index != followedSentence || needsFollow {
            follow(index ?? (sentences.isEmpty ? nil : 0), animated: followedSentence != nil)
        }
    }

    private func updateFill(at time: Double) {
        var lo = 0
        var hi = characters.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if Double(characters[mid].time.startMs) <= time { lo = mid + 1 } else { hi = mid }
        }
        let next = lo - 1
        guard next >= 0 else {
            if front >= 0 {
                textStorage.addAttribute(.foregroundColor, value: UIColor.white.withAlphaComponent(0.35),
                                         range: NSRange(location: 0, length: NSMaxRange(characters[front].range)))
            }
            front = -1
            frontOpacity = -1
            return
        }
        let alpha = TranscriptLogic.characterOpacity(atMs: time, timing: characters[next].time)
        guard next != front || abs(alpha - frontOpacity) > 0.005 else { return }
        textStorage.beginEditing()
        if next > front {
            let start = front >= 0 ? characters[front].range.location : 0
            let end = characters[next].range.location
            if end > start {
                textStorage.addAttribute(.foregroundColor, value: UIColor.white,
                                         range: NSRange(location: start, length: end - start))
            }
        } else if next < front {
            let start = characters[next].range.location
            let end = NSMaxRange(characters[front].range)
            textStorage.addAttribute(.foregroundColor, value: UIColor.white.withAlphaComponent(0.35),
                                     range: NSRange(location: start, length: end - start))
        }
        textStorage.addAttribute(.foregroundColor, value: UIColor.white.withAlphaComponent(alpha),
                                 range: characters[next].range)
        textStorage.endEditing()
        front = next
        frontOpacity = alpha
    }

    private func follow(_ index: Int?, animated: Bool) {
        guard let index, sentenceRanges.indices.contains(index), bounds.width > 0,
              sentenceRanges[index].range.length > 0 else { return }
        let character = NSRange(location: sentenceRanges[index].range.location, length: 1)
        let glyph = layoutManager.glyphRange(forCharacterRange: character, actualCharacterRange: nil)
        let rect = layoutManager.boundingRect(forGlyphRange: glyph, in: textContainer)
        let desired = rect.minY + textContainerInset.top - visibleHeight * 0.36
        let maximum = max(0, contentSize.height - bounds.height)
        followedSentence = index
        needsFollow = false
        setContentOffset(CGPoint(x: 0, y: min(max(0, desired), maximum)), animated: animated)
    }

    @objc private func tapped(_ gesture: UITapGestureRecognizer) {
        var point = gesture.location(in: self)
        point.x -= textContainerInset.left
        point.y -= textContainerInset.top
        guard layoutManager.numberOfGlyphs > 0 else { blankTap?(); return }
        let glyph = layoutManager.glyphIndex(for: point, in: textContainer)
        let rect = layoutManager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: textContainer)
        guard rect.insetBy(dx: -2, dy: -3).contains(point) else { blankTap?(); return }
        let character = layoutManager.characterIndexForGlyph(at: glyph)
        guard let sentence = sentenceRanges.first(where: { NSLocationInRange(character, $0.range) }) else { return }
        browsing = false
        resumeFollow?.cancel()
        needsFollow = true
        seek?(sentence.startMs)
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        browsing = true
        resumeFollow?.cancel()
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { scheduleFollow() }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { scheduleFollow() }

    private func scheduleFollow() {
        resumeFollow?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.browsing = false
            self?.needsFollow = true
            self?.refresh()
        }
        resumeFollow = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: work)
    }

    func stop() {
        link?.invalidate()
        link = nil
        resumeFollow?.cancel()
        position = nil
        seek = nil
        blankTap = nil
    }

    deinit { link?.invalidate(); resumeFollow?.cancel() }
}
