import XCTest
@testable import tingshu

/// 无启动页 + 更新页内卡片守卫。
/// 1. 冷启动直接进书架，无闪屏覆盖层/停留计时，预热只在后台跑；
/// 2. 更新检测结果在「我的」页内展开卡片，不再遮罩弹窗；
/// 3. 自动检测命中且未「暂不更新」时自动展开一次。
final class LaunchAndUpdateTests: XCTestCase {

    private static func source(_ rel: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(rel), encoding: .utf8)
    }

    func testNoSplashAndPreloaderOnIOS() throws {
        let preload = try Self.source("tingshu/Services/LaunchPreloader.swift")
        XCTAssertTrue(preload.contains("static func run(container: AppContainer) async"))
        XCTAssertTrue(preload.contains("categoryId: \"recommend\""))
        XCTAssertFalse(preload.contains("autoCheckOnLaunch"), "更新检测不得在预热里重复")

        let content = try Self.source("tingshu/UI/ContentView.swift")
        XCTAssertFalse(content.contains("SplashView"), "无启动页覆盖层")
        XCTAssertFalse(content.contains("showSplash"))
        XCTAssertFalse(content.contains("preloadReady"), "无就绪信号等待")
        XCTAssertFalse(content.contains("await LaunchPreloader.run(container: container)"),
                       "首帧不得拉发现页元数据；封面由挂载后的列表按本地缓存预热")
        XCTAssertTrue(content.contains("XCTestConfigurationFilePath"),
                      "预热须跳过测试宿主，避免 CI 被请求拖慢")
    }

    func testInlineUpdateCardOnIOS() throws {
        let mine = try Self.source("tingshu/UI/Mine/MineScreen.swift")
        XCTAssertTrue(mine.contains("if showUpdateDialog, let info = updateInfo {"),
                      "更新卡片须在「版本」Section 内展开")
        XCTAssertTrue(mine.contains("updateDialog(info)"))
        XCTAssertTrue(mine.contains("@State private var didAutoPresentUpdate = false"))
        XCTAssertTrue(mine.contains("dismissedVersion != updateAvailableVersion, updateInfo == nil"))
        XCTAssertTrue(mine.contains("Task { await checkUpdate() }"))
        XCTAssertTrue(mine.contains(".background(Color(uiColor: .secondarySystemBackground))"),
                      "卡片不得再是黑色遮罩弹窗")
        XCTAssertFalse(mine.contains("Color.black.opacity(0.38)"), "遮罩须移除")
    }

    func testSplashAndInlineUpdateOnAndroid() throws {
        let splash = try Self.source("../../android_app/lib/ios_style/splash_screen.dart")
        XCTAssertTrue(splash.contains("class LaunchSplash extends StatefulWidget"))
        XCTAssertTrue(splash.contains("static const _totalTicks = 60"))
        XCTAssertTrue(splash.contains("static const _minTicks = 16"), "0.8s 最小展示")
        XCTAssertTrue(splash.contains("Duration(milliseconds: 50)"))
        XCTAssertTrue(splash.contains("_preloadDone"), "预热完成就绪信号")
        XCTAssertTrue(splash.contains("tick >= _minTicks && _preloadDone"), "预热完成即提前结束")
        XCTAssertTrue(splash.contains("_warm(router, SourceRegistry.ytysxs, 'yanqing')"))
        XCTAssertTrue(splash.contains("if (_done) return widget.child;"))

        let app = try Self.source("../../android_app/lib/ios_style/app.dart")
        XCTAssertTrue(app.contains("const LaunchSplash(child: HomeShell())"),
                      "移动端仍须 LaunchSplash + HomeShell")

        let mine = try Self.source("../../android_app/lib/ios_style/mine_screen.dart")
        XCTAssertTrue(mine.contains("bool _didAutoPresentUpdate = false"))
        XCTAssertTrue(mine.contains("_dismissedVersion != v &&"))
        XCTAssertTrue(mine.contains("await _checkUpdate(context);"),
                      "自动检测命中后须展开页内面板，而非只写红点")
    }
}
