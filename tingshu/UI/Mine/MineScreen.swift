import CoreTransferable
import PhotosUI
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
    @AppStorage(ProfileSignature.storageKey)
    private var profileSignature = ProfileSignature.defaultText
    @State private var showEditName = false
    @State private var editingName = ""
    @State private var showEditSignature = false
    @State private var editingSignature = ""
    @State private var avatarStore = ProfileAvatarStore.shared
    @State private var showAvatarPicker = false
    @State private var avatarPickerItem: PhotosPickerItem?
    @State private var showAvatarError = false
    @AppStorage(AutoDownloadSettings.enabledKey) private var autoDownloadNext = false
    @AppStorage(AutoDownloadSettings.countKey) private var autoDownloadCount = 5
    @Query private var favorites: [FavoriteModel]
    @AppStorage("cacheLastFreedBytes") private var cacheLastFreedBytes: Int = 0

    /// 展示版本号：动态读 Bundle 的 CFBundleShortVersionString，
    /// 与 project.yml 构建设置永远同源；不展示括号内构建号。
    static var displayVersion: String {
        let info = Bundle.main.infoDictionary ?? [:]
        return info["CFBundleShortVersionString"] as? String ?? "unknown"
    }

    /// 设置行标签：图标统一系统蓝、文字主色（照橘读设置页 Label 默认蓝图标）。
    private func settingsLabel(_ title: String, systemImage: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: systemImage)
                .foregroundStyle(Color.accentColor)
                .frame(width: 24, alignment: .center)
            Text(title)
                .foregroundStyle(Color.primary)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                // 橘听：个人资料卡（照橘读）——Logo、名字、标语、四项数据卡。
                Section {
                    VStack(spacing: 10) {
                        Button {
                            showAvatarPicker = true
                        } label: {
                            ProfileAvatarView(
                                image: avatarStore.image,
                                size: 84
                            )
                        }
                        .buttonStyle(.plain)
                        .padding(.top, 2)
                        .accessibilityLabel("更换头像")
                        .accessibilityHint("打开相册选择头像，长按可恢复默认头像")
                        .accessibilityIdentifier("profile_avatar")
                        .contextMenu {
                            Button {
                                showAvatarPicker = true
                            } label: {
                                Label("更换头像", systemImage: "photo")
                            }
                            if avatarStore.hasCustomAvatar {
                                Button(role: .destructive) {
                                    avatarStore.reset()
                                } label: {
                                    Label("恢复默认头像", systemImage: "headphones")
                                }
                            }
                        }
                        Button {
                            editingName = profileName
                            showEditName = true
                        } label: {
                            Text(profileName)
                                .font(.system(size: 28, weight: .bold))
                                .foregroundStyle(.primary)
                                .multilineTextAlignment(.center)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("编辑名字")
                        .accessibilityValue(profileName)
                        Button {
                            editingSignature = profileSignature
                            showEditSignature = true
                        } label: {
                            Text(profileSignature)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .lineLimit(2)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("编辑签名")
                        .accessibilityValue(profileSignature)
                        .accessibilityHint("点按编辑签名，长按可恢复默认签名")
                        .accessibilityIdentifier("profile_signature")
                        .contextMenu {
                            Button {
                                editingSignature = profileSignature
                                showEditSignature = true
                            } label: {
                                Text("编辑签名")
                            }
                            if profileSignature != ProfileSignature.defaultText {
                                Button {
                                    profileSignature = ProfileSignature.defaultText
                                } label: {
                                    Label("恢复默认签名", systemImage: "arrow.counterclockwise")
                                }
                            }
                        }
                        // 照橘读资料卡：隐藏 NavigationLink 叠在数据卡下，
                        // 整卡可点进收听统计，但不显示列表自带的小三角箭头。
                        ZStack {
                            NavigationLink {
                                ListeningTrendScreen()
                            } label: { EmptyView() }
                            .opacity(0)

                            DataCardContent(store: container?.listeningTimeStore,
                                            shelfCount: favorites.count)
                        }
                        .padding(.top, 6)
                    }
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 0, leading: 4, bottom: 8, trailing: 4))
                }

                Section("常用") {
                    // 橘听：外观照橘读——点行直接弹液态玻璃菜单（iOS 26 原生 Menu），
                    // 不跳子页面；选中带对勾并立即保存，翻色等菜单收起后平滑应用，
                    // 避免菜单动画中全树翻色卡顿（见 ThemeStore.appliedThemeMode）。
                    Menu {
                        Picker("外观", selection: themeModeBinding) {
                            Text("浅色").tag(ThemeStore.MODE_LIGHT)
                            Text("深色").tag(ThemeStore.MODE_DARK)
                            Text("跟随系统").tag(ThemeStore.MODE_FOLLOW_SYSTEM)
                        }
                    } label: {
                        HStack {
                            settingsLabel("外观", systemImage: "circle.lefthalf.filled")
                            Spacer()
                            Text(themeModeTitle)
                                .foregroundStyle(.secondary)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        .contentShape(Rectangle())
                    }
                    // 根视图蓝色 tint 会把 Menu 标签染蓝，右侧值+箭头要浅灰：
                    // Menu 单独压回 secondary tint（行图标显式 accent 蓝、标题主色不受影响）。
                    .tint(.secondary)
                    .accessibilityIdentifier("mine_theme")
                    NavigationLink {
                        DownloadsScreen()
                    } label: {
                        settingsLabel("下载", systemImage: "arrow.down.circle")
                    }.accessibilityIdentifier("mine_downloads")
                    NavigationLink {
                        HistoryScreen()
                    } label: {
                        settingsLabel("听书历史", systemImage: "clock.arrow.circlepath")
                    }.accessibilityIdentifier("mine_history")
                    NavigationLink {
                        ShelfManagementScreen()
                    } label: {
                        settingsLabel("书架管理", systemImage: "books.vertical")
                    }.accessibilityIdentifier("mine_shelf_management")
                    Button {
                        showClearCacheConfirm = true
                    } label: {
                        HStack {
                            settingsLabel("清理缓存", systemImage: "trash.circle")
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
                    .tint(.secondary) // 同外观行：右侧值保持浅灰，不被根视图蓝 tint 染蓝
                    .buttonStyle(.pressable)
                }

                Section("下载与数据") {
                    Toggle(isOn: $autoDownloadNext) {
                        settingsLabel("自动下载后续章", systemImage: "arrow.down.circle.dotted")
                    }
                    .accessibilityIdentifier("mine_auto_download")
                    Menu {
                        Picker("自动下载章数", selection: $autoDownloadCount) {
                            ForEach(AutoDownloadSettings.allowedCounts, id: \.self) { count in
                                Text("\(count) 章").tag(count)
                            }
                        }
                    } label: {
                        HStack {
                            settingsLabel("自动下载章数", systemImage: "list.number")
                            Spacer()
                            Text("\(autoDownloadCount) 章")
                                .foregroundStyle(.secondary)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .tint(.secondary)
                    .disabled(!autoDownloadNext)
                    .accessibilityIdentifier("mine_auto_download_count")
                    NavigationLink {
                        DataBackupScreen()
                    } label: {
                        settingsLabel("数据备份", systemImage: "externaldrive")
                    }.accessibilityIdentifier("mine_data_backup")
                }

                Section("AI") {
                    NavigationLink {
                        ChapterSummarySettingsScreen()
                    } label: {
                        settingsLabel("AI 小结", systemImage: "text.book.closed")
                    }.accessibilityIdentifier("mine_summary_ai")
                }

                Section("关于") {
                    HStack {
                        settingsLabel("橘听", systemImage: "headphones")
                        Spacer()
                        Text("v\(Self.displayVersion)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    NavigationLink {
                        DisclaimerScreen()
                    } label: {
                        settingsLabel("免责声明", systemImage: "doc.text")
                    }
                    Text("基于开源项目 tangxl00/tingshu（MIT 协议）改造；播放页与迷你播放栏参照 Coda（AGPL-3.0）骨架与动画改造。本软件以 AGPL-3.0 发布，许可证见仓库 LICENSE。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .contentMargins(.top, 0, for: .scrollContent) // 大标题下资料卡紧贴，不留空白（照橘读设置页）
            .contentMargins(.bottom, 96, for: .scrollContent) // 迷你播放条上移后底部留白，末行不被挡
            .navigationTitle("设置")
            .tabTitleDisplayMode()
            .onAppear {
                cacheBytes = CacheCleaner.cacheSizeBytes()
            }
        }
        .photosPicker(
            isPresented: $showAvatarPicker,
            selection: $avatarPickerItem,
            matching: .images
        )
        .onChange(of: avatarPickerItem) { _, item in
            guard let item else { return }
            Task { @MainActor in
                defer { avatarPickerItem = nil }
                do {
                    guard let data = try await item.loadTransferable(type: Data.self),
                          avatarStore.save(imageData: data) else {
                        showAvatarError = true
                        return
                    }
                } catch {
                    showAvatarError = true
                }
            }
        }
        .alert("头像保存失败", isPresented: $showAvatarError) {
            Button("好", role: .cancel) {}
        } message: {
            Text("这张图片暂时无法保存，请换一张再试。")
        }
        .alert("编辑名字", isPresented: $showEditName) {
            TextField("名字", text: $editingName)
            Button("取消", role: .cancel) {}
            Button("保存") {
                let name = editingName.trimmingCharacters(in: .whitespacesAndNewlines)
                if !name.isEmpty { profileName = name }
            }
        }
        .alert("编辑签名", isPresented: $showEditSignature) {
            TextField("签名", text: $editingSignature)
            Button("取消", role: .cancel) {}
            if profileSignature != ProfileSignature.defaultText {
                Button("恢复默认") {
                    profileSignature = ProfileSignature.defaultText
                }
            }
            Button("保存") {
                let signature = editingSignature
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                profileSignature = signature.isEmpty
                    ? ProfileSignature.defaultText
                    : String(signature.prefix(40))
            }
        } message: {
            Text("最多 40 个字，留空将恢复默认签名。")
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

    /// 外观菜单当前值（读 ThemeStore，@Observable 驱动行右侧文字即时更新）。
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

    /// 菜单内 Picker 绑定：选择即写入 ThemeStore 保存，根视图翻色延迟到菜单收起后。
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
    private var durationMinutes: Int {
        _ = store?.revision // 播放中周期结算后资料卡实时刷新
        return Int((store?.totalMs ?? 0) / 60_000)
    }
    private var durationValue: String {
        let m = durationMinutes
        if m < 60 { return "\(m)" }
        let h = Double(m) / 60
        return h == h.rounded() ? String(Int(h)) : String(format: "%.1f", h)
    }
    private var durationUnit: String { durationMinutes < 60 ? "分钟" : "小时" }
}
