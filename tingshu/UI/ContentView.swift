import SwiftUI
import SwiftData
import UIKit

/// 橘听根界面：底栏「听书 / 设置」+ 右侧独立搜索圆圈，默认打开听书。
/// 听书 = 大标题下分段胶囊「书架 | 发现」+ 右上…菜单（下载/历史/书架管理）；
/// 搜索圆圈 = 独立搜索页；设置 = 资料卡统计/外观/AI小结/清理缓存/备份/关于。
/// 液态玻璃只用控件层：iOS 26 原生 TabView 底栏 + 迷你播放条材质，
/// 正文区保持简约，白蓝基调（系统蓝强调，橙只留图标/默认头像）。
/// 无启动页：冷启动直接进书架，预热与恢复会话都在后台跑，不阻塞首屏。
struct ContentView: View {
    @State private var selectedTab = 0
    @State private var showPlayer = false
    @Namespace private var playerTransition
    @Environment(\.colorScheme) private var applicationColorScheme
    /// 选择模式（章节多选 / 下载多选）期间隐藏迷你播放条，
    /// 避免与底部操作条叠层挡行；退出选择模式由子页面恢复。
    @State private var miniPlayerHiddenForSelection = false
    @Environment(\.appContainer) private var container
    @State private var didRestoreOnLaunch = false
    @State private var showStorageRecovery = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ZStack {
            TabView(selection: $selectedTab) {
                Tab("听书", systemImage: "headphones", value: 0) {
                    ListeningHomeScreen(onOpenPlayer: { showPlayer = true })
                        .environment(\.coverPrefetchEnabled, selectedTab == 0 && !showPlayer && scenePhase == .active)
                }
                Tab("设置", systemImage: "gearshape", value: 1) {
                    MineScreen()
                }
                Tab(value: 2, role: .search) {
                    DiscoverScreen(
                        mode: .search,
                        onOpenAlbum: { _ in },
                        onOpenPlayer: { showPlayer = true }
                    )
                    .environment(\.coverPrefetchEnabled, selectedTab == 2 && !showPlayer && scenePhase == .active)
                }
            }
            .tint(Color.accentColor) // 白蓝基调：底栏选中/链接/segmented 统一系统蓝
            .modifier(MiniPlayerAccessory(
                isEnabled: selectedTab != 2 && !miniPlayerHiddenForSelection,
                onTap: { showPlayer = true }, transitionNamespace: playerTransition))

            // iOS 26 以下回退：legacyOverlay 悬浮胶囊，底距照 Coda
            // FloatingChrome：bottomMargin 6 + tabBarHeight 64 + barSpacing 8。
            // iOS 26 走系统 tabViewBottomAccessory（见下方 modifier），
            // 尺寸/玻璃/与底栏间距由系统容器给，与 Coda 同形态。
            if #unavailable(iOS 26.0) {
                VStack {
                    Spacer()
                    if selectedTab != 2 && !miniPlayerHiddenForSelection {
                        MiniPlayerBar(onTap: { showPlayer = true }, transitionNamespace: playerTransition)
                            .padding(.bottom, 78)
                    }
                }
                .ignoresSafeArea(.keyboard)
            }
        }
        .fullScreenCover(isPresented: $showPlayer) {
            PlayerScreen(sheetColorScheme: ThemeStore.colorScheme(
                for: container?.themeStore.appliedThemeMode ?? ThemeStore.MODE_FOLLOW_SYSTEM) ?? applicationColorScheme)
                // Coda IOSMainWindow.zoomNowPlayingRoot: system owns interactive
                // shrink-to-mini-player dismissal, including pan cancellation.
                .navigationTransition(.zoom(sourceID: "nowPlayingSurface", in: playerTransition))
                .presentationBackground(.clear)
        }
        .environment(\.openPlayer, { showPlayer = true })
        .environment(\.setMiniPlayerHidden, { miniPlayerHiddenForSelection = $0 })
        .transaction { if reduceMotion { $0.animation = nil } }
        .onChange(of: scenePhase) { _, phase in
            CoverImagePrefetchPolicy.shared.setForeground(phase == .active)
        }
        .alert("数据恢复提示", isPresented: $showStorageRecovery) {
            Button("知道了", role: .cancel) {}
        } message: { Text(container?.storageRecoveryMessage ?? "") }
        .onOpenURL { url in
            guard let action = HomeShortcuts.action(for: url) else { return }
            NotificationCenter.default.post(
                name: .homeShortcutAction, object: action)
        }
        .onReceive(NotificationCenter.default.publisher(for: .homeShortcutAction)) { note in
            guard let action = note.object as? String else { return }
            switch action {
            case HomeShortcuts.actionResume:
                showPlayer = true
            case HomeShortcuts.actionSearch:
                selectedTab = 2
            default:
                break
            }
        }
        .task {
            CoverImagePrefetchPolicy.shared.setForeground(scenePhase == .active)
            // Let the shelf shell mount before optional restore/prewarm work.
            await Task.yield()
            guard !Task.isCancelled else { return }
            showStorageRecovery = container?.storageRecoveryMessage != nil
            if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil,
               let container {
                container.appIconStore.restore()
                HomeShortcuts.refresh(lastAlbumTitle: nil)
                Task.detached(priority: .utility) { TingYouApp.ensureDocumentsPlaceholder() }
                container.shelfUpdates.startIfNeeded(container: container)
                // Discovery owns its load when first visited; no launch-time
                // rank/image prewarm competes with the shelf's first frame.
            }
            guard !didRestoreOnLaunch else { return }
            didRestoreOnLaunch = true
            guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil
                else { return }
            await restoreLastSession()
        }
    }

    /// 启动恢复：读最新一条 HistoryModel → HistoryResumePlanner 重建队列 →
    /// prepareQueue（不调 play()）。拉取失败降级单章（planner 内建）。
    /// 无历史 / 无容器（预览态）保持现状不动。
    private func restoreLastSession() async {
        guard let container else { return }
        let ctx = container.modelContainer.mainContext
        try? PlaybackCheckpoint.restore(into: ctx)
        var descriptor = FetchDescriptor<HistoryModel>(
            predicate: HistoryModel.visibleHistory,
            sortBy: [SortDescriptor(\.updatedAt, order: .reverse)])
        descriptor.fetchLimit = 1
        guard let latest = try? ctx.fetch(descriptor).first else { return }
        let clearedAt = ListeningLibrary.shared.historyClearedAt

        let album = Album(
            albumId: latest.albumId, title: latest.albumTitle, author: nil, teller: nil,
            coverUrl: latest.coverUrl, intro: nil, category: nil, categoryId: nil,
            type: nil, typeId: nil, status: nil, chapterCount: nil,
            updatedAt: nil, playCount: nil, available: true,
            source: latest.src, detailPath: latest.detailPath
        )
        guard container.playbackManager.currentAlbum == nil else { return }
        // 进入即显示：先用历史记录同步种子迷你条（书名/封面/章节），
        // 目录网络拉取完成后再 prepareQueue 无缝接管，不等恢复才浮现。
        container.playbackManager.seedRestoredMiniPlayer(
            album: album, chapterTitle: latest.chapterTitle)
        PlayerArtworkStore.shared.restore(url: latest.coverUrl, source: latest.src)
        let router = container.sourceRouter
        let planner = HistoryResumePlanner(fetchChapters: { src, albumId, detailPath in
            // sourceRouter 为非可选值（CI 编译错误修正：guard let 不成立），直接使用
            return try await router.chapters(src: src, albumId: albumId, detailPath: detailPath)
        })
        let outcome = await planner.plan(
            src: latest.src, albumId: latest.albumId, detailPath: latest.detailPath,
            chapterIdx: latest.chapterIdx, chapterTitle: latest.chapterTitle
        )
        // 恢复不出声：prepareQueue 只装载（autoPlay:false），不调用 play()。
        // 迷你播放条由 currentAlbum 驱动自然显示，用户点播放续听。
        // build 54 · 需求 c（1 基源早一章缺陷修复）：`HistoryResumePlanner.locate`
        // 给出的是**数组位置（0 基）**，旧实现传 `startIdx:` 会被当成「章 index 值」
        // 再匹配一次——1 基源上位置 k-1 命中章号 k-1，启动恢复稳定早一章。
        // 现显式走 `start:` 的 `.arrayPosition`，不做二次猜测。
        // 请求目录期间可能已经清空历史，不能再加载之前的书。
        guard clearedAt == ListeningLibrary.shared.historyClearedAt,
              container.playbackManager.currentAlbum?.listeningKey == album.listeningKey,
              container.playbackManager.currentChapters.isEmpty else { return }
        switch outcome {
        // build 54 · 需求 c：启动恢复同样 silentWrite——恢复是「读取历史」而非「产生进度」，
        // 若照写会把本书 updatedAt 顶成「现在」，覆盖用户上次真实收听的位置，
        // 下次打开书就会定位到本次装载点而非上次收听点。用户真点播放才落历史。
        case .fullQueue(let chapters, _):
            guard let startIdx = ListeningLibrary.verifiedPosition(in: chapters, index: latest.chapterIdx, title: latest.chapterTitle) else { return }
            container.playbackManager.prepareQueue(
                album: album, chapters: chapters,
                start: .arrayPosition(startIdx), startPosMs: ListeningLibrary.resume(latest.positionMs, since: latest.updatedAt),
                silentWrite: true
            )
        case .singleChapter(let chapter):
            let key = PlayUri.build(src: latest.src, albumId: latest.albumId, chapterIdx: latest.chapterIdx)
            let downloaded = ChapterDownloadManager.localFileURL(
                src: latest.src, albumId: latest.albumId, chapterIdx: latest.chapterIdx)
            guard downloaded != nil || ChapterAudioCache.shared.cachedFileURL(forKey: key) != nil else { return }
            container.playbackManager.prepareQueue(
                album: album, chapters: [chapter],
                start: .arrayPosition(0), startPosMs: ListeningLibrary.resume(latest.positionMs, since: latest.updatedAt),
                silentWrite: true
            )
        }
    }
}


/// 照 Coda IOSMiniPlayerAccessory：iOS 26 系统 bottom accessory 容器，
/// placement 内嵌时 inlineAccessory（封面 30、无上下章/章节行），
/// 展开时 bottomAccessory（封面 40、按钮 36/图标 20、padding h12 v6）。
/// 搜索 Tab / 选择模式隐藏：26.1 用 isEnabled，26.0 条件内容。
private struct MiniPlayerAccessory: ViewModifier {
    let isEnabled: Bool
    let onTap: () -> Void
    let transitionNamespace: Namespace.ID
    func body(content: Content) -> some View {
        if #available(iOS 26.1, *) {
            content.tabViewBottomAccessory(isEnabled: isEnabled) { accessory }
        } else if #available(iOS 26.0, *) {
            content.tabViewBottomAccessory {
                if isEnabled { accessory }
            }
        } else {
            content
        }
    }
    @ViewBuilder private var accessory: some View {
        if #available(iOS 26.0, *) {
            MiniPlayerAccessoryContent(onTap: onTap, transitionNamespace: transitionNamespace)
        }
    }
}

@available(iOS 26.0, *)
private struct MiniPlayerAccessoryContent: View {
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement
    let onTap: () -> Void
    let transitionNamespace: Namespace.ID
    var body: some View {
        MiniPlayerBar(onTap: onTap,
                      presentation: (placement.map { $0 == .inline } ?? true)
                          ? .inlineAccessory : .bottomAccessory,
                      transitionNamespace: transitionNamespace)
    }
}
