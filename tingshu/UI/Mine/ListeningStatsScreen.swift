import Photos
import SwiftUI
import SwiftData
import UIKit

/// 橘听收听统计（照橘读阅读统计）：资料卡点进。
/// 数据口径：按天时长为历史已有；按小时/按书时长从本页上线起记，此前如实为 0。
struct ListeningTrendScreen: View {
    @Environment(\.appContainer) private var container
    @AppStorage("profile_name") private var profileName = "小橘"
    @AppStorage(ProfileSignature.storageKey)
    private var profileSignature = ProfileSignature.defaultText
    @Query private var favorites: [FavoriteModel]
    @Query private var history: [HistoryModel]

    @State private var period: Period = .week
    @State private var offset = 0          // 0=本期，-1=上一期…
    @State private var selectedBar: Int? = nil
    @State private var showAllBooks = false
    @State private var pendingDelete: BookStat? = nil
    // 分享图用 item 驱动 sheet：图片与呈现同一状态，避免 isPresented 先弹空 sheet 白屏。
    @State private var shareItem: ShareImageItem? = nil
    @State private var isPreparingShare = false
    @State private var refreshTick = 0
    @State private var avatarStore = ProfileAvatarStore.shared

    enum Period: String, CaseIterable, Identifiable {
        case day = "日", week = "周", month = "月", year = "年", all = "全部"
        var id: String { rawValue }
    }

    struct Bar: Identifiable {
        let id: Int
        let label: String       // 轴标签（可为空）
        let detailLabel: String // 点选气泡标题
        let ms: Int64
    }

    struct BookStat: Identifiable {
        let key: String
        let title: String
        let ms: Int64          // 累计时长
        let periodMs: Int64    // 本期时长（按书按天记录）
        let finished: Int
        let coverUrl: String?
        let subtitle: String?  // 主播/作者
        var id: String { key }
    }

    private var store: ListeningTimeStore? { container?.listeningTimeStore }
    private var cal: Calendar { Calendar.current }

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                periodPicker

                if period != .all {
                    periodNav
                }

                // 数据卡 3+2，照橘读阅读统计
                HStack(spacing: 12) {
                    statCard(title: "本期时长", value: Self.durationText(periodTotalMs))
                    statCard(title: "收听天数", value: "\(store?.listeningDays ?? 0) 天")
                    statCard(title: "连续收听", value: "\(store?.streakDays ?? 0) 天")
                }
                HStack(spacing: 12) {
                    statCard(title: "已听集数",
                             value: "\(ListeningLibrary.shared.totalFinishedCount) 集")
                    statCard(title: "收听书籍", value: "\(listenedBookCount) 本")
                }

                chart

                if !ranking.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("单书排行").font(.headline)
                        VStack(spacing: 0) {
                            ForEach(visibleRanking) { book in
                                SwipeDeleteRow { rankingRow(book) } onDelete: {
                                    pendingDelete = book
                                }
                                if book.id != visibleRanking.last?.id {
                                    Divider().padding(.leading, 102)
                                }
                            }
                        }
                        .padding(.vertical, 8)
                        .background(Color(uiColor: .secondarySystemGroupedBackground),
                                    in: RoundedRectangle(cornerRadius: 24))
                        if ranking.count > 5 {
                            Button(showAllBooks ? "收起" : "展开全部（共 \(ranking.count) 本）") {
                                withAnimation(CodaPageMotion.standard) { showAllBooks.toggle() }
                            }
                            .font(.subheadline)
                            .frame(maxWidth: .infinity)
                        }
                    }
                }

                Text("累计收听 \(Self.durationText(store?.totalMs ?? 0)) · 共 \(store?.listeningDays ?? 0) 天")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(16)
            .padding(.bottom, 72) // 避开迷你播放条
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle("收听统计")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    guard !isPreparingShare else { return }
                    isPreparingShare = true
                    Task { @MainActor in
                        defer { isPreparingShare = false }
                        if let image = await renderShareImage() {
                            shareItem = ShareImageItem(image: image)
                        }
                    }
                } label: {
                    if isPreparingShare {
                        ProgressView()
                    } else {
                        Image(systemName: "square.and.arrow.up")
                    }
                }
                .disabled(isPreparingShare)
                .accessibilityLabel(isPreparingShare ? "正在准备分享图" : "分享统计")
            }
        }
        .sheet(item: $shareItem) { item in
            SharePreviewSheet(image: item.image)
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
                .presentationBackground(Color(uiColor: .systemGroupedBackground))
        }
        .alert("删除这本书的统计记录？",
               isPresented: Binding(get: { pendingDelete != nil },
                                    set: { if !$0 { pendingDelete = nil } })) {
            Button("删除", role: .destructive) {
                if let book = pendingDelete { deleteStat(book) }
                pendingDelete = nil
            }
            Button("取消", role: .cancel) { pendingDelete = nil }
        } message: {
            Text("「\(jutingTruncatedBookTitle(pendingDelete?.title ?? ""))」的收听时长和已听集数将从统计中移除，删除后无法恢复。")
        }
        .onAppear { refreshTick += 1 }
        .onChange(of: period) { _, _ in offset = 0; selectedBar = nil }
        .onChange(of: offset) { _, _ in selectedBar = nil }
    }

    // MARK: - 数据卡（照橘读 statCard）

    private var periodTotalMs: Int64 {
        currentBars.reduce(Int64(0)) { $0 + $1.ms }
    }

    private func statCard(title: String, value: String) -> some View {
        VStack(spacing: 4) {
            Text(value).font(.headline).lineLimit(1).minimumScaleFactor(0.7)
            Text(title).font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 14)
        .modifier(StatisticsCardStyle())
    }

    // MARK: - 周期切换与翻期

    private var periodPicker: some View {
        Picker("周期", selection: $period) {
            ForEach(Period.allCases) { Text($0.rawValue).tag($0) }
        }
        .pickerStyle(.segmented)
    }

    private var periodNav: some View {
        HStack {
            Button {
                offset -= 1
            } label: {
                Image(systemName: "chevron.left").frame(width: 36, height: 36)
            }
            Spacer()
            Text(periodTitle).font(.headline)
            Spacer()
            Button {
                offset += 1
            } label: {
                Image(systemName: "chevron.right").frame(width: 36, height: 36)
            }
            .disabled(offset >= 0)
            .opacity(offset >= 0 ? 0.3 : 1)
        }
    }

    private var periodTitle: String {
        let f = DateFormatter()
        switch period {
        case .day: f.dateFormat = "M月d日"
        case .week: f.dateFormat = "M月d日起一周"
        case .month: f.dateFormat = "yyyy年M月"
        case .year: f.dateFormat = "yyyy年"
        case .all: return "全部"
        }
        return f.string(from: periodBaseDate)
    }

    /// 当前期起始日（周=周一，月=1日，年=1月1日）。
    private var periodBaseDate: Date {
        let today = cal.startOfDay(for: Date())
        switch period {
        case .day:
            return cal.date(byAdding: .day, value: offset, to: today) ?? today
        case .week:
            let weekday = cal.component(.weekday, from: today) // 周日=1
            let monday = cal.date(byAdding: .day, value: -((weekday + 5) % 7), to: today) ?? today
            return cal.date(byAdding: .weekOfYear, value: offset, to: monday) ?? monday
        case .month:
            let first = cal.date(from: cal.dateComponents([.year, .month], from: today)) ?? today
            return cal.date(byAdding: .month, value: offset, to: first) ?? first
        case .year:
            let first = cal.date(from: cal.dateComponents([.year], from: today)) ?? today
            return cal.date(byAdding: .year, value: offset, to: first) ?? first
        case .all:
            return today
        }
    }

    private var dayKeysInPeriod: [String] {
        let base = periodBaseDate
        let count: Int
        switch period {
        case .week: count = 7
        case .month: count = cal.range(of: .day, in: .month, for: base)?.count ?? 30
        case .year: count = cal.range(of: .day, in: .year, for: base)?.count ?? 365
        default: count = 1
        }
        return (0..<count).compactMap {
            cal.date(byAdding: .day, value: $0, to: base).map(Self.dayKey)
        }
    }

    // MARK: - 柱状图

    private var currentBars: [Bar] {
        _ = refreshTick
        _ = store?.revision // 播放中 15s 周期结算后本页实时刷新
        let daily = store?.dailyMs ?? [:]
        let base = periodBaseDate
        switch period {
        case .day:
            // 日档按 2 小时聚合 12 根宽柱（24 根细柱太密不好看）：
            // 小时桶两两相加；日档与分享图均不显示轴标签。
            let hourly = store?.hourlyMs ?? [:]
            let day = Self.dayKey(base)
            return (0..<12).map { i in
                let h = i * 2
                let ms = (hourly[String(format: "%@-%02d", day, h)] ?? 0)
                    + (hourly[String(format: "%@-%02d", day, h + 1)] ?? 0)
                return Bar(id: i,
                    label: "",
                    detailLabel: "\(h):00 – \(h + 2):00",
                    ms: ms)
            }
        case .week:
            let names = ["周一", "周二", "周三", "周四", "周五", "周六", "周日"]
            return (0..<7).map { i in
                let d = cal.date(byAdding: .day, value: i, to: base) ?? base
                return Bar(id: i, label: names[i],
                           detailLabel: "\(names[i]) \(Self.monthDay(d))",
                           ms: daily[Self.dayKey(d)] ?? 0)
            }
        case .month:
            let days = cal.range(of: .day, in: .month, for: base)?.count ?? 30
            return (1...days).map { d in
                let date = cal.date(byAdding: .day, value: d - 1, to: base) ?? base
                return Bar(id: d,
                           // 月视图柱下不显示日期数字（照橘读/Zest），
                           // 点柱子气泡仍显示日期+时长（detailLabel）。
                           label: "",
                           detailLabel: Self.monthDay(date),
                           ms: daily[Self.dayKey(date)] ?? 0)
            }
        case .year:
            return (1...12).map { m in
                let ms = daily.filter { key, _ in
                    key.hasPrefix(String(format: "%04d-%02d-", cal.component(.year, from: base), m))
                }.values.reduce(Int64(0), +)
                return Bar(id: m, label: "\(m)月", detailLabel: "\(m)月", ms: ms)
            }
        case .all:
            let years = Set(daily.keys.compactMap { Int($0.prefix(4)) })
            let current = cal.component(.year, from: Date())
            let start = years.min() ?? current
            return (start...current).map { y in
                let ms = daily.filter { $0.key.hasPrefix("\(y)-") }.values.reduce(Int64(0), +)
                return Bar(id: y, label: "\(y)", detailLabel: "\(y)年", ms: ms)
            }
        }
    }

    private var chart: some View {
        let bars = currentBars
        let selected = selectedBar.flatMap { id in bars.first { $0.id == id } }
            ?? bars.first { $0.id == defaultBarId }
            ?? bars.last
        return VStack(spacing: 12) {
            // Reserve a width-constrained row: bubbles cannot cover the plot or escape the card.
            if let selected {
                Text("\(selected.detailLabel) · \(Self.durationText(selected.ms))")
                    .font(.caption.bold())
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Color.accentColor, in: Capsule())
                    .frame(maxWidth: .infinity)
            }
            StatisticsBarPlot(bars: bars, selectedID: selected?.id) { id in
                selectedBar = id
            }
            if !bars.contains(where: { $0.ms > 0 }) {
                Text("这个区间还没有收听记录")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .modifier(StatisticsCardStyle())
    }

    /// 未点选时默认选中当前时段的柱子（本期=现在，往期=该期最后一根）。
    private var defaultBarId: Int {
        let now = Date()
        switch period {
        case .day: return offset == 0 ? cal.component(.hour, from: now) / 2 : 11
        case .week: return offset == 0 ? (cal.component(.weekday, from: now) + 5) % 7 : 6
        case .month:
            return offset == 0 ? cal.component(.day, from: now)
                : (cal.range(of: .day, in: .month, for: periodBaseDate)?.count ?? 30)
        case .year: return offset == 0 ? cal.component(.month, from: now) : 12
        case .all: return cal.component(.year, from: now)
        }
    }

    // MARK: - 单书排行

    private var ranking: [BookStat] {
        _ = refreshTick
        _ = store?.revision
        let bookMs = store?.bookMs ?? [:]
        let bookDaily = store?.bookDailyMs ?? [:]
        let titles = store?.bookTitles ?? [:]
        var nameByKey: [String: String] = titles
        var coverByKey: [String: String] = [:]
        var subByKey: [String: String] = [:]
        for fav in favorites {
            let k = "\(fav.src):\(fav.albumId)"
            nameByKey[k] = fav.title
            if let c = fav.coverUrl { coverByKey[k] = c }
            if let t = fav.teller ?? fav.author, !t.isEmpty { subByKey[k] = t }
        }
        for h in history {
            let k = "\(h.src):\(h.albumId)"
            nameByKey[k] = h.albumTitle
            if coverByKey[k] == nil, let c = h.coverUrl { coverByKey[k] = c }
        }
        // 本期 day keys（全部=不限）
        let periodKeys: Set<String>? = period == .all ? nil : Set(dayKeysInPeriod)
        let keys = Set(bookMs.keys).union(ListeningLibrary.shared.heardKeys)
            .subtracting(store?.hiddenBookKeys ?? [])
        return keys.map { key in
            let total = bookMs[key] ?? 0
            var periodMs: Int64
            if let periodKeys {
                periodMs = bookDaily
                    .filter { $0.key.hasPrefix("\(key)|") }
                    .filter { periodKeys.contains(String($0.key.dropFirst(key.count + 1))) }
                    .values.reduce(Int64(0), +)
                // 按书按天记录本版才开始；本期且该书尚无按天记录时，
                // 累计全部发生在本版上线后（即本期内），以累计作本期。
                if periodMs == 0, offset == 0,
                   !bookDaily.keys.contains(where: { $0.hasPrefix("\(key)|") }) {
                    periodMs = total
                }
            } else {
                periodMs = total
            }
            return BookStat(key: key,
                            title: nameByKey[key] ?? "未知书籍",
                            ms: total,
                            periodMs: periodMs,
                            finished: ListeningLibrary.shared.finishedCount(for: key),
                            coverUrl: coverByKey[key],
                            subtitle: subByKey[key])
        }
        .filter { $0.periodMs > 0 || (period == .all && $0.finished > 0) }
        .sorted {
            if $0.periodMs != $1.periodMs { return $0.periodMs > $1.periodMs }
            return $0.finished > $1.finished
        }
    }

    /// 收听书籍数：有收听时长或已听集数的书（删统计后即时减少，
    /// 不再用书架收藏数冒充）。
    private var listenedBookCount: Int {
        _ = refreshTick
        _ = store?.revision
        _ = ListeningLibrary.shared.revision
        let keys = Set((store?.bookMs ?? [:]).filter { $0.value > 0 }.keys)
            .union(ListeningLibrary.shared.heardKeys)
            .subtracting(store?.hiddenBookKeys ?? [])
        return keys.count
    }

    private var visibleRanking: [BookStat] {
        showAllBooks ? ranking : Array(ranking.prefix(5))
    }

    private func rankingRow(_ book: BookStat) -> some View {
        HStack(spacing: 14) {
            Group {
                if let cover = book.coverUrl, !cover.isEmpty {
                    CoverImage(url: cover, size: 76)
                } else {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10)
                            .fill(Color(red: 0.13, green: 0.28, blue: 0.55))
                        Text(book.title).font(.caption2).foregroundStyle(.white)
                            .lineLimit(3).padding(4)
                    }
                }
            }
            .frame(width: 76, height: 76)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            VStack(alignment: .leading, spacing: 5) {
                Text(book.title).font(.headline).lineLimit(2)
                if let sub = book.subtitle {
                    Text(sub).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                }
                Text("本期 \(Self.durationText(book.periodMs)) · 累计 \(Self.durationText(book.ms))")
                    .font(.subheadline)
                if book.finished > 0 {
                    Text("已听完 \(book.finished) 集")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            }
            Spacer()
        }
        .padding(.vertical, 12)
    }

    private func deleteStat(_ book: BookStat) {
        // 全量扣减：时长从总/按天/按小时移除，已听集数清零，
        // 统计页与资料卡靠 revision + refreshTick 即时刷新。
        store?.removeBookStat(book.key)
        ListeningLibrary.shared.clear(book.key)
        refreshTick += 1
    }

    // MARK: - 分享图

    @MainActor
    private func renderShareImage() async -> UIImage? {
        let rangeTitle: String = switch period {
        case .day: "今日 · \(periodTitle)"
        case .week: "本周 · \(periodTitle)"
        case .month: "本月 · \(periodTitle)"
        case .year: "本年 · \(periodTitle)"
        case .all: "全部收听"
        }
        // Snapshot displayed values before awaiting artwork downloads.
        var card = ShareCardView(
            name: profileName,
            signature: profileSignature,
            avatarImage: avatarStore.image,
            rangeTitle: rangeTitle,
            totalText: "\(Self.durationText(periodTotalMs)) · \(ListeningLibrary.shared.totalFinishedCount) 集",
            daysText: "收听 \(store?.listeningDays ?? 0) 天 · 连续收听 \(store?.streakDays ?? 0) 天",
            bars: currentBars,
            topBooks: Array(ranking.prefix(10)))
        // Coda ListeningReportShareSheet.render: preload before ImageRenderer.
        // The existing cache retains source-specific Referer headers.
        let requests = card.topBooks.compactMap { book -> (String, URL, String)? in
            guard let raw = book.coverUrl, let url = URL(string: raw),
                  ["https", "http"].contains(url.scheme?.lowercased() ?? "") else { return nil }
            return (book.key, url, String(book.key.prefix { $0 != ":" }))
        }
        var images: [String: UIImage] = [:]
        await withTaskGroup(of: (String, UIImage?).self) { group in
            for (key, url, source) in requests {
                group.addTask {
                    (key, await CoverImageCache.shared.image(for: url, source: source, pixelSize: 160))
                }
            }
            for await (key, image) in group { images[key] = image }
        }
        guard !Task.isCancelled else { return nil }
        card.coverImages = images
        let renderer = ImageRenderer(content: card)
        renderer.scale = 3
        return renderer.uiImage
    }

    // MARK: - 工具

    static func dayKey(_ date: Date) -> String {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"
        return f.string(from: date)
    }

    static func monthDay(_ date: Date) -> String {
        let f = DateFormatter(); f.dateFormat = "M月d日"
        return f.string(from: date)
    }

    /// 时长文案：<1 分钟显秒，<1 小时显分钟，≥1 小时显 X 小时 Y 分。
    static func durationText(_ ms: Int64) -> String {
        let sec = ms / 1000
        if sec < 60 { return "\(sec) 秒" }
        let min = sec / 60
        if min < 60 { return "\(min) 分钟" }
        let h = min / 60, m = min % 60
        return m == 0 ? "\(h) 小时" : "\(h) 小时 \(m) 分"
    }
}

/// 分享卡：照橘读 StatsShareCard——头像+报告标题、总时长、蓝柱图、单书排行。
private struct ShareCardView: View {
    let name: String
    let signature: String
    let avatarImage: UIImage?
    let rangeTitle: String
    let totalText: String
    let daysText: String
    let bars: [ListeningTrendScreen.Bar]
    let topBooks: [ListeningTrendScreen.BookStat]
    var coverImages: [String: UIImage] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: 28) {
            HStack(spacing: 14) {
                ProfileAvatarView(image: avatarImage, size: 56)
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(name)的收听报告").font(.title3.weight(.bold))
                    Text(rangeTitle).font(.subheadline).foregroundStyle(.secondary)
                    Text(signature).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            VStack(spacing: 8) {
                Text(totalText)
                    .font(.system(size: 36, weight: .bold))
                    .lineLimit(1).minimumScaleFactor(0.7)
                Text(daysText).font(.subheadline).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            barChart
            if !topBooks.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    Text("单书排行").font(.headline)
                    ForEach(Array(topBooks.enumerated()), id: \.element.id) { i, book in
                        HStack(spacing: 12) {
                            Text("\(i + 1)")
                                .font(.system(size: 14, weight: .bold, design: .rounded))
                                .monospacedDigit()
                                .frame(width: 18)
                            shareCover(for: book)
                            Text(book.title)
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Text(ListeningTrendScreen.durationText(book.periodMs))
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .layoutPriority(1)
                                .frame(minWidth: 72, alignment: .trailing)
                        }
                        .font(.subheadline)
                        .frame(minHeight: 34)
                    }
                }
            }
        }
        .padding(36)
        .frame(width: 450)
        .background(Color(uiColor: .systemGroupedBackground))
        .environment(\.colorScheme, .light)
    }

    private var barChart: some View {
        StatisticsBarPlot(bars: bars)
            .padding(16)
            .modifier(StatisticsCardStyle())
    }

    private func shareCover(for book: ListeningTrendScreen.BookStat) -> some View {
        Group {
            if let image = coverImages[book.key] {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Color(uiColor: .systemGray5)
                    .overlay { Image(systemName: "book.closed").foregroundStyle(.secondary) }
            }
        }
        // Coda ListeningReportShareCard TOP row: 34pt cover, 7pt radius.
        .frame(width: 34, height: 34)
        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        .accessibilityHidden(true)
    }
}

/// Coda ReportCard panel geometry; white in light appearance, adaptive in dark.
private struct StatisticsCardStyle: ViewModifier {
    func body(content: Content) -> some View {
        content
            .background(Color(uiColor: .secondarySystemGroupedBackground),
                        in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .shadow(color: .black.opacity(0.05), radius: 8, y: 3)
    }
}

/// Shared by the interactive page and exported card across every period.
private struct StatisticsBarPlot: View {
    let bars: [ListeningTrendScreen.Bar]
    var selectedID: Int? = nil
    var onSelect: ((Int) -> Void)? = nil

    var body: some View {
        let peak = max(bars.map(\.ms).max() ?? 0, 1)
        let showsLabels = bars.contains { !$0.label.isEmpty }
        HStack(alignment: .bottom, spacing: bars.count > 14 ? 2 : 6) {
            ForEach(bars) { bar in
                VStack(spacing: 6) {
                    ZStack(alignment: .bottom) {
                        if bar.ms > 0 {
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(LinearGradient(
                                    colors: [Color.accentColor, Color.accentColor.opacity(0.4)],
                                    startPoint: .top, endPoint: .bottom))
                                .opacity(selectedID == nil || selectedID == bar.id ? 1 : 0.6)
                                .frame(maxWidth: 34)
                                .frame(height: max(4, 110 * CGFloat(bar.ms) / CGFloat(peak)))
                        } else {
                            Circle().fill(Color(uiColor: .systemGray4))
                                .frame(width: 4, height: 4)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 110, alignment: .bottom)
                    if showsLabels {
                        Text(bar.label.isEmpty ? " " : bar.label)
                            .font(.caption2).foregroundStyle(.secondary)
                            .lineLimit(1).minimumScaleFactor(0.5)
                            .frame(maxWidth: .infinity)
                    }
                }
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
                .onTapGesture { onSelect?(bar.id) }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(bar.detailLabel)，\(ListeningTrendScreen.durationText(bar.ms))")
                .accessibilityAddTraits(onSelect == nil ? [] : .isButton)
                .accessibilityAction { onSelect?(bar.id) }
            }
        }
    }
}

/// 左滑露出删除按钮的行（照橘读 SwipeDeleteRow），高度随内容自适应。
private struct SwipeDeleteRow<Content: View>: View {
    @ViewBuilder let content: () -> Content
    let onDelete: () -> Void
    @State private var offset: CGFloat = 0
    @State private var base: CGFloat = 0

    var body: some View {
        ZStack(alignment: .trailing) {
            Button(role: .destructive) {
                offset = 0; base = 0
                onDelete()
            } label: {
                VStack(spacing: 4) {
                    Image(systemName: "trash")
                    Text("删除记录").font(.caption)
                }
                .foregroundStyle(.white)
                .frame(width: 88)
                .frame(maxHeight: .infinity)
                .background(Color.red.opacity(offset == 0 ? 0 : 1))
            }
            content()
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(Color(uiColor: .secondarySystemGroupedBackground))
                .offset(x: offset)
                .gesture(DragGesture(minimumDistance: 24)
                    .onChanged { value in
                        if abs(value.translation.width) > abs(value.translation.height) {
                            offset = min(0, max(-88, base + value.translation.width))
                        }
                    }
                    .onEnded { _ in
                        offset = offset < -44 ? -88 : 0
                        base = offset
                    })
        }
        .clipped()
    }
}

/// 分享图 sheet 的 item 包装：图片就绪才呈现，杜绝空 sheet 白屏。
private struct ShareImageItem: Identifiable {
    let id = UUID()
    let image: UIImage
}

/// 分享预览页：先看大图，再保存或分享；预览与分享使用同一张渲染结果。
private struct SharePreviewSheet: View {
    let image: UIImage

    @Environment(\.dismiss) private var dismiss
    @State private var isSaving = false
    @State private var didSave = false
    @State private var saveError: String? = nil

    var body: some View {
        NavigationStack {
            VStack(spacing: 18) {
                ScrollView {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 24, style: .continuous)
                                .stroke(Color.primary.opacity(0.08), lineWidth: 0.75)
                        }
                        .shadow(color: Color.black.opacity(0.14), radius: 18, y: 8)
                        .padding(.horizontal, 22)
                        .padding(.vertical, 12)
                        .accessibilityLabel("收听统计分享图预览")
                }

                HStack(spacing: 12) {
                    Button {
                        saveToPhotoLibrary()
                    } label: {
                        Label(didSave ? "已保存" : "保存图片",
                              systemImage: didSave ? "checkmark.circle.fill" : "arrow.down.to.line")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                            .glassCapsule(interactive: true)
                    }
                    .buttonStyle(.plain)
                    .disabled(isSaving || didSave)

                    ShareLink(
                        item: Image(uiImage: image),
                        preview: SharePreview("橘听 · 收听统计",
                                              image: Image(uiImage: image))
                    ) {
                        Label("分享", systemImage: "square.and.arrow.up")
                            .font(.headline)
                            .foregroundStyle(Color.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                            .background(Color.accentColor, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 22)
                .padding(.bottom, 12)
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("分享预览")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
            .overlay(alignment: .top) {
                if didSave {
                    Label("已保存到相册", systemImage: "checkmark.circle.fill")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .glassCapsule()
                        .padding(.top, 12)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .animation(CodaPageMotion.standard, value: didSave)
            .alert("保存失败", isPresented: Binding(
                get: { saveError != nil },
                set: { if !$0 { saveError = nil } }
            )) {
                Button("好", role: .cancel) { saveError = nil }
            } message: {
                Text(saveError ?? "")
            }
        }
    }

    private func saveToPhotoLibrary() {
        guard !isSaving, !didSave else { return }
        isSaving = true

        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                Task { @MainActor in
                    isSaving = false
                    saveError = "没有相册写入权限，请在系统设置里允许橘听添加照片后再试。"
                }
                return
            }

            PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAsset(from: image)
            } completionHandler: { success, error in
                Task { @MainActor in
                    isSaving = false
                    if success {
                        didSave = true
                    } else {
                        saveError = error?.localizedDescription ?? "图片未能保存到相册，请稍后再试。"
                    }
                }
            }
        }
    }
}
