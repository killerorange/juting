import SwiftUI
import AVFoundation

@main
struct JutingApp: App {
    init() {
        // 网页音频切后台 / 锁屏继续播放的基础设置。
        // 配合 Info.plist 的 UIBackgroundModes = audio。
        // 是否真的不断播取决于网站播放器写法，需真机验收。
        let session = AVAudioSession.sharedInstance()
        // 只设类别不抢占激活，免得一打开 App 就打断别处正在放的音乐；
        // 网页开始播放时系统会激活会话。
        try? session.setCategory(.playback, mode: .default)
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
