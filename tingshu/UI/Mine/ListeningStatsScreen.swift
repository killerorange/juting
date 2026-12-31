import SwiftUI
import SwiftData
import UIKit

/// 橘听收听统计（照橘读阅读统计）：资料卡点进。
/// 数据口径：按天时长为历史已有；按小时/按书时长从本页上线起记，此前如实为 0。
struct ListeningTrendScreen: View {
    @Environment(\.appContainer) private var container
    @AppStorage("profile_name") private var profileName = "小橘"
    @Query private var favorites: [FavoriteModel]
    @Query private var history: [HistoryModel]

    @State private var period: Period = .week
    @State private var offset = 0          // 0=本期，-1=上一期…
    @State private var selectedBar: Int? = nil
    @State private var showAllBooks = false
    @State private var pendingDelete: BookStat? = nil
    @State private var shareImage: UIImage? = nil
    @State private var showShare = false
    @State private var refreshTick = 0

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
        let ms: Int64
        let finished: Int
        var id: String { key }
    }

    private var store: ListeningTimeStore? { container?.listeningTimeStore }
    private var cal: Calendar { Calendar.current }

    var body: some View {
        List {
            Section {
                headerCard
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 4, leading: 4, bottom: 4, trailing: 4))
            }
            Section {
                periodPicker
                periodNav
                chart
            }
            Section("单书排行") {
                if ranking.isEmpty {
                    Text("还没有收听记录，听一集后这里会出现排行。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(visibleRanking) { book in
                        rankingRow(book)
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) {
                                    pendingDelete = book
                                } label: {
                                    Label("删除", systemImage: "trash")
                                }
                            }
                    }
                    if ranking.count > 5 {
                        Button(showAllBooks ? "收起" : "展开全部 \(ranking.count) 本") {
                            withAnimation { showAllBooks.toggle() }
                        }
                        .font(.subheadline)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("收听统计")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    shareImage = renderShareImage()
                    showShare = shareImage != nil
                } label: {
                    Image(systemName: "square.and.arrow.up")
                }
                .accessibilityLabel("分享统计")
            }
        }
        .sheet(isPresented: $showShare) {
            if let shareImage {
                ActivityShareSheet(items: [shareImage])
            }
        }
        .confirmationDialog("删除这本书的统计记录？",
                            isPresented: Binding(get: { pendingDelete != nil },
                                                 set: { if !$0 { pendingDelete = nil } }),
                            titleVisibility: .visible) {
            Button("删除后无法恢复", role: .destructive) {
                if let book = pendingDelete { deleteStat(book) }
                pendingDelete = nil
            }
            Button("取消", role: .cancel) { pendingDelete = nil }
        } message: {
            Text("「\(pendingDelete?.title ?? "")」的收听时长与已听集数将从统计中移除，总时长与按天记录不受影响。")
        }
        .onAppear { refreshTick += 1 }
        .onChange(of: period) { _, _ in offset = 0; selectedBar = nil }
        .onChange(of: offset) { _, _ in selectedBar = nil }
    }

    // MARK: - 顶部数据卡

    private var headerCard: some View {
        let bars = currentBars
        let total = bars.reduce(Int64(0)) { $0 + $1.ms }
        let activeDays = periodActiveDays
        return VStack(spacing: 14) {
            HStack(spacing: 0) {
                statCell(Self.durationText(total), label: "\(periodTitle)收听")
                divider
                statCell("\(activeDays)", unit: "天", label: "收听天数")
                divider
                statCell("\(ListeningLibrary.shared.totalFinishedCount)", unit: "集", label: "已听集数")
                divider
                statCell("\(favorites.count)", unit: "本", label: "书架书籍")
            }
            Text("累计收听 \(Self.durationText(store?.totalMs ?? 0)) · 共 \(store?.listeningDays ?? 0) 天")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 18)
        .padding(.horizontal, 8)
        .background(Color(uiColor: .secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }

    private var divider: some View {
        Rectangle().fill(Color.secondary.opacity(0.25)).frame(width: 0.5, height: 44)
    }

    private func statCell(_ value: String, unit: String = "", label: String) -> some View {
        VStack(spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(value)
                    .font(.system(size: 26, weight: .bold))
                    .monospacedDigit().lineLimit(1).minimumScaleFactor(0.55)
                if !unit.isEmpty {
                    Text(unit).font(.subheadline).foregroundStyle(.secondary)
                }
            }
            Text(label).font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - 周期切换与翻期

    private var periodPicker: some View {
        Picker("周期", selection: $period) {
            ForEach(Period.allCases) { Text($0.rawValue).tag($0) }
        }
        .pickerStyle(.segmented)
        .listRowBackground(Color.clear)
        .listRowInsets(EdgeInsets(top: 2, leading: 4, bottom: 2, trailing: 4))
    }

    private var periodNav: some View {
        HStack {
            Button {
                offset -= 1
            } label: {
                Image(systemName: "chevron.left")
                    .frame(width: 34, height: 34)
                    .glassCapsule(interactive: true, enabled: period != .all)
            }
            .buttonStyle(.plain)
            .disabled(period == .all)
            .opacity(period == .all ? 0.3 : 1)
            Spacer()
            Text(periodTitle)
                .font(.subheadline.weight(.semibold))
            Spacer()
            Button {
                offset += 1
            } label: {
                Image(systemName: "chevron.right")
                    .frame(width: 34, height: 34)
                    .glassCapsule(interactive: true, enabled: offset < 0)
            }
            .buttonStyle(.plain)
            .disabled(offset >= 0)
            .opacity(offset >= 0 ? 0.3 : 1)
        }
        .listRowBackground(Color.clear)
        .listRowInsets(EdgeInsets(top: 2, leading: 4, bottom: 2, trailing: 4))
    }

    private var periodTitle: String {
        let base = periodBaseDate
        let f = DateFormatter()
        switch period {
        case .day:
            if offset == 0 { return "今天" }
            f.dateFormat = "M月d日"; return f.string(from: base)
        case .week:
            if offset == 0 { return "本周" }
            f.dateFormat = "M月d日"
            let end = cal.date(byAdding: .day, value: 6, to: base) ?? base
            return "\(f.string(from: base)) – \(f.string(from: end))"
        case .month:
            f.dateFormat = "yyyy年M月"; return f.string(from: base)
        case .year:
            f.dateFormat = "yyyy年"; return f.string(from: base)
        case .all:
            return "全部"
        }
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

    private var periodActiveDays: Int {
        let daily = store?.dailyMs ?? [:]
        switch period {
        case .day:
            return (daily[Self.dayKey(periodBaseDate)] ?? 0) > 0 ? 1 : 0
        case .week, .month, .year:
            return dayKeysInPeriod.filter { (daily[$0] ?? 0) > 0 }.count
        case .all:
            return store?.listeningDays ?? 0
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
        let daily = store?.dailyMs ?? [:]
        let base = periodBaseDate
        switch period {
        case .day:
            let hourly = store?.hourlyMs ?? [:]
            let day = Self.dayKey(base)
            return (0..<24).map { h in
                Bar(id: h,
                    label: [0, 6, 12, 18].contains(h) ? "\(h)时" : "",
                    detailLabel: "\(h):00 – \(h + 1):00",
                    ms: hourly[String(format: "%@-%02d", day, h)] ?? 0)
            }
        case .week:
            let names = ["一", "二", "三", "四", "五", "六", "日"]
            return (0..<7).map { i in
                let d = cal.date(byAdding: .day, value: i, to: base) ?? base
                return Bar(id: i, label: names[i],
                           detailLabel: "周\(names[i]) \(Self.monthDay(d))",
                           ms: daily[Self.dayKey(d)] ?? 0)
            }
        case .month:
            let days = cal.range(of: .day, in: .month, for: base)?.count ?? 30
            return (1...days).map { d in
                let date = cal.date(byAdding: .day, value: d - 1, to: base) ?? base
                return Bar(id: d,
                           label: [1, 8, 15, 22, 29].contains(d) ? "\(d)" : "",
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
        let maxMs = max(bars.map(\.ms).max() ?? 0, 1)
        let selected = selectedBar.flatMap { id in bars.first { $0.id == id } }
            ?? bars.first { $0.id == defaultBarId }
            ?? bars.last
        return VStack(spacing: 10) {
            // 点选气泡：数值 + 时段，照橘读柱状图点选
            if let selected {
                HStack(spacing: 6) {
                    Text(selected.detailLabel).foregroundStyle(.secondary)
                    Text(Self.durationText(selected.ms)).fontWeight(.semibold)
                }
                .font(.subheadline)
                .padding(.horizontal, 14).padding(.vertical, 7)
                .glassCapsule()
            }
            HStack(alignment: .bottom, spacing: bars.count > 14 ? 3 : 8) {
                ForEach(bars) { bar in
                    VStack(spacing: 6) {
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(bar.id == selected?.id
                                  ? Color.primary
                                  : Color.primary.opacity(bar.ms > 0 ? 0.35 : 0.10))
                            .frame(height: max(4, 130 * CGFloat(bar.ms) / CGFloat(maxMs)))
                        Text(bar.label)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .fixedSize()
                            .frame(height: 14)
                    }
                    .frame(maxWidth: .infinity)
                    .contentShape(Rectangle())
                    .onTapGesture { selectedBar = bar.id }
                }
            }
            .frame(height: 160, alignment: .bottom)
            if period == .day {
                Text("小时统计从本版开始记录，此前时段为 0。")
                    .font(.caption2).foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 6)
    }

    /// 未点选时默认选中当前时段的柱子（本期=现在，往期=该期最后一根）。
    private var defaultBarId: Int {
        let now = Date()
        switch period {
        case .day: return offset == 0 ? cal.component(.hour, from: now) : 23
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
        let bookMs = store?.bookMs ?? [:]
        let titles = store?.bookTitles ?? [:]
        var nameByKey: [String: String] = titles
        for fav in favorites { nameByKey["\(fav.src):\(fav.albumId)"] = fav.title }
        for h in history { nameByKey["\(h.src):\(h.albumId)"] = h.albumTitle }
        let keys = Set(bookMs.keys).union(ListeningLibrary.shared.heardKeys)
            .subtracting(store?.hiddenBookKeys ?? [])
        return keys.map { key in
            BookStat(key: key,
                     title: nameByKey[key] ?? "未知书籍",
                     ms: bookMs[key] ?? 0,
                     finished: ListeningLibrary.shared.finishedCount(for: key))
        }
        .filter { $0.ms > 0 || $0.finished > 0 }
        .sorted {
            if $0.ms != $1.ms { return $0.ms > $1.ms }
            return $0.finished > $1.finished
        }
    }

    private var visibleRanking: [BookStat] {
        showAllBooks ? ranking : Array(ranking.prefix(5))
    }

    private func rankingRow(_ book: BookStat) -> some View {
        let maxMs = max(ranking.map(\.ms).max() ?? 0, 1)
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(book.title).lineLimit(1)
                Spacer()
                Text(book.ms > 0
                     ? "\(Self.durationText(book.ms)) · \(book.finished) 集"
                     : "\(book.finished) 集")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if book.ms > 0 {
                GeometryReader { geo in
                    RoundedRectangle(cornerRadius: 3)
                        .fill(Color.primary.opacity(0.55))
                        .frame(width: geo.size.width * CGFloat(book.ms) / CGFloat(maxMs))
                }
                .frame(height: 5)
            }
        }
        .padding(.vertical, 2)
    }

    private func deleteStat(_ book: BookStat) {
        // 只删统计排行，不清已听勾选（详情页章节已听标记保留）
        store?.removeBookStat(book.key)
        refreshTick += 1
    }

    // MARK: - 分享图

    @MainActor
    private func renderShareImage() -> UIImage? {
        let card = ShareCardView(
            name: profileName,
            totalText: Self.durationText(store?.totalMs ?? 0),
            days: store?.listeningDays ?? 0,
            finished: ListeningLibrary.shared.totalFinishedCount,
            shelf: favorites.count,
            topBooks: Array(ranking.prefix(3)))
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

/// 分享卡：资料 + 四项统计 + 排行前三，简约白底。
private struct ShareCardView: View {
    let name: String
    let totalText: String
    let days: Int
    let finished: Int
    let shelf: Int
    let topBooks: [ListeningTrendScreen.BookStat]

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "headphones")
                .font(.system(size: 48, weight: .medium))
                .foregroundStyle(Color.orange)
            VStack(spacing: 4) {
                Text(name).font(.system(size: 26, weight: .bold))
                Text("让听书回到你喜欢的样子")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            HStack(spacing: 0) {
                cell(totalText, "累计收听")
                cell("\(days) 天", "收听天数")
                cell("\(finished) 集", "已听集数")
                cell("\(shelf) 本", "书架书籍")
            }
            .padding(.vertical, 16)
            .background(Color(uiColor: .secondarySystemGroupedBackground),
                        in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            if !topBooks.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("收听最多").font(.headline)
                    ForEach(Array(topBooks.enumerated()), id: \.element.id) { i, book in
                        HStack {
                            Text("\(i + 1)").foregroundStyle(.secondary)
                            Text(book.title).lineLimit(1)
                            Spacer()
                            Text(book.ms > 0
                                 ? ListeningTrendScreen.durationText(book.ms)
                                 : "\(book.finished) 集")
                                .foregroundStyle(.secondary)
                        }
                        .font(.subheadline)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Text("橘听 · 收听统计")
                .font(.caption).foregroundStyle(.tertiary)
        }
        .padding(28)
        .frame(width: 360)
        .background(Color(uiColor: .systemBackground))
        .environment(\.colorScheme, .light)
    }

    private func cell(_ value: String, _ label: String) -> some View {
        VStack(spacing: 5) {
            Text(value)
                .font(.system(size: 17, weight: .bold))
                .lineLimit(1).minimumScaleFactor(0.6)
            Text(label).font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }
}

/// 系统分享面板（存相册 / 发微信等）。
private struct ActivityShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}
