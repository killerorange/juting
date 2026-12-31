import SwiftUI

/// 全局播放器打开动作。
///
/// 专辑页从「发现 / 书架 / 搜索」多处推入，逐层透传闭包会污染中间页面签名。
/// 这里用 SwiftUI Environment 注入 ContentView 的 `$showPlayer`，
/// 使任意子页面（当前为 AlbumScreen）点章后可直接唤起播放器 sheet。
private struct OpenPlayerKey: EnvironmentKey {
    static let defaultValue: () -> Void = {}
}

extension EnvironmentValues {
    var openPlayer: () -> Void {
        get { self[OpenPlayerKey.self] }
        set { self[OpenPlayerKey.self] = newValue }
    }
}

/// 选择模式隐藏迷你播放条：章节多选 / 我的下载多选时，底部操作条与
/// 迷你播放条叠层会挡行、透字。子页面进选择模式时通知 ContentView
/// 隐藏迷你条（只是不显示，播放不中断），退出 / 离开页面恢复，
/// 同搜索 Tab 的做法。
private struct SetMiniPlayerHiddenKey: EnvironmentKey {
    static let defaultValue: (Bool) -> Void = { _ in }
}

extension EnvironmentValues {
    var setMiniPlayerHidden: (Bool) -> Void {
        get { self[SetMiniPlayerHiddenKey.self] }
        set { self[SetMiniPlayerHiddenKey.self] = newValue }
    }
}
