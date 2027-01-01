import AVFoundation
import MediaPlayer
import SwiftUI
import UIKit

/// 播放页（v1.3.0，参照 Coda NowPlayingView 竖屏骨架改造，AGPL-3.0）：
/// 封面高斯模糊全屏背景 + 深色遮罩；封面页（大封面居中、书名章节在封面
/// 下方、星星/…在右）与文稿页（左上小封面+书名+第X章章节名+星星+…、
/// 中间文稿三行）两状态，同一棵视图树内 matchedGeometryEffect 让封面
/// 在大/小之间旅行（Coda portraitSharedArtwork 同思路），暂停时大封面
/// 微缩（Coda pausedInset）。点小封面收起播放页缩回迷你条、回原页续播。
/// 进度条中间倍速胶囊；控制行月亮睡眠定时/上一章/播放/下一章/连播模式；
/// 音量条（MPVolumeView，参照 Coda IOSSystemVolumeSlider）+ iPhone 输出；
/// 底行三图标本章小结/目录/文稿（文稿切换封面/文稿两状态，开启高亮）。
struct PlayerScreen: View {
    @Environment(\.appContainer) private var container
    @Environment(\.dismiss) private var dismiss
    @Namespace private var coverNamespace

    enum PlayerSheet: Identifiable, Equatable {
        case chapters, settings, summary, detail
        var id: Self { self }
    }

    @State private var activeSheet: PlayerSheet?
    @State private var isFavorite = false
    /// false=封面页，true=文稿页。
    @State private var showTranscriptPage = false
    @State private var recordedError: String?
    @State private var menuMessage: String?
    /// 自动下载后续章（v1.3.0 从设置页迁入播放页…菜单，设置页不重复）。
    @AppStorage(AutoDownloadSettings.enabledKey) private var autoDownloadNext = false
    @AppStorage(AutoDownloadSettings.countKey) private var autoDownloadCount = 5
    /// 全屏下滑收起跟手位移（只挂顶部把手区，防与文稿滚动/滑杆打架）。
    @State private var dragOffset: CGFloat = 0
    @State private var routeName = "iPhone"

    private var pm: PlaybackManager? { container?.playbackManager }
    private var bookKey: String { pm?.currentAlbum?.listeningKey ?? "" }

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
        // 全屏布局（GPT 审查 P0）：根部不再用安全区内的 GeometryReader
        // 定尺寸+clipped——那会把背景的 ignoresSafeArea 扩展裁回安全区，
        // 造成上下白边、底行被切。改为背景层单独 ignoresSafeArea 铺满
        // 状态栏到 home indicator，前景 VStack 留在安全区内自然布局，
        // 底行完整可见。忽略安全区后 geo.safeAreaInsets 归零（Gemini
        // 员工确认），故前景不读 insets、靠系统安全区定位。
        ZStack {
            GeometryReader { geo in
                blurredBackground(size: geo.size)
            }
            .ignoresSafeArea()
            VStack(spacing: 0) {
                dragHandle
                if showTranscriptPage {
                    transcriptHeader
                    transcriptBody
                        .frame(maxHeight: .infinity)
                        .transition(.opacity)
                } else {
                    coverPage(availableSize: UIScreen.main.bounds.size)
                        .frame(maxHeight: .infinity)
                        .transition(.opacity)
                }
                if let playbackError = pm?.playbackError {
                    errorBanner(playbackError)
                } else if pm?.isChapterLoading == true {
                    Text("加载中…")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.75))
                        .padding(.bottom, 4)
                }
                if let pm {
                    PlayerProgressSection(pm: pm, speedMenu: speedCapsule)
                }
                controlRow
                volumeRow
                bottomRow
            }
            .padding(.horizontal, 24)
            .padding(.top, 2)
            .padding(.bottom, 6)
            .offset(y: dragOffset)
        }
        .foregroundStyle(.white)
        .preferredColorScheme(.dark)
        .animation(.smooth(duration: 0.38), value: showTranscriptPage) // Coda PortraitPageMotion: artwork .30 / header .40
        .animation(.easeInOut(duration: 0.3), value: pm?.isPlaying ?? false) // Coda NowPlayingPortraitArtwork
        .onChange(of: pm?.playbackError) { _, err in
            guard let err, err != recordedError else { return }
            recordedError = err
            let code = err.contains("付费") || err.contains("VIP") ? "PAID"
                : err.contains("网络") || err.contains("连接") ? "NETWORK" : "PLAYBACK"
            UsageTracker.shared.recordPlayFailure(code)
        }
        .sheet(item: $activeSheet) { sheet in
            sheetContent(sheet)
        }
        .alert("提示", isPresented: Binding(
            get: { menuMessage != nil },
            set: { if !$0 { menuMessage = nil } })) {
            Button("好", role: .cancel) { menuMessage = nil }
        } message: {
            Text(menuMessage ?? "")
        }
        .task(id: favoriteKey) { await refreshFavorite() }
        .onAppear {
            routeName = AVAudioSession.sharedInstance().currentRoute
                .outputs.first?.portName ?? "iPhone"
            Task { await refreshFavorite() }
            autoGenerateTranscriptIfDownloaded()
        }
        .onReceive(NotificationCenter.default.publisher(
            for: AVAudioSession.routeChangeNotification)) { _ in
            routeName = AVAudioSession.sharedInstance().currentRoute
                .outputs.first?.portName ?? "iPhone"
        }
        .onChange(of: transcriptKey) { _, _ in
            autoGenerateTranscriptIfDownloaded()
        }
    }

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

    /// 顶部拖拽横条（照 Coda）：点按或下滑收起；手势只挂把手区。
    private var dragHandle: some View {
        Capsule()
            .fill(.white.opacity(0.45))
            .frame(width: 44, height: 5)
            .frame(maxWidth: .infinity)
            .frame(height: 26)
            .contentShape(Rectangle())
            .onTapGesture { dismiss() }
            .gesture(
                DragGesture(minimumDistance: 4)
                    .onChanged { value in
                        dragOffset = max(0, value.translation.height)
                    }
                    .onEnded { value in
                        if value.translation.height > 110
                            || value.predictedEndTranslation.height > 220 {
                            dismiss()
                        } else {
                            withAnimation(.spring(response: 0.32,
                                                  dampingFraction: 0.85)) {
                                dragOffset = 0
                            }
                        }
                    })
            .accessibilityLabel("收起播放页")
            .accessibilityIdentifier("player_collapse")
    }

    // MARK: - 背景（参照 Coda NowPlayingFluidBackground 的封面模糊思路，
    // 本地用静态高斯模糊+深色遮罩保文字可读，不跑流体动画省电）

    private func blurredBackground(size: CGSize) -> some View {
        // v1.3.1 真机溢出修复：背景封面必须有确定尺寸。size:nil 时
        // aspectRatio(.fill) 的真实封面图会以固有尺寸撑大 ZStack，
        // 前景 VStack 被居中到超宽容器里整体右移（种子无封面时不复现）。
        // 给 CoverImage 传 max(宽,高) 的方形尺寸再裁到屏幕矩形。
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

    // MARK: - 封面页

    private func coverPage(availableSize: CGSize) -> some View {
        // 封面尺寸按屏宽封顶：水平边距 24×2 内不溢出。
        let coverSize = min(320, availableSize.width - 48,
                            max(180, availableSize.height * 0.33))
        return VStack(spacing: 0) {
            Spacer(minLength: 8)
            CoverImage(url: pm?.coverUrl, size: coverSize,
                       source: pm?.currentAlbum?.source)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .shadow(color: .black.opacity((pm?.isPlaying ?? false) ? 0.34 : 0.18),
                        radius: (pm?.isPlaying ?? false) ? 26 : 14,
                        y: (pm?.isPlaying ?? false) ? 15 : 8)
                .scaleEffect((pm?.isPlaying ?? false) ? 1 : 0.93)
                .matchedGeometryEffect(id: "player_cover", in: coverNamespace)
            Spacer(minLength: 16)
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(pm?.currentAlbumTitle ?? "")
                        .font(.title3.weight(.semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Text(chapterLine)
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.68))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                starButton
                moreMenu
            }
            Spacer(minLength: 8)
        }
    }

    private var chapterLine: String {
        guard let pm else { return "" }
        let title = pm.currentChapterTitle
        return title.isEmpty
            ? "第 \(pm.currentChapterIdx + 1) 章"
            : "第 \(pm.currentChapterIdx + 1) 章 · \(title)"
    }

    /// 星星（播放页内）：不在书架白色描边、在书架白色实心，不用蓝爱心。
    private var starButton: some View {
        Button { toggleFavorite() } label: {
            Image(systemName: isFavorite ? "star.fill" : "star")
                .font(.title3)
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(isFavorite ? "移出书架" : "加入书架")
        .accessibilityIdentifier("player_star")
    }

    // MARK: - 文稿页

    private var transcriptHeader: some View {
        HStack(spacing: 12) {
            // 点小封面收起播放页、缩回迷你条回原页继续播放。
            Button { dismiss() } label: {
                CoverImage(url: pm?.coverUrl, size: 64,
                           source: pm?.currentAlbum?.source)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .shadow(color: .black.opacity(0.35), radius: 8, y: 3)
                    .matchedGeometryEffect(id: "player_cover", in: coverNamespace)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("收起播放页")
            .accessibilityIdentifier("player_collapse_cover")
            VStack(alignment: .leading, spacing: 2) {
                Text(pm?.currentAlbumTitle ?? "")
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text(chapterLine)
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.68))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            starButton
            moreMenu
        }
        .padding(.top, 6)
    }

    @ViewBuilder
    private var transcriptBody: some View {
        if let pm, let album = pm.currentAlbum, let chapter = currentChapter {
            let manager = ChapterTranscriptManager.shared
            if let document = manager.document(album: album, chapter: chapter) {
                threeLineSentences(document: document, pm: pm)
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

    /// 文稿歌词式（参照 Coda AppleMusicLyricsColumn / MeloX 滚动动效思路，
    /// GPL-3.0 与本仓 AGPL 兼容；实现为本地重写）：多行可见、上下渐隐、
    /// 当前句大而亮带微光、非当前句按距离变淡微糊、长句按标点细切分
    /// 显示（时间按字数在句内分配）、换句平滑滚动、点句跳转。
    private func threeLineSentences(document: TranscriptDocument,
                                    pm: PlaybackManager) -> some View {
        let lines = Self.displayLines(document.sentences)
        let currentIndex = TranscriptLogic.sentenceIndex(
            atMs: pm.currentPositionMs, sentences: lines) ?? 0
        return VStack(spacing: 0) {
            GeometryReader { geo in
                ScrollViewReader { proxy in
                    ScrollView(showsIndicators: false) {
                        LazyVStack(alignment: .leading, spacing: 24) {
                            Color.clear.frame(height: geo.size.height * 0.38)
                            ForEach(Array(lines.enumerated()), id: \.element.id) { index, line in
                                lyricRow(line: line, index: index,
                                         currentIndex: currentIndex, pm: pm)
                            }
                            Color.clear.frame(height: geo.size.height * 0.42)
                        }
                    }
                    .mask {
                        LinearGradient(
                            stops: [
                                .init(color: .clear, location: 0),
                                .init(color: .black, location: 0.14),
                                .init(color: .black, location: 0.86),
                                .init(color: .clear, location: 1),
                            ],
                            startPoint: .top, endPoint: .bottom)
                    }
                    .onAppear {
                        proxy.scrollTo(lines[currentIndex].id, anchor: .center)
                    }
                    .onChange(of: currentIndex) { _, newIndex in
                        withAnimation(.spring(response: 0.55,
                                              dampingFraction: 0.86)) {
                            proxy.scrollTo(lines[newIndex].id, anchor: .center)
                        }
                    }
                }
            }
            HStack {
                Text("本文稿由AI生成")
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.45))
                Spacer()
                Button("重新生成") {
                    if let album = pm.currentAlbum, let chapter = currentChapter {
                        ChapterTranscriptManager.shared.regenerate(
                            album: album, chapter: chapter,
                            position: pm.currentChapterIdx)
                    }
                }
                .font(.caption2)
                .foregroundStyle(.white.opacity(0.65))
                .accessibilityIdentifier("transcript_regenerate")
            }
            .padding(.top, 6)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("transcript_card")
    }

    private func lyricRow(line: TranscriptSentence, index: Int,
                          currentIndex: Int, pm: PlaybackManager) -> some View {
        let distance = index - currentIndex
        let isCurrent = distance == 0
        let opacity: Double = isCurrent ? 1
            : distance < 0 ? 0.30
            : max(0.30, 0.58 - Double(abs(distance)) * 0.055)
        return Button { pm.seek(to: line.startMs) } label: {
            karaokeText(line: line, isCurrent: isCurrent, pm: pm)
                .font(.system(size: 26, weight: .bold))
                .foregroundStyle(.white)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .opacity(opacity)
                .scaleEffect(isCurrent ? 1 : 0.98, anchor: .leading)
                .blur(radius: isCurrent ? 0 : min(2.2, CGFloat(abs(distance)) * 0.45))
                .shadow(color: .white.opacity(isCurrent ? 0.16 : 0),
                        radius: isCurrent ? 12 : 0)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .id(line.id)
        .accessibilityIdentifier("transcript_sentence_\(line.id)")
    }

    /// 卡拉OK逐字高亮（参照喜马拉雅文稿与 AMLL/MeloX 逐字歌词思路；
    /// AMLL TTML 数据 CC0、MeloX GPL-3.0 与本仓 AGPL 兼容，实现本地重写）：
    /// 当前段按句时间戳内插已读字数，已读暖粉、未读白，整段完整折行。
    private func karaokeText(line: TranscriptSentence, isCurrent: Bool,
                             pm: PlaybackManager) -> Text {
        guard isCurrent, line.endMs > line.startMs else {
            return Text(line.text)
        }
        let progress = min(1, max(0, Double(pm.currentPositionMs - line.startMs)
                                   / Double(line.endMs - line.startMs)))
        let chars = Array(line.text)
        let readCount = Int((Double(chars.count) * progress).rounded())
        var attributed = AttributedString()
        for (idx, ch) in chars.enumerated() {
            var piece = AttributedString(String(ch))
            piece.foregroundColor = idx < readCount
                ? Color(red: 1.0, green: 0.62, blue: 0.62) : .white
            attributed += piece
        }
        return Text(attributed)
    }

    /// 长句按标点细切分显示：每片不超过约 18 字，时间按字数在原句
    /// 时间窗内单调分配（只影响显示高亮，点句跳片首）。
    /// displayLines 每秒随进度重算整章切分浪费，单条缓存按
    /// 句数+首尾时间+总字数命中（文稿不变则不重切）。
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

    /// 分段优先标点（GPT 审查 P2）：软阈值 12 字后遇标点才断，
    /// 强标点（。！？；）8 字即可断；无标点长串 26 字兜底硬切，
    /// 避免旧版 20 字硬切落在语义中间、切分过密连续滚动。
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
        // 尾片太短并入前片，避免一行两三个字。
        if pieces.count > 1, let last = pieces.last, last.count < 6 {
            pieces[pieces.count - 2] += last
            pieces.removeLast()
        }
        return pieces.map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// 无文稿但实时字幕开着：歌词式多行呈现最近识别结果。
    private func liveSubtitleLines(pm: PlaybackManager) -> some View {
        let engine = pm.subtitles
        let history = engine.lines.suffix(6).map(\.text)
        let current = engine.partial.isEmpty
            ? (engine.statusText ?? "正在识别…") : engine.partial
        return VStack(alignment: .leading, spacing: 24) {
            Spacer()
            ForEach(Array(history.enumerated()), id: \.offset) { idx, text in
                Text(text)
                    .font(.system(size: 26, weight: .bold))
                    .foregroundStyle(.white.opacity(
                        0.30 + 0.28 * Double(idx + 1) / Double(max(1, history.count))))
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Text(current)
                .font(.system(size: 26, weight: .bold))
                .foregroundStyle(.white)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .shadow(color: .white.opacity(0.16), radius: 12)
            Spacer()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .mask {
            LinearGradient(
                stops: [
                    .init(color: .clear, location: 0),
                    .init(color: .black, location: 0.14),
                    .init(color: .black, location: 0.86),
                    .init(color: .clear, location: 1),
                ],
                startPoint: .top, endPoint: .bottom)
        }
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
                Text("整章转成文稿，当前句高亮跟随，点哪句跳到哪听。在线章会先下载本章音频（播放中排队，不抢流量）。")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.75))
                    .multilineTextAlignment(.center)
                generateButton(album: album, chapter: chapter, pm: pm)
            }
            Spacer()
        }
        .padding(.horizontal, 8)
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
    }

    // MARK: - …菜单

    private var moreMenu: some View {
        Menu {
            Button {
                activeSheet = .detail
            } label: {
                Label("书籍详情", systemImage: "book")
            }
            Button {
                downloadCurrentChapter()
            } label: {
                Label("下载本章", systemImage: "arrow.down.circle")
            }
            Button {
                downloadNextChapters()
            } label: {
                Label("下载后续 10 章", systemImage: "arrow.down.circle.dotted")
            }
            Toggle(isOn: $autoDownloadNext) {
                Label("自动下载后续章", systemImage: "arrow.down.circle.dotted")
            }
            Menu {
                Picker("自动下载章数", selection: $autoDownloadCount) {
                    ForEach(AutoDownloadSettings.allowedCounts, id: \.self) { count in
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
            Button {
                activeSheet = .settings
            } label: {
                Label("片头片尾跳过", systemImage: "forward.end.alt")
            }
            Button {
                toggleSubtitles()
            } label: {
                Label((pm?.subtitles.isEnabled ?? false) ? "关闭实时字幕" : "开启实时字幕",
                      systemImage: "captions.bubble")
            }
            ShareLink(item: shareText) {
                Label("分享", systemImage: "square.and.arrow.up")
            }
            if isFavorite {
                Button(role: .destructive) {
                    toggleFavorite()
                } label: {
                    Label("移出书架", systemImage: "star.slash")
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("更多")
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
        if enable { showTranscriptPage = true }
    }

    // MARK: - 进度 / 控制 / 音量 / 底行

    /// 进度条中间倍速胶囊（对应 Coda 音质胶囊位），点开倍速菜单 0.75–2。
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
                .font(.caption.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .overlay { Capsule().strokeBorder(.white.opacity(0.4), lineWidth: 1) }
                .contentShape(Capsule())
        }
        .disabled(pm == nil)
        .accessibilityLabel("倍速 \(ListeningLibrary.rate(pm?.speed ?? 1.0))")
        .accessibilityIdentifier("player_speed")
    }

    private var controlRow: some View {
        HStack(spacing: 0) {
            timerMenu
                .frame(maxWidth: .infinity)
            Button { pm?.previousChapter() } label: {
                Image(systemName: "backward.fill")
                    .font(.title2)
                    .frame(width: 52, height: 52)
                    .contentShape(Rectangle())
            }
            .frame(maxWidth: .infinity)
            .accessibilityLabel("上一章")
            .accessibilityIdentifier("player_previous_chapter")
            Button { pm?.togglePlayPause() } label: {
                Image(systemName: (pm?.isPlaying ?? false) ? "pause.fill" : "play.fill")
                    .font(.system(size: 46))
                    .frame(width: 72, height: 64)
                    .contentShape(Rectangle())
            }
            .frame(maxWidth: .infinity)
            .accessibilityLabel((pm?.isPlaying ?? false) ? "暂停" : "播放")
            .accessibilityIdentifier("player_play_pause")
            .onLongPressGesture(
                minimumDuration: 0.3,
                perform: { pm?.temporaryRate(true) },
                onPressingChanged: { if !$0 { pm?.temporaryRate(false) } })
            Button { pm?.nextChapter() } label: {
                Image(systemName: "forward.fill")
                    .font(.title2)
                    .frame(width: 52, height: 52)
                    .contentShape(Rectangle())
            }
            .frame(maxWidth: .infinity)
            .accessibilityLabel("下一章")
            .accessibilityIdentifier("player_next_chapter")
            playModeMenu
                .frame(maxWidth: .infinity)
        }
        .foregroundStyle(.white)
        .padding(.top, 6)
    }

    /// 月亮睡眠定时菜单（原定时菜单逻辑保留）。
    private var timerMenu: some View {
        Menu {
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
                            applyTimer(pm, mode: .endOfChapter, chapters: count)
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
                Image(systemName: (pm?.sleepConfig.mode ?? .off) == .off
                      ? "moon" : "moon.fill")
                    .font(.title3)
                if let pm, pm.sleepConfig.mode != .off {
                    SleepReadout(pm: pm).font(.caption2)
                }
            }
            .foregroundStyle(.white)
            .frame(width: 52, height: 52)
            .contentShape(Rectangle())
        }
        .disabled(pm == nil)
        .accessibilityLabel("睡眠定时")
        .accessibilityIdentifier("player_sleep_timer")
    }

    /// 连播模式：顺序连播 / 单章循环 / 播完本章停。
    private var playModeMenu: some View {
        Menu {
            if let pm {
                ForEach([PlayMode.sequence, .repeatOne, .stopAfterChapter],
                        id: \.self) { mode in
                    menuCheckButton(mode.displayName,
                                    selected: pm.playMode == mode) {
                        pm.setPlayMode(mode)
                    }
                }
            }
        } label: {
            Image(systemName: playModeSymbol)
                .font(.title3)
                .foregroundStyle(.white)
                .frame(width: 52, height: 52)
                .contentShape(Rectangle())
        }
        .disabled(pm == nil)
        .accessibilityLabel("连播模式 \(pm?.playMode.displayName ?? "")")
        .accessibilityIdentifier("player_play_mode")
    }

    private var playModeSymbol: String {
        switch pm?.playMode ?? .sequence {
        case .sequence, .repeatAll: return "repeat"
        case .repeatOne: return "repeat.1"
        case .stopAfterChapter: return "stop.circle"
        }
    }

    private var volumeRow: some View {
        HStack(spacing: 10) {
            Image(systemName: "speaker.fill")
                .font(.caption)
                .foregroundStyle(.white.opacity(0.75))
            SystemVolumeSlider()
                .frame(maxWidth: .infinity)
                .frame(height: 32)
            Image(systemName: "speaker.wave.3.fill")
                .font(.caption)
                .foregroundStyle(.white.opacity(0.75))
        }
        .padding(.top, 2)
    }

    /// 底行：左 iPhone 输出（AirPlay 路由），右三图标本章小结/目录/文稿。
    private var bottomRow: some View {
        HStack(spacing: 0) {
            HStack(spacing: 6) {
                RoutePickerButton()
                    .frame(width: 30, height: 44)
                Text(routeName)
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.9))
                    .lineLimit(1)
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("输出设备 \(routeName)")
            .accessibilityIdentifier("player_route")
            Spacer()
            bottomIcon("text.bubble", label: "本章小结",
                       identifier: "player_summary", active: false) {
                activeSheet = .summary
            }
            bottomIcon("list.bullet", label: "目录",
                       identifier: "player_chapters", active: false) {
                activeSheet = .chapters
            }
            bottomIcon("quote.bubble",
                       label: "文稿",
                       identifier: "player_transcript",
                       active: showTranscriptPage) {
                showTranscriptPage.toggle()
                if showTranscriptPage { autoGenerateTranscriptIfDownloaded() }
            }
        }
        .padding(.top, 4)
    }

    private func bottomIcon(_ symbol: String, label: String,
                            identifier: String, active: Bool,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.title3)
                .foregroundStyle(.white)
                .frame(width: 52, height: 44)
                .background(active ? Color.white.opacity(0.18) : .clear,
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .contentShape(Rectangle())
        }
        .accessibilityLabel(label)
        .accessibilityIdentifier(identifier)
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
        .padding(.bottom, 6)
    }

    // MARK: - 定时菜单辅助（沿用旧播放页逻辑）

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
        isFavorite = await repo.isFavorite(src: album.source, albumId: album.albumId)
    }

    private func toggleFavorite() {
        guard let album = pm?.currentAlbum,
              let repo = container?.albumRepository else { return }
        Task {
            if isFavorite {
                await repo.removeFavorite(src: album.source, albumId: album.albumId,
                                          detailPath: album.detailPath)
            } else {
                await repo.addFavorite(album: album)
            }
            isFavorite = await repo.isFavorite(src: album.source, albumId: album.albumId)
        }
    }
}

/// 进度区（隔离 1Hz 刷新）：照 Coda NowPlayingScrubber/PlayerSlider——
/// 细白条无圆钮（轨高 5、白 .25 底、已播纯白），拖动时显 13pt 白钮；
/// 左已播、右剩余负时间，倍速描边胶囊居中。
private struct PlayerProgressSection: View {
    let pm: PlaybackManager
    let speedMenu: AnyView
    @State private var dragging = false
    @State private var dragFraction: Double = 0

    init<SpeedMenu: View>(pm: PlaybackManager, speedMenu: SpeedMenu) {
        self.pm = pm
        self.speedMenu = AnyView(speedMenu)
    }

    private var fraction: Double {
        if dragging { return dragFraction }
        guard pm.durationMs > 0 else { return 0 }
        return min(1, max(0, Double(pm.currentPositionMs) / Double(pm.durationMs)))
    }

    var body: some View {
        VStack(spacing: 4) {
            GeometryReader { geo in
                let w = geo.size.width
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(.white.opacity(0.25))
                        .frame(height: dragging ? 7 : 5)
                    Capsule()
                        .fill(.white)
                        .frame(width: max(0, w * fraction),
                               height: dragging ? 7 : 5)
                    Circle()
                        .fill(.white)
                        .frame(width: 13, height: 13)
                        .shadow(color: .black.opacity(0.3), radius: 2, y: 1)
                        .offset(x: min(max(0, w * fraction - 6.5), w - 13))
                        .opacity(dragging ? 1 : 0)
                }
                .frame(maxHeight: .infinity, alignment: .center)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { g in
                            dragging = true
                            dragFraction = min(1, max(0, g.location.x / w))
                        }
                        .onEnded { g in
                            let final = min(1, max(0, g.location.x / w))
                            dragFraction = final
                            dragging = false
                            pm.seek(to: Int64(Double(pm.durationMs) * final))
                        })
                .animation(.easeOut(duration: 0.15), value: dragging)
            }
            .frame(height: 28)
            ZStack {
                HStack {
                    Text(formatMs(displayedPositionMs))
                        .font(.caption).monospacedDigit()
                        .foregroundStyle(.white.opacity(0.8))
                        .accessibilityIdentifier("player_time_label")
                    Spacer()
                    Text("-" + formatMs(max(0, pm.durationMs - displayedPositionMs)))
                        .font(.caption).monospacedDigit()
                        .foregroundStyle(.white.opacity(0.8))
                }
                speedMenu
            }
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

/// 系统音量条（照 Coda IOSSystemVolumeSlider/CompactVolumeView，AGPL）：
/// MPVolumeView 拥有滑块本体与手势，轨道图透明、自绘细白 rail，
/// 钮常态隐藏、按压高亮时显 13pt 白钮；KVO outputVolume 同步 rail。
private struct SystemVolumeSlider: UIViewRepresentable {
    func makeUIView(context: Context) -> CompactVolumeView {
        CompactVolumeView()
    }

    func updateUIView(_ uiView: CompactVolumeView, context: Context) {}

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

        init() {
            super.init(frame: CGRect(x: 0, y: 0, width: 200, height: 32))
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
            applyStyle()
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

        private func applyStyle() {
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
            let height: CGFloat = 5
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
            let filled = width * fraction
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            trackLayer.frame = CGRect(x: 0, y: y, width: width, height: height)
            trackLayer.cornerRadius = height / 2
            fillLayer.frame = CGRect(x: 0, y: y, width: filled, height: height)
            fillLayer.cornerRadius = min(filled, height) / 2
            fillLayer.isHidden = fraction <= 0 || filled <= 0
            CATransaction.commit()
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

/// iPhone 输出 / AirPlay 路由钮（MPVolumeView 只显示路由钮形态）。
private struct RoutePickerButton: UIViewRepresentable {
    func makeUIView(context: Context) -> MPVolumeView {
        let view = MPVolumeView(frame: .zero)
        view.showsVolumeSlider = false
        view.showsRouteButton = true
        view.tintColor = .white
        return view
    }

    func updateUIView(_ uiView: MPVolumeView, context: Context) {
        uiView.tintColor = .white
    }
}
