import Foundation
import Observation
import SwiftUI

/// 外观唯一数据源。
/// 修复（Bug 3）：原实现是普通类 + MineScreen 里另有一份 @AppStorage("theme_mode") 双入口，
/// 且全工程无任何 .preferredColorScheme 消费——设置只存不用，切换外观无效果。
/// 现改为 @Observable，UI 在根视图读取 themeMode 驱动 .preferredColorScheme，切换即时生效。
@Observable
@MainActor
final class ThemeStore {
    static let MODE_LIGHT = 0
    static let MODE_DARK = 1
    static let MODE_FOLLOW_SYSTEM = 2

    static let storageKey = "theme_mode"

    private let defaults: UserDefaults

    /// 用户选中的模式（0 浅色 / 1 深色 / 2 跟随系统）。
    /// 菜单对勾与设置行右侧文字读这个值，点选后立即更新并保存。
    var themeMode: Int {
        didSet {
            guard oldValue != themeMode else { return }
            defaults.set(themeMode, forKey: Self.storageKey)
        }
    }

    /// 已应用到根视图的模式。橘听：外观菜单点选后若立刻改根视图
    /// preferredColorScheme，菜单收起动画还没结束就会全树翻色，
    /// 液态玻璃底栏/菜单残影一起重算，真机表现为卡顿和黑块。
    /// 因此选中值先保存，应用值等菜单收起（约 0.35s）后再平滑切换。
    private(set) var appliedThemeMode: Int

    @ObservationIgnored private var pendingApplyTask: Task<Void, Never>?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        // 未设置时默认跟随系统（与原 @AppStorage 默认值 2 一致）
        let initialMode = defaults.object(forKey: Self.storageKey) == nil
            ? Self.MODE_FOLLOW_SYSTEM
            : defaults.integer(forKey: Self.storageKey)
        themeMode = initialMode
        appliedThemeMode = initialMode
    }

    func setMode(_ mode: Int) {
        let clamped = min(max(mode, Self.MODE_LIGHT), Self.MODE_FOLLOW_SYSTEM)
        themeMode = clamped

        pendingApplyTask?.cancel()
        pendingApplyTask = nil
        guard clamped != appliedThemeMode else { return }

        pendingApplyTask = Task { @MainActor [weak self] in
            // 等原生 Menu 收起动画结束，再翻色，避免与菜单/玻璃底栏同帧重算。
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled, let self, self.themeMode == clamped else { return }
            withAnimation(CodaPageMotion.smooth) {
                self.appliedThemeMode = clamped
            }
            self.pendingApplyTask = nil
        }
    }

    /// 0/1/2 → ColorScheme 映射（nil = 跟随系统）；纯函数，根视图与单测共用
    static func colorScheme(for mode: Int) -> ColorScheme? {
        switch mode {
        case MODE_LIGHT: return .light
        case MODE_DARK: return .dark
        default: return nil
        }
    }
}

/// 收听时长唯一数据源：播放器周期结算写入，统计页/资料卡读 revision 刷新。
/// 必须共用同一实例（AppContainer 注入 PlaybackManager），
/// 否则写入方 bump 的 revision 界面读不到，统计停在旧值。
@Observable
final class ListeningTimeStore {
    /// 每次结算/删统计后 +1；界面读它登记观察，15 秒一结算只重绘统计相关视图。
    private(set) var revision = 0
    private let kTotal = "listening_total_ms"
    private let kToday = "listening_today_ms"
    private let kDay = "listening_day"
    // v2.0.10：连续听书天数（纯本地，无账号、无云同步）
    private let kStreak = "listening_streak_days"
    private let kLastListenDay = "listening_last_day"
    /// 优化·数据卡详情：按天收听时长（yyyy-MM-dd → 毫秒），用于近 7 天趋势。
    private let kDaily = "listening_daily_ms"
    /// 橘听收听统计：按小时收听时长（yyyy-MM-dd-HH → 毫秒），从统计页上线起记，
    /// 此前无小时级历史（日视图旧时段如实为 0，不编造）。
    private let kHourly = "listening_hourly_ms"
    /// 橘听收听统计：按书收听时长（listeningKey → 毫秒）与书名，从统计页上线起记。
    private let kBookMs = "listening_book_ms"
    private let kBookTitle = "listening_book_title"
    private let kBookHidden = "listening_book_hidden"
    /// 橘听收听统计照橘读：按书按天时长（listeningKey|yyyy-MM-dd → 毫秒），
    /// 算单书排行「本期时长」；从本版起记，此前只有按书累计。
    private let kBookDaily = "listening_book_daily_ms"
    /// 按书按小时时长（listeningKey|yyyy-MM-dd-HH → 毫秒），删单书统计时
    /// 精确扣减小时桶；此前无此记录的旧数据按天比例扣减兜底。
    private let kBookHourly = "listening_book_hourly_ms"
    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    var totalMs: Int64 {
        get { Int64(defaults.integer(forKey: kTotal)) }
        set { defaults.set(Int(newValue), forKey: kTotal) }
    }

    var todayMs: Int64 {
        get {
            let storedDay = defaults.string(forKey: kDay) ?? ""
            let today = Self.todayKey()
            if storedDay != today {
                defaults.set(today, forKey: kDay)
                defaults.set(0, forKey: kToday)
                return 0
            }
            return Int64(defaults.integer(forKey: kToday))
        }
        set {
            defaults.set(Self.todayKey(), forKey: kDay)
            defaults.set(Int(newValue), forKey: kToday)
        }
    }

    /// 当前连续天数：上次收听日 = 今天或昨天则延续，否则重新计。
    var streakDays: Int {
        get {
            let last = defaults.string(forKey: kLastListenDay) ?? ""
            guard !last.isEmpty else { return 0 }
            let today = Self.todayKey()
            if last == today || last == Self.previousDayKey(after: today) {
                // 昨天听过 → 延续；今天已听过 → 当前 streak 已含今天
                return defaults.integer(forKey: kStreak)
            }
            return 0
        }
    }

    static func todayKey() -> String {
        let fmt = DateFormatter(); fmt.dateFormat = "yyyy-MM-dd"
        return fmt.string(from: Date())
    }

    /// 纯函数：给定某日 yyyy-MM-dd，返回前一日。供连续天数判定与单测共用。
    static func previousDayKey(after day: String) -> String {
        let fmt = DateFormatter(); fmt.dateFormat = "yyyy-MM-dd"
        guard let d = fmt.date(from: day) else { return "" }
        let prev = Calendar.current.date(byAdding: .day, value: -1, to: d) ?? d
        return fmt.string(from: prev)
    }

    /// 纯函数：依据「上次收听日 / 本次收听日 / 既有连续天数」算出新连续天数。
    /// - last == today：同一天，不变
    /// - last == yesterday：+1
    /// - 其它（首次、断签、无效日期）：重置为 1
    static func nextStreak(lastDay: String, today: String, current: Int) -> Int {
        if lastDay == today { return max(1, current) }
        if lastDay == previousDayKey(after: today) { return current + 1 }
        return 1
    }

    func addSession(_ ms: Int64, bookKey: String? = nil, bookTitle: String? = nil) {
        guard ms > 0 else { return }
        totalMs += ms
        todayMs += ms
        let today = Self.todayKey()
        let last = defaults.string(forKey: kLastListenDay) ?? ""
        let next = Self.nextStreak(lastDay: last, today: today,
                                   current: defaults.integer(forKey: kStreak))
        defaults.set(next, forKey: kStreak)
        defaults.set(today, forKey: kLastListenDay)
        // 优化·数据卡详情：累计到当天
        var daily = defaults.dictionary(forKey: kDaily) as? [String: NSNumber] ?? [:]
        let dayMs = daily[today]?.int64Value ?? 0
        daily[today] = NSNumber(value: dayMs + ms)
        defaults.set(daily, forKey: kDaily)
        // 橘听收听统计：小时桶 + 按书累计（同一结算口径，不另开计时）
        let hourKey = Self.hourKey()
        var hourly = defaults.dictionary(forKey: kHourly) as? [String: NSNumber] ?? [:]
        hourly[hourKey] = NSNumber(value: (hourly[hourKey]?.int64Value ?? 0) + ms)
        // 只保留近 400 天小时桶，防无限膨胀
        if hourly.count > 400 * 24 {
            let cutoff = Self.dayKey(daysAgo: 400)
            hourly = hourly.filter { $0.key >= cutoff }
        }
        defaults.set(hourly, forKey: kHourly)
        if let bookKey, !bookKey.isEmpty {
            // 重新收听后从排行隐藏名单移除
            var hidden = Set(defaults.stringArray(forKey: kBookHidden) ?? [])
            if hidden.remove(bookKey) != nil {
                defaults.set(Array(hidden), forKey: kBookHidden)
            }
            var books = defaults.dictionary(forKey: kBookMs) as? [String: NSNumber] ?? [:]
            books[bookKey] = NSNumber(value: (books[bookKey]?.int64Value ?? 0) + ms)
            defaults.set(books, forKey: kBookMs)
            var bookDaily = defaults.dictionary(forKey: kBookDaily) as? [String: NSNumber] ?? [:]
            let bdKey = "\(bookKey)|\(today)"
            bookDaily[bdKey] = NSNumber(value: (bookDaily[bdKey]?.int64Value ?? 0) + ms)
            defaults.set(bookDaily, forKey: kBookDaily)
            var bookHourly = defaults.dictionary(forKey: kBookHourly) as? [String: NSNumber] ?? [:]
            let bhKey = "\(bookKey)|\(hourKey)"
            bookHourly[bhKey] = NSNumber(value: (bookHourly[bhKey]?.int64Value ?? 0) + ms)
            if bookHourly.count > 400 * 24 * 20 {
                let cutoff = Self.dayKey(daysAgo: 400)
                bookHourly = bookHourly.filter { String($0.key.suffix(13)) >= cutoff }
            }
            defaults.set(bookHourly, forKey: kBookHourly)
            if let bookTitle, !bookTitle.isEmpty {
                var titles = defaults.dictionary(forKey: kBookTitle) as? [String: String] ?? [:]
                titles[bookKey] = bookTitle
                defaults.set(titles, forKey: kBookTitle)
            }
        }
        revision += 1 // 统计页/资料卡靠 revision 实时刷新，不等重进页面
    }

    static func hourKey(_ date: Date = Date()) -> String {
        let fmt = DateFormatter(); fmt.dateFormat = "yyyy-MM-dd-HH"
        return fmt.string(from: date)
    }

    static func dayKey(daysAgo: Int) -> String {
        let d = Calendar.current.date(byAdding: .day, value: -daysAgo, to: Date()) ?? Date()
        let fmt = DateFormatter(); fmt.dateFormat = "yyyy-MM-dd"
        return fmt.string(from: d)
    }

    /// 全部按天记录（yyyy-MM-dd → 毫秒）。
    var dailyMs: [String: Int64] {
        (defaults.dictionary(forKey: kDaily) as? [String: NSNumber] ?? [:])
            .mapValues { $0.int64Value }
    }

    /// 全部按小时记录（yyyy-MM-dd-HH → 毫秒）。
    var hourlyMs: [String: Int64] {
        (defaults.dictionary(forKey: kHourly) as? [String: NSNumber] ?? [:])
            .mapValues { $0.int64Value }
    }

    /// 按书收听时长（listeningKey → 毫秒）。
    var bookMs: [String: Int64] {
        (defaults.dictionary(forKey: kBookMs) as? [String: NSNumber] ?? [:])
            .mapValues { $0.int64Value }
    }

    /// 按书按天时长（listeningKey|yyyy-MM-dd → 毫秒）。
    var bookDailyMs: [String: Int64] {
        (defaults.dictionary(forKey: kBookDaily) as? [String: NSNumber] ?? [:])
            .mapValues { $0.int64Value }
    }

    /// 按书书名（listeningKey → 书名）。
    var bookTitles: [String: String] {
        defaults.dictionary(forKey: kBookTitle) as? [String: String] ?? [:]
    }

    /// 排行中隐藏的书（用户左滑删除统计后隐藏，重新收听解除）。
    var hiddenBookKeys: Set<String> {
        Set(defaults.stringArray(forKey: kBookHidden) ?? [])
    }

    /// 删除某书统计记录：全量扣减（照橘读删记录归零口径）。
    /// 该书时长从总时长、按天、按小时中移除；按书/按书按天/按书按小时
    /// 记录删除并隐藏排行。已听集数由调用方清 ListeningLibrary。
    /// 旧数据无按书按小时记录时，按该书按天时长在当天小时桶间比例扣减；
    /// 按书按天上线前的残余时长在按天/按小时总量间比例扣减，保证总量归零口径。
    func removeBookStat(_ key: String) {
        var books = defaults.dictionary(forKey: kBookMs) as? [String: NSNumber] ?? [:]
        var bookDaily = defaults.dictionary(forKey: kBookDaily) as? [String: NSNumber] ?? [:]
        var bookHourly = defaults.dictionary(forKey: kBookHourly) as? [String: NSNumber] ?? [:]
        let myDaily = bookDaily.filter { $0.key.hasPrefix("\(key)|") }
        let myHourly = bookHourly.filter { $0.key.hasPrefix("\(key)|") }
        let bookTotal = books[key]?.int64Value
            ?? myDaily.values.reduce(Int64(0)) { $0 + $1.int64Value }

        // 总时长
        totalMs = max(0, totalMs - bookTotal)

        // 按天：先按该书按天记录精确扣，残余比例扣
        var daily = dailyMs
        var dailyDeducted: Int64 = 0
        for (bdKey, value) in myDaily {
            let day = String(bdKey.dropFirst(key.count + 1))
            let cut = min(daily[day] ?? 0, value.int64Value)
            daily[day] = (daily[day] ?? 0) - cut
            dailyDeducted += cut
        }
        Self.deductProportionally(&daily, amount: bookTotal - dailyDeducted)
        daily = daily.filter { $0.value > 0 }
        defaults.set(daily.mapValues { NSNumber(value: $0) }, forKey: kDaily)
        // 今日时长与按天口径对齐
        defaults.set(Self.todayKey(), forKey: kDay)
        defaults.set(Int(daily[Self.todayKey()] ?? 0), forKey: kToday)
        // 连续天数按扣减后的按天记录重算
        let positiveDays = Set(daily.keys)
        var streak = 0
        var cursor = positiveDays.contains(Self.todayKey())
            ? Self.todayKey() : Self.previousDayKey(after: Self.todayKey())
        while positiveDays.contains(cursor) {
            streak += 1
            cursor = Self.previousDayKey(after: cursor)
        }
        defaults.set(streak, forKey: kStreak)
        if let last = positiveDays.max() {
            defaults.set(last, forKey: kLastListenDay)
        } else {
            defaults.removeObject(forKey: kLastListenDay)
        }

        // 按小时：先按该书按小时记录精确扣；未覆盖部分按天比例扣，
        // 仍残余（按书按天上线前）全量比例扣。
        var hourly = hourlyMs
        var hourlyDeducted: Int64 = 0
        var coveredByDay: [String: Int64] = [:]
        for (bhKey, value) in myHourly {
            let hour = String(bhKey.dropFirst(key.count + 1))
            let cut = min(hourly[hour] ?? 0, value.int64Value)
            hourly[hour] = (hourly[hour] ?? 0) - cut
            hourlyDeducted += cut
            coveredByDay[String(hour.prefix(10)), default: 0] += value.int64Value
        }
        for (bdKey, value) in myDaily {
            let day = String(bdKey.dropFirst(key.count + 1))
            let uncovered = value.int64Value - (coveredByDay[day] ?? 0)
            if uncovered > 0 {
                hourlyDeducted += Self.deductProportionally(
                    &hourly, amount: uncovered,
                    keys: hourly.keys.filter { $0.hasPrefix(day) })
            }
        }
        Self.deductProportionally(&hourly, amount: bookTotal - hourlyDeducted)
        hourly = hourly.filter { $0.value > 0 }
        defaults.set(hourly.mapValues { NSNumber(value: $0) }, forKey: kHourly)

        // 按书记录删除 + 排行隐藏（重新收听时 addSession 自动解除隐藏）
        books.removeValue(forKey: key)
        defaults.set(books, forKey: kBookMs)
        var titles = defaults.dictionary(forKey: kBookTitle) as? [String: String] ?? [:]
        titles.removeValue(forKey: key)
        defaults.set(titles, forKey: kBookTitle)
        bookDaily = bookDaily.filter { !$0.key.hasPrefix("\(key)|") }
        defaults.set(bookDaily, forKey: kBookDaily)
        bookHourly = bookHourly.filter { !$0.key.hasPrefix("\(key)|") }
        defaults.set(bookHourly, forKey: kBookHourly)
        var hidden = hiddenBookKeys
        hidden.insert(key)
        defaults.set(Array(hidden), forKey: kBookHidden)
        revision += 1
    }

    /// 从字典指定键（默认全部正值键）中按现有值比例扣减 amount，
    /// 单键不扣成负数；返回实际扣减量。旧数据无明细时的总量兜底。
    @discardableResult
    static func deductProportionally(_ dict: inout [String: Int64],
                                     amount: Int64,
                                     keys: [String]? = nil) -> Int64 {
        guard amount > 0 else { return 0 }
        let targets = (keys ?? Array(dict.keys)).filter { (dict[$0] ?? 0) > 0 }
        let total = targets.reduce(Int64(0)) { $0 + (dict[$1] ?? 0) }
        guard total > 0 else { return 0 }
        let cutTotal = min(amount, total)
        var deducted: Int64 = 0
        for (i, k) in targets.enumerated() {
            let value = dict[k] ?? 0
            // Lifetime statistics can overflow the intermediate product long
            // before their individual millisecond counters exceed Int64.
            let product = cutTotal.multipliedReportingOverflow(by: value)
            let proportional: Int64
            if product.overflow {
                let fraction = Double(cutTotal) * (Double(value) / Double(total))
                proportional = fraction >= Double(cutTotal) ? cutTotal : Int64(fraction)
            } else { proportional = product.partialValue / total }
            let cut = i == targets.count - 1
                ? min(value, cutTotal - deducted)
                : min(value, min(cutTotal - deducted, proportional))
            dict[k] = value - cut
            deducted += cut
        }
        // 整数除法残差再逐键补扣
        var rest = cutTotal - deducted
        for k in targets where rest > 0 {
            let cut = min(dict[k] ?? 0, rest)
            dict[k] = (dict[k] ?? 0) - cut
            deducted += cut
            rest -= cut
        }
        return deducted
    }

    /// 橘听资料卡：累计收听天数（按天记录中时长 > 0 的天数）。
    var listeningDays: Int {
        let daily = defaults.dictionary(forKey: kDaily) as? [String: NSNumber] ?? [:]
        return daily.values.filter { $0.int64Value > 0 }.count
    }

    /// 优化·数据卡详情：近 N 天（含今天）的收听时长，按日期升序返回。
    /// - Parameter days: 天数，默认 7
    /// - Returns: 数组元素为 (yyyy-MM-dd, 毫秒)，缺失的日期补 0。
    func lastNDays(_ days: Int = 7) -> [(day: String, ms: Int64)] {
        let daily = defaults.dictionary(forKey: kDaily) as? [String: NSNumber] ?? [:]
        let today = Self.todayKey()
        var result: [(day: String, ms: Int64)] = []
        var cursor = today
        for _ in 0..<max(0, days) {
            result.insert((day: cursor, ms: daily[cursor]?.int64Value ?? 0), at: 0)
            cursor = Self.previousDayKey(after: cursor)
        }
        return result
    }
}

final class SkipSettingsStore {
    private let kIntro = "skip_intro_"
    private let kOutro = "skip_outro_"
    /// build 25：defaults 可注入（单测用 UserDefaults(suiteName:) 隔离，不污染真实跳过设置）。
    private let defaults: UserDefaults

    /// 对齐安卓 SkipSettingsStore.MAX_SECONDS：最多跳过 10 分钟。
    static let maxSeconds = 600

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func intro(for src: String, albumId: Int64) -> Int {
        defaults.integer(forKey: "\(kIntro)\(src)_\(albumId)")
    }
    func setIntro(_ sec: Int, src: String, albumId: Int64) {
        defaults.set(min(max(sec, 0), Self.maxSeconds), forKey: "\(kIntro)\(src)_\(albumId)")
    }
    func outro(for src: String, albumId: Int64) -> Int {
        defaults.integer(forKey: "\(kOutro)\(src)_\(albumId)")
    }
    func setOutro(_ sec: Int, src: String, albumId: Int64) {
        defaults.set(min(max(sec, 0), Self.maxSeconds), forKey: "\(kOutro)\(src)_\(albumId)")
    }
}

final class SourceEnabledStore {
    private let kPrefix = "source_enabled_"
    /// build 22：defaults 可注入（单测用 UserDefaults(suiteName:) 隔离，不污染真实开关状态）
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// build 22 · 对齐安卓 SEARCH_SOURCES：参与搜索聚合的音源（固定顺序）。
    /// 「导入」（IMPORT）不在其列——不参与搜索聚合。
    /// build 37 · 反馈 1：听十五（ting15）/ 书音FM（mekui）下架，6 → 4 源。
    /// build 38 · 反馈 1：59听书网（ting59）下架，4 → 3 源。
    /// build 45 · 反馈 3：悦听有声书（ytysxs）下架（用户点名），3 → 2 源。
    /// build 50 · 任务 2（音源对齐 PC）：补入易听书（yitingshu），2 → 3 源
    ///（与 PC 端 v1.1.13 音源清单对齐：tingyou / bili / yitingshu）。
    /// v2.0.2 · 悦听（ytysxs）重新接入，2 → 3 源（本地索引搜索，参与聚合）。
    /// 听友FM网站（tingyou_web）已从搜索聚合移除；常量/适配器/路由保留供儿童源与存量书架。
    static let searchSources: [String] = [SourceRegistry.TINGYOU] // 橘听：搜索只走听友

    func isEnabled(_ src: String) -> Bool {
        defaults.object(forKey: "\(kPrefix)\(src)") == nil
            ? true
            : defaults.bool(forKey: "\(kPrefix)\(src)")
    }
    func setEnabled(_ src: String, _ enabled: Bool) {
        defaults.set(enabled, forKey: "\(kPrefix)\(src)")
    }

    /// 参与搜索聚合的启用音源（按 searchSources 固定顺序，过滤启用集）。
    /// v2.2.6：再经 SourceRegistry.visible 按启动授权快照剔除未授权的
    /// 唔语蜻蜓FM（静态 searchSources 清单本身保持不变，供旧守卫校验）。
    func enabledSearchSources() -> [String] {
        SourceRegistry.visible(Self.searchSources).filter { isEnabled($0) }
    }

    /// build 22 · 对齐安卓 toggleSource：带「至少保留一个」保护的定向设置。
    /// 关闭最后一个启用的搜索源时拒绝（返回 false，状态不变）；「导入」不受此保护。
    @discardableResult
    func setEnabledGuarded(_ src: String, _ enabled: Bool) -> Bool {
        let active = Self.searchSources
        if !enabled && active.contains(src) {
            let otherEnabled = active.contains { $0 != src && isEnabled($0) }
            if !otherEnabled { return false } // 最后一个启用源，禁止关闭
        }
        setEnabled(src, enabled)
        return true
    }

    /// 翻转语义的切换（对齐安卓 toggleSource 按钮行为）。
    @discardableResult
    func toggleSource(_ src: String) -> Bool {
        setEnabledGuarded(src, !isEnabled(src))
    }
}

final class ShelfLayoutStore {
    static let LAYOUT_LIST = 0
    static let LAYOUT_GRID = 1

    var layout: Int {
        get { max(0, min(1, UserDefaults.standard.integer(forKey: "shelf_layout"))) }
        set { UserDefaults.standard.set(newValue, forKey: "shelf_layout") }
    }
}
