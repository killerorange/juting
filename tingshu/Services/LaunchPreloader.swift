import Foundation

/// 冷启动后台预加载（无启动页，首屏直接进书架，预热不阻塞界面）。
///
/// 原则：
/// - 全部失败静默，不阻塞进入主界面；
/// - 复用既有 SourceRouter，不新增网络出口；
/// - 更新检测不在这里重复发起；
/// - 章节信息由 PlaybackManager.restoreLastSession 与悦听详情预取承担，
///   这里不再重复拉取，避免冷启动请求放大。
@MainActor
enum LaunchPreloader {

    /// 并发预热两源发现页第一页（听友FM / 悦听）。
    static func run(container: AppContainer) async {
        // 橘听：只预热听友推荐页。
        await warm(container, SourceRegistry.TINGYOU, "recommend")
    }

    private static func warm(_ container: AppContainer,
                             _ source: String,
                             _ category: String) async {
        _ = try? await container.sourceRouter.discoverCategory(
            src: source, categoryId: category, page: 1)
    }
}
