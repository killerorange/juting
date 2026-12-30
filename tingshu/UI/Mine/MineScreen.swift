import SwiftUI
import SwiftData
import UIKit

struct MineScreen: View {
    @Environment(\.appContainer) private var container
    // v2.0.5：缓存清理模块
    @State private var cacheBytes: Int64 = 0
    @State private var showClearCacheConfirm = false
    @State private var cacheMessage = ""
    @State private var showCacheMessage = false
    // 优化·缓存清理量化：记录上次清理时间与释放量，清理后一并返回给用户。
    @AppStorage("cacheLastClearedAt") private var cacheLastClearedAt: Double = 0
    @AppStorage("cacheLastFreedBytes") private var cacheLastFreedBytes: Int = 0

    /// 展示版本号：动态读 Bundle 的 CFBundleShortVersionString / CFBundleVersion，
    /// 与 project.yml 构建设置永远同源，杜绝静态字面量漂移。
    static var displayVersion: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let short = info["CFBundleShortVersionString"] as? String ?? "unknown"
        let build = info["CFBundleVersion"] as? String ?? "unknown"
        return "\(short) (\(build))"
    }

    var body: some View {
        NavigationStack {
            List {
                // v2.4.8 · 听书数据三列卡（大数字 + 小标签，首屏即见）。
                Section("听书数据") {
                    // 优化·数据卡点击进详情：近 7 天趋势
                    NavigationLink {
                        ListeningTrendScreen()
                    } label: {
                        DataCardContent(store: container?.listeningTimeStore)
                    }
                }

                Section("常用") {
                    NavigationLink("书架") {
                        ShelfScreen()
                    }.accessibilityIdentifier("mine_shelf")
                    NavigationLink("听书历史") {
                        HistoryScreen()
                    }.accessibilityIdentifier("mine_history")
                    NavigationLink("外观模式") {
                        ThemePickerScreen()
                    }
                    Button {
                        showClearCacheConfirm = true
                    } label: {
                        HStack {
                            Label("清理缓存", systemImage: "trash.circle")
                            Spacer()
                            VStack(alignment: .trailing, spacing: 2) {
                                Text("当前 \(CacheCleaner.format(cacheBytes))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                if cacheLastClearedAt > 0 {
                                    Text("上次清理 \(Self.formatClearDate(cacheLastClearedAt)) · 释放 \(CacheCleaner.format(Int64(cacheLastFreedBytes)))")
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                }
                            }
                        }
                        // v2.6.2：整行热区，Spacer 空白处也可点
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.pressable)
                }

                Section("关于") {
                    HStack {
                        Label("橘听", systemImage: "headphones")
                        Spacer()
                        Text("v\(Self.displayVersion)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    NavigationLink("免责声明") {
                        DisclaimerScreen()
                    }
                    Text("基于开源项目 tangxl00/tingshu（MIT 协议）改造，数据来源 tingyouba 听友源。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .toolbar(.hidden, for: .navigationBar)
            .onAppear {
                cacheBytes = CacheCleaner.cacheSizeBytes()
            }
        }
        // v2.0.5：缓存清理确认 + 结果提示
        .alert("清理缓存", isPresented: $showClearCacheConfirm) {
            Button("取消", role: .cancel) {}
            Button("清理", role: .destructive) {
                let freed = CacheCleaner.clear()
                cacheBytes = CacheCleaner.cacheSizeBytes()
                cacheLastFreedBytes = Int(freed)
                cacheLastClearedAt = Date().timeIntervalSince1970
                cacheMessage = "已释放 \(CacheCleaner.format(freed)) 缓存\n上次清理：\(Self.formatClearDate(cacheLastClearedAt))"
                showCacheMessage = true
            }
        } message: {
            Text("将清理临时缓存（音频预取、封面图片、发现缓存），不影响已添加的离线下载与收听记录。")
        }
        .alert("清理缓存", isPresented: $showCacheMessage) {
            Button("好", role: .cancel) {}
        } message: {
            Text(cacheMessage)
        }
    }

    static func formatClearDate(_ ts: Double) -> String {
        guard ts > 0 else { return "—" }
        let d = Date(timeIntervalSince1970: ts)
        let f = DateFormatter(); f.dateFormat = "MM-dd HH:mm"
        return f.string(from: d)
    }


    func formatTime(_ ms: Int64) -> String {
        let sec = ms / 1000
        let h = sec / 3600
        let m = (sec % 3600) / 60
        if h > 0 { return "\(h)小时\(m)分" }
        return "\(m)分钟"
    }
}

struct ThemePickerScreen: View {
    @Environment(\.appContainer) private var container

    private var themeMode: Int {
        container?.themeStore.themeMode ?? ThemeStore.MODE_FOLLOW_SYSTEM
    }

    var body: some View {
        List {
            themeRow("浅色", mode: ThemeStore.MODE_LIGHT)
            themeRow("深色", mode: ThemeStore.MODE_DARK)
            themeRow("跟随系统", mode: ThemeStore.MODE_FOLLOW_SYSTEM)
        }
        .navigationTitle("外观模式")
    }

    /// 统一选择行：按压反馈（.pressable）+ 选中高亮底色，选中态与按压态可区分
    private func themeRow(_ title: String, mode: Int) -> some View {
        let selected = themeMode == mode
        return Button {
            container?.themeStore.setMode(mode)
        } label: {
            HStack {
                Text(title)
                    .foregroundStyle(selected ? Color.accentColor : Color.primary)
                Spacer()
                if selected {
                    Image(systemName: "checkmark")
                        .foregroundStyle(Color.accentColor)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.pressable)
        .listRowBackground(
            Group { if selected { Color.accentColor.opacity(0.12) } }
        )
    }
}

extension View {
    func checkmark(_ show: Bool) -> some View {
        HStack {
            self
            Spacer()
            if show { Image(systemName: "checkmark").foregroundStyle(Color.accentColor) }
        }
    }
}


struct ListeningTrendScreen: View {
    @Environment(\.appContainer) private var container

    private var days: [(day: String, ms: Int64)] {
        container?.listeningTimeStore.lastNDays(7) ?? []
    }

    var body: some View {
        List {
            Section("近 7 天") {
                ForEach(days, id: \.day) { item in
                    HStack {
                        Text(Self.shortDay(item.day))
                            .frame(width: 52, alignment: .leading)
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                RoundedRectangle(cornerRadius: 4)
                                    .fill(Color.accentColor.opacity(0.12))
                                RoundedRectangle(cornerRadius: 4)
                                    .fill(Color.accentColor)
                                    .frame(width: Self.barWidth(ms: item.ms, maxWidth: geo.size.width,
                                                                 maxMs: days.map { $0.ms }.max() ?? 1))
                            }
                        }
                        .frame(height: 14)
                        Text(formatTime(item.ms))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(width: 62, alignment: .trailing)
                    }
                }
            }
        }
        .navigationTitle("收听趋势")
        .navigationBarTitleDisplayMode(.inline)
    }

    static func shortDay(_ day: String) -> String {
        let parts = day.split(separator: "-")
        guard parts.count == 3 else { return day }
        return "\(parts[1])/\(parts[2])"
    }

    static func barWidth(ms: Int64, maxWidth: CGFloat, maxMs: Int64) -> CGFloat {
        guard maxMs > 0 else { return 0 }
        return maxWidth * CGFloat(Double(ms) / Double(maxMs))
    }

    func formatTime(_ ms: Int64) -> String {
        let sec = ms / 1000
        let h = sec / 3600
        let m = (sec % 3600) / 60
        if h > 0 { return "\(h)h\(m)m" }
        return "\(m)m"
    }
}



/// 优化·数据卡内容：拆成独立视图，降低 SwiftUI 类型检查负担。
private struct DataCardContent: View {
    let store: ListeningTimeStore?

    var body: some View {
        HStack(spacing: 0) {
            cell(title: "总时长", value: formatTime(store?.totalMs ?? 0))
            cell(title: "今日时长", value: formatTime(store?.todayMs ?? 0))
            cell(title: "连续听书", value: "\(store?.streakDays ?? 0) 天")
        }
        .padding(.vertical, 4)
    }

    private func cell(title: String, value: String) -> some View {
        VStack(spacing: 4) {
            Text(value).font(.headline)
            Text(title).font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }

    private func formatTime(_ ms: Int64) -> String {
        let sec = ms / 1000
        let h = sec / 3600
        let m = (sec % 3600) / 60
        if h > 0 { return "\(h)小时\(m)分" }
        return "\(m)分钟"
    }
}
