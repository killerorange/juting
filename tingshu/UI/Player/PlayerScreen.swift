import SwiftUI
import UIKit

struct PlayerScreen: View {
    @Environment(\.appContainer) private var container
    @Environment(\.dismiss) private var dismiss

    /// build 23：弹窗呈现机制重构——四个 `.sheet(isPresented:)` 挂在同一视图链上是
    /// SwiftUI 已知限制（只有最后挂载的可靠生效），真机表现为倍速/章节按钮点不出弹窗。
    /// 官方推荐形态：单枚举驱动 `.sheet(item:)`，同一时刻最多呈现一个弹窗，行为确定。
    enum PlayerSheet: Identifiable, Equatable {
        case chapters, settings
        var id: Self { self }
    }

    @AppStorage("seek_step") private var step = 15
    @State private var coverTint = Color.secondary
    @State private var activeSheet: PlayerSheet?
    @State private var isFavorite = false
    /// 文稿卡显隐：有文稿/生成中打开播放页自动显示，与实时字幕二选一。
    @State private var transcriptVisible = false
    /// v2.4.6：播放失败计数去抖（同一条错误只记一次）。
    @State private var recordedError: String?

    private var pm: PlaybackManager? { container?.playbackManager }

    private var bookKey: String { pm?.currentAlbum?.listeningKey ?? "" }
    private var tools: some View {
        HStack(spacing: 0) {
            Button { activeSheet = .chapters } label: {
                VStack(spacing: 3) {
                    Image(systemName: "list.bullet").font(.title2)
                    Text("章节").font(.footnote)
                }.frame(maxWidth: .infinity, minHeight: 48).contentShape(Rectangle())
            }
            .accessibilityIdentifier("player_chapters")
            // 橘听：单源；定时/倍速改原生弹出菜单（液态玻璃），不弹 sheet。
            timerMenu
            subtitleButton
            transcriptButton
            speedMenu
            Button { activeSheet = .settings } label: {
                VStack(spacing: 3) {
                    Image(systemName: "slider.horizontal.3").font(.title2)
                    Text("设置").font(.footnote)
                }.frame(maxWidth: .infinity, minHeight: 48).contentShape(Rectangle())
            }
            .accessibilityLabel("播放器设置")
            .accessibilityIdentifier("player_settings")
        }
        .lineLimit(1)
        .minimumScaleFactor(0.7)
        .buttonStyle(.pressable)
        .foregroundStyle(.primary)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(maxWidth: 460)
        .glassCapsule()
        .padding(.horizontal, 16)
    }

    /// 字幕开关：开启后实时语音识别当前播放音频，封面下方滚动显示。
    private var subtitleButton: some View {
        let enabled = pm?.subtitles.isEnabled ?? false
        return Button {
            if !enabled { transcriptVisible = false }
            pm?.subtitles.setEnabled(!enabled)
        } label: {
            VStack(spacing: 3) {
                Image(systemName: enabled ? "captions.bubble.fill" : "captions.bubble")
                    .font(.title2)
                    .foregroundStyle(enabled ? Color.accentColor : Color.primary)
                Text("字幕").font(.footnote)
            }.frame(maxWidth: .infinity, minHeight: 48).contentShape(Rectangle())
        }
        .disabled(pm == nil)
        .accessibilityLabel(enabled ? "关闭字幕" : "开启字幕")
        .accessibilityIdentifier("player_subtitles")
    }

    /// 字幕区：最近几句（引擎只保留 12 行、id 稳定）+ 正在识别的尾巴。
    /// 只在新行提交时无动画滚到底：partial 高频更新不触发滚动/重绘整表
    /// （原 40 行 offset 身份 + 0.2 秒滚动动画是卡顿来源之一）。
    @ViewBuilder
    private var subtitleCard: some View {
        if let pm, pm.subtitles.isEnabled {
            let engine = pm.subtitles
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(engine.lines) { line in
                            Text(line.text)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        if !engine.partial.isEmpty {
                            Text(engine.partial)
                                .font(.body.bold())
                                .frame(maxWidth: .infinity, alignment: .leading)
                        } else if engine.lines.isEmpty {
                            Text(engine.statusText ?? "正在识别…")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        if let status = engine.statusText, !engine.lines.isEmpty {
                            Text(status)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        Color.clear.frame(height: 1).id("subtitle_bottom")
                    }
                    .padding(12)
                }
                .onChange(of: engine.lines.last?.id) { _, _ in
                    proxy.scrollTo("subtitle_bottom", anchor: .bottom)
                }
            }
            .frame(height: 92)
            .frame(maxWidth: 460)
            .glassCard(cornerRadius: 18)
            .padding(.horizontal, 16)
        }
    }


    // MARK: - 文稿模式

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

    /// 文稿开关：整章 AI 文稿（句级高亮跟随、点句跳转）。
    /// 打开时关实时字幕（二选一）；已下载章打开即补生成。
    private var transcriptButton: some View {
        let hasDocument = currentChapter.flatMap { chapter in
            pm?.currentAlbum.map {
                ChapterTranscriptManager.shared.document(
                    album: $0, chapter: chapter) != nil
            }
        } ?? false
        let active = transcriptVisible || hasDocument
        return Button {
            transcriptVisible.toggle()
            if transcriptVisible {
                pm?.subtitles.setEnabled(false)
                requestTranscriptIfDownloaded()
            }
        } label: {
            VStack(spacing: 3) {
                Image(systemName: active ? "doc.text.fill" : "doc.text")
                    .font(.title2)
                    .foregroundStyle(active ? Color.accentColor : Color.primary)
                Text("文稿").font(.footnote)
            }.frame(maxWidth: .infinity, minHeight: 48).contentShape(Rectangle())
        }
        .disabled(pm == nil || currentChapter == nil)
        .accessibilityLabel(transcriptVisible ? "关闭文稿" : "打开文稿")
        .accessibilityIdentifier("player_transcript")
    }

    private func requestTranscriptIfDownloaded() {
        guard let pm, let album = pm.currentAlbum,
              let chapter = currentChapter else { return }
        // 打开时补：已下载章自动生成（未授权不弹窗，卡内给生成钮）。
        ChapterTranscriptManager.shared.request(
            album: album, chapter: chapter, position: pm.currentChapterIdx,
            userInitiated: false)
    }

    private func refreshTranscriptVisibility() {
        guard let pm, let album = pm.currentAlbum,
              let chapter = currentChapter else { return }
        let manager = ChapterTranscriptManager.shared
        if manager.document(album: album, chapter: chapter) != nil {
            transcriptVisible = true
            return
        }
        switch manager.phase(album: album, chapter: chapter) {
        case .generating:
            transcriptVisible = true
        case .idle, .needsPermission, .failed, .ready:
            // 已下载但无文稿：打开播放页补生成并展示进度/权限提示。
            if ChapterDownloadManager.localFileURL(
                src: album.source, albumId: album.albumId,
                chapterIdx: chapter.index) != nil {
                transcriptVisible = true
                requestTranscriptIfDownloaded()
            }
        }
    }

    @ViewBuilder
    private var transcriptCard: some View {
        if transcriptVisible, let pm, let album = pm.currentAlbum,
           let chapter = currentChapter {
            let manager = ChapterTranscriptManager.shared
            let document = manager.document(album: album, chapter: chapter)
            let phase = manager.phase(album: album, chapter: chapter)
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("本文稿由AI生成")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if document != nil {
                        Button("重新生成") {
                            manager.regenerate(
                                album: album, chapter: chapter,
                                position: pm.currentChapterIdx)
                        }
                        .font(.caption)
                        .accessibilityIdentifier("transcript_regenerate")
                    }
                }
                if let document {
                    transcriptSentences(document: document, pm: pm)
                } else {
                    transcriptPlaceholder(
                        phase: phase, album: album, chapter: chapter, pm: pm)
                }
            }
            .padding(12)
            .frame(height: document == nil ? 128 : 232)
            .frame(maxWidth: 460)
            .glassCard(cornerRadius: 18)
            .padding(.horizontal, 16)
            .accessibilityIdentifier("transcript_card")
        }
    }

    private func transcriptSentences(
        document: TranscriptDocument, pm: PlaybackManager) -> some View {
        let currentIndex = TranscriptLogic.sentenceIndex(
            atMs: pm.currentPositionMs, sentences: document.sentences)
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(document.sentences.enumerated()),
                            id: \.element.id) { index, sentence in
                        Button {
                            pm.seek(to: sentence.startMs)
                        } label: {
                            Text(sentence.text)
                                .font(index == currentIndex
                                      ? .body.bold() : .body)
                                .foregroundStyle(index == currentIndex
                                                 ? Color.primary
                                                 : Color.secondary)
                                .frame(maxWidth: .infinity,
                                       alignment: .leading)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(
                                    index == currentIndex
                                        ? Color.accentColor.opacity(0.16)
                                        : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 8))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .id(sentence.id)
                        .accessibilityIdentifier(
                            "transcript_sentence_\(sentence.id)")
                    }
                }
            }
            .frame(height: 184)
            .onChange(of: currentIndex) { _, newIndex in
                // 句子少时内容不满一屏，scrollTo 居中会把列表推偏留白。
                if document.sentences.count > 8, let newIndex,
                   document.sentences.indices.contains(newIndex) {
                    withAnimation(.easeInOut(duration: 0.25)) {
                        proxy.scrollTo(document.sentences[newIndex].id,
                                       anchor: .center)
                    }
                }
            }
            .onAppear {
                if document.sentences.count > 8, let currentIndex,
                   document.sentences.indices.contains(currentIndex) {
                    proxy.scrollTo(document.sentences[currentIndex].id,
                                   anchor: .center)
                }
            }
        }
    }

    @ViewBuilder
    private func transcriptPlaceholder(
        phase: ChapterTranscriptManager.Phase,
        album: Album, chapter: Chapter, pm: PlaybackManager) -> some View {
        let manager = ChapterTranscriptManager.shared
        switch phase {
        case .generating(let progress, let message):
            VStack(alignment: .leading, spacing: 8) {
                if let progress {
                    ProgressView(value: progress)
                } else {
                    ProgressView()
                }
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Button("取消生成") {
                    manager.cancel(album: album, chapter: chapter)
                }
                .font(.subheadline.bold())
                .accessibilityIdentifier("transcript_cancel")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        case .failed(let message):
            transcriptGeneratePrompt(message: message, album: album,
                                     chapter: chapter, pm: pm)
        case .needsPermission:
            transcriptGeneratePrompt(
                message: "生成文稿需要语音识别权限，点生成后允许即可",
                album: album, chapter: chapter, pm: pm)
        case .idle, .ready:
            VStack(alignment: .leading, spacing: 8) {
                Text("整章转成文稿，当前句高亮跟随，点哪句跳到哪听。在线章会先下载本章音频（播放中排队，不抢流量）。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Button("生成文稿") {
                    manager.request(
                        album: album, chapter: chapter,
                        position: pm.currentChapterIdx, userInitiated: true)
                }
                .font(.subheadline.bold())
                .accessibilityIdentifier("transcript_generate")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func transcriptGeneratePrompt(
        message: String, album: Album, chapter: Chapter,
        pm: PlaybackManager) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Button("生成文稿") {
                ChapterTranscriptManager.shared.request(
                    album: album, chapter: chapter,
                    position: pm.currentChapterIdx, userInitiated: true)
            }
            .font(.subheadline.bold())
            .accessibilityIdentifier("transcript_generate")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - 定时 / 倍速弹出菜单

    private static let speedPresets: [Float] = PlaybackManager.speedPresets
    private static let timerMinutePresets = [5, 10, 15, 30, 45, 60, 90]

    private var speedMenu: some View {
        Menu {
            if let pm {
                Picker("播放速度", selection: Binding(get: { pm.speed }, set: { pm.speed = $0 })) {
                    ForEach(Self.speedPresets, id: \.self) { rate in
                        Text(ListeningLibrary.rate(rate)).tag(rate)
                    }
                }
            }
        } label: {
            VStack(spacing: 3) {
                Text(ListeningLibrary.rate(pm?.speed ?? 1.0)).font(.headline).monospacedDigit()
                Text("倍速").font(.footnote)
            }.frame(maxWidth: .infinity, minHeight: 48).contentShape(Rectangle())
        }
        .disabled(pm == nil)
        .accessibilityLabel("倍速 \(ListeningLibrary.rate(pm?.speed ?? 1.0))")
        .accessibilityIdentifier("player_speed")
    }

    private var timerMenu: some View {
        Menu {
            if let pm {
                if pm.sleepConfig.mode != .off {
                    Section {
                        Text(timerStatusText(pm))
                    }
                }
                menuCheckButton("关闭", selected: pm.sleepConfig.mode == .off) {
                    applyTimer(pm, mode: .off)
                }
                Menu("按章节") {
                    ForEach(1...3, id: \.self) { count in
                        menuCheckButton("听完 \(count) 章后停止",
                                        selected: pm.sleepConfig.mode == .endOfChapter && pm.sleepConfig.chapters == count) {
                            applyTimer(pm, mode: .endOfChapter, chapters: count)
                        }
                    }
                }
                Menu("倒计时") {
                    ForEach(Self.timerMinutePresets, id: \.self) { minutes in
                        menuCheckButton("\(minutes) 分钟",
                                        selected: pm.sleepConfig.mode == .countdown && pm.sleepConfig.minutes == minutes) {
                            applyTimer(pm, mode: .countdown, minutes: minutes)
                        }
                    }
                }
                Menu("定点") {
                    ForEach(0..<24, id: \.self) { hour in
                        Menu(String(format: "%02d 时", hour)) {
                            ForEach([0, 15, 30, 45], id: \.self) { minute in
                                let minuteOfDay = hour * 60 + minute
                                menuCheckButton(String(format: "%02d:%02d", hour, minute),
                                                selected: pm.sleepConfig.mode == .scheduledTime && pm.sleepConfig.minuteOfDay == minuteOfDay) {
                                    applyTimer(pm, mode: .scheduledTime, minuteOfDay: minuteOfDay)
                                }
                            }
                        }
                    }
                }
            }
        } label: {
            VStack(spacing: 3) {
                Image(systemName: "clock").font(.title2)
                if let pm { SleepReadout(pm: pm).font(.footnote) }
            }.frame(maxWidth: .infinity, minHeight: 48).contentShape(Rectangle())
        }
        .disabled(pm == nil)
        .accessibilityLabel("定时")
        .accessibilityIdentifier("player_sleep_timer")
    }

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
                            chapters: Int? = nil, minutes: Int? = nil, minuteOfDay: Int? = nil) {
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

    var body: some View {
        NavigationStack {
            GeometryReader { geo in
                ScrollView {
                VStack(spacing: 14) {
                    CoverImage(url: pm?.coverUrl,
                               size: Self.coverSize(availableHeight: geo.size.height
                                                    - ((pm?.subtitles.isEnabled ?? false) ? 106 : 0)
                                                    - (transcriptVisible ? 246 : 0)),
                               source: pm?.currentAlbum?.source, tint: $coverTint)

                    VStack(spacing: 4) {
                        if let pm, !pm.currentChapters.isEmpty {
                            Text("第 \(pm.currentChapterIdx + 1) 章 / 共 \(pm.currentChapters.count) 章")
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                        Text(pm?.currentChapterTitle ?? "").font(.title2.bold()).lineLimit(2)
                            .multilineTextAlignment(.center).padding(.horizontal)
                    }

                    subtitleCard
                    transcriptCard

                    // v2.0.0：封面缩至 3/4 后整体布局上移，进度条落在屏幕中间偏下
                    Spacer(minLength: 0)

                    // v1.4.3 · P0（取证 D）：播放失败非阻断提示——不打断界面、可重试
                    //（此前 .failed 完全静默，点章失败用户无感知）
                    if let playbackError = pm?.playbackError {
                        VStack(spacing: 6) {
                            Text("第 \((pm?.currentChapterIdx ?? 0) + 1) 章播放失败 · \(playbackError)")
                                .font(.caption)
                                .foregroundStyle(.red)
                                .multilineTextAlignment(.center)
                            HStack {
                                Button { pm?.retryCurrentChapter() } label: {
                                    Text("重试")
                                }
                                if let pm, pm.currentChapterIdx + 1 < pm.currentChapters.count {
                                    Button("跳过本章") { pm.nextChapter() }
                                }
                            }
                            .font(.caption.bold())
                            .buttonStyle(.bordered)
                        }
                        .padding(.horizontal, 24)
                    }

                    // build 45 · CI 第一轮（反馈 2a）：加载中间态——点章到就绪之间
                    // 的可感知反馈；此前这段区间完全静默（H 空窗根因之一）。
                    if pm?.isChapterLoading == true, pm?.playbackError == nil {
                        Text("加载中…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    // 进度区隔离子视图：currentPositionMs 每秒跳动，只重绘进度条与时间，
                    // 不牵连封面/工具行玻璃/菜单整页重算。
                    if let pm {
                        PlayerProgressSection(pm: pm)
                    }

                    // 播放器控制行 5 键：上/下章分列两端，15 秒后退/前进置于中间。
                    HStack(spacing: max(4, min(20, (geo.size.width - 270) / 4))) {
                        Button { pm?.previousChapter() } label: {
                            Image(systemName: "backward.end.fill").font(.title).frame(width: 44, height: 44)
                        }
                        .accessibilityLabel("上一章")
                        .accessibilityIdentifier("player_previous_chapter")
                        Button { pm?.seekRelative(-Int64(step * 1000)) } label: {
                            Image(systemName: "gobackward").font(.system(size: 30))
                                .overlay(Text("\(step)").font(.caption2.bold())).frame(width: 44, height: 44)
                        }
                        .accessibilityLabel("后退\(step)秒")
                        .accessibilityIdentifier("player_seek_back_15")
                        Button { pm?.togglePlayPause() } label: {
                            Image(systemName: (pm?.isPlaying ?? false) ? "pause.circle.fill" : "play.circle.fill")
                                .font(.system(size: 76))
                                .foregroundStyle(Color.accentColor)
                        }
                        // build 45 · CI 第一轮（反馈 2c）：播放/暂停按钮此前只有 SF
                        // Symbol 无文本——XCUITest「暂停」断言永不命中（H 播放态判据
                        // 锚错）。补 accessibilityLabel（同时是 VoiceOver 正确行为）
                        // + 稳定 identifier。
                        .accessibilityLabel((pm?.isPlaying ?? false) ? "暂停" : "播放")
                        .accessibilityIdentifier("player_play_pause")
                        .onLongPressGesture(minimumDuration: 0.3, perform: { pm?.temporaryRate(true) }, onPressingChanged: { if !$0 { pm?.temporaryRate(false) } })
                        Button { pm?.seekRelative(Int64(step * 1000)) } label: {
                            Image(systemName: "goforward").font(.system(size: 30))
                                .overlay(Text("\(step)").font(.caption2.bold())).frame(width: 44, height: 44)
                        }
                        .accessibilityLabel("前进\(step)秒")
                        .accessibilityIdentifier("player_seek_forward_15")
                        Button { pm?.nextChapter() } label: {
                            Image(systemName: "forward.end.fill").font(.title).frame(width: 44, height: 44)
                        }
                        .accessibilityLabel("下一章")
                        .accessibilityIdentifier("player_next_chapter")
                    }
                    .foregroundStyle(.primary)

                    tools
                    // v2.0.0：底部只留少量弹性，上方 Spacer 吸收剩余高度
                    Spacer(minLength: 0)
                        .frame(maxHeight: 36)
                }
                .frame(width: geo.size.width).frame(minHeight: geo.size.height)
                }
                .background(LinearGradient(colors: [coverTint.opacity(0.24), Color(.systemBackground)], startPoint: .top, endPoint: .center))
            }
            .navigationTitle(pm?.currentAlbumTitle ?? "")
            .navigationBarTitleDisplayMode(.inline)
            // v2.4.6：新的播放失败（错误文案变化）记一次匿名计数，不含原文。
            .onChange(of: pm?.playbackError) { _, err in
                guard let err, err != recordedError else { return }
                recordedError = err
                let code = err.contains("付费") || err.contains("VIP") ? "PAID"
                    : err.contains("网络") || err.contains("连接") ? "NETWORK" : "PLAYBACK"
                UsageTracker.shared.recordPlayFailure(code)
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { toggleFavorite() } label: {
                        Image(systemName: isFavorite ? "heart.fill" : "heart")
                            // 与详情页爱心统一：实心 accent 蓝、空心 secondary。
                            .foregroundStyle(isFavorite ? Color.accentColor : Color.secondary)
                    }.accessibilityLabel(isFavorite ? "取消收藏" : "收藏")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
            // build 23：四个 `.sheet(isPresented:)` 合并为单枚举驱动的 `.sheet(item:)`——
            // 同一视图链上多个 sheet 修饰符只有最后挂载的可靠生效（SwiftUI 已知限制），
            // build 22 真机表现为倍速/章节弹窗点不出来；`sheet(item:)` 是官方推荐形态。
            // ShareLink 与 .task 保持不动（非弹窗呈现机制）。
            // build 26（倍速真机隔离设计）：弹窗内容闭包改为**呈现时非可选捕获**——
            // 原四个 case 读写全走 pm?.xxx 可选链，pm 为 nil 时静默无操作（与真机现象
            // 「面板弹出正常、选择后按钮数字与语速均不变」完全吻合，静态审查无法区分）。
            // 捕获非可选引用后：pm 非 nil 则写入链路无静默失败可能；
            // pm 为 nil 则直接显示诊断视图（用户截图即定位断点）。
            .sheet(item: $activeSheet) { sheet in
                Group {
                    if let pm {
                        switch sheet {
                        case .chapters:
                            ChapterListSheet(
                                chapters: pm.currentChapters,
                                currentIdx: pm.currentChapterIdx,
                                completed: ListeningLibrary.shared.completed(bookKey)
                            ) { idx in
                                pm.playChapter(at: idx)
                            }
                        case .settings:
                            PlayerSettingsSheet(
                                introSec: pm.introSkipSeconds, outroSec: pm.outroSkipSeconds,
                                onIntroChange: { sec in pm.setIntroSkip(sec) },
                                onOutroChange: { sec in pm.setOutroSkip(sec) }
                            ).id(pm.currentAlbum?.listeningKey)
                        }
                    } else {
                        // build 26 诊断占位：真机上若出现此视图 = pm 在弹窗上下文为 nil
                        //（写入链路死亡的可选链分支被显式化），请截图反馈直接定位。
                        ContentUnavailableView("播放器未就绪", systemImage: "exclamationmark.triangle",
                            description: Text("诊断信息：播放管理器为空，请截图反馈"))
                    }
                }
            }
        }
        .task(id: favoriteKey) {
            // Bug 2：收藏态从数据库初始化（原为固定 false）
            await refreshFavorite()
        }
        .onAppear {
            // 详情页可能刚切换收藏；每次打开播放页都回读仓库同步爱心状态。
            Task { await refreshFavorite() }
            refreshTranscriptVisibility()
        }
        .onChange(of: transcriptKey) { _, _ in
            refreshTranscriptVisibility()
        }
    }

    /// 收藏定位键：当前专辑变化时重新查库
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
            // 以库为准回读，避免并发态错位
            isFavorite = await repo.isFavorite(src: album.source, albumId: album.albumId)
        }
    }

    /// 一页布局封面尺寸：为标题/进度/控制/功能区预留约 300pt，剩余空间给封面，
    /// 夹在 120–280pt 之间，避免小屏溢出或大屏封面过大。
    private static func coverSize(availableHeight h: CGFloat) -> CGFloat {
        // v2.0.0：封面缩小到原先的 3/4（280→210，上限同步收敛）
        min(230, max(100, h - 435))
    }

    func formatMs(_ ms: Int64) -> String {
        let sec = ms / 1000
        let m = sec / 60
        let s = sec % 60
        return String(format: "%02d:%02d", m, s)
    }

    /// build 21 · 反馈 1：ShareLink 的分享文案。
    private var shareText: String {
        let title = pm?.currentAlbumTitle ?? ""
        return title.isEmpty ? "推荐使用橘听" : "我在橘听听《\(title)》，推荐给你"
    }
}

/// 播放页进度区（隔离 1Hz 进度刷新）。
private struct PlayerProgressSection: View {
    let pm: PlaybackManager
    var body: some View {
        VStack(spacing: 0) {
            DotProgress(
                value: pm.durationMs > 0 ? Double(pm.currentPositionMs) / Double(pm.durationMs) : 0,
                buffered: pm.bufferedFraction,
                onSeek: { pct in
                    pm.seek(to: Int64(Double(pm.durationMs) * pct))
                }
            )
            .frame(height: 40)
            .padding(.horizontal)

            HStack {
                Text(formatMs(pm.currentPositionMs)).font(.caption).monospacedDigit()
                    .accessibilityIdentifier("player_time_label")
                Spacer()
                Text(formatMs(pm.durationMs)).font(.caption).monospacedDigit()
            }
            .padding(.horizontal)
        }
    }

    private func formatMs(_ ms: Int64) -> String {
        let sec = ms / 1000
        return String(format: "%02d:%02d", sec / 60, sec % 60)
    }
}
