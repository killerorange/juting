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
    // 橘听资料卡：名字可编辑，默认「小橘」
    @AppStorage("profile_name") private var profileName = "小橘"
    @State private var showEditName = false
    @State private var editingName = ""
    @Query private var favorites: [FavoriteModel]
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
                // 橘听：个人资料卡（照橘读）——Logo、名字、标语、四项数据卡。
                Section {
                    VStack(spacing: 10) {
                        Image(systemName: "headphones")
                            .font(.system(size: 54, weight: .medium))
                            .foregroundStyle(Color.orange)
                            .padding(.top, 12)
                        HStack(spacing: 6) {
                            Text(profileName)
                                .font(.system(size: 28, weight: .bold))
                            Button {
                                editingName = profileName
                                showEditName = true
                            } label: {
                                Image(systemName: "pencil")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("编辑名字")
                        }
                        Text("让听书回到你喜欢的样子")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        NavigationLink {
                            ListeningTrendScreen()
                        } label: {
                            DataCardContent(store: container?.listeningTimeStore,
                                            shelfCount: favorites.count)
                        }
                        .buttonStyle(.plain)
                        .padding(.top, 6)
                    }
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 4, leading: 4, bottom: 8, trailing: 4))
                }

                Section("常用") {
                    NavigationLink("听书历史") {
                        HistoryScreen()
                    }.accessibilityIdentifier("mine_history")
                    NavigationLink("我的下载") {
                        DownloadsScreen()
                    }.accessibilityIdentifier("mine_downloads")
                    // 橘听：外观模式照橘读——点行直接弹液态玻璃菜单（iOS 26 原生 Menu），
                    // 不跳子页面；选中带对勾，选择即生效并保存（ThemeStore）。
                    Menu {
                        Picker("外观模式", selection: themeModeBinding) {
                            Text("浅色").tag(ThemeStore.MODE_LIGHT)
                            Text("深色").tag(ThemeStore.MODE_DARK)
                            Text("跟随系统").tag(ThemeStore.MODE_FOLLOW_SYSTEM)
                        }
                    } label: {
                        HStack {
                            Label("外观模式", systemImage: "circle.lefthalf.filled")
                                .foregroundStyle(Color.primary)
                            Spacer()
                            Text(themeModeTitle)
                                .foregroundStyle(.secondary)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .accessibilityIdentifier("mine_theme")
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
                    Text("基于开源项目 tangxl00/tingshu（MIT 协议）改造。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .contentMargins(.bottom, 96, for: .scrollContent) // 迷你播放条上移后底部留白，末行不被挡
            .toolbar(.hidden, for: .navigationBar)
            .onAppear {
                cacheBytes = CacheCleaner.cacheSizeBytes()
            }
        }
        .alert("编辑名字", isPresented: $showEditName) {
            TextField("名字", text: $editingName)
            Button("取消", role: .cancel) {}
            Button("保存") {
                let name = editingName.trimmingCharacters(in: .whitespacesAndNewlines)
                if !name.isEmpty { profileName = name }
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

    /// 外观模式菜单当前值（读 ThemeStore，@Observable 驱动行右侧文字即时更新）。
    private var themeMode: Int {
        container?.themeStore.themeMode ?? ThemeStore.MODE_FOLLOW_SYSTEM
    }

    private var themeModeTitle: String {
        switch themeMode {
        case ThemeStore.MODE_LIGHT: return "浅色"
        case ThemeStore.MODE_DARK: return "深色"
        default: return "跟随系统"
        }
    }

    /// 菜单内 Picker 绑定：选择即写入 ThemeStore（保存 + 根视图 preferredColorScheme 生效）。
    private var themeModeBinding: Binding<Int> {
        Binding(
            get: { themeMode },
            set: { container?.themeStore.setMode($0) }
        )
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

extension View {
    func checkmark(_ show: Bool) -> some View {
        HStack {
            self
            Spacer()
            if show { Image(systemName: "checkmark").foregroundStyle(Color.accentColor) }
        }
    }
}


/// 橘听资料卡数据行：收听时长 / 书架书籍 / 收听天数 / 已听集数，
/// 白色圆角卡一行四项，大数字 + 单位 + 标签，竖线分隔（照橘读）。
private struct DataCardContent: View {
    let store: ListeningTimeStore?
    let shelfCount: Int

    var body: some View {
        HStack(spacing: 0) {
            cell(durationValue, unit: durationUnit, label: "收听时长")
            divider
            cell("\(shelfCount)", unit: "本", label: "书架书籍")
            divider
            cell("\(store?.listeningDays ?? 0)", unit: "天", label: "收听天数")
            divider
            cell("\(ListeningLibrary.shared.totalFinishedCount)", unit: "集", label: "已听集数")
        }
        .padding(.vertical, 18)
        .padding(.horizontal, 8)
        .background(Color(uiColor: .secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .contentShape(Rectangle())
    }

    private var divider: some View {
        Rectangle()
            .fill(Color.secondary.opacity(0.25))
            .frame(width: 0.5, height: 44)
    }

    private func cell(_ value: String, unit: String, label: String) -> some View {
        VStack(spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(value)
                    .font(.system(size: 30, weight: .bold))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                Text(unit)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }

    /// 收听时长自适应：不足 1 小时显示分钟，满 1 小时显示小时（一位小数）。
    private var durationMinutes: Int { Int((store?.totalMs ?? 0) / 60_000) }
    private var durationValue: String {
        let m = durationMinutes
        if m < 60 { return "\(m)" }
        let h = Double(m) / 60
        return h == h.rounded() ? String(Int(h)) : String(format: "%.1f", h)
    }
    private var durationUnit: String { durationMinutes < 60 ? "分钟" : "小时" }
}
