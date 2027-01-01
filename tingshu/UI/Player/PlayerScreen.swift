import AVFoundation
import AVKit
import MediaPlayer
import SwiftUI
import UIKit

// 播放页直接移植 Coda（Wow-CaiCai/Coda，AGPL-3.0）iPhone 竖屏 NowPlayingView：
// 结构/尺寸/布局/动画照 Coda 源码原样（portraitLayoutContent、ControlMetrics、
// NowPlayingTrackInfoRow、PlayerTransportControls、NowPlayingScrubber、
// NowPlayingQualityControl 胶囊、volumeControl/IOSSystemVolumeSlider、
// portraitUtilityBar、NowPlayingPortraitArtwork、AppleMusicLyricsColumn、
// PortraitPageMotion、NowPlayingPresentation 把手），只换数据绑定为橘听：
// 书名/第X章章节名/白色星星/…菜单/月亮睡眠定时/上一章·播放暂停·下一章/
// 连播模式/倍速胶囊替音质/文稿替歌词/本章小结·目录·文稿替评论·队列·歌词。
// 与 Coda 的差异及原因见文件末尾注释。

/// Coda PortraitPageMotion 原样（MeloX 移植，GPL-3.0，橘听 AGPL 兼容）。
private enum PortraitPageMotion {
    static func artwork(reduced: Bool) -> Animation? {
        guard !reduced else { return nil }
        return smooth(duration: 0.30)
    }
    static func lyricsSpatial(reduced: Bool) -> Animation? {
        guard !reduced else { return nil }
        return .interpolatingSpring(mass: 1, stiffness: 350, damping: 40,
                                    initialVelocity: 0)
    }
    static func opacity(reduced: Bool) -> Animation? {
        reduced ? nil : .timingCurve(0.42, 0, 0.58, 1, duration: 0.18)
    }
    static func header(presented: Bool, reduced: Bool) -> Animation? {
        guard !reduced else { return nil }
        return smooth(duration: presented ? 0.40 : 0.24)
            .delay(presented ? 0.08 : 0)
    }
    static func smooth(duration: Double) -> Animation {
        .smooth(duration: duration) // 橘听部署目标 iOS 18
    }
}

/// Coda NowPlayingSliderStyle 原样。
private enum NowPlayingSliderStyle {
    static let trackHeight: CGFloat = 5
    static let trackOpacity: Double = 0.25
    static let draggingThumbDiameter: CGFloat = 13
    static let thumbShadowOpacity: Double = 0.3
    static let thumbShadowRadius: CGFloat = 2
    static let thumbShadowOffset: CGFloat = 1
}

/// Coda CodaPressableButtonStyle 的按压反馈（scale 0.9、dimming 0.7）。
private struct CodaPressableButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.9 : 1)
            .opacity(configuration.isPressed ? 0.7 : 1)
            .animation(.easeOut(duration: configuration.isPressed ? 0.10 : 0.25),
                       value: configuration.isPressed)
    }
}

struct PlayerScreen: View {
    @Environment(\.appContainer) private var container
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reducePlayerMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var playerVoiceOverEnabled
    @ScaledMetric(relativeTo: .title3) private var iPadMetadataHeight: CGFloat = 56

    enum PlayerSheet: Identifiable, Equatable {
        case chapters, settings, summary, detail
        var id: Self { self }
    }

    @State private var activeSheet: PlayerSheet?
    @State private var isFavorite = false
    /// Coda showsSingleColumnLyrics：false=封面页，true=文稿页。
    @State private var showsTranscript = false
    @State private var recordedError: String?
    @State private var menuMessage: String?
    @AppStorage(AutoDownloadSettings.enabledKey) private var autoDownloadNext = false
    @AppStorage(AutoDownloadSettings.countKey) private var autoDownloadCount = 5
    @State private var routeName = "iPhone"
    @State private var routeSymbol = "iphone"
    // Coda portrait 共享封面/控制区自动隐藏状态。
    @State private var portraitArtworkPageFrame: CGRect = .zero
    @State private var portraitControlsCollapsed = false
    @State private var portraitControlsHeight: CGFloat = 320
    @State private var portraitControlsActivityGeneration = 0
    @State private var bounceScale: CGFloat = 1
    // 卡拉OK逐字填充锚点：播放位置 1 秒一拍，帧间按倍速插值。
    @State private var karaokeAnchorMs: Int64 = 0
    @State private var karaokeAnchorDate = Date()

    private var pm: PlaybackManager? { container?.playbackManager }
    private var bookKey: String { pm?.currentAlbum?.listeningKey ?? "" }
    private var showsArtwork: Bool { !showsTranscript }

    private var currentChapter: Chapter? {
        guard let pm, pm.currentChapters.indices.contains(pm.currentChapterIdx)
        else { return nil }
        return pm.currentChapters[pm.currentChapterIdx]
    }

    private var transcriptKey: String {
        guard let pm, let album = pm.currentAlbum, let chapter = currentChapter
        else { return "" }
        return ChapterTranscriptManager.key(album: album, chapter: chapter)
    }

    var body: some View {
        GeometryReader { geo in
            // geo.size 是安全区尺寸；背景须加回上下安全区才是全屏尺寸，
            // 否则固定高度的背景锚在屏幕顶、底部留一条黑带（真机实测）。
            // Coda backdrop 同理靠全屏尺寸铺满，前景仍在安全区内布局。
            let fullSize = CGSize(
                width: geo.size.width + geo.safeAreaInsets.leading
                    + geo.safeAreaInsets.trailing,
                height: geo.size.height + geo.safeAreaInsets.top
                    + geo.safeAreaInsets.bottom)
            ZStack(alignment: .top) {
                portraitLayout(size: geo.size)
                dismissIndicator
            }
            // 前景只使用安全区尺寸。全屏背景不能作为 ZStack 的尺寸来源：
            // 它比 geo.size 多出四边 insets，会让底部对齐的控制区越过可见底边。
            .frame(width: geo.size.width, height: geo.size.height, alignment: .top)
            .background {
                blurredBackground(size: fullSize)
                    .ignoresSafeArea()
            }
        }
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
        .preferredColorScheme(.dark)
        .onChange(of: pm?.playbackError) { _, err in
            guard let err, err != recordedError else { return }
            recordedError = err
            let code = err.contains("付费") || err.contains("VIP") ? "PAID"
                : err.contains("网络") || err.contains("连接") ? "NETWORK" : "PLAYBACK"
            UsageTracker.shared.recordPlayFailure(code)
        }
        .sheet(item: $activeSheet) { sheet in sheetContent(sheet) }
        .alert("提示", isPresented: Binding(
            get: { menuMessage != nil },
            set: { if !$0 { menuMessage = nil } })) {
            Button("好", role: .cancel) { menuMessage = nil }
        } message: {
            Text(menuMessage ?? "")
        }
        .task(id: favoriteKey) { await refreshFavorite() }
        .onAppear {
            updateRoute()
            Task { await refreshFavorite() }
            autoGenerateTranscriptIfDownloaded()
        }
        .onReceive(NotificationCenter.default.publisher(
            for: AVAudioSession.routeChangeNotification)
            .receive(on: RunLoop.main)) { _ in updateRoute() }
        .onReceive(NotificationCenter.default.publisher(
            for: UIApplication.didBecomeActiveNotification)) { _ in updateRoute() }
        .onChange(of: transcriptKey) { _, _ in
            autoGenerateTranscriptIfDownloaded()
        }
        .onChange(of: pm?.currentPositionMs) { _, newValue in
            karaokeAnchorMs = newValue ?? 0
            karaokeAnchorDate = Date()
        }
    }

    /// Coda NowPlayingPresentation 把手原样：60×5、白 0.52、距顶 8，
    /// 命中区 180×82，点按收起（橘听 fullScreenCover 无系统下滑手势）。
    private var dismissIndicator: some View {
        Capsule()
            .fill(.white.opacity(0.52))
            .frame(width: 60, height: 5)
            .padding(.top, 8)
            .frame(width: 180, height: 82, alignment: .top)
            .contentShape(Rectangle())
            .onTapGesture { dismiss() }
            .accessibilityLabel("下拉关闭播放页")
            .accessibilityIdentifier("player_collapse")
            .accessibilityAddTraits(.isButton)
    }

    // MARK: - 背景（Coda NowPlayingFluidBackground 为 Metal 流体+频谱驱动，
    // 依赖其音频频谱管线，橘听无此管线；保留封面模糊全屏铺满+深色遮罩，
    // 状态栏白字。差异原因见文件末尾。）

    private func blurredBackground(size: CGSize) -> some View {
        ZStack {
            Color.black
            CoverImage(url: pm?.coverUrl, size: max(size.width, size.height),
                       source: pm?.currentAlbum?.source)
                .frame(width: size.width, height: size.height)
                .clipped()
                .blur(radius: 60)
                .saturation(1.25)
                .scaleEffect(1.4)
            LinearGradient(
                colors: [.black.opacity(0.38), .black.opacity(0.55)],
                startPoint: .top, endPoint: .bottom)
        }
        .frame(width: size.width, height: size.height)
        .clipped()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    // MARK: - Coda ControlMetrics / playbackControls 原样

    private struct ControlMetrics {
        let scale: CGFloat
        init(width: CGFloat) { scale = min(1.15, max(0.95, width / 356)) }
        var progressHeight: CGFloat { 52 * scale }
        var progressGap: CGFloat { 24 * scale }
        var transportHeight: CGFloat { 82 * scale }
        var transportGap: CGFloat { 36 * scale }
        var volumeHeight: CGFloat { 32 * scale }
        var utilityGap: CGFloat { 4 * scale }
        var utilityHeight: CGFloat { 50 * scale }
        var trackHeight: CGFloat { 7 * scale }
        var totalHeight: CGFloat { 280 * scale }
    }

    private func portraitControlsWidth(availableWidth: CGFloat) -> CGFloat {
        max(0, min(availableWidth - 16, 420))
    }

    private func playbackControls(width: CGFloat) -> some View {
        let metrics = ControlMetrics(width: width)
        return VStack(spacing: 0) {
            controlLayer(offset: 180, showDelay: 0.025, hideDelay: 0.075) {
                scrubber(width: width, metrics: metrics)
            }
            Color.clear.frame(height: metrics.progressGap)
            controlLayer(offset: 165, showDelay: 0.05, hideDelay: 0.05) {
                transportControls(width: width, height: metrics.transportHeight)
            }
            Color.clear.frame(height: metrics.transportGap)
            controlLayer(offset: 148, showDelay: 0.075, hideDelay: 0.025) {
                volumeControl(rowHeight: metrics.volumeHeight,
                              trackHeight: metrics.trackHeight)
            }
            Color.clear.frame(height: metrics.utilityGap)
            controlLayer(offset: 128, showDelay: 0.10, hideDelay: 0) {
                utilityBar.frame(height: metrics.utilityHeight)
            }
        }
        .frame(width: width)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func controlLayer<Content: View>(
        offset: CGFloat, showDelay: Double, hideDelay: Double,
        @ViewBuilder content: () -> Content) -> some View {
        content()
            .offset(y: portraitControlsCollapsed && !reducePlayerMotion ? offset : 0)
            .opacity(portraitControlsCollapsed ? 0 : 1)
            .animation(portraitInterfaceAnimation(
                duration: 0.24,
                delay: portraitControlsCollapsed ? hideDelay : showDelay),
                       value: portraitControlsCollapsed)
    }

    private func portraitInterfaceAnimation(duration: Double,
                                            delay: Double = 0) -> Animation? {
        guard !reducePlayerMotion else { return nil }
        return .smooth(duration: duration).delay(delay)
    }

    // MARK: - Coda portraitLayoutContent 原样（单页：封面 ⇄ 文稿）

    private func portraitLayout(size: CGSize) -> some View {
        portraitControlsAutoHide(portraitLayoutContent(size: size))
    }

    private func portraitControlsAutoHide<Content: View>(_ content: Content)
        -> some View {
        content
            .onPreferenceChange(PortraitControlsHeightKey.self) { height in
                if height > 0 { portraitControlsHeight = height }
            }
            .onAppear {
                if showsArtwork { registerPortraitControlsActivity() }
                else { restartPortraitControlsIdleTimer() }
            }
            .onChange(of: showsArtwork) { artwork in
                if artwork { registerPortraitControlsActivity() }
                else { restartPortraitControlsIdleTimer() }
            }
            .onChange(of: pm?.currentChapterIdx) { _ in
                restartPortraitControlsIdleTimer()
            }
            .onChange(of: pm?.isPlaying) { _ in
                registerPortraitControlsActivity()
            }
            .onChange(of: playerVoiceOverEnabled) { _ in
                registerPortraitControlsActivity()
            }
            .task(id: portraitControlsActivityGeneration) {
                guard !showsArtwork, pm?.isPlaying == true,
                      !portraitControlsCollapsed, !playerVoiceOverEnabled
                else { return }
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                guard !Task.isCancelled else { return }
                setPortraitControlsVisible(false)
            }
    }

    private func registerPortraitControlsActivity() {
        portraitControlsActivityGeneration &+= 1
        withAnimation(portraitInterfaceAnimation(duration: 0.34)) {
            portraitControlsCollapsed = false
        }
    }

    private func restartPortraitControlsIdleTimer() {
        portraitControlsActivityGeneration &+= 1
    }

    private func togglePortraitControlsFromTap() {
        guard !portraitControlsCollapsed, !playerVoiceOverEnabled else {
            registerPortraitControlsActivity()
            return
        }
        portraitControlsActivityGeneration &+= 1
        withAnimation(portraitInterfaceAnimation(duration: 0.34)) {
            portraitControlsCollapsed = true
        }
    }

    private func setPortraitControlsVisible(_ visible: Bool) {
        if visible {
            registerPortraitControlsActivity()
        } else {
            guard pm?.isPlaying == true, !showsArtwork,
                  !playerVoiceOverEnabled, !portraitControlsCollapsed
            else { return }
            portraitControlsActivityGeneration &+= 1
            withAnimation(portraitInterfaceAnimation(duration: 0.34)) {
                portraitControlsCollapsed = true
            }
        }
    }

    private func portraitLayoutContent(size: CGSize) -> some View {
        let inset: CGFloat = 24
        let width = max(0, min(size.width - inset * 2, 960))
        let contentWidth = portraitControlsWidth(availableWidth: width)
        let lyricsVisible = !showsArtwork
        return ZStack(alignment: .bottom) {
            VStack(spacing: 8) { // Theme.Spacing.small
                trackHeader(width: contentWidth)
                    .offset(y: showsArtwork && !reducePlayerMotion ? 40 : 0)
                    .opacity(showsArtwork ? 0 : 1)
                    .animation(PortraitPageMotion.header(
                        presented: !showsArtwork, reduced: reducePlayerMotion),
                               value: showsArtwork)
                transcriptPanel
                    .layoutPriority(-1)
                    .scaleEffect(!lyricsVisible && !reducePlayerMotion ? 0.90 : 1)
                    .animation(PortraitPageMotion.lyricsSpatial(
                        reduced: reducePlayerMotion), value: lyricsVisible)
                    .opacity(lyricsVisible ? 1 : 0)
                    .animation(PortraitPageMotion.opacity(
                        reduced: reducePlayerMotion), value: lyricsVisible)
            }
            .frame(width: contentWidth)
            .allowsHitTesting(!showsArtwork)
            .accessibilityHidden(showsArtwork)

            portraitArtworkContent(width: width)
                .offset(y: showsArtwork || reducePlayerMotion ? 0 : -300)
                .opacity(showsArtwork ? 1 : 0)
                .allowsHitTesting(showsArtwork)
                .accessibilityHidden(!showsArtwork)
                .animation(reducePlayerMotion ? nil : PortraitPageMotion.smooth(
                    duration: showsArtwork ? 0.22 : 0.24)
                    .delay(showsArtwork ? 0.07 : 0), value: showsArtwork)

            if let playbackError = pm?.playbackError {
                errorBanner(playbackError)
                    .frame(width: contentWidth)
                    .padding(.bottom, portraitControlsHeight + 8)
            } else if pm?.isChapterLoading == true, showsArtwork {
                Text("加载中…")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.75))
                    .padding(.bottom, portraitControlsHeight + 8)
            }

            playbackControls(width: contentWidth)
                .background {
                    GeometryReader { controls in
                        Color.clear.preference(
                            key: PortraitControlsHeightKey.self,
                            value: controls.size.height)
                    }
                }
                .allowsHitTesting(!portraitControlsCollapsed)
                .accessibilityHidden(portraitControlsCollapsed)
        }
        .frame(width: width)
        .background {
            portraitArtworkContent(width: width, measuresArtwork: true)
                .hidden()
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .overlay {
            portraitSharedArtwork(expanded: showsArtwork,
                                  headerLeading: (width - contentWidth) / 2)
        }
        .coordinateSpace(name: "NowPlayingPortraitArtwork")
        .onPreferenceChange(PortraitArtworkFrameKey.self) { frame in
            guard frame.width > 0, frame.height > 0,
                  frame.minX.isFinite, frame.minY.isFinite,
                  frame.width.isFinite, frame.height.isFinite else { return }
            if abs(frame.minX - portraitArtworkPageFrame.minX) > 0.5
                || abs(frame.minY - portraitArtworkPageFrame.minY) > 0.5
                || abs(frame.width - portraitArtworkPageFrame.width) > 0.5
                || abs(frame.height - portraitArtworkPageFrame.height) > 0.5 {
                portraitArtworkPageFrame = frame
            }
        }
        .padding(.top, 34)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .accessibilityIdentifier("portraitNowPlaying")
    }

    /// Coda portraitArtworkContent 原样：封面占元数据与控制区上方空间。
    private func portraitArtworkContent(width: CGFloat,
                                        measuresArtwork: Bool = false)
        -> some View {
        GeometryReader { available in
            let controlsWidth = portraitControlsWidth(availableWidth: width)
            let metrics = ControlMetrics(width: controlsWidth)
            let controlsHeight = metrics.progressHeight + metrics.progressGap
                + metrics.transportHeight + metrics.transportGap
                + metrics.volumeHeight + metrics.utilityGap
                + metrics.utilityHeight
            // 与标题、控制区的内沿对齐；保留 Coda 的高度预算与居中方式。
            let coverSize = max(0, min(controlsWidth,
                available.size.height - controlsHeight - iPadMetadataHeight - 32))
            VStack(spacing: 0) {
                artworkLink(size: coverSize, expanded: true)
                    .frame(width: coverSize, height: coverSize)
                    .background {
                        if measuresArtwork {
                            GeometryReader { geometry in
                                Color.clear.preference(
                                    key: PortraitArtworkFrameKey.self,
                                    value: geometry.frame(
                                        in: .named("NowPlayingPortraitArtwork")))
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                trackInfoRow(metadataWidth: max(
                    0, controlsWidth - (88 + 2 * 8)))
                    .frame(width: controlsWidth, alignment: .leading)
                    .frame(minHeight: iPadMetadataHeight)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 20)
                    .padding(.bottom, 12)
                Color.clear.frame(height: controlsHeight)
                    .accessibilityHidden(true)
            }
            .frame(width: width, height: available.size.height)
        }
    }

    /// Coda portraitSharedArtwork 原样：一层封面在小（72）/大之间旅行，
    /// 暂停时大封面内缩到 0.74。点小封面收起，点大封面切换控制区显隐。
    @ViewBuilder
    private func portraitSharedArtwork(expanded: Bool,
                                       headerLeading: CGFloat) -> some View {
        if portraitArtworkPageFrame.width > 0 {
            let frame = expanded ? portraitArtworkPageFrame
                : CGRect(x: headerLeading, y: 0, width: 72, height: 72)
            let pausedInset = expanded && !(pm?.isPlaying ?? false)
                ? frame.width * (1 - 0.74) / 2 : 0
            let displayedFrame = frame.insetBy(dx: pausedInset, dy: pausedInset)
            portraitArtwork(isArtworkPage: expanded,
                                size: displayedFrame.width)
                .frame(width: displayedFrame.width,
                       height: displayedFrame.height)
                .position(x: displayedFrame.midX, y: displayedFrame.midY)
                .animation(PortraitPageMotion.artwork(
                    reduced: reducePlayerMotion), value: expanded)
                .animation(reducePlayerMotion ? nil
                           : PortraitPageMotion.smooth(duration: 0.48),
                           value: pm?.isPlaying ?? false)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    /// Coda NowPlayingPortraitArtwork 原样（占位图标换 book.closed）：
    /// 圆角 12、播放/暂停阴影、起播 bounce 1.055。
    private func portraitArtwork(isArtworkPage: Bool,
                                 size: CGFloat) -> some View {
        let isPlaying = pm?.isPlaying ?? false
        return Rectangle().fill(.white.opacity(0.06))
            .overlay {
                CoverImage(url: pm?.coverUrl, size: size,
                           source: pm?.currentAlbum?.source)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .scaleEffect(bounceScale)
            .shadow(color: .black.opacity(
                isArtworkPage ? (isPlaying ? 0.34 : 0.18) : 0),
                    radius: isArtworkPage ? (isPlaying ? 26 : 14) : 0,
                    y: isArtworkPage ? (isPlaying ? 15 : 8) : 0)
            .animation(reducePlayerMotion ? nil : .easeInOut(duration: 0.3),
                       value: isPlaying)
            .task(id: isArtworkPage && isPlaying && !reducePlayerMotion) {
                await animateBounce(
                    shouldBounce: isArtworkPage && isPlaying
                        && !reducePlayerMotion)
            }
    }

    private func animateBounce(shouldBounce: Bool) async {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) { bounceScale = 1 }
        guard shouldBounce else { return }
        await Task.yield()
        guard !Task.isCancelled else { return }
        withAnimation(.easeOut(duration: 0.17)) { bounceScale = 1.055 }
        do { try await Task.sleep(for: .milliseconds(170)) } catch { return }
        guard !Task.isCancelled else { return }
        withAnimation(.spring(duration: 0.42, bounce: 0.24)) {
            bounceScale = 1
        }
    }

    private func artworkLink(size: CGFloat, expanded: Bool) -> some View {
        Color.clear
            .frame(width: size, height: size)
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .onTapGesture {
                if expanded { togglePortraitControlsFromTap() } else { dismiss() }
            }
            .accessibilityElement()
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(expanded ? "切换播放控制区" : "收起播放页")
            .accessibilityAction {
                if expanded { togglePortraitControlsFromTap() } else { dismiss() }
            }
            .accessibilityIdentifier(expanded ? "player_large_cover"
                                              : "player_collapse_cover")
    }

    // MARK: - Coda singleColumnTrackHeader / NowPlayingTrackInfoRow 原样

    private func trackHeader(width: CGFloat) -> some View {
        HStack(spacing: 12) {
            artworkLink(size: 72, expanded: false)
            trackInfoRow(metadataWidth: max(
                0, width - 72 - 12 - (88 + 2 * 8)))
                .frame(maxWidth: .infinity)
        }
        .frame(width: width)
        .frame(minHeight: max(72, iPadMetadataHeight))
        .fixedSize(horizontal: false, vertical: true)
    }

    private var chapterLine: String {
        guard let pm else { return "" }
        let title = pm.currentChapterTitle
        return title.isEmpty
            ? "第 \(pm.currentChapterIdx + 1) 章"
            : "第 \(pm.currentChapterIdx + 1) 章 · \(title)"
    }

    private func trackInfoRow(metadataWidth: CGFloat) -> some View {
        HStack(spacing: 8) { // Theme.Spacing.small
            VStack(alignment: .leading, spacing: 2) {
                Text(pm?.currentAlbumTitle ?? "")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text(chapterLine)
                    .font(.title3)
                    .foregroundStyle(.white.opacity(0.62))
                    .lineLimit(1)
            }
            .frame(width: metadataWidth, alignment: .leading)
            .clipped()
            .frame(maxWidth: .infinity, alignment: .leading)
            starButton
            moreMenu
        }
    }

    /// 星星（Coda PlayerFavoriteButton size 22 / side 44）：不在书架白色
    /// 描边、在书架白色实心。
    private var starButton: some View {
        Button { toggleFavorite() } label: {
            Image(systemName: isFavorite ? "star.fill" : "star")
                .font(.system(size: 22))
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(CodaPressableButtonStyle())
        .accessibilityLabel(isFavorite ? "移出书架" : "加入书架")
        .accessibilityIdentifier("player_star")
    }

    // MARK: - 文稿页（Coda AppleMusicLyricsColumn 数值原样：
    // 字号 primaryFontSize(width)=min(48,max(36,36+(w-600)*0.035))，
    // iPhone 宽下为 36 bold；行距 25*fontSize/36；锚点 0.36；
    // 非当前句 opacity/blur/scale/glow 照 AppleMusicLyricRow；
    // 上下渐隐 mask 照 lyricsViewportMask，底边扣控制区高度。
    // 长段完整折行不截断，卡拉OK逐字高亮，点句跳转。）

    @ViewBuilder
    private var transcriptPanel: some View {
        ZStack {
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture { togglePortraitControlsFromTap() }
                .accessibilityHidden(true)
            transcriptBody
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var transcriptBody: some View {
        if let pm, let album = pm.currentAlbum, let chapter = currentChapter {
            let manager = ChapterTranscriptManager.shared
            if let document = manager.document(album: album, chapter: chapter) {
                lyricColumn(document: document, pm: pm)
            } else if let partial = manager.partialDocument(
                album: album, chapter: chapter) {
                // 边生成边显示：已识别句子先渲染，整章完成无缝换完整文稿。
                lyricColumn(document: partial, pm: pm)
            } else if pm.subtitles.isEnabled {
                liveSubtitleLines(pm: pm)
            } else {
                transcriptPlaceholder(
                    phase: manager.phase(album: album, chapter: chapter),
                    album: album, chapter: chapter, pm: pm)
            }
        } else {
            Spacer()
        }
    }

    private func lyricColumn(document: TranscriptDocument,
                             pm: PlaybackManager) -> some View {
        let lines = Self.displayLines(document.sentences)
        let currentIndex = TranscriptLogic.sentenceIndex(
            atMs: pm.currentPositionMs, sentences: lines) ?? 0
        return VStack(spacing: 0) {
            GeometryReader { geo in
                let fontSize = min(48, max(36, 36 + (geo.size.width - 600) * 0.035))
                    .rounded()
                ScrollViewReader { proxy in
                    ScrollView(showsIndicators: false) {
                        LazyVStack(alignment: .leading,
                                   spacing: 25 * fontSize / 36) {
                            Color.clear.frame(height: geo.size.height * 0.36)
                            ForEach(Array(lines.enumerated()),
                                    id: \.element.id) { index, line in
                                lyricRow(line: line, index: index,
                                         currentIndex: currentIndex,
                                         fontSize: fontSize, pm: pm)
                            }
                            Color.clear.frame(height: geo.size.height * 0.64)
                        }
                    }
                    .contentShape(Rectangle())
                    .simultaneousGesture(TapGesture()
                        .onEnded { togglePortraitControlsFromTap() })
                    .clipped()
                    .mask { lyricsViewportMask(height: geo.size.height) }
                    .onAppear {
                        proxy.scrollTo(lines[currentIndex].id,
                                       anchor: UnitPoint(x: 0.5, y: 0.36))
                    }
                    .onChange(of: currentIndex) { _, newIndex in
                        // Coda LyricScrollSpring.lineChange：frequency 10、
                        // dampingRatio 0.9 → stiffness 100、damping 18。
                        withAnimation(.interpolatingSpring(
                            mass: 1, stiffness: 100, damping: 18,
                            initialVelocity: 0)) {
                            proxy.scrollTo(lines[newIndex].id,
                                           anchor: UnitPoint(x: 0.5, y: 0.36))
                        }
                    }
                }
            }
            HStack {
                Text(document.engine == "partial"
                     ? "本文稿由AI生成 · 生成中，已识别部分先显示"
                     : "本文稿由AI生成")
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.45))
                Spacer()
                if document.engine == "partial" {
                    Button("取消生成") {
                        if let album = pm.currentAlbum,
                           let chapter = currentChapter {
                            ChapterTranscriptManager.shared.cancel(
                                album: album, chapter: chapter)
                        }
                    }
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.65))
                    .accessibilityIdentifier("transcript_cancel")
                }
                if document.engine != "partial" {
                    Button("重新生成") {
                        if let album = pm.currentAlbum,
                           let chapter = currentChapter {
                            ChapterTranscriptManager.shared.regenerate(
                                album: album, chapter: chapter,
                                position: pm.currentChapterIdx)
                        }
                    }
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.65))
                    .accessibilityIdentifier("transcript_regenerate")
                }
            }
            .padding(.top, 6)
            .padding(.bottom, portraitControlsCollapsed
                     ? 0 : portraitControlsHeight)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("transcript_card")
    }

    /// Coda lyricsViewportMask 公式。Coda 歌词视口是全高、控制区浮在
    /// 上面，故 mask 扣 bottomOverlayHeight；橘听文稿区已用页脚
    /// padding 预留控制区高度，视口本身就在控制区上方，再扣一次会把
    /// 当前行以下整片遮没（真机实测只剩顶部一句）。故 overlay=0，
    /// 只保留上下渐隐。
    private func lyricsViewportMask(height: CGFloat) -> some View {
        let overlay: CGFloat = 0
        let bottom = min(1, max(0.12, (height - overlay) / max(height, 1)))
        return LinearGradient(stops: [
            .init(color: .clear, location: 0),
            .init(color: .black, location: min(0.10, bottom * 0.2)),
            .init(color: .black, location: max(0.10, bottom - 0.10)),
            .init(color: .clear, location: bottom),
            .init(color: .clear, location: 1),
        ], startPoint: .top, endPoint: .bottom)
        .animation(reducePlayerMotion ? nil : .easeInOut(duration: 0.34),
                   value: bottom)
    }

    /// Coda AppleMusicLyricRow 原样数值。
    private func lyricRow(line: TranscriptSentence, index: Int,
                          currentIndex: Int, fontSize: CGFloat,
                          pm: PlaybackManager) -> some View {
        let distance = index - currentIndex
        let isActive = distance == 0
        let opacity: Double = isActive ? 1
            : distance < 0 ? 0.30
            : max(0.30, 0.58 - Double(abs(distance)) * 0.055)
        let blur: CGFloat = isActive ? 0
            : min(3.5, CGFloat(abs(distance)) * 0.65)
        return Button { pm.seek(to: line.startMs) } label: {
            karaokeText(line: line, isCurrent: isActive, pm: pm)
                .font(.system(size: fontSize, weight: .bold))
                .foregroundStyle(.white)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .opacity(opacity)
                // Coda 级联：换句时各行按与当前行距离逐行延迟跟随，
                // 非当前行带滞后位移，尾行慢启动再追上（MeloX cascade 简化移植，
                // delayStep 0.05 照 LyricScrollMovement）。
                .offset(y: isActive ? 0 : CGFloat(min(abs(distance), 6)) * 2)
                .animation(reducePlayerMotion ? nil
                           : .interpolatingSpring(mass: 1, stiffness: 100,
                                                  damping: 18)
                               .delay(Double(min(abs(distance), 8)) * 0.05),
                           value: currentIndex)
                .scaleEffect(isActive ? 1 : 0.98, anchor: .leading)
                .shadow(color: .white.opacity(isActive ? 0.14 : 0),
                        radius: isActive ? 12 : 0)
                .animation(reducePlayerMotion ? nil : .interpolatingSpring(
                    mass: 1, stiffness: 100, damping: 18), value: opacity)
                .blur(radius: blur)
                .animation(reducePlayerMotion ? nil
                           : .timingCurve(0.33, 0, 0.2, 0.1, duration: 0.12),
                           value: blur)
                .contentShape(Rectangle())
        }
        .buttonStyle(LyricPressButtonStyle())
        .id(line.id)
        .accessibilityAddTraits(isActive ? [.isSelected] : [])
        .accessibilityHint("跳转到这句文稿")
        .accessibilityIdentifier("transcript_sentence_\(line.id)")
    }

    /// 卡拉OK逐字填充（照 Coda KaraokeLyricLine：已读纯白、未读白 0.35、
    /// 前锋字 alpha 平滑渐显）。文稿句时间戳来自 SpeechAnalyzer 词级
    /// 时间戳拼句；句内逐字按字数+标点停顿加权内插。播放位置 1 秒一拍，
    /// TimelineView 50ms 帧驱动、锚点+倍速插值，填充平滑移动不跳变；
    /// 只重绘当前行文本，不牵连整列。
    @ViewBuilder
    private func karaokeText(line: TranscriptSentence, isCurrent: Bool,
                             pm: PlaybackManager) -> some View {
        if isCurrent, line.endMs > line.startMs {
            TimelineView(.periodic(from: .now, by: 0.05)) { context in
                Text(Self.karaokeAttributed(
                    line: line,
                    positionMs: estimatedPositionMs(pm: pm, now: context.date)))
            }
        } else {
            Text(line.text)
        }
    }

    private func estimatedPositionMs(pm: PlaybackManager, now: Date) -> Int64 {
        guard pm.isPlaying else { return pm.currentPositionMs }
        // 锚点过期（切章/拖动后首拍未到）直接用真实位置，不外推。
        let elapsed = now.timeIntervalSince(karaokeAnchorDate)
        guard elapsed >= 0, elapsed < 2 else { return pm.currentPositionMs }
        let estimated = karaokeAnchorMs
            + Int64(elapsed * Double(pm.speed) * 1000)
        // 不跑在真实位置前面超过一拍，防填充冲过声音。
        return min(estimated, pm.currentPositionMs + 1000)
    }

    private static func karaokeAttributed(
        line: TranscriptSentence, positionMs: Int64) -> AttributedString {
        let progress = min(1, max(0, Double(positionMs - line.startMs)
                                   / Double(line.endMs - line.startMs)))
        let chars = Array(line.text)
        // 标点停顿加权：句读处填充慢下来，贴近朗读节奏。
        let weights: [Double] = chars.map { ch in
            if "。！？；…".contains(ch) { return 2.5 }
            if "，、：".contains(ch) { return 1.8 }
            if ch.isWhitespace { return 0.4 }
            return 1
        }
        let total = max(weights.reduce(0, +), 0.001)
        var attributed = AttributedString()
        var consumed = 0.0
        for (idx, ch) in chars.enumerated() {
            let charStart = consumed / total
            consumed += weights[idx]
            let charEnd = consumed / total
            var piece = AttributedString(String(ch))
            if progress >= charEnd {
                piece.foregroundColor = .white
            } else if progress <= charStart {
                piece.foregroundColor = .white.opacity(0.35)
            } else {
                // 前锋字：alpha 随填充进度 0.35→1 平滑渐显。
                let frac = (progress - charStart) / max(charEnd - charStart, 0.001)
                piece.foregroundColor = .white.opacity(0.35 + 0.65 * frac)
            }
            attributed += piece
        }
        return attributed
    }

    private static var displayLinesCache:
        (key: String, lines: [TranscriptSentence])?

    static func displayLines(_ sentences: [TranscriptSentence])
        -> [TranscriptSentence] {
        let cacheKey = "\(sentences.count)|\(sentences.first?.startMs ?? 0)|"
            + "\(sentences.last?.endMs ?? 0)|"
            + "\(sentences.reduce(0) { $0 + $1.text.count })"
        if let cached = displayLinesCache, cached.key == cacheKey {
            return cached.lines
        }
        var result: [TranscriptSentence] = []
        var nextId = 0
        for sentence in sentences {
            let pieces = splitPieces(sentence.text)
            guard pieces.count > 1 else {
                result.append(TranscriptSentence(
                    id: nextId, startMs: sentence.startMs,
                    endMs: sentence.endMs, text: sentence.text))
                nextId += 1
                continue
            }
            let totalChars = max(1, pieces.reduce(0) { $0 + $1.count })
            let span = max(0, sentence.endMs - sentence.startMs)
            var consumed = 0
            for piece in pieces {
                let start = sentence.startMs
                    + span * Int64(consumed) / Int64(totalChars)
                consumed += piece.count
                let end = sentence.startMs
                    + span * Int64(consumed) / Int64(totalChars)
                result.append(TranscriptSentence(
                    id: nextId, startMs: start, endMs: end, text: piece))
                nextId += 1
            }
        }
        displayLinesCache = (cacheKey, result)
        return result
    }

    private static func splitPieces(_ text: String) -> [String] {
        let strong: Set<Character> = ["。", "！", "？", "；", ";", "…"]
        let soft: Set<Character> = ["，", ",", "、", "：", ":"]
        var pieces: [String] = []
        var current = ""
        for ch in text {
            current.append(ch)
            if strong.contains(ch), current.count >= 8 {
                pieces.append(current)
                current = ""
            } else if soft.contains(ch), current.count >= 12 {
                pieces.append(current)
                current = ""
            } else if current.count >= 26 {
                pieces.append(current)
                current = ""
            }
        }
        if !current.isEmpty { pieces.append(current) }
        if pieces.count > 1, let last = pieces.last, last.count < 6 {
            pieces[pieces.count - 2] += last
            pieces.removeLast()
        }
        return pieces.map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    private func liveSubtitleLines(pm: PlaybackManager) -> some View {
        let engine = pm.subtitles
        let history = engine.lines.suffix(6).map(\.text)
        let current = engine.partial.isEmpty
            ? (engine.statusText ?? "正在识别…") : engine.partial
        return VStack(alignment: .leading, spacing: 25) {
            Spacer()
            ForEach(Array(history.enumerated()), id: \.offset) { idx, text in
                Text(text)
                    .font(.system(size: 36, weight: .bold))
                    .foregroundStyle(.white.opacity(
                        0.30 + 0.28 * Double(idx + 1)
                            / Double(max(1, history.count))))
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Text(current)
                .font(.system(size: 36, weight: .bold))
                .foregroundStyle(.white)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .shadow(color: .white.opacity(0.14), radius: 12)
            Spacer()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.bottom, portraitControlsCollapsed
                 ? 0 : portraitControlsHeight)
    }

    @ViewBuilder
    private func transcriptPlaceholder(
        phase: ChapterTranscriptManager.Phase,
        album: Album, chapter: Chapter, pm: PlaybackManager) -> some View {
        let manager = ChapterTranscriptManager.shared
        VStack(spacing: 14) {
            Spacer()
            switch phase {
            case .generating(let progress, let message):
                if let progress {
                    ProgressView(value: progress).tint(.white)
                } else {
                    ProgressView().tint(.white)
                }
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.75))
                    .multilineTextAlignment(.center)
                Button("取消生成") {
                    manager.cancel(album: album, chapter: chapter)
                }
                .font(.subheadline.bold())
                .accessibilityIdentifier("transcript_cancel")
            case .failed(let message):
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.75))
                    .multilineTextAlignment(.center)
                generateButton(album: album, chapter: chapter, pm: pm)
            case .needsPermission:
                Text("生成文稿需要语音识别权限，点生成后允许即可")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.75))
                    .multilineTextAlignment(.center)
                generateButton(album: album, chapter: chapter, pm: pm)
            case .idle, .ready:
                Text("整章转成文稿，当前句高亮跟随，点哪句跳到哪听。在线章会先低优先级下载本章音频，不抢播放；识别出的句子边生成边显示。")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.75))
                    .multilineTextAlignment(.center)
                generateButton(album: album, chapter: chapter, pm: pm)
            }
            Spacer()
        }
        .padding(.horizontal, 8)
        .padding(.bottom, portraitControlsCollapsed
                 ? 0 : portraitControlsHeight)
        .accessibilityIdentifier("transcript_card")
    }

    private func generateButton(album: Album, chapter: Chapter,
                                pm: PlaybackManager) -> some View {
        Button("生成文稿") {
            ChapterTranscriptManager.shared.request(
                album: album, chapter: chapter,
                position: pm.currentChapterIdx, userInitiated: true)
        }
        .font(.subheadline.bold())
        .buttonStyle(.borderedProminent)
        .accessibilityIdentifier("transcript_generate")
    }

    private func autoGenerateTranscriptIfDownloaded() {
        guard let pm, let album = pm.currentAlbum,
              let chapter = currentChapter else { return }
        if ChapterDownloadManager.localFileURL(
            src: album.source, albumId: album.albumId,
            chapterIdx: chapter.index) != nil {
            ChapterTranscriptManager.shared.request(
                album: album, chapter: chapter,
                position: pm.currentChapterIdx, userInitiated: false)
        }
        // 预生成下一章文稿（仅已下载章，自动低优先排队，不额外下载；
        // 手动生成当前章会插队到它前面）。切到下一章时文稿已就绪。
        let nextIdx = pm.currentChapterIdx + 1
        if pm.currentChapters.indices.contains(nextIdx) {
            let next = pm.currentChapters[nextIdx]
            if ChapterDownloadManager.localFileURL(
                src: album.source, albumId: album.albumId,
                chapterIdx: next.index) != nil {
                ChapterTranscriptManager.shared.request(
                    album: album, chapter: next,
                    position: nextIdx, userInitiated: false)
            }
        }
    }

    // MARK: - …菜单（按钮照 Coda NowPlayingTrackMoreMenu portrait 样式：
    // ellipsis title3 semibold、40pt 标签、44pt 命中；内容换橘听）

    private var moreMenu: some View {
        Menu {
            Button { activeSheet = .detail } label: {
                Label("书籍详情", systemImage: "book")
            }
            Button { downloadCurrentChapter() } label: {
                Label("下载本章", systemImage: "arrow.down.circle")
            }
            Button { downloadNextChapters() } label: {
                Label("下载后续 10 章", systemImage: "arrow.down.circle.dotted")
            }
            Toggle(isOn: $autoDownloadNext) {
                Label("自动下载后续章", systemImage: "arrow.down.circle.dotted")
            }
            Menu {
                Picker("自动下载章数", selection: $autoDownloadCount) {
                    ForEach(AutoDownloadSettings.allowedCounts, id: \.self) {
                        count in
                        Text("\(count) 章").tag(count)
                    }
                }
            } label: {
                Label("自动下载章数（\(autoDownloadCount) 章）",
                      systemImage: "list.number")
            }
            .disabled(!autoDownloadNext)
            Button {
                menuMessage = "追更提醒已开启：书架会在有新章时显示「更新 N 章」标签。"
            } label: {
                Label("追更提醒", systemImage: "bell")
            }
            Button { activeSheet = .settings } label: {
                Label("片头片尾跳过", systemImage: "forward.end.alt")
            }
            Button { toggleSubtitles() } label: {
                Label((pm?.subtitles.isEnabled ?? false)
                      ? "关闭实时字幕" : "开启实时字幕",
                      systemImage: "captions.bubble")
            }
            ShareLink(item: shareText) {
                Label("分享", systemImage: "square.and.arrow.up")
            }
            if isFavorite {
                Button(role: .destructive) { toggleFavorite() } label: {
                    Label("移出书架", systemImage: "star.slash")
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.white)
                .frame(width: 40, height: 40)
                .contentShape(Circle())
        }
        .menuOrder(.fixed)
        .tint(.white)
        .preferredColorScheme(.dark)
        .buttonStyle(CodaPressableButtonStyle())
        .frame(width: 44, height: 44)
        .contentShape(Rectangle())
        .accessibilityLabel("更多操作")
        .accessibilityIdentifier("player_more")
    }

    private var shareText: String {
        let title = pm?.currentAlbumTitle ?? ""
        return title.isEmpty ? "推荐使用橘听" : "我在橘听听《\(title)》，推荐给你"
    }

    private func downloadCurrentChapter() {
        guard let pm, let album = pm.currentAlbum,
              let chapter = currentChapter else { return }
        ChapterDownloadManager.shared.enqueue(
            album: album, chapter: chapter, position: pm.currentChapterIdx)
        menuMessage = "本章已加入下载队列。"
    }

    private func downloadNextChapters() {
        guard let pm, let album = pm.currentAlbum else { return }
        let start = pm.currentChapterIdx
        let items = pm.currentChapters.enumerated()
            .filter { $0.offset >= start && $0.offset < start + 10 }
            .map { (chapter: $0.element, position: $0.offset) }
        ChapterDownloadManager.shared.enqueueBatch(album: album, chapters: items)
        menuMessage = "后续 \(items.count) 章已加入下载队列。"
    }

    private func toggleSubtitles() {
        guard let pm else { return }
        let enable = !pm.subtitles.isEnabled
        pm.subtitles.setEnabled(enable)
        if enable { showsTranscript = true }
    }

    // MARK: - Coda NowPlayingScrubber 原样（倍速胶囊替音质胶囊：
    // NowPlayingQualityControl 的 slot 148×24、胶囊字号 10.5 medium、
    // 白 0.70、高 21、描边白 0.28 线宽 0.75、横 padding 7）

    private func scrubber(width: CGFloat, metrics: ControlMetrics)
        -> some View {
        Group {
            if let pm {
                PlayerScrubberSection(pm: pm,
                                      trackHeight: metrics.trackHeight)
            } else {
                Color.clear
            }
        }
        .frame(width: width, height: metrics.progressHeight)
        .overlay(alignment: .bottom) {
            speedCapsule
                .frame(width: 148, height: 24)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("nowPlayingProgress")
    }

    private var speedCapsule: some View {
        Menu {
            if let pm {
                Picker("播放速度", selection: Binding(
                    get: { pm.speed }, set: { pm.speed = $0 })) {
                    ForEach(PlaybackManager.speedPresets, id: \.self) { rate in
                        Text(ListeningLibrary.rate(rate)).tag(rate)
                    }
                }
            }
        } label: {
            Text(ListeningLibrary.rate(pm?.speed ?? 1.0))
                .font(.system(size: 10.5, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(.white.opacity(0.70))
                .padding(.horizontal, 7)
                .frame(height: 21)
                .overlay {
                    Capsule().strokeBorder(.white.opacity(0.28),
                                           lineWidth: 0.75)
                }
                .fixedSize(horizontal: true, vertical: false)
                .contentShape(Capsule())
                .frame(maxWidth: .infinity, minHeight: 24)
        }
        .buttonStyle(.plain)
        .disabled(pm == nil)
        .accessibilityLabel("倍速 \(ListeningLibrary.rate(pm?.speed ?? 1.0))")
        .accessibilityIdentifier("player_speed")
    }

    // MARK: - Coda PlayerTransportControls 原样（五等分、glyphScale=
    // min(1,width/280)、侧钮 17、上一/下一 28、播放 40 semibold；
    // 左侧随机位换月亮睡眠定时，右侧循环位为连播模式菜单）

    private func transportControls(width: CGFloat, height: CGFloat)
        -> some View {
        let glyphScale = min(1, width / 280)
        let slot = width / 5
        return HStack(spacing: 0) {
            timerMenu(size: 17 * glyphScale, width: slot, height: height)
            transportButton(icon: "backward.fill", label: "上一章",
                            size: 28 * glyphScale, width: slot,
                            height: height, identifier: "player_previous_chapter") {
                pm?.previousChapter()
            }
            playPauseButton(size: 40 * glyphScale, width: slot, height: height)
            transportButton(icon: "forward.fill", label: "下一章",
                            size: 28 * glyphScale, width: slot,
                            height: height, identifier: "player_next_chapter") {
                pm?.nextChapter()
            }
            playModeMenu(size: 17 * glyphScale, width: slot, height: height)
        }
        .frame(width: width, height: height)
    }

    /// Coda PlayerTransportButton 原样（含 active 底、按压反馈）。
    private func transportLabel(icon: String, size: CGFloat, width: CGFloat,
                                height: CGFloat, active: Bool) -> some View {
        Image(systemName: icon)
            .font(.system(size: size, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: width, height: height)
            .background {
                RoundedRectangle(cornerRadius: 8)
                    .fill(.white.opacity(active ? 0.14 : 0))
                    .frame(width: min(width, size + 16),
                           height: min(height, size + 12))
            }
            .contentShape(Rectangle())
            .animation(reducePlayerMotion ? nil : .easeInOut(duration: 0.2),
                       value: active)
    }

    private func transportButton(icon: String, label: String, size: CGFloat,
                                 width: CGFloat, height: CGFloat,
                                 identifier: String,
                                 action: @escaping () -> Void) -> some View {
        Button(action: action) {
            transportLabel(icon: icon, size: size, width: width,
                           height: height, active: false)
        }
        .buttonStyle(CodaPressableButtonStyle())
        .accessibilityLabel(label)
        .accessibilityIdentifier(identifier)
    }

    /// Coda PlayerPlayPauseButton 原样（加载中转圈）；长按临时倍速保留。
    private func playPauseButton(size: CGFloat, width: CGFloat,
                                 height: CGFloat) -> some View {
        let isPlaying = pm?.isPlaying ?? false
        let isLoading = pm?.isChapterLoading ?? false
        return Button { pm?.togglePlayPause() } label: {
            ZStack {
                if isLoading {
                    ProgressView().tint(.white)
                } else {
                    Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: size, weight: .semibold))
                }
            }
            .frame(width: width, height: height)
            .contentShape(Rectangle())
            .foregroundStyle(.white)
        }
        .buttonStyle(CodaPressableButtonStyle())
        .accessibilityLabel(isLoading ? "正在加载"
                            : (isPlaying ? "暂停" : "播放"))
        .accessibilityIdentifier("player_play_pause")
        .onLongPressGesture(
            minimumDuration: 0.3,
            perform: { pm?.temporaryRate(true) },
            onPressingChanged: { if !$0 { pm?.temporaryRate(false) } })
    }

    /// 月亮睡眠定时（占 Coda 随机播放位，尺寸/active 底照 transport）。
    private func timerMenu(size: CGFloat, width: CGFloat, height: CGFloat)
        -> some View {
        let active = (pm?.sleepConfig.mode ?? .off) != .off
        return Menu {
            if let pm {
                if pm.sleepConfig.mode != .off {
                    Section { Text(timerStatusText(pm)) }
                }
                menuCheckButton("关闭", selected: pm.sleepConfig.mode == .off) {
                    applyTimer(pm, mode: .off)
                }
                Menu("按章节") {
                    ForEach(1...3, id: \.self) { count in
                        menuCheckButton(
                            "听完 \(count) 章后停止",
                            selected: pm.sleepConfig.mode == .endOfChapter
                                && pm.sleepConfig.chapters == count) {
                            applyTimer(pm, mode: .endOfChapter,
                                       chapters: count)
                        }
                    }
                }
                Menu("倒计时") {
                    ForEach([5, 10, 15, 30, 45, 60, 90], id: \.self) { minutes in
                        menuCheckButton(
                            "\(minutes) 分钟",
                            selected: pm.sleepConfig.mode == .countdown
                                && pm.sleepConfig.minutes == minutes) {
                            applyTimer(pm, mode: .countdown, minutes: minutes)
                        }
                    }
                }
                Menu("定点") {
                    ForEach(0..<24, id: \.self) { hour in
                        Menu(String(format: "%02d 时", hour)) {
                            ForEach([0, 15, 30, 45], id: \.self) { minute in
                                let minuteOfDay = hour * 60 + minute
                                menuCheckButton(
                                    String(format: "%02d:%02d", hour, minute),
                                    selected: pm.sleepConfig.mode == .scheduledTime
                                        && pm.sleepConfig.minuteOfDay == minuteOfDay) {
                                    applyTimer(pm, mode: .scheduledTime,
                                               minuteOfDay: minuteOfDay)
                                }
                            }
                        }
                    }
                }
            }
        } label: {
            VStack(spacing: 1) {
                Image(systemName: active ? "moon.fill" : "moon")
                    .font(.system(size: size, weight: .semibold))
                if let pm, active {
                    SleepReadout(pm: pm).font(.caption2)
                }
            }
            .foregroundStyle(.white)
            .frame(width: width, height: height)
            .background {
                RoundedRectangle(cornerRadius: 8)
                    .fill(.white.opacity(active ? 0.14 : 0))
                    .frame(width: min(width, size + 16),
                           height: min(height, size + 12))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(CodaPressableButtonStyle())
        .disabled(pm == nil)
        .accessibilityLabel("睡眠定时")
        .accessibilityIdentifier("player_sleep_timer")
    }

    /// 连播模式（占 Coda 循环位）：顺序/单章循环/列表循环/播完本章停。
    private func playModeMenu(size: CGFloat, width: CGFloat, height: CGFloat)
        -> some View {
        let mode = pm?.playMode ?? .sequence
        return Menu {
            if let pm {
                ForEach(PlayMode.allCases, id: \.self) { candidate in
                    menuCheckButton(candidate.displayName,
                                    selected: pm.playMode == candidate) {
                        pm.setPlayMode(candidate)
                    }
                }
            }
        } label: {
            transportLabel(icon: mode.symbolName, size: size, width: width,
                           height: height, active: mode != .sequence)
        }
        .buttonStyle(CodaPressableButtonStyle())
        .disabled(pm == nil)
        .accessibilityLabel("连播模式 \(mode.displayName)")
        .accessibilityIdentifier("player_play_mode")
    }

    // MARK: - Coda volumeControl 原样（spacing 12、speaker.fill 13、
    // IOSSystemVolumeSlider 带电平图标、白 0.6）

    private func volumeControl(rowHeight: CGFloat, trackHeight: CGFloat)
        -> some View {
        HStack(spacing: 12) { // Theme.Spacing.control
            Image(systemName: "speaker.fill").font(.system(size: 13))
            SystemVolumeSlider(trackHeight: trackHeight)
                .frame(height: rowHeight)
        }
        .foregroundStyle(.white.opacity(0.6))
        .frame(height: rowHeight)
    }

    // MARK: - Coda portraitUtilityBar 原样（左输出设备、右三图标
    // spacing 8、iPadPanelButton 20 medium/44/选中白 1 未选 0.65/
    // 选中底白 0.16 圆角 10 padding 3；评论→本章小结、队列→目录、
    // 歌词→文稿切换封面/文稿）

    private var utilityBar: some View {
        HStack(spacing: 0) {
            deviceButton
                .layoutPriority(-1)
            Spacer(minLength: 12)
            HStack(spacing: 8) { // Theme.Spacing.small
                panelButton("text.bubble", label: "本章小结",
                            identifier: "player_summary", selected: false) {
                    activeSheet = .summary
                }
                panelButton("list.bullet", label: "目录",
                            identifier: "player_chapters", selected: false) {
                    activeSheet = .chapters
                }
                panelButton("quote.bubble", label: "文稿",
                            identifier: "player_transcript",
                            selected: showsTranscript) {
                    showsTranscript.toggle()
                    if showsTranscript { autoGenerateTranscriptIfDownloaded() }
                }
                .accessibilityValue(showsTranscript ? "已显示" : "已收起")
                .accessibilityHint("切换文稿与大封面")
            }
            .fixedSize(horizontal: true, vertical: false)
        }
    }

    private func panelButton(_ icon: String, label: String,
                             identifier: String, selected: Bool,
                             action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(.white.opacity(selected ? 1 : 0.65))
                .frame(width: 44, height: 44)
                .background {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(.white.opacity(selected ? 0.16 : 0))
                        .padding(3)
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(CodaPressableButtonStyle())
        .animation(reducePlayerMotion ? nil : .easeInOut(duration: 0.2),
                   value: selected)
        .accessibilityLabel(label)
        .accessibilityIdentifier(identifier)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    /// Coda CurrentPlaybackDeviceButton 原样数值（图标 19 medium、宽 24、
    /// 名 13 medium、白 0.85、spacing 8、横 padding 8、min 44×44），
    /// 路由选择照 Coda AnchoredAirPlayPicker，用透明按钮覆盖整块设备标签。
    private var deviceButton: some View {
        HStack(spacing: 8) {
            Image(systemName: routeSymbol)
                .frame(width: 24)
                .font(.system(size: 19, weight: .medium))
            Text(routeName)
                .font(.system(size: 13, weight: .medium))
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .foregroundStyle(.white.opacity(0.85))
        .padding(.horizontal, 8)
        .frame(minWidth: 44, minHeight: 44)
        .accessibilityHidden(true)
        .overlay { RoutePickerButton(accessibilityName: "输出设备 \(routeName)") }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("输出设备 \(routeName)")
        .accessibilityIdentifier("player_route")
    }

    private func updateRoute() {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        var seen = Set<String>()
        let names = outputs.map { output in
            output.portType == .builtInSpeaker || output.portType == .builtInReceiver
                ? UIDevice.current.model : output.portName
        }.filter { !$0.isEmpty && seen.insert($0).inserted }
        routeName = names.isEmpty ? UIDevice.current.model : names.joined(separator: "、")
        routeSymbol = outputs.first.map(Self.outputSymbol(for:))
            ?? (UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone")
    }

    // Coda CurrentPlaybackDeviceButton.symbol(for:)：图标跟随实际输出设备。
    private static func outputSymbol(for output: AVAudioSessionPortDescription) -> String {
        let name = output.portName.lowercased().filter { !$0.isWhitespace && $0 != "-" }
        switch output.portType {
        case .builtInSpeaker, .builtInReceiver:
            return UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
        case .bluetoothA2DP, .bluetoothHFP, .bluetoothLE:
            if name.contains("airpodsmax") { return "airpodsmax" }
            if name.contains("airpodspro") { return "airpodspro" }
            if name.contains("airpods") { return "airpods" }
            return "headphones"
        case .headphones, .headsetMic:
            return "headphones"
        case .airPlay:
            if name.contains("homepodmini") { return "homepodmini" }
            if name.contains("homepod") { return "homepod" }
            if name.contains("appletv") { return "appletv" }
            if name.contains("macbook") { return "laptopcomputer" }
            if name.contains("mac") { return "desktopcomputer" }
            return "hifispeaker"
        case .HDMI, .displayPort:
            return "display"
        default:
            return "hifispeaker"
        }
    }

    private func errorBanner(_ playbackError: String) -> some View {
        VStack(spacing: 6) {
            Text("第 \((pm?.currentChapterIdx ?? 0) + 1) 章播放失败 · \(playbackError)")
                .font(.caption)
                .foregroundStyle(.red)
                .multilineTextAlignment(.center)
            HStack {
                Button("重试") { pm?.retryCurrentChapter() }
                if let pm, pm.currentChapterIdx + 1 < pm.currentChapters.count {
                    Button("跳过本章") { pm.nextChapter() }
                }
            }
            .font(.caption.bold())
            .buttonStyle(.bordered)
        }
    }

    // MARK: - Sheets

    @ViewBuilder
    private func sheetContent(_ sheet: PlayerSheet) -> some View {
        if let pm {
            switch sheet {
            case .chapters:
                ChapterListSheet(
                    chapters: pm.currentChapters,
                    currentIdx: pm.currentChapterIdx,
                    completed: ListeningLibrary.shared.completed(bookKey)
                ) { idx in pm.playChapter(at: idx) }
            case .settings:
                PlayerSettingsSheet(
                    introSec: pm.introSkipSeconds, outroSec: pm.outroSkipSeconds,
                    onIntroChange: { sec in pm.setIntroSkip(sec) },
                    onOutroChange: { sec in pm.setOutroSkip(sec) }
                ).id(pm.currentAlbum?.listeningKey)
            case .summary:
                ChapterSummarySheet(
                    bookTitle: pm.currentAlbumTitle,
                    chapterTitle: pm.currentChapterTitle,
                    summaryKey: transcriptKey,
                    sentences: currentChapter.flatMap { chapter in
                        pm.currentAlbum.flatMap {
                            ChapterTranscriptManager.shared.document(
                                album: $0, chapter: chapter)?.sentences
                        }
                    },
                    positionMs: pm.currentPositionMs)
            case .detail:
                if let album = pm.currentAlbum {
                    NavigationStack {
                        AlbumScreen(album: album)
                            .toolbar {
                                ToolbarItem(placement: .topBarTrailing) {
                                    Button("完成") { activeSheet = nil }
                                }
                            }
                    }
                }
            }
        } else {
            ContentUnavailableView("播放器未就绪",
                                   systemImage: "exclamationmark.triangle",
                                   description: Text("诊断信息：播放管理器为空，请截图反馈"))
        }
    }

    // MARK: - 定时菜单辅助

    private func timerStatusText(_ pm: PlaybackManager) -> String {
        switch pm.sleepConfig.mode {
        case .off: return "定时未开启"
        case .endOfChapter: return "听完 \(pm.sleepConfig.chapters) 章后停止"
        case .countdown, .scheduledTime:
            if let deadline = pm.sleepDeadline {
                let f = DateFormatter()
                f.dateFormat = "HH:mm"
                return "将于 \(f.string(from: deadline)) 停止"
            }
            return "定时已开启"
        }
    }

    private func applyTimer(_ pm: PlaybackManager, mode: SleepTimerMode,
                            chapters: Int? = nil, minutes: Int? = nil,
                            minuteOfDay: Int? = nil) {
        var config = pm.sleepConfig
        config.mode = mode
        if let chapters { config.chapters = chapters }
        if let minutes { config.minutes = minutes }
        if let minuteOfDay { config.minuteOfDay = minuteOfDay }
        pm.applySleepTimer(config: config)
    }

    private func menuCheckButton(_ title: String, selected: Bool,
                                 action: @escaping () -> Void) -> some View {
        Button(action: action) {
            if selected {
                Label(title, systemImage: "checkmark")
            } else {
                Text(title)
            }
        }
    }

    // MARK: - 书架星星

    private var favoriteKey: String {
        "\(pm?.currentAlbum?.source ?? "")|\(pm?.currentAlbum?.albumId ?? 0)"
    }

    private func refreshFavorite() async {
        guard let album = pm?.currentAlbum,
              let repo = container?.albumRepository else { return }
        isFavorite = await repo.isFavorite(src: album.source,
                                           albumId: album.albumId)
    }

    private func toggleFavorite() {
        guard let album = pm?.currentAlbum,
              let repo = container?.albumRepository else { return }
        Task {
            if isFavorite {
                await repo.removeFavorite(src: album.source,
                                          albumId: album.albumId,
                                          detailPath: album.detailPath)
            } else {
                await repo.addFavorite(album: album)
            }
            isFavorite = await repo.isFavorite(src: album.source,
                                               albumId: album.albumId)
        }
    }
}

/// Coda PortraitArtworkFrameKey / PortraitControlsHeightKey 原样。
private struct PortraitArtworkFrameKey: PreferenceKey {
    static let defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if next.width > 0, next.height > 0 { value = next }
    }
}

private struct PortraitControlsHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// Coda LyricPressButtonStyle 原样（flush 列无横 gutter，背景横 padding 0）。
private struct LyricPressButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(.white.opacity(configuration.isPressed ? 0.12 : 0))
                    .padding(.vertical, -8)
                    .allowsHitTesting(false)
            }
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.96 : 1)
            .animation(reduceMotion ? nil
                       : .easeOut(duration: configuration.isPressed
                                  ? 0.10 : 0.38),
                       value: configuration.isPressed)
    }
}

/// Coda NowPlayingScrubber + PlayerSlider/PlayerSliderRail 原样数值：
/// VStack spacing 5、滑杆高 24、轨白 0.25、拖动钮 13（阴影 0.3/2/1，
/// 钮尺寸 spring response 0.24 damping 0.72）、时间 caption 等宽白 0.55、
/// 剩余带 − 号。隔离 1Hz 刷新只重绘本区。
private struct PlayerScrubberSection: View {
    let pm: PlaybackManager
    let trackHeight: CGFloat
    @State private var dragging = false
    @State private var dragFraction: Double = 0

    private var fraction: Double {
        if dragging { return dragFraction }
        guard pm.durationMs > 0 else { return 0 }
        return min(1, max(0, Double(pm.currentPositionMs)
                          / Double(pm.durationMs)))
    }

    var body: some View {
        VStack(spacing: 5) {
            GeometryReader { geo in
                let w = geo.size.width
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(.white.opacity(NowPlayingSliderStyle.trackOpacity))
                        .frame(width: w, height: trackHeight)
                    Capsule()
                        .fill(.white)
                        .frame(width: w * fraction, height: trackHeight)
                        .opacity(fraction > 0 ? 1 : 0)
                    Circle()
                        .fill(.white)
                        .frame(width: NowPlayingSliderStyle
                            .draggingThumbDiameter,
                               height: NowPlayingSliderStyle
                            .draggingThumbDiameter)
                        .shadow(color: .black.opacity(
                            NowPlayingSliderStyle.thumbShadowOpacity),
                                radius: NowPlayingSliderStyle.thumbShadowRadius,
                                y: NowPlayingSliderStyle.thumbShadowOffset)
                        .offset(x: w * fraction
                                - NowPlayingSliderStyle
                            .draggingThumbDiameter / 2)
                        .opacity(dragging ? 1 : 0)
                }
                .frame(maxHeight: .infinity, alignment: .center)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { g in
                            guard CGRect(origin: .zero, size: geo.size)
                                .contains(g.startLocation) || dragging
                            else { return }
                            dragging = true
                            dragFraction = min(1, max(0, g.location.x / w))
                        }
                        .onEnded { g in
                            guard dragging else { return }
                            let final = min(1, max(0, g.location.x / w))
                            dragFraction = final
                            dragging = false
                            pm.seek(to: Int64(Double(pm.durationMs) * final))
                        })
            }
            .frame(height: 24)
            HStack {
                Text(formatMs(displayedPositionMs))
                    .accessibilityIdentifier("player_time_label")
                Spacer()
                Text("−" + formatMs(max(0, pm.durationMs
                                        - displayedPositionMs)))
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.white.opacity(0.55))
        }
    }

    private var displayedPositionMs: Int64 {
        dragging ? Int64(Double(pm.durationMs) * dragFraction)
            : pm.currentPositionMs
    }

    private func formatMs(_ ms: Int64) -> String {
        let sec = ms / 1000
        return String(format: "%02d:%02d", sec / 60, sec % 60)
    }
}
/// Coda IOSSystemVolumeSlider 原样移植（AGPL-3.0）：HStack spacing 12，
/// MPVolumeView 拥有滑块本体与手势，轨道图透明、自绘 rail（轨高随
/// ControlMetrics.trackHeight），钮常态隐藏、按压显 13pt 白钮；
/// 右侧 PlayerVolumeIcon 电平图标（15pt、宽 22）。
private struct SystemVolumeSlider: View {
    var trackHeight: CGFloat = NowPlayingSliderStyle.trackHeight
    @State private var volumeFraction =
        Double(AVAudioSession.sharedInstance().outputVolume)

    var body: some View {
        HStack(spacing: 12) { // Theme.Spacing.control
            SystemVolumeBridge(trackHeight: trackHeight)
                .frame(maxWidth: .infinity)
                .layoutPriority(1)
            volumeIcon
        }
        .onReceive(NotificationCenter.default.publisher(
            for: AVAudioSession.routeChangeNotification)) { _ in
            volumeFraction = Double(
                AVAudioSession.sharedInstance().outputVolume)
        }
        .task {
            // 电平图标跟随系统音量（硬件键/控制中心），0.25s 采样足够。
            while !Task.isCancelled {
                volumeFraction = Double(
                    AVAudioSession.sharedInstance().outputVolume)
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    /// Coda PlayerVolumeIcon 原样。
    private var volumeIcon: some View {
        let symbol: String = switch volumeFraction {
        case ...0.001: "speaker.slash.fill"
        case ..<0.35: "speaker.wave.1.fill"
        case ..<0.7: "speaker.wave.2.fill"
        default: "speaker.wave.3.fill"
        }
        return Image(systemName: symbol)
            .font(.system(size: 15))
            .frame(width: 22)
            .accessibilityHidden(true)
    }
}

private struct SystemVolumeBridge: UIViewRepresentable {
    let trackHeight: CGFloat
    func makeUIView(context: Context) -> CompactVolumeView {
        CompactVolumeView(trackHeight: trackHeight)
    }
    func updateUIView(_ uiView: CompactVolumeView, context: Context) {
        uiView.applyStyle(trackHeight: trackHeight)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: CompactVolumeView,
                      context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 200, height: proposal.height ?? 32)
    }

    final class CompactVolumeView: MPVolumeView {
        private static let thumbInset: CGFloat = 3
        private static var thumbWidth: CGFloat { 13 + thumbInset * 2 }
        private let rail = UIView()
        private let trackLayer = CALayer()
        private let fillLayer = CALayer()
        private weak var trackedSlider: UISlider?
        private var volumeObservation: NSKeyValueObservation?
        private var lastSliderChange = Date.distantPast

        private var trackHeight: CGFloat
        private var styledTrackHeight: CGFloat?

        init(trackHeight: CGFloat) {
            self.trackHeight = trackHeight
            super.init(frame: CGRect(x: 0, y: 0, width: 200, height: 44))
            backgroundColor = .clear
            showsRouteButton = false
            showsVolumeSlider = true
            rail.isUserInteractionEnabled = false
            rail.backgroundColor = .clear
            trackLayer.backgroundColor = UIColor.white
                .withAlphaComponent(0.25).cgColor
            fillLayer.backgroundColor = UIColor.white.cgColor
            rail.layer.addSublayer(trackLayer)
            rail.layer.addSublayer(fillLayer)
            addSubview(rail)
            applyStyle(trackHeight: trackHeight)
            volumeObservation = AVAudioSession.sharedInstance()
                .observe(\.outputVolume, options: [.new]) { [weak self] _, _ in
                    DispatchQueue.main.async { self?.updateRail() }
                }
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func volumeSliderRect(forBounds bounds: CGRect) -> CGRect {
            bounds.insetBy(dx: -Self.thumbWidth / 2, dy: 0)
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            sendSubviewToBack(rail)
            rail.frame = bounds
            if let slider = volumeSlider, slider !== trackedSlider {
                trackedSlider = slider
                slider.addTarget(self, action: #selector(sliderValueChanged),
                                 for: .valueChanged)
                slider.accessibilityLabel = "音量"
            }
            updateRail()
        }

        func applyStyle(trackHeight: CGFloat) {
            let height = max(1, trackHeight)
            guard styledTrackHeight != height else { return }
            styledTrackHeight = height
            self.trackHeight = height
            let clearTrack = Self.clearTrackImage()
            let thumb = Self.thumbImage(visible: true)
            let hiddenThumb = Self.thumbImage(visible: false)
            for state: UIControl.State in [.normal, .highlighted, .disabled] {
                setMinimumVolumeSliderImage(clearTrack, for: state)
                setMaximumVolumeSliderImage(clearTrack, for: state)
                setVolumeThumbImage(state == .highlighted ? thumb : hiddenThumb,
                                    for: state)
            }
            volumeSlider?.accessibilityLabel = "音量"
            setNeedsLayout()
        }

        private var volumeSlider: UISlider? {
            subviews.compactMap { $0 as? UISlider }.first
        }

        @objc private func sliderValueChanged() {
            lastSliderChange = Date()
            updateRail()
        }

        private func updateRail() {
            let width = bounds.width
            let height = min(trackHeight, bounds.height)
            let y = (bounds.height - height) / 2
            let value: Float
            if let slider = volumeSlider,
               slider.isTracking || Date().timeIntervalSince(lastSliderChange) < 0.5 {
                let span = slider.maximumValue - slider.minimumValue
                value = span > 0 ? (slider.value - slider.minimumValue) / span : 0
            } else {
                value = AVAudioSession.sharedInstance().outputVolume
            }
            let fraction = CGFloat(value.isFinite ? min(max(value, 0), 1) : 0)
            let filled = fillEnd(fraction: fraction, width: width)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            trackLayer.frame = CGRect(x: 0, y: y, width: width, height: height)
            trackLayer.cornerRadius = height / 2
            fillLayer.frame = CGRect(x: 0, y: y, width: filled, height: height)
            fillLayer.cornerRadius = min(filled, height) / 2
            fillLayer.isHidden = fraction <= 0 || filled <= 0
            CATransaction.commit()
        }

        private func fillEnd(fraction: CGFloat, width: CGFloat) -> CGFloat {
            guard let slider = volumeSlider, slider.bounds.width > 0
            else { return width * fraction }
            let span = slider.maximumValue - slider.minimumValue
            let value = slider.minimumValue + Float(fraction) * span
            let thumb = slider.thumbRect(forBounds: slider.bounds,
                                         trackRect: slider.trackRect(
                                            forBounds: slider.bounds),
                                         value: value)
            let centre = slider.convert(
                CGPoint(x: thumb.midX, y: thumb.midY), to: self).x
            return min(max(centre, 0), width)
        }

        private static func clearTrackImage() -> UIImage {
            UIGraphicsImageRenderer(size: CGSize(width: 3, height: 1)).image { _ in }
                .resizableImage(withCapInsets: UIEdgeInsets(top: 0, left: 1, bottom: 0, right: 1))
        }

        private static func thumbImage(visible: Bool) -> UIImage {
            let diameter: CGFloat = 13
            let inset = thumbInset
            let size = CGSize(width: diameter + inset * 2,
                              height: diameter + inset * 2)
            return UIGraphicsImageRenderer(size: size).image { renderer in
                guard visible else { return }
                renderer.cgContext.setShadow(
                    offset: CGSize(width: 0, height: 1), blur: 2,
                    color: UIColor.black.withAlphaComponent(0.3).cgColor)
                UIColor.white.setFill()
                UIBezierPath(ovalIn: CGRect(x: inset, y: inset,
                                            width: diameter, height: diameter)).fill()
            }
        }
    }
}

/// Coda AnchoredAirPlayPicker：全标签可点、能力检测、系统选择器回退及退出清理。
private struct RoutePickerButton: UIViewRepresentable {
    let accessibilityName: String

    final class PickerView: UIView {
        let button = UIButton(type: .custom)
        let anchor = UIView()
        let fallback = AVRoutePickerView()

        override init(frame: CGRect) {
            super.init(frame: frame)
            overrideUserInterfaceStyle = .dark
            anchor.isUserInteractionEnabled = false
            fallback.tintColor = .clear
            fallback.activeTintColor = .clear
            fallback.prioritizesVideoDevices = false
            fallback.isUserInteractionEnabled = false
            fallback.accessibilityElementsHidden = true
            addSubview(fallback)
            addSubview(anchor)
            addSubview(button)
            button.accessibilityIdentifier = "iPadAirPlayButton"
            button.accessibilityValue = "已收起"
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func layoutSubviews() {
            super.layoutSubviews()
            fallback.frame = bounds
            button.frame = bounds
            // Point at the icon rather than the centre of the device-name label.
            anchor.frame = CGRect(x: 0, y: 0, width: min(44, bounds.width), height: bounds.height)
        }
    }

    final class Coordinator: NSObject, AVRoutePickerViewDelegate {
        private var controls: NSObject?
        weak var picker: PickerView?

        @objc func showPicker(_ sender: UIButton) {
            guard controls == nil, let picker, picker.window != nil else { return }
            guard let controlsType = NSClassFromString("MPMediaControls") as? NSObject.Type else {
                showFallback(in: picker)
                return
            }
            let controls = controlsType.init()
            let selectors = ["setSourceView:", "setPreferredWidth:", "setDismissHandler:", "present", "dismiss"]
            guard selectors.allSatisfy({ controls.responds(to: NSSelectorFromString($0)) }) else {
                showFallback(in: picker)
                return
            }
            picker.layoutIfNeeded()
            controls.setValue(picker.anchor, forKey: "sourceView")
            controls.setValue(294.0, forKey: "preferredWidth")
            let dismiss: @convention(block) () -> Void = { [weak self] in
                DispatchQueue.main.async {
                    self?.controls = nil
                    self?.picker?.button.accessibilityValue = "已收起"
                }
            }
            controls.setValue(dismiss, forKey: "dismissHandler")
            self.controls = controls
            controls.perform(NSSelectorFromString("present"))
            picker.button.accessibilityValue = "已展开"
        }

        private func showFallback(in picker: PickerView) {
            picker.fallback.subviews.compactMap { $0 as? UIButton }.first?
                .sendActions(for: .touchUpInside)
        }

        func routePickerViewWillBeginPresentingRoutes(_ routePickerView: AVRoutePickerView) {
            picker?.button.accessibilityValue = "已展开"
        }

        func routePickerViewDidEndPresentingRoutes(_ routePickerView: AVRoutePickerView) {
            picker?.button.accessibilityValue = "已收起"
        }

        func dismiss() {
            controls?.perform(NSSelectorFromString("dismiss"))
            controls = nil
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIView(context: Context) -> PickerView {
        let view = PickerView()
        context.coordinator.picker = view
        view.fallback.delegate = context.coordinator
        view.button.addTarget(context.coordinator, action: #selector(Coordinator.showPicker(_:)), for: .touchUpInside)
        return view
    }
    func updateUIView(_ view: PickerView, context: Context) {
        view.button.accessibilityLabel = accessibilityName
    }
    static func dismantleUIView(_ view: PickerView, coordinator: Coordinator) {
        coordinator.dismiss()
    }
}

// 与 Coda 仍存在的差异及原因：
// 1. 背景：Coda NowPlayingFluidBackground 是 Metal 流体+音频频谱驱动，
//    依赖其 PlayerService 频谱管线与 ArtworkColors 提取；橘听无频谱管线，
//    保留封面高斯模糊+深色遮罩全屏铺满（视觉骨架一致，无流体动画）。
// 2. 动效封面（MotionCover）：Coda 专属动态封面服务，橘听无数据源，不移植。
// 3. 歌词逐字：Coda 有逐字时间戳原生绘制 alpha 渐显；橘听文稿只有句级
//    时间戳，卡拉OK按句内插已读字数（白色填充推进），长段按标点细切分显示。
// 4. 歌词浏览/跟随：级联已简化移植（逐行延迟 spring+滞后位移，
//    delayStep 0.05、lineChange spring 照 LyricScrollMovement/Spring）；
//    浏览态检测（isBrowsing opacity 0.72、去 blur）未移植。
// 5. 控制区自动隐藏：照 Coda 3 秒收起/点空白切换/分层 offset 与延迟；
//    未移植 NowPlayingControlsTouchObserver 的触摸中防收起（橘听控制区
//    交互都会经 isPlaying/页面变化重置计时，拖动进度中不收起靠
//    scrubber 自身状态，极端长按拖动 >3s 可能收起，点空白可唤回）。
// 6. 呈现：Coda 为 zoom/sheet 呈现带系统下滑手势；橘听 fullScreenCover
//    无系统手势，把手点按收起（尺寸/位置照 Coda NowPlayingPresentation）。
// 7. 音质胶囊→倍速胶囊、随机→月亮睡眠定时、评论/队列/歌词→
//    本章小结/目录/文稿、收藏→书架星星、专辑→书籍详情：数据绑定替换，
//    尺寸/位置/动画不变。连播菜单含列表循环（PlayMode.repeatAll）。
