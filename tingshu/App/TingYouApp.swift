import SwiftUI
import SwiftData

@main
struct TingYouApp: App {
    let container: AppContainer

    init() {
        // 橘听：单源听友，无远程音源目录、无更新检测、无授权码快照。
        container = AppContainer()
        // build 45 · 反馈 4：全局「点搜索框以外任何地方」收起键盘——window 级
        // UIKit recognizer（cancelsTouchesInView=false 不吞事件，List 行导航
        // 照常激活），替代 b43/b44 的五处局部手势挂载。
        GlobalKeyboardDismiss.installOnce()
        // 确保 Documents 非空，文件 App「我的 iPhone」里能看到橘听文件夹
        // （空 Documents 时系统可能不显示该 App 的文件夹）。
        Self.ensureDocumentsPlaceholder()
        // v2.0.10：刷新主屏/锁屏快捷入口
        HomeShortcuts.refresh(lastAlbumTitle: nil)
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(container)
                // Bug 3 修复：外观此前只存不用（全工程无 .preferredColorScheme）。
                // 根视图读 appliedThemeMode：菜单点选先保存，菜单收起后才翻色，
                // 避免收起动画中全树重绘+液态玻璃重算造成卡顿/残影/黑块。
                .preferredColorScheme(
                    ThemeStore.colorScheme(for: container.themeStore.appliedThemeMode)
                )
        }
        .modelContainer(container.modelContainer)
    }
}

extension TingYouApp {
    /// Documents 为空时写一份下载说明占位，让文件 App 显示橘听文件夹；
    /// 已有任何文件（下载/说明）则不打扰，用户删掉说明也不会反复生成
    /// （下载文件夹在时 Documents 非空）。
    static func ensureDocumentsPlaceholder() {
        let fm = FileManager.default
        guard let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first,
              let contents = try? fm.contentsOfDirectory(atPath: docs.path),
              contents.isEmpty else { return }
        let note = docs.appendingPathComponent("下载说明.txt")
        let text = "在橘听里下载的章节会保存在这里，按书名分文件夹。\n"
        try? text.write(to: note, atomically: true, encoding: .utf8)
    }
}

extension Notification.Name {
    static let homeShortcutAction = Notification.Name("homeShortcutAction")
}
