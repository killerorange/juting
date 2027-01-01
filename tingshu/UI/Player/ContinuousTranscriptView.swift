// Coda AppleMusicLyricsColumn / KaraokeGlyphRenderer typography, spring and wipe
// constants. Continuous paragraph layout is the requested Juting adaptation.
import CoreText
import QuartzCore
import SwiftUI
import UIKit

struct ContinuousTranscriptView: UIViewRepresentable {
    let sentences: [TranscriptSentence]
    let positionMs: Int64
    let playing: Bool
    let presented: Bool
    let controlsVisible: Bool
    let bottomOverlayHeight: CGFloat
    let reduceMotion: Bool
    let position: () -> Double
    let onSeek: (Int64) -> Void
    let onBlankTap: () -> Void
    let onControlsVisibilityChange: (Bool) -> Void

    func makeUIView(context: Context) -> ContinuousTranscriptScrollView { ContinuousTranscriptScrollView() }
    func updateUIView(_ view: ContinuousTranscriptScrollView, context: Context) {
        view.update(self)
    }
    static func dismantleUIView(_ view: ContinuousTranscriptScrollView, coordinator: ()) { view.stop() }
}

private struct TranscriptGlyph: Equatable {
    let range: NSRange
    let time: TranscriptCharacterTiming
}
private struct TranscriptVisualLine {
    let range: NSRange
    let text: String
    let line: CTLine
    let frame: CGRect
    let baseline: CGFloat
    let glyphs: [TranscriptGlyph]
    let sentence: Int
}

/// Coda native karaoke host with Juting's pre-wrapped continuous-text data.
/// Glyph tile caches, lift, emphasis, glow and dirty rects live in the Coda renderer.
private final class TranscriptLineView: UIView {
    private var renderer = KaraokeGlyphRenderer()
    private var time: TimeInterval = 0
    var seekAction: (() -> Void)?

    init(row: TranscriptVisualLine, fontSize: CGFloat) {
        // Coda KaraokeLineView reserves 8pt for glyph lift and glow on every edge.
        super.init(frame: row.frame.insetBy(dx: -8, dy: -8))
        isOpaque = false
        backgroundColor = .clear
        contentMode = .topLeft
        layer.drawsAsynchronously = true
        isAccessibilityElement = true
        accessibilityLabel = row.text
        accessibilityTraits = .button
        accessibilityHint = "跳转到这句文稿"
        let attributed = NSAttributedString(string: row.text, attributes: [
            .font: UIFont.systemFont(ofSize: fontSize, weight: .bold),
            .foregroundColor: UIColor.white
        ])
        let timings = zip(row.text, row.glyphs).map { character, glyph in
            let start = Double(glyph.time.startMs) / 1000
            let end = Double(glyph.time.endMs) / 1000
            return LyricTimingTextAttribute(startTime: start, endTime: end,
                syllableStartTime: start, syllableEndTime: end, characterIndex: 0, characterCount: 1,
                wordStartTime: start, wordEndTime: end, wordCharacterIndex: 0, wordCharacterCount: 1,
                usesWordTimingForLongTone: false, isWhitespace: character.isWhitespace)
        }
        renderer.update(attributed: attributed, timings: timings, size: fontSize)
        setNeedsDisplay()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
    override func accessibilityActivate() -> Bool { seekAction?(); return true }

    func update(time: Double) {
        self.time = time / 1000
        if let dirty = renderer.invalidatedRect(at: self.time) {
            // Coda KaraokeLineView.step converts its bottom-up renderer rect.
            let visible = CGRect(x: dirty.minX, y: bounds.height - dirty.maxY,
                width: dirty.width, height: dirty.height).intersection(bounds)
            if !visible.isEmpty { setNeedsDisplay(visible) }
        }
    }
    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext() else { return }
        context.saveGState()
        context.textMatrix = .identity
        context.translateBy(x: 0, y: bounds.height)
        context.scaleBy(x: 1, y: -1)
        renderer.draw(in: bounds.insetBy(dx: 8, dy: 8), context: context,
                      at: time, scale: max(2, traitCollection.displayScale))
        context.restoreGState()
    }
}

final class ContinuousTranscriptScrollView: UIScrollView, UIScrollViewDelegate {
    private final class Clock: NSObject {
        weak var view: ContinuousTranscriptScrollView?
        @objc func tick() { view?.refresh() }
    }
    private struct Movement {
        let origin: CGFloat
        let destination: CGFloat
        let lags: [Int: CGFloat]
        let carried: [Int: CGFloat]
        func correction(_ row: Int, offset: CGFloat) -> CGFloat {
            guard let lag = lags[row], origin != destination else { return 0 }
            let distance = origin - destination
            let p = min(1, max(0, (origin - offset) / distance))
            guard p > 0 else { return carried[row] ?? 0 }
            guard p < 1 else { return 0 }
            let rowP = p * p / (p + lag * (1 - p)) // Coda LyricScrollMovement.offset
            // Coda geometry stores -contentOffset; UIKit stores +contentOffset.
            return -distance * (p - rowP) + (carried[row] ?? 0) * (1 - rowP)
        }
    }
    private let canvas = UIView()
    private let clock = Clock()
    private var link: CADisplayLink?
    private var inputs: ContinuousTranscriptView?
    private var sentences: [TranscriptSentence] = []
    private var sentenceRanges: [NSRange] = []
    private var glyphs: [TranscriptGlyph] = []
    private var rows: [TranscriptVisualLine] = []
    private var mounted: [Int: TranscriptLineView] = [:]
    private var fontSize: CGFloat = 36
    private var layoutWidth: CGFloat = 0
    private var layoutDirty = true
    private var needsFollow = true
    private var followedLine: Int?
    private var browsing = false
    private var resumeFollow: DispatchWorkItem?
    private var animator: UIViewPropertyAnimator?
    private var movement: Movement?
    private var refreshing = false
    private var lastOffset: CGFloat = 0
    private var visibilityTracker = LyricsScrollInterfaceVisibilityTracker()
    private var controlsVisible = true
    private var lastActiveSentence: Int?
    private var lastBrowsing = false
    private var trackingViewport = CGSize.zero

    init() {
        super.init(frame: .zero)
        backgroundColor = .clear
        canvas.backgroundColor = .clear
        addSubview(canvas)
        delegate = self
        showsVerticalScrollIndicator = false
        contentInsetAdjustmentBehavior = .never
        alwaysBounceVertical = true
        accessibilityIdentifier = "transcript_continuous_text"
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped(_:))))
        panGestureRecognizer.addTarget(self, action: #selector(panned(_:)))
        clock.view = self
        let displayLink = CADisplayLink(target: clock, selector: #selector(Clock.tick))
        displayLink.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        displayLink.add(to: .main, forMode: .common)
        displayLink.isPaused = true
        link = displayLink
        NotificationCenter.default.addObserver(self, selector: #selector(suspendRendering),
            name: UIApplication.didEnterBackgroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(resumeRendering),
            name: UIApplication.didBecomeActiveNotification, object: nil)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func update(_ inputs: ContinuousTranscriptView) {
        let old = self.inputs
        self.inputs = inputs
        controlsVisible = inputs.controlsVisible
        if old?.controlsVisible != inputs.controlsVisible {
            visibilityTracker.begin(isInterfaceVisible: controlsVisible)
        }
        if old?.presented != inputs.presented {
            needsFollow = true
            setNeedsLayout()
        }
        if old?.bottomOverlayHeight != inputs.bottomOverlayHeight {
            // Revealing the bar during a finger pan must not rebase scroll.
            if !browsing { needsFollow = true }
            setNeedsLayout()
        }
        if sentences != inputs.sentences {
            sentences = inputs.sentences; layoutDirty = true; setNeedsLayout()
        }
        if inputs.reduceMotion, animator != nil { cancelMovement(keepCorrections: false) }
        updateClock(); refresh()
    }
    private var visibleHeight: CGFloat { max(44, bounds.height - (inputs?.bottomOverlayHeight ?? 0)) }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0, inputs?.presented == true else { return }
        if layoutDirty || layoutWidth != bounds.width { rebuildLayout() }
        let height = (rows.last?.frame.maxY ?? 0) + bounds.height - visibleHeight * 0.36
        let size = CGSize(width: bounds.width, height: max(bounds.height, height))
        if contentSize != size { contentSize = size; needsFollow = true }
        canvas.frame = CGRect(origin: .zero, size: size)
        refresh()
    }
    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if previousTraitCollection?.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory {
            layoutDirty = true
            followedLine = nil
            setNeedsLayout()
        }
    }
    private func rebuildLayout() {
        let previousRows = rows
        let sameWidth = layoutWidth == bounds.width
        layoutDirty = true
        cancelMovement(keepCorrections: sameWidth)
        layoutWidth = bounds.width; layoutDirty = false
        let baseSize = min(48, max(36, 36 + (bounds.width - 600) * 0.035)).rounded()
        fontSize = UIFontMetrics(forTextStyle: .title1).scaledValue(for: baseSize, compatibleWith: traitCollection)
        let font = UIFont.systemFont(ofSize: fontSize, weight: .bold)
        let text = NSMutableAttributedString(string: "")
        glyphs.removeAll(keepingCapacity: true); sentenceRanges.removeAll(keepingCapacity: true)
        for sentence in sentences {
            let start = text.length
            for (character, timing) in zip(sentence.text, TranscriptLogic.timings(for: sentence)) {
                let part = String(character)
                glyphs.append(TranscriptGlyph(range: NSRange(location: text.length, length: part.utf16.count), time: timing))
                text.append(NSAttributedString(string: part))
            }
            sentenceRanges.append(NSRange(location: start, length: text.length - start))
        }
        text.addAttributes([.font: font, .foregroundColor: UIColor.white], range: NSRange(location: 0, length: text.length))
        let typesetter = CTTypesetterCreateWithAttributedString(text as CFAttributedString)
        let string = text.string as NSString
        var offset = 0, glyphIndex = 0, sentenceIndex = 0
        // Coda pads the full viewport. Overlay visibility must never rebase
        // existing text when a partial-recognition update appends more rows.
        var y = bounds.height * 0.36
        var nextRows: [TranscriptVisualLine] = []
        while offset < text.length {
            let length = CTTypesetterSuggestLineBreak(typesetter, offset, Double(bounds.width))
            guard length > 0 else { break }
            let range = NSRange(location: offset, length: length)
            let line = CTTypesetterCreateLine(typesetter, CFRange(location: offset, length: length))
            var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
            _ = CTLineGetTypographicBounds(line, &ascent, &descent, &leading)
            let height = ceil(max(font.lineHeight, ascent + descent + leading))
            let startGlyph = glyphIndex
            while glyphIndex < glyphs.count && glyphs[glyphIndex].range.location < NSMaxRange(range) { glyphIndex += 1 }
            while sentenceIndex + 1 < sentenceRanges.count && NSMaxRange(sentenceRanges[sentenceIndex]) <= offset { sentenceIndex += 1 }
            nextRows.append(TranscriptVisualLine(range: range, text: string.substring(with: range), line: line,
                frame: CGRect(x: 0, y: y, width: bounds.width, height: height), baseline: ceil(ascent),
                glyphs: Array(glyphs[startGlyph..<glyphIndex]), sentence: sentenceIndex))
            offset += length
            y += height + 25 * fontSize / 36 // Coda visual line spacing; no sentence breaks inserted
        }
        // Partial recognition appends preserve every unchanged cached visual row.
        for (index, view) in Array(mounted) {
            let unchanged = sameWidth && previousRows.indices.contains(index) && nextRows.indices.contains(index)
                && previousRows[index].range == nextRows[index].range
                && previousRows[index].glyphs == nextRows[index].glyphs
                && previousRows[index].text == nextRows[index].text
                && previousRows[index].sentence == nextRows[index].sentence
                && previousRows[index].frame == nextRows[index].frame
            if !unchanged { view.removeFromSuperview(); mounted[index] = nil }
        }
        rows = nextRows; needsFollow = true
    }
    private func activeLine(at time: Double) -> Int? {
        guard !rows.isEmpty else { return nil }
        var lo = 0, hi = glyphs.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if Double(glyphs[mid].time.startMs) <= time { lo = mid + 1 } else { hi = mid }
        }
        guard lo > 0 else { return 0 }
        let location = glyphs[lo - 1].range.location
        lo = 0; hi = rows.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if NSMaxRange(rows[mid].range) <= location { lo = mid + 1 } else { hi = mid }
        }
        return min(lo, rows.count - 1)
    }
    // Coda virtualizes its lyric rows. Our continuous-text adapter uses binary
    // bounds too: a long chapter must not be scanned at display-link cadence.
    private func visibleRows(in rect: CGRect) -> Range<Int> {
        var lo = 0, hi = rows.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if rows[mid].frame.maxY < rect.minY { lo = mid + 1 } else { hi = mid }
        }
        let first = lo
        hi = rows.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if rows[mid].frame.minY <= rect.maxY { lo = mid + 1 } else { hi = mid }
        }
        return first..<lo
    }
    private func refresh() {
        guard !refreshing, !layoutDirty, bounds.width > 0, let inputs, inputs.presented else { return }
        refreshing = true
        defer { refreshing = false }
        let time = inputs.playing ? inputs.position() : Double(inputs.positionMs)
        guard time.isFinite else { return }
        if !browsing, let line = activeLine(at: time), line != followedLine || needsFollow { follow(line) }
        let offset = animator == nil ? contentOffset.y : (layer.presentation()?.bounds.origin.y ?? contentOffset.y)
        let viewport = CGRect(x: 0, y: offset, width: bounds.width, height: bounds.height)
        var visible = Set(visibleRows(in: viewport))
        if let movement {
            visible.formUnion(visibleRows(in: CGRect(x: 0, y: movement.destination,
                width: bounds.width, height: bounds.height)))
        }
        let active = TranscriptLogic.sentenceIndex(atMs: Int64(max(0, time)), sentences: sentences)
        let styleChanged = active != lastActiveSentence || browsing != lastBrowsing
        for (index, view) in Array(mounted) where !visible.contains(index) {
            view.removeFromSuperview(); mounted[index] = nil
        }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        var previousBottom = -CGFloat.greatestFiniteMagnitude
        for index in visible.sorted() {
            let row = rows[index]
            let isNew = mounted[index] == nil
            let view: TranscriptLineView
            if let existing = mounted[index] { view = existing }
            else {
                view = TranscriptLineView(row: row, fontSize: fontSize)
                let target = sentences.indices.contains(row.sentence) ? sentences[row.sentence].startMs : 0
                view.seekAction = { [weak self] in self?.inputs?.onSeek(target) }
                mounted[index] = view; canvas.addSubview(view)
            }
            let correction = movement?.correction(index, offset: offset) ?? 0
            let y = max(row.frame.minY + correction, previousBottom) // no overlapping visual-line boxes
            previousBottom = y + row.frame.height
            view.transform = CGAffineTransform(translationX: 0, y: y - row.frame.minY)
            view.update(time: time)
            if isNew || styleChanged {
                let containsActive = active.map { sentenceRanges.indices.contains($0)
                    && NSIntersectionRange(row.range, sentenceRanges[$0]).length > 0 } ?? false
                let distance = containsActive ? 0 : row.sentence - (active ?? 0)
                let opacity: Float = distance == 0 ? 1 : browsing ? 0.72
                    : distance < 0 ? 0.30 : Float(max(0.30, 0.58 - Double(abs(distance)) * 0.055))
                if !isNew && !inputs.reduceMotion {
                    let animation = CASpringAnimation(keyPath: "opacity")
                    animation.mass = 1; animation.stiffness = 100; animation.damping = 18
                    animation.fromValue = view.layer.presentation()?.opacity ?? view.layer.opacity
                    animation.toValue = opacity; animation.duration = animation.settlingDuration
                    view.layer.add(animation, forKey: "lyricBrightness")
                }
                view.layer.opacity = opacity
            }
        }
        CATransaction.commit()
        lastActiveSentence = active; lastBrowsing = browsing
    }
    private func follow(_ index: Int) {
        let initial = followedLine == nil, previous = followedLine
        let origin = cancelMovement(keepCorrections: true)
        followedLine = index; needsFollow = false
        let target = rows[index].frame
        let destination = min(max(0, target.minY - (visibleHeight - target.height) * 0.36), max(0, contentSize.height - bounds.height))
        guard !initial, inputs?.reduceMotion != true, abs(destination - origin) >= 1 else {
            for view in mounted.values { view.transform = .identity }
            setContentOffset(CGPoint(x: 0, y: destination), animated: false)
            return
        }
        // Coda LyricScrollSpring.lineChange and timedWord; mass=1.
        var frequency = 10.0, dampingRatio = 0.9
        if let previous, rows.indices.contains(previous), rows[previous].sentence != rows[index].sentence {
            let a = rows[previous].sentence, b = rows[index].sentence
            if sentences.indices.contains(a), sentences.indices.contains(b),
               sentences[a].characterTimings != nil, sentences[b].characterTimings != nil {
                let gap = Double(sentences[b].startMs - sentences[a].endMs) / 1000
                let p = min(1, max(0, (gap - 0.20) / 0.55))
                frequency = 2 * .pi / (0.48 + p * 0.27); dampingRatio = 0.90 - p * 0.12
            }
        }
        let attenuation = frequency * dampingRatio
        let oscillation = frequency * sqrt(1 - dampingRatio * dampingRatio)
        let baseDuration = log(hypot(1, attenuation / oscillation) / 0.005) / attenuation
        let visible = Array(Set(visibleRows(in: CGRect(x: 0, y: origin, width: bounds.width, height: bounds.height)))
            .union(visibleRows(in: CGRect(x: 0, y: destination, width: bounds.width, height: bounds.height)))).sorted()
        let ordered = origin < destination ? visible : Array(visible.reversed())
        let delayStep = origin < destination ? 0.05 : 0.025
        let cascades = abs(destination - origin) < visibleHeight * 0.75
        var lags: [Int: CGFloat] = [:], carried: [Int: CGFloat] = [:]
        for (order, row) in ordered.enumerated() {
            lags[row] = cascades ? min(Double(max(order - 1, 0)) * delayStep / baseDuration, 0.8) : 0
            carried[row] = mounted[row]?.transform.ty ?? 0
        }
        let duration = baseDuration + (cascades ? Double(max(ordered.count - 2, 0)) * delayStep : 0)
        let speed = baseDuration / duration
        movement = Movement(origin: origin, destination: destination, lags: lags, carried: carried)
        let timing = UISpringTimingParameters(mass: 1, stiffness: frequency * frequency * speed * speed,
                                             damping: 2 * attenuation * speed, initialVelocity: .zero)
        let animation = UIViewPropertyAnimator(duration: duration, timingParameters: timing)
        animator = animation
        animation.addAnimations { [weak self] in self?.contentOffset = CGPoint(x: 0, y: destination) }
        animation.addCompletion { [weak self, weak animation] _ in
            guard let self, self.animator === animation else { return }
            self.animator = nil; self.movement = nil
            for view in self.mounted.values { view.transform = .identity }
            self.refresh(); self.updateClock()
        }
        animation.startAnimation(); updateClock()
    }
    @discardableResult
    private func cancelMovement(keepCorrections: Bool) -> CGFloat {
        let offset = animator == nil ? contentOffset.y : (layer.presentation()?.bounds.origin.y ?? contentOffset.y)
        animator?.stopAnimation(true); animator = nil; movement = nil
        if !keepCorrections { for view in mounted.values { view.transform = .identity } }
        setContentOffset(CGPoint(x: 0, y: offset), animated: false)
        return offset
    }
    @objc private func tapped(_ gesture: UITapGestureRecognizer) {
        let point = gesture.location(in: canvas)
        guard let (index, view) = mounted.first(where: { $0.value.frame.contains(point) }) else { inputs?.onBlankTap(); return }
        let row = rows[index]
        let location = CTLineGetStringIndexForPosition(row.line,
            CGPoint(x: gesture.location(in: view).x - 8, y: gesture.location(in: view).y - 8))
        guard location != kCFNotFound,
              let sentence = sentenceRanges.firstIndex(where: { NSLocationInRange(location, $0) }) else { inputs?.onBlankTap(); return }
        browsing = false; resumeFollow?.cancel(); needsFollow = true
        inputs?.onSeek(sentences[sentence].startMs)
    }
    @objc private func panned(_ gesture: UIPanGestureRecognizer) {
        if gesture.state == .began {
            visibilityTracker.begin(isInterfaceVisible: controlsVisible)
        } else if gesture.state == .cancelled || gesture.state == .failed {
            visibilityTracker.end()
            scheduleFollow()
        }
        // At the top edge rubber-banding produces no normalized delta; honor the pull too.
        if gesture.state == .changed, !controlsVisible, gesture.translation(in: self).y > 0, contentOffset.y <= 0 {
            controlsVisible = true
            visibilityTracker.begin(isInterfaceVisible: true)
            inputs?.onControlsVisibilityChange(true)
        }
    }
    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        browsing = true; resumeFollow?.cancel(); cancelMovement(keepCorrections: false)
        visibilityTracker.begin(isInterfaceVisible: controlsVisible)
        lastOffset = max(0, contentOffset.y)
        trackingViewport = bounds.size
        refresh()
    }
    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        let offset = min(max(0, contentOffset.y), max(0, contentSize.height - bounds.height))
        let delta = offset - lastOffset
        lastOffset = offset
        if trackingViewport != bounds.size {
            trackingViewport = bounds.size
            refresh()
            return
        }
        if isDragging || isDecelerating {
            if let visible = visibilityTracker.update(offsetDelta: delta, hideThreshold: 200) {
                controlsVisible = visible
                inputs?.onControlsVisibilityChange(visible)
            }
        } else {
            visibilityTracker.end()
        }
        refresh()
    }
    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { scheduleFollow() }
    }
    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { scheduleFollow() }
    private func scheduleFollow() {
        visibilityTracker.end()
        resumeFollow?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.browsing = false; self?.needsFollow = true; self?.refresh()
        }
        resumeFollow = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work) // Coda LyricsScrollTracking.holdDuration
    }
    private func updateClock() {
        link?.isPaused = window == nil || inputs?.presented != true
            || UIApplication.shared.applicationState == .background
            || (inputs?.playing != true && animator == nil)
    }
    override func didMoveToWindow() { super.didMoveToWindow(); updateClock() }
    @objc private func suspendRendering() { link?.isPaused = true }
    @objc private func resumeRendering() { refresh(); updateClock() }
    func stop() {
        link?.invalidate(); link = nil; resumeFollow?.cancel()
        animator?.stopAnimation(true); animator = nil; inputs = nil
        NotificationCenter.default.removeObserver(self)
    }
    deinit { link?.invalidate(); resumeFollow?.cancel(); NotificationCenter.default.removeObserver(self) }
}
