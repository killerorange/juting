import Foundation

/// 冷启动后台预加载（无启动页，首屏直接进书架，预热不阻塞界面）。
///
/// 原则：
/// - 全部失败静默，不阻塞进入主界面；
/// - 复用既有 SourceRouter，不新增网络出口；
/// - 更新检测不在这里重复发起；
/// - 章节信息由 PlaybackManager.restoreLastSession 与悦听详情预取承担，
///   这里不再重复拉取，避免冷启动请求放大。
///
/// 发现页首屏（榜单·推荐）预热结果必须真正落到发现页磁盘缓存，
/// 否则只是白发一遍请求：用户点进发现页时缓存未命中、还要等网络，
/// 且与预热重复请求。落盘后 DiscoverViewModel 首帧读缓存秒显，
/// 后台再静默刷新；预热还在跑时进发现页则等同一请求（见
/// awaitRecommendIfRunning），不重复发请求。顺带预取首屏封面进
/// CoverImageCache，用户切过去时封面已在内存/磁盘，不逐张等图。
@MainActor
enum LaunchPreloader {

    /// 正在跑的推荐页预热任务（发现页首次加载可搭同一请求）。
    private static var recommendTask: Task<(albums: [Album], hasMore: Bool)?, Never>?

    /// 预热发现页默认首屏（榜单·推荐第 1 页）。
    static func run(container: AppContainer) async {
        if let existing = recommendTask {
            _ = await existing.value
            return
        }
        let task = Task<(albums: [Album], hasMore: Bool)?, Never> {
            await warmRecommend(container)
        }
        recommendTask = task
        _ = await task.value
        // 只清自己这一轮；等待者已拿到 task 引用，不受影响。
        if recommendTask == task { recommendTask = nil }
    }

    /// 预热还在跑时返回其结果（失败/空返回 nil，调用方走正常请求）；
    /// 没在跑返回 nil（已完成的结果在磁盘缓存里，调用方读缓存）。
    static func awaitRecommendIfRunning() async -> (albums: [Album], hasMore: Bool)? {
        guard let task = recommendTask else { return nil }
        guard let result = await task.value, !result.albums.isEmpty else { return nil }
        return result
    }

    private static func warmRecommend(
        _ container: AppContainer
    ) async -> (albums: [Album], hasMore: Bool)? {
        guard let result = try? await container.sourceRouter.discoverCategory(
            src: SourceRegistry.TINGYOU, categoryId: "recommend", page: 1),
            !result.albums.isEmpty else { return nil }
        // 与 DiscoverViewModel 相同的缓存键（tingyou|recommend），
        // 写入放后台，不占主线程。
        let albums = result.albums
        Task.detached(priority: .utility) {
            try? DiskDiscoverCache().saveSection("tingyou|recommend", albums: albums)
        }
        // 保留可选发现预热入口，但不在启动时调用。即使将来启用，
        // 也只提交六张低优先级候选，受总六并发/最多一个预取限制。
        // 不等封面下完才返回数据——搭预热请求的发现页先上书单，
        // 封面随后逐张补齐（与正常加载同一体验）。
        Task {
            await withTaskGroup(of: Void.self) { group in
                for album in albums.prefix(6) {
                    guard let cover = album.coverUrl, let url = URL(string: cover) else { continue }
                    let source = album.source
                    group.addTask {
                        _ = await CoverImageCache.shared.image(for: url, source: source, priority: .prefetch)
                    }
                }
            }
        }
        return result
    }
}
