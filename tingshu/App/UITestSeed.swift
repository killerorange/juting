#if DEBUG
import Foundation
import SwiftData

/// UI 自动测试种子数据：仅 DEBUG 编译，正式 Release IPA 不含此代码。
/// 启动参数带 `-JutingUITestSeed` 时注入一本种子书（书架/历史/已听/统计），
/// 并把播放器静默装载到第 3 章，让模拟器截图不绑实时网络。
/// 种子源 `uitest` 不在 SourceRouter 路由表内，详情章节加载本地抛错，
/// 不会发出真实请求。
@MainActor
enum UITestSeed {
    static let argument = "-JutingUITestSeed"
    static let albumId: Int64 = 990_001
    static let source = "uitest"
    static var key: String { "\(source):\(albumId)" }

    static func applyIfRequested(container: AppContainer) {
        guard ProcessInfo.processInfo.arguments.contains(argument) else { return }
        let context = container.modelContainer.mainContext
        // 确定性种子：先清旧收藏/历史，避免模拟器残留数据干扰截图断言。
        if let favorites = try? context.fetch(FetchDescriptor<FavoriteModel>()) {
            favorites.forEach { context.delete($0) }
        }
        if let histories = try? context.fetch(FetchDescriptor<HistoryModel>()) {
            histories.forEach { context.delete($0) }
        }
        context.insert(FavoriteModel(
            src: source, albumId: albumId, title: "自动测试书",
            author: "测试作者", teller: "测试播音", coverUrl: nil,
            chapterCount: 12, createdAt: 1_767_225_600_000))
        context.insert(HistoryModel(
            src: source, albumId: albumId, albumTitle: "自动测试书",
            chapterIdx: 3, chapterTitle: "第3章 种子章节",
            positionMs: 152_000, durationMs: 600_000,
            updatedAt: Int64(Date().timeIntervalSince1970 * 1000)))
        try? context.save()

        let defaults = UserDefaults.standard
        defaults.set("小橘", forKey: "profile_name")
        defaults.set(true, forKey: "shelf_grid")
        defaults.set(12, forKey: "total_" + key)
        defaults.set(2, forKey: "new_" + key)
        defaults.set(false, forKey: AutoDownloadSettings.enabledKey)
        defaults.set(false, forKey: "live_subtitles_enabled")
        defaults.set(5, forKey: AutoDownloadSettings.countKey)

        // 统计种子：累计 75 分钟，今天 45 分钟，单书排行可见。
        let today = ListeningTimeStore.todayKey()
        let hour = ListeningTimeStore.hourKey()
        defaults.set(75 * 60_000, forKey: "listening_total_ms")
        defaults.set(today, forKey: "listening_day")
        defaults.set(45 * 60_000, forKey: "listening_today_ms")
        defaults.set([today: NSNumber(value: 45 * 60_000)],
                     forKey: "listening_daily_ms")
        defaults.set([hour: NSNumber(value: 45 * 60_000)],
                     forKey: "listening_hourly_ms")
        defaults.set([key: NSNumber(value: 45 * 60_000)],
                     forKey: "listening_book_ms")
        defaults.set(["\(key)|\(today)": NSNumber(value: 45 * 60_000)],
                     forKey: "listening_book_daily_ms")
        defaults.set(["\(key)|\(hour)": NSNumber(value: 45 * 60_000)],
                     forKey: "listening_book_hourly_ms")
        defaults.set([key: "自动测试书"], forKey: "listening_book_title")
        defaults.set(1, forKey: "listening_streak_days")
        defaults.set(today, forKey: "listening_last_day")

        ListeningLibrary.shared.clear(key)
        ListeningLibrary.shared.setFinished([990_101, 990_102], key: key, value: true)

        let album = Album(
            albumId: albumId, title: "自动测试书", author: "测试作者",
            teller: "测试播音", coverUrl: nil, intro: nil, category: nil,
            categoryId: nil, type: nil, typeId: nil, status: nil,
            chapterCount: 12, updatedAt: nil, playCount: nil,
            available: true, source: source, detailPath: nil)
        let chapters = (1...12).map {
            Chapter(chapterId: 990_100 + Int64($0), index: $0,
                    title: "第\($0)章 种子章节", durationSec: 600)
        }
        // 文稿种子：第 3 章整章文稿，续听位置 152 秒落在第 3 句，
        // UI 截图验文稿卡/当前句高亮，不绑真实识别。
        let transcript = TranscriptDocument(
            source: source, albumId: albumId, chapterIndex: 3,
            chapterId: 990_103, chapterTitle: "第3章 种子章节",
            engine: "analyzer", createdAt: 1_767_225_600_000,
            durationMs: 600_000,
            sentences: [
                .init(id: 0, startMs: 0, endMs: 58_000,
                      text: "本文稿由AI生成，这是种子文稿的第一句。"),
                .init(id: 1, startMs: 60_000, endMs: 118_000,
                      text: "第二句用来验证句子列表与时间戳排列。"),
                .init(id: 2, startMs: 120_000, endMs: 178_000,
                      text: "当前播放位置在这一句，应当高亮跟随。"),
                .init(id: 3, startMs: 180_000, endMs: 238_000,
                      text: "点按任意一句可以跳转到对应位置收听。"),
                .init(id: 4, startMs: 240_000, endMs: 298_000,
                      text: "文稿生成后缓存在本地，下次打开直接显示。"),
            ])
        try? TranscriptStore.shared.save(transcript)

        container.playbackManager.prepareQueue(
            album: album, chapters: chapters,
            start: .arrayPosition(2), startPosMs: 152_000, silentWrite: true)
    }
}
#endif
