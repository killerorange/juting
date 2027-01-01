import XCTest

/// 橘听模拟器 UI 测试（自动测试推广首批）。
/// 种子数据由 DEBUG 专属 `-JutingUITestSeed` 注入（正式包不编译该代码），
/// 不绑实时网络：详情章节接口对种子源本地抛错，断言只看导航与爱心状态。
/// 每步截图 keepAlways，CI 随 xcresult 上传供亲眼检查白屏/重叠/错位。
/// 真机项不在此测：在线起播切章、后台播放、锁屏控制、字幕权限、
/// LiveContainer 容器文件可见性。
final class JutingAutoUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() async throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments += ["-JutingUITestSeed"]
        app.launch()
    }

    private func screenshot(_ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func element(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    func testMainFlowWithScreenshots() {
        // 1) 听书页首屏（v1.3.0 底栏听书/设置+搜索圆圈）：
        // 大标题听书 + 分段胶囊书架|发现，书架段种子书 + 迷你播放条
        let seedBook = element("shelf_book_uitest:990001")
        XCTAssertTrue(seedBook.waitForExistence(timeout: 10), "书架种子书未出现")
        XCTAssertTrue(app.tabBars.buttons["听书"].exists)
        XCTAssertTrue(app.tabBars.buttons["设置"].exists)
        XCTAssertTrue(element("segment_shelf").exists)
        XCTAssertTrue(element("segment_discover").exists)
        screenshot("01-listening-shelf")

        // 2) 详情页：爱心为已加入态（移出书架），点按切到未加入再切回
        seedBook.tap()
        XCTAssertTrue(element("album_screen_title").waitForExistence(timeout: 10),
                      "详情页未打开")
        let heart = element("album_favorite_toggle")
        XCTAssertTrue(heart.waitForExistence(timeout: 5), "详情页爱心未出现")
        XCTAssertEqual(heart.label, "移出书架", "种子书应在书架，爱心实心态")
        screenshot("02-album-detail-heart-on")
        heart.tap()
        XCTAssertTrue(app.buttons["加入书架"].waitForExistence(timeout: 5),
                      "点爱心后应切未加入态")
        screenshot("03-album-detail-heart-off")
        app.buttons["加入书架"].tap()
        XCTAssertTrue(app.buttons["移出书架"].waitForExistence(timeout: 5),
                      "再点爱心应切回已加入态")

        // 返回书架，点迷你播放条进播放页，爱心状态与详情同步
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(seedBook.waitForExistence(timeout: 10), "返回书架失败")
        // 迷你条章节名唯一（书架卡片只有书名），点它进播放页
        let miniChapter = app.staticTexts["第3章 种子章节"].firstMatch
        XCTAssertTrue(miniChapter.waitForExistence(timeout: 5), "迷你播放条未出现")
        miniChapter.tap()
        // v1.3.0 Coda 版式：播放页星星（实心=在书架）与详情同步
        let playerStar = element("player_star")
        if !playerStar.waitForExistence(timeout: 10) {
            // zoom 转场偶发点按未打开，重试点迷你条
            miniChapter.tap()
        }
        XCTAssertTrue(playerStar.waitForExistence(timeout: 15),
                      "播放页星星未出现")
        XCTAssertEqual(playerStar.label, "移出书架", "星星应与详情同步为在书架")
        screenshot("04-player-cover")
        playerStar.tap()
        XCTAssertTrue(app.buttons["加入书架"].waitForExistence(timeout: 5),
                      "播放页点星星应切未加入态")
        app.buttons["加入书架"].tap()
        XCTAssertTrue(app.buttons["移出书架"].waitForExistence(timeout: 5))

        // 文稿页：点底行「文稿」切三行文稿，当前句（152 秒处第 3 句）可见；
        // 点上一句跳转后文稿仍在（seek 不关卡）。
        element("player_transcript").tap()
        XCTAssertTrue(element("transcript_card").waitForExistence(timeout: 5),
                      "文稿页未显示")
        let currentSentence = element("transcript_sentence_2")
        XCTAssertTrue(currentSentence.waitForExistence(timeout: 5),
                      "文稿当前句未出现")
        screenshot("05-transcript")
        element("transcript_sentence_1").tap()
        XCTAssertTrue(element("transcript_card").waitForExistence(timeout: 5),
                      "点句跳转后文稿卡应保留")
        // 点小封面收起播放页回书架
        element("player_collapse_cover").tap()
        XCTAssertTrue(seedBook.waitForExistence(timeout: 10), "收起播放页失败")
        // v1.3.0 迷你播放栏：上一章/暂停/下一章钮与细进度线
        XCTAssertTrue(element("mini_previous_chapter").waitForExistence(timeout: 5),
                      "迷你栏上一章钮未出现")
        XCTAssertTrue(element("mini_next_chapter").exists, "迷你栏下一章钮未出现")
        screenshot("05b-mini-player")

        // 4) 听书页…菜单（下载/听书历史/书架管理）截图后收起，
        // 再切发现分段（只断言页面骨架，不等实时榜单数据）
        element("listening_home_more").tap()
        XCTAssertTrue(app.buttons["下载"].waitForExistence(timeout: 5),
                      "听书页…菜单未出现")
        screenshot("06-listening-more-menu")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        element("segment_discover").tap()
        XCTAssertTrue(element("segment_discover").waitForExistence(timeout: 5))
        screenshot("06b-listening-discover")
        element("segment_shelf").tap()

        // 5) 设置页资料卡 → 收听统计
        // 顺序注意：搜索放最后。iOS 26 点搜索圆圈后底栏形变成搜索框，
        // 其余 Tab 钮命中点移出屏幕（构建 #43 实测 {-1,-1} 点不到），
        // 先测设置再进搜索，避免依赖系统取消形变的退出路径。
        XCTAssertTrue(app.tabBars.buttons["设置"].waitForExistence(timeout: 10))
        app.tabBars.buttons["设置"].tap()
        XCTAssertTrue(element("profile_avatar").waitForExistence(timeout: 10),
                      "设置资料卡未出现")
        XCTAssertTrue(app.staticTexts["收听时长"].exists)
        screenshot("07-settings-profile")
        app.staticTexts["收听时长"].tap()
        XCTAssertTrue(app.navigationBars["收听统计"].waitForExistence(timeout: 10),
                      "收听统计页未出现")
        XCTAssertTrue(app.staticTexts["单书排行"].waitForExistence(timeout: 5),
                      "统计页种子排行未出现")
        screenshot("08-listening-stats")
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(element("profile_avatar").waitForExistence(timeout: 10),
                      "返回设置页失败")

        // 6) 搜索圆圈：点底栏右侧搜索入口进搜索页（放最后，见上）
        let searchTab = app.tabBars.buttons["搜索"]
        if searchTab.exists {
            searchTab.tap()
        } else {
            // iOS 26 搜索圆圈无文字标签时点底栏最右侧区域
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.94)).tap()
        }
        XCTAssertTrue(app.navigationBars["搜索"].waitForExistence(timeout: 10),
                      "搜索页未出现")
        screenshot("09-search")
    }
}
