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
        // v2.0.10：刷新主屏/锁屏快捷入口
        HomeShortcuts.refresh(lastAlbumTitle: nil)
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(container)
                // Bug 3 修复：外观模式此前只存不用（全工程无 .preferredColorScheme）。
                // 读取 @Observable ThemeStore.themeMode → 切换即时生效（无需重启）。
                .preferredColorScheme(
                    ThemeStore.colorScheme(for: container.themeStore.themeMode)
                )
        }
        .modelContainer(container.modelContainer)
    }
}

extension Notification.Name {
    static let homeShortcutAction = Notification.Name("homeShortcutAction")
}
