import SwiftUI
import SwiftData
import UIKit

/// 橘听根界面：底栏「书架 / 发现 / 设置」+ 右侧独立搜索圆圈，默认打开书架。
/// 书架 = 收藏书籍；发现 = 榜单/评书/小说分段浏览；搜索圆圈 = 独立搜索页；
/// 设置 = 听书历史、外观、缓存与关于。
/// 液态玻璃只用控件层：iOS 26 原生 TabView 底栏 + 迷你播放条材质，
/// 正文区保持简约，白蓝基调（系统蓝强调，橙只留图标/默认头像）。
/// 无启动页：冷启动直接进书架，预热与恢复会话都在后台跑，不阻塞首屏。
struct ContentView: View {
    @State private var selectedTab = 0
    @State private var showPlayer = false
    /// 选择模式（章节多选 / 我的下载多选）期间隐藏迷你播放条，
    /// 避免与底部操作条叠层挡行；退出选择模式由子页面恢复。
    @State private var miniPlayerHiddenForSelection = false
    @Environment(\.appContainer) private var container
    @State private var didRestoreOnLaunch = false

    var body: some View {
        ZStack {
            TabView(selection: $selectedTab) {
                Tab("书架", systemImage: "books.vertical", value: 0) {
                    ShelfScreen()
                }
                Tab("发现", systemImage: "safari", value: 1) {
                    DiscoverScreen(
                        onOpenAlbum: { _ in },
                        onOpenPlayer: { showPlayer = true }
                    )
                }
                Tab("设置", systemImage: "gearshape", value: 2) {
                    MineScreen()
                }
                Tab(value: 3, role: .search) {
                    DiscoverScreen(
                        mode: .search,
                        onOpenAlbum: { _ in },
                        onOpenPlayer: { showPlayer = true }
                    )
                }
            }
            .tint(Color.accentColor) // 白蓝基调：底栏选中/链接/segmented 统一系统蓝

            VStack {
                Spacer()
                // 搜索 Tab / 选择模式隐藏迷你播放条：此前抬高到搜索框上方
                // 会挡结果列表，选择模式会与底部操作条叠层挡行；
                // 隐藏只是不显示，播放不中断，离开后恢复。
                if selectedTab != 3 && !miniPlayerHiddenForSelection {
                    MiniPlayerBar(onTap: { showPlayer = true })
                        // iOS 26 浮动底栏上方留呼吸间距，避免与底栏重叠。
                        .padding(.bottom, 72)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.easeInOut(duration: 0.25), value: selectedTab)
            .animation(.easeInOut(duration: 0.25), value: miniPlayerHiddenForSelection)
            .ignoresSafeArea(.keyboard)
        }
        .sheet(isPresented: $showPlayer) {
            PlayerScreen()
        }
        .environment(\.openPlayer, { showPlayer = true })
        .environment(\.setMiniPlayerHidden, { miniPlayerHiddenForSelection = $0 })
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
                selectedTab = 3
            default:
                break
            }
        }
        .task {
            if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil,
               let container {
                container.shelfUpdates.startIfNeeded(container: container)
                // 后台预热发现页，不阻塞首屏、无就绪信号等待。
                Task { await LaunchPreloader.run(container: container) }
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
        let descriptor = FetchDescriptor<HistoryModel>(
            predicate: HistoryModel.visibleHistory,
            sortBy: [SortDescriptor(\.updatedAt, order: .reverse)])
        guard let latest = try? ctx.fetch(descriptor).first else { return }
        let clearedAt = ListeningLibrary.shared.historyClearedAt

        let album = Album(
            albumId: latest.albumId, title: latest.albumTitle, author: nil, teller: nil,
            coverUrl: latest.coverUrl, intro: nil, category: nil, categoryId: nil,
            type: nil, typeId: nil, status: nil, chapterCount: nil,
            updatedAt: nil, playCount: nil, available: true,
            source: latest.src, detailPath: latest.detailPath
        )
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
              container.playbackManager.currentAlbum == nil else { return }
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
            guard ChapterAudioCache.shared.cachedFileURL(forKey: key) != nil else { return }
            container.playbackManager.prepareQueue(
                album: album, chapters: [chapter],
                start: .arrayPosition(0), startPosMs: ListeningLibrary.resume(latest.positionMs, since: latest.updatedAt),
                silentWrite: true
            )
        }
    }
}
