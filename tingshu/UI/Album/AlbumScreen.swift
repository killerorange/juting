import SwiftUI
import SwiftData

/// 专辑详情页：章节列表按专辑来源走 SourceRouter 真实路由（P0-3）——
/// tingyou 走 JSON API；
/// 点击章节经 PlaybackManager 播放（占位 URI 由 AVAssetResourceLoaderDelegate 惰性解析直链）。
/// build 45 · 反馈 3：悦听（ytysxs）摘除——AntibotException 拦截文案删除
///（存量 ytysxs 书 chapters 走 default 分支报「源已下架」）。
///
/// build 54 · 需求 a/b/c/d/e（历史进度定位）：打开本书即定位到上次收听——
/// 数据源是**本地历史**（`HistoryModel`），本页只读本地；定位 = 章节列表滚动到该章
/// 并高亮 + 需要时播放器静默装载该章历史位置（不先播第一章再跳）。
/// 无历史保持原行为（需求 d）。
struct AlbumScreen: View {
    let album: Album
    @State private var chapters: [Chapter] = []
    @State private var isLoading = true
    @State private var loadError: String?
    @State private var chapterLoadRevision: UInt64 = 0
    @State private var showLastDirectory = false
    /// build 36 · 反馈 6：章节列表加载完成后是否已自动定位过（只定位一次，切章不抢滚动）
    @State private var didScrollToCurrent = false
    /// build 54：打开本书的历史定位结论（nil = 无历史，需求 d 行为不变）
    @State private var resumePlan: OpenResumePlan?
    /// UI 增强：章节目录正序/倒序（仅展示顺序，不改变播放队列与 chapterIdx 口径）
    @State private var chaptersReversed = false
    /// 多选下载：选择模式开关 + 已选章节的数组位置（跨分组保留，位置口径与下载队列一致）
    @State private var isSelectingForDownload = false
    @State private var selectedPositions: Set<Int> = []
    @State private var expandedIntro = false
    @State private var rangeStart: Int?
    @State private var selectedGroup = 0
    @Environment(\.appContainer) private var container
    @Environment(\.modelContext) private var modelContext
    @Environment(\.openPlayer) private var openPlayer
    // v2.0.10：详情页相关推荐（本地收藏/历史，纯函数打分）
    @Query private var allFavorites: [FavoriteModel]
    @Query private var allHistory: [HistoryModel]

    /// UI 增强：章节展示顺序。倒序仅作用于本页 ForEach，playChapter 仍传原 chapters，
    /// 保证播放队列下标与 chapterIdx 口径不变（abts 同为纯展示层顺序切换）。
    private struct DirectoryRow: Identifiable {
        let position: Int
        let chapter: Chapter
        var id: Int64 { chapter.chapterId }
    }

    private var displayedChapters: [DirectoryRow] {
        let range = ChapterRanges.bounds(total: chapters.count, group: selectedGroup)
        let selected = range.map { DirectoryRow(position: $0, chapter: chapters[$0]) }
        return chaptersReversed ? Array(selected.reversed()) : selected
    }

    /// v2.0.10：相关推荐候选 = 本地收藏 + 历史（去重），纯函数打分。
    private var relatedAlbums: [RecommendationService.Candidate] {
        var seen = Set<String>()
        var candidates: [RecommendationService.Candidate] = []
        for f in allFavorites {
            let key = "\(f.src)_\(f.albumId)"
            guard seen.insert(key).inserted else { continue }
            candidates.append(.init(src: f.src, albumId: f.albumId, title: f.title,
                                    author: f.author, teller: f.teller, category: nil,
                                    coverUrl: f.coverUrl, playCount: nil))
        }
        for h in allHistory {
            let key = "\(h.src)_\(h.albumId)"
            guard seen.insert(key).inserted else { continue }
            candidates.append(.init(src: h.src, albumId: h.albumId, title: h.albumTitle,
                                    author: nil, teller: nil, category: nil,
                                    coverUrl: h.coverUrl, playCount: nil))
        }
        let selfCandidate = RecommendationService.Candidate(
            src: album.source, albumId: album.albumId, title: album.title,
            author: album.author, teller: album.teller, category: album.category,
            coverUrl: album.coverUrl, playCount: album.playCount.map { Int($0) })
        return RecommendationService.related(to: selfCandidate, from: candidates)
    }

    private var completed: Set<Int64> {
        ListeningLibrary.shared.completed(album.listeningKey)
    }

    var body: some View {
        ScrollViewReader { proxy in
        List {
            Section {
                HStack(spacing: 12) {
                    CoverImage(url: album.coverUrl, size: 90, source: album.source)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(album.title).font(.headline).lineLimit(2)
                            // build 42 · 任务一：专辑页特征元素标识——XCUITest 断言
                            // NavigationLink 是否真的推入 AlbumScreen（用例 A/B 的判据）
                            .accessibilityIdentifier("album_screen_title")
                        if let author = album.author {
                            Text(author).font(.subheadline).foregroundStyle(.secondary)
                        }
                        if let teller = album.teller {
                            Text("播音：\(teller)").font(.caption).foregroundStyle(.secondary)
                        }
                        if !SourceRegistry.displayName(src: album.source).isEmpty {
                            Text(SourceRegistry.displayName(src: album.source))
                                .font(.caption2)
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(.quaternary, in: Capsule())
                        }
                    }
                }
                // build 54 · 需求 a（「选中该章节并恢复到历史进度点」）：
                // 打开即看到上次听到哪章、播到几成，一键续听。
                if let plan = resumePlan {
                    Button {
                        startPlayback(plan.chapter)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "play.circle.fill").foregroundStyle(Color.accentColor)
                            Text("继续收听：\(plan.chapter.title) · \(progressText(plan))")
                                .lineLimit(1)
                        }
                        .font(.subheadline.weight(.medium))
                        .padding(.horizontal, 14).padding(.vertical, 9)
                        .glassCapsule(interactive: true)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("album_resume_button")
                }
            }

            if let intro = album.intro, !intro.isEmpty {
                Section("简介") {
                    Text(intro).font(.footnote).foregroundStyle(.secondary).lineLimit(expandedIntro ? nil : 3)
                    Button(expandedIntro ? "收起" : "展开简介") { expandedIntro.toggle() }
                }
            }

            Section {
                if isLoading {
                    ProgressView().frame(maxWidth: .infinity, alignment: .center)
                } else if let loadError {
                    Text(loadError).font(.footnote).foregroundStyle(.secondary)
                } else {
                    if showLastDirectory {
                        Text("刷新失败，保留上次加载的目录。可下拉重试。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    // UI 增强：目录头「已听 N / 共 M 章」+ 正序/倒序切换（abts 同款交互）
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("目录（\(chapters.count) 章）")
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                            if !completed.isEmpty {
                                Text("已听完 \(completed.count)")
                                    .font(.caption)
                                    .foregroundStyle(Color.accentColor)
                                    .lineLimit(1)
                            }
                        }
                        .layoutPriority(1)
                        Spacer(minLength: 0)
                        Button(isSelectingForDownload ? "取消" : "选择") {
                            if isSelectingForDownload {
                                exitDownloadSelection()
                            } else {
                                withAnimation(.easeInOut(duration: 0.25)) {
                                    isSelectingForDownload = true
                                }
                            }
                        }
                        .font(.subheadline)
                        .accessibilityIdentifier("album_download_select_toggle")
                        if !isSelectingForDownload {
                        if let index = chapters.firstIndex(where: isCurrentChapter) {
                            Button {
                                selectedGroup = ChapterRanges.group(of: index, total: chapters.count)
                                let id = chapters[index].chapterId
                                DispatchQueue.main.async { proxy.scrollTo(id, anchor: .center) }
                            } label: {
                                Image(systemName: "scope")
                                    .font(.system(size: 16, weight: .medium))
                                    .foregroundStyle(Color.accentColor)
                                    .frame(width: 40, height: 40)
                                    .glassSurface(in: Circle(), interactive: true)
                                    .contentShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("定位当前章")
                        }
                        Button {
                            ChapterDownloadManager.shared.enqueueBatch(
                                album: album,
                                chapters: displayedChapters.map { ($0.chapter, $0.position) })
                        } label: {
                            Image(systemName: "tray.and.arrow.down")
                                .font(.system(size: 16, weight: .medium))
                                .foregroundStyle(Color.accentColor)
                                .frame(width: 40, height: 40)
                                .glassSurface(in: Circle(), interactive: true)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("下载本组")
                        .accessibilityIdentifier("album_download_group")
                        Button {
                            chaptersReversed.toggle()
                            selectedGroup = chaptersReversed
                                ? ChapterRanges.group(of: chapters.count - 1, total: chapters.count) : 0
                        } label: {
                            Image(systemName: chaptersReversed ? "arrow.down" : "arrow.up")
                                .font(.system(size: 16, weight: .medium))
                                .foregroundStyle(Color.accentColor)
                                .frame(width: 40, height: 40)
                                .glassSurface(in: Circle(), interactive: true)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(chaptersReversed ? "倒序" : "正序")
                        .accessibilityIdentifier("album_chapter_order_toggle")
                        }
                    }
                    if ChapterRanges.enabled(chapters.count) {
                        ChapterRangeBar(total: chapters.count, selected: selectedGroup,
                                        reversed: chaptersReversed) { group in
                            selectedGroup = group
                        }
                        .listRowInsets(EdgeInsets(top: 2, leading: 8, bottom: 2, trailing: 8))
                    }
                    ForEach(displayedChapters) { row in
                        let ch = row.chapter
                        HStack(spacing: 4) {
                        Button {
                            if isSelectingForDownload {
                                toggleDownloadSelection(row)
                            } else {
                                startPlayback(ch)
                            }
                        } label: {
                            HStack {
                                if isSelectingForDownload {
                                    Image(systemName: selectionIcon(ch, position: row.position))
                                        .foregroundStyle(selectionIconColor(ch, position: row.position))
                                        .frame(width: 24)
                                }
                                // UI 增强：标题自带序号时不重复编号（avoid "0. P1 绪论"）
                                if chapterTitleHasOwnIndex(ch.title) {
                                    Circle().fill(Color.secondary.opacity(isChapterListened(ch) ? 0.25 : 0.5))
                                        .frame(width: 5, height: 5)
                                        .frame(width: 28, alignment: .trailing)
                                } else {
                                    Text("\(row.position + 1).").font(.caption).foregroundStyle(.secondary)
                                        .monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
                                        .frame(minWidth: 28, alignment: .trailing)
                                }
                                Text(ch.title).lineLimit(1)
                                if isActivelyPlaying(ch) {
                                    // build 36 · 反馈 6：当前正在播放的章节高亮标识
                                    Image(systemName: "speaker.wave.2.fill")
                                        .font(.caption2)
                                        .foregroundStyle(Color.accentColor)
                                }
                                Spacer()
                                // UI 增强：已听章节 ✓（当前章不显示，避免与高亮冲突）
                                if isChapterListened(ch) && !isCurrentChapter(ch) {
                                    Image(systemName: "checkmark")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .accessibilityIdentifier("album_chapter_done_\(ch.index)")
                                }
                                if let dur = ch.durationSec {
                                    Text(formatDuration(dur)).font(.caption2).foregroundStyle(.tertiary)
                                }
                            }
                            // v2.6.2：整行热区，Spacer 空白处也可点
                            .contentShape(Rectangle())
                        }
                        .foregroundStyle(isCurrentChapter(ch) ? Color.accentColor : (isChapterListened(ch) ? Color.secondary : Color.primary))
                        if isSelectingForDownload {
                            if let label = selectionStatusLabel(ch) {
                                Text(label).font(.caption2).foregroundStyle(.secondary)
                            }
                        } else {
                            downloadButton(ch, position: row.position)
                        }
                        }
                        .contextMenu {
                            if !isSelectingForDownload {
                                Button("选择章节下载") {
                                    withAnimation(.easeInOut(duration: 0.25)) {
                                        isSelectingForDownload = true
                                    }
                                    if isDownloadSelectable(ch) {
                                        selectedPositions.insert(row.position)
                                    }
                                }
                            }
                            if let rec = ChapterDownloadManager.shared.record(
                                src: album.source, albumId: album.albumId, chapterIdx: ch.index),
                               rec.state == .done {
                                Button("删除下载", role: .destructive) {
                                    ChapterDownloadManager.shared.delete(id: rec.id)
                                }
                            } else {
                                Button("下载本章") {
                                    ChapterDownloadManager.shared.enqueue(
                                        album: album, chapter: ch, position: row.position)
                                }
                            }
                            Button(isChapterListened(ch) ? "标为未听" : "标为已听") {
                                ListeningLibrary.shared.setFinished([ch.chapterId], key: album.listeningKey, value: !isChapterListened(ch))
                            }
                            Button("设为范围起点") { rangeStart = chapters.firstIndex { $0.chapterId == ch.chapterId } }
                            if let start = rangeStart, chapters.indices.contains(start) {
                                Button("从第 \(start+1) 章到此章标为已听") {
                                    guard let end = chapters.firstIndex(where: { $0.chapterId == ch.chapterId }) else { return }
                                    let ids = chapters[min(start,end)...max(start,end)].map(\.chapterId)
                                    ListeningLibrary.shared.setFinished(ids, key: album.listeningKey, value: true)
                                    rangeStart = nil
                                }
                            }
                        }
                        .id(ch.id)
                        // build 45.2：章节行稳定锚（用例 H 点第一集；B站分P标题是
                        // UP 自定义名，BEGINSWITH 'P1' 匹配不可靠——CI 第二轮实证）
                        .accessibilityIdentifier("album_chapter_row_\(ch.index)")
                    }
                }
            } header: {
                Text("章节")
            }

            // v2.0.10：相关推荐（基于本地收藏/历史的作者/播音/音源匹配）
            if !relatedAlbums.isEmpty {
                Section("相关推荐") {
                    ForEach(relatedAlbums, id: \.id) { c in
                        NavigationLink {
                            AlbumScreen(album: Album(
                                albumId: c.albumId, title: c.title, author: c.author,
                                teller: c.teller, coverUrl: c.coverUrl, intro: nil,
                                category: c.category, categoryId: nil, type: nil,
                                typeId: nil, status: nil, chapterCount: nil,
                                updatedAt: nil, playCount: nil, available: nil,
                                source: c.src, detailPath: nil))
                        } label: {
                            HStack {
                                CoverImage(url: c.coverUrl, size: 40, source: c.src)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(c.title).font(.subheadline).lineLimit(1)
                                    if let a = c.author, !a.isEmpty {
                                        Text(a).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        // 迷你播放条上移后底部留白，末章不被挡；选择模式再让出操作条高度
        .contentMargins(.bottom, isSelectingForDownload ? 190 : 96, for: .scrollContent)
        .overlay(alignment: .bottom) {
            if isSelectingForDownload {
                downloadSelectionBar
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.25), value: isSelectingForDownload)
        .navigationTitle(album.title)
        .navigationBarTitleDisplayMode(.large)
        // v2.2.5：章节加载改非结构化 Task——`.task` 会随视图重渲染/滚动取消，
        // 分页音源多页串行时更容易撞上取消，表现为「章节加载失败：cancelled」。
        // 用独立 Task 承载，不继承视图取消传播；isLoading 由 loadChapters 自身收口。
        .task {
            Task { await loadChapters() }
        }
        // 悦听加速 #1：下拉强制失效磁盘缓存并重拉（其余音源等效普通重试）。
        .refreshable {
            await loadChapters(forceRefresh: true)
        }
        // build 36 · 反馈 6 + build 54：章节列表就绪后定位——
        // 优先「本书正在播放的章」，其次「本书历史章」。
        .onChange(of: chapters) { _, _ in
            applyOpenPositioning(proxy: proxy)
        }
        }
    }

    // MARK: - build 54 · 打开即定位（需求 a / b / c / d / e）

    /// 章节就绪后的定位动作（只做一次）：
    /// 1. 本书正在播放 → 沿用 build 36 行为（滚到播放章），不再重复装载；
    /// 2. 否则取本书历史（合并后的本地真相）→ `OpenResumePlanner.plan`；
    /// 3. 需要时把播放器**静默装载**到历史章与历史位置（`autoPlay:false`，
    ///    不先播第一章再跳——需求 e「无声音闪断」）；
    /// 4. 章节列表滚动到该章（需求 e「打开即到位」）。
    private func applyOpenPositioning(proxy: ScrollViewProxy) {
        guard !chapters.isEmpty, !didScrollToCurrent else { return }
        let pm = container?.playbackManager
        if scrollToPlayingChapter(proxy: proxy) { return }

        let plan = OpenResumePlanner.plan(album: album, chapters: chapters,
                                          snapshots: localHistorySnapshots(),
                                          anchor: queueAnchorForThisAlbum(),
                                          isPlaying: pm?.isPlaying ?? false)
        guard let plan, ListeningLibrary.verifiedPosition(in: chapters, index: plan.target.chapterIdx, title: plan.target.chapterTitle) == plan.arrayPosition else { return }
        selectedGroup = ChapterRanges.group(of: plan.arrayPosition, total: chapters.count)
        resumePlan = plan   // 需求 d：无历史，行为不变

        if plan.shouldPrepare, let pm {
            // silentWrite: true —— 定位装载**不得写历史**：装载内部会强制落一条
            // 起播记录，若照写，打开一次详情页就把本书 updatedAt 顶成「现在」，
            // 覆盖用户真实续播位置，下次打开会定位到本次装载点而非上次收听点。
            // 只有用户真点播放（playChapter / 继续收听）才落历史。
            pm.prepareQueue(album: album, chapters: chapters,
                            start: .arrayPosition(plan.arrayPosition),
                            startPosMs: plan.startPosMs,
                            silentWrite: true)
        }
        didScrollToCurrent = true
        DispatchQueue.main.async {
            withAnimation {
                proxy.scrollTo(plan.chapter.chapterId, anchor: .center)
            }
        }
    }

    /// 本书历史快照（SwiftData 本地）。
    private func localHistorySnapshots() -> [HistorySnapshot] {
        let src = album.source
        let albumId = album.albumId
        let fd = FetchDescriptor<HistoryModel>(
            predicate: #Predicate { $0.src == src && $0.albumId == albumId })
        let rows = (try? modelContext.fetch(fd)) ?? []
        return rows.map { HistorySnapshot($0) }
    }

    private func queueAnchorForThisAlbum() -> QueueAnchor? {
        // build 55 · P2-4：这里必须返回**播放器实际装载态**（哪怕装的是另一本书）——
        // b54 只在本专辑时返回 anchor、否则返回 nil，`shouldPrepare` 把 nil 当成
        // 「播放器空闲」→ 暂停态下打开另一本书就把原队列掀掉。
        guard let pm = container?.playbackManager, let cur = pm.currentAlbum else { return nil }
        return QueueAnchor(src: cur.source, albumId: cur.albumId,
                           arrayPosition: pm.currentChapters.indices.contains(pm.currentChapterIdx)
                               ? pm.currentChapterIdx : nil)
    }

    private func progressText(_ plan: OpenResumePlan) -> String {
        let dur = plan.chapter.durationSec.map { Int64($0) * 1000 } ?? plan.target.durationMs
        guard dur > 0 else { return "已播 \(plan.startPosMs / 1000) 秒" }
        let pct = Int(Double(plan.startPosMs) / Double(dur) * 100)
        return "已播 \(min(max(pct, 0), 100))%"
    }

    /// build 36 · 反馈 6：本专辑正在播放时，取播放中章节定位（只定位一次）。
    /// 匹配口径：专辑（source + albumId）一致 且 章节列表含播放中章节（chapterId 匹配）。
    private func scrollToPlayingChapter(proxy: ScrollViewProxy) -> Bool {
        guard !didScrollToCurrent,
              let pm = container?.playbackManager,
              pm.currentAlbum?.albumId == album.albumId,
              pm.currentAlbum?.source == album.source,
              pm.currentChapterIdx >= 0, pm.currentChapterIdx < pm.currentChapters.count else { return false }
        let playing = pm.currentChapters[pm.currentChapterIdx]
        guard let pos = chapters.firstIndex(where: { $0.chapterId == playing.chapterId }) else { return false }
        selectedGroup = ChapterRanges.group(of: pos, total: chapters.count)
        didScrollToCurrent = true
        DispatchQueue.main.async {
            withAnimation {
                proxy.scrollTo(playing.chapterId, anchor: .center)
            }
        }
        return true
    }

    /// 该章节是否为当前章（高亮判定）：播放器装载本书且停在该章 → 是；
    /// 否则回落到「打开书的历史定位章」。
    private func isCurrentChapter(_ ch: Chapter) -> Bool {
        if let pm = container?.playbackManager,
           pm.currentAlbum?.albumId == album.albumId,
           pm.currentAlbum?.source == album.source,
           pm.currentChapterIdx >= 0, pm.currentChapterIdx < pm.currentChapters.count {
            return pm.currentChapters[pm.currentChapterIdx].chapterId == ch.chapterId
        }
        if let plan = resumePlan { return plan.chapter.chapterId == ch.chapterId }
        return false
    }

    private func isChapterListened(_ ch: Chapter) -> Bool {
        completed.contains(ch.chapterId)
    }

    /// UI 增强：章节标题是否自带序号——纯函数见 `ChapterTitleFormatting.hasOwnIndex`，
    /// 与 abts `_ownIndex` 正则等价，单测见 AlbumChapterUITests。
    private func chapterTitleHasOwnIndex(_ title: String) -> Bool {
        ChapterTitleFormatting.hasOwnIndex(title)
    }

    /// 只有确实在出声播放时显示喇叭图标（历史高亮不冒播放态）。
    private func isActivelyPlaying(_ ch: Chapter) -> Bool {
        guard let pm = container?.playbackManager, pm.isPlaying,
              pm.currentAlbum?.albumId == album.albumId,
              pm.currentAlbum?.source == album.source,
              pm.currentChapterIdx >= 0, pm.currentChapterIdx < pm.currentChapters.count else { return false }
        return pm.currentChapters[pm.currentChapterIdx].chapterId == ch.chapterId
    }

    /// 多源章节加载（P0-3 / P1-10：复用容器内 SourceRouter，不再自建 APIClient）
    private func loadChapters(forceRefresh: Bool = false) async {
        guard let router = container?.sourceRouter else { return }
        chapterLoadRevision &+= 1
        let revision = chapterLoadRevision
        isLoading = true
        loadError = nil
        showLastDirectory = false
        do {
            let loaded = try await router.chapters(
                src: album.source,
                albumId: album.albumId,
                detailPath: album.detailPath,
                forceRefresh: forceRefresh)
            guard revision == chapterLoadRevision else { return }
            chapters = loaded
            selectedGroup = min(selectedGroup, max(0, ChapterRanges.count(chapters.count) - 1))
            if !chapters.isEmpty,
               chapters.count >= UserDefaults.standard.integer(forKey: "total_" + album.listeningKey) {
                UserDefaults.standard.set(chapters.count, forKey: "total_" + album.listeningKey)
                UserDefaults.standard.set(0, forKey: "new_"+album.listeningKey)
                ListeningLibrary.shared.revision += 1
            }
        } catch is TingyouNetworkFailure where !chapters.isEmpty {
            guard revision == chapterLoadRevision else { return }
            showLastDirectory = true
        } catch let error as PaidChapterException {
            guard revision == chapterLoadRevision else { return }
            loadError = "该专辑为付费内容，已拦截"
        } catch let urlError as URLError where urlError.code == .cancelled {
            guard revision == chapterLoadRevision else { return }
            // v2.2.5：不向用户透出英文「cancelled」——请求被取消时给出可重试的中文提示。
            loadError = "章节加载中断，请下拉或重新进入重试"
            print("Album chapters cancelled (\(album.source)): \(urlError)")
        } catch {
            guard revision == chapterLoadRevision else { return }
            loadError = "章节加载失败：\(error.localizedDescription)"
            print("Album load error (\(album.source)): \(error)")
        }
        isLoading = false
    }

    /// 点章 / 继续收听的统一入口：先装载并播放，再唤起播放器 sheet。
    private func startPlayback(_ ch: Chapter) {
        playChapter(ch)
        openPlayer()
    }

    /// build 54：点章播放。**点的正是历史定位章**时从历史位置续播
    /// （需求 a/b：不用手动翻找、不用自己拖进度）；其余章从 0 起播（原行为不变）。
    private func playChapter(_ ch: Chapter) {
        let resumeMs: Int64 = {
            guard let plan = resumePlan, plan.chapter.chapterId == ch.chapterId else { return 0 }
            return plan.startPosMs
        }()
        guard let position = chapters.firstIndex(where: { $0.chapterId == ch.chapterId }) else { return }
        container?.playbackManager.playQueue(
            album: album,
            chapters: chapters,
            startArrayPosition: position,
            startPosMs: resumeMs)
    }

    // MARK: - 多选下载

    /// 已下载 / 排队 / 下载中的章节不可再选；未下载与失败（重试）可选。
    private func isDownloadSelectable(_ ch: Chapter) -> Bool {
        switch ChapterDownloadManager.shared.record(
            src: album.source, albumId: album.albumId, chapterIdx: ch.index)?.state {
        case .done, .pending, .downloading: return false
        case .failed, nil: return true
        }
    }

    private func selectionIcon(_ ch: Chapter, position: Int) -> String {
        if !isDownloadSelectable(ch) || selectedPositions.contains(position) {
            return "checkmark.circle.fill"
        }
        return "circle"
    }

    private func selectionIconColor(_ ch: Chapter, position: Int) -> Color {
        selectedPositions.contains(position) ? Color.accentColor : Color.secondary
    }

    private func selectionStatusLabel(_ ch: Chapter) -> String? {
        switch ChapterDownloadManager.shared.record(
            src: album.source, albumId: album.albumId, chapterIdx: ch.index)?.state {
        case .done: return "已下载"
        case .pending, .downloading: return "下载中"
        case .failed, nil: return nil
        }
    }

    private func toggleDownloadSelection(_ row: DirectoryRow) {
        guard isDownloadSelectable(row.chapter) else { return }
        if selectedPositions.contains(row.position) {
            selectedPositions.remove(row.position)
        } else {
            selectedPositions.insert(row.position)
        }
    }

    private var selectableDisplayedPositions: [Int] {
        displayedChapters.filter { isDownloadSelectable($0.chapter) }.map(\.position)
    }

    private var allDisplayedSelected: Bool {
        let selectable = selectableDisplayedPositions
        return !selectable.isEmpty && selectable.allSatisfy { selectedPositions.contains($0) }
    }

    private func exitDownloadSelection() {
        withAnimation(.easeInOut(duration: 0.25)) {
            isSelectingForDownload = false
        }
        // 等操作条滑出动画结束再清计数，避免「已选 N」在动画中跳变 0；
        // 若期间重新进入选择模式则不清（新一轮选择已开始）。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            if !isSelectingForDownload { selectedPositions = [] }
        }
    }

    private func downloadSelectedChapters() {
        let items = selectedPositions.sorted()
            .filter { chapters.indices.contains($0) }
            .map { (chapter: chapters[$0], position: $0) }
        ChapterDownloadManager.shared.enqueueBatch(album: album, chapters: items)
        exitDownloadSelection()
    }

    /// 迷你播放条是否在显示（决定操作条浮多高才不与它重叠）。
    private var hasMiniPlayer: Bool {
        !(container?.playbackManager.currentAlbumTitle.isEmpty ?? true)
    }

    /// 选择模式底部玻璃操作条：全选本组 / 已选计数 / 下载。
    private var downloadSelectionBar: some View {
        HStack(spacing: 16) {
            Button(allDisplayedSelected ? "取消全选" : "全选本组") {
                if allDisplayedSelected {
                    selectedPositions.subtract(selectableDisplayedPositions)
                } else {
                    selectedPositions.formUnion(selectableDisplayedPositions)
                }
            }
            .accessibilityIdentifier("album_download_select_all")
            Spacer()
            Text("已选 \(selectedPositions.count) 章")
                .foregroundStyle(.secondary)
            Button {
                downloadSelectedChapters()
            } label: {
                Text("下载").fontWeight(.semibold)
            }
            .disabled(selectedPositions.isEmpty)
            .accessibilityIdentifier("album_download_selected")
        }
        .font(.subheadline)
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .glassCapsule()
        .padding(.horizontal, 16)
        // 浮在迷你播放条上方；无播放条时浮在底栏上方
        .padding(.bottom, hasMiniPlayer ? 146 : 92)
    }

    /// 章节行下载状态按钮：拆独立子视图隔离 records 读取，
    /// 下载进度变化只重绘按钮本身，不牵连整张章节表。
    private func downloadButton(_ ch: Chapter, position: Int) -> some View {
        ChapterDownloadButton(album: album, chapter: ch, position: position)
    }

    private func formatDuration(_ sec: Int) -> String {
        String(format: "%d:%02d", sec / 60, sec % 60)
    }
}

/// 章节下载状态按钮（未下载=下载图标，排队/下载中=进度圈，已下载=对勾，失败=重试）。
private struct ChapterDownloadButton: View {
    let album: Album
    let chapter: Chapter
    let position: Int
    var body: some View {
        let manager = ChapterDownloadManager.shared
        let record = manager.record(src: album.source, albumId: album.albumId,
                                    chapterIdx: chapter.index)
        switch record?.state {
        case .done:
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.secondary)
                .accessibilityLabel("已下载")
        case .pending, .downloading:
            ProgressView(value: record?.progress ?? 0)
                .progressViewStyle(.circular)
                .controlSize(.small)
                .accessibilityLabel("下载中")
        case .failed:
            Button {
                if let record { manager.retry(id: record.id) }
            } label: {
                Image(systemName: "exclamationmark.arrow.circlepath")
                    .foregroundStyle(.red)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("下载失败，点按重试")
        case nil:
            Button {
                manager.enqueue(album: album, chapter: chapter, position: position)
            } label: {
                Image(systemName: "arrow.down.circle")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("下载本章")
        }
    }
}
