import SwiftUI

/// 橘听主界面：原生底栏只有「听书 / 我」两项。
///
/// 保活说明：两个 WKWebView 实例由这里的 @StateObject 模型长期持有，
/// 不随 SwiftUI 视图重建而销毁。切栏时只是把同一个 WebView 重新挂上，
/// 不会重载页面，也不会打断听书栏正在播放的音频。
struct ContentView: View {
    @StateObject private var listening = WebTabModel(
        homeURL: URL(string: "https://tingyouba.com/listening")!
    )
    @StateObject private var me = WebTabModel(
        homeURL: URL(string: "https://tingyouba.com/me")!
    )
    @State private var selection = 0

    private let orange = Color(red: 0.96, green: 0.45, blue: 0.08)

    var body: some View {
        TabView(selection: $selection) {
            WebTabView(model: listening)
                .tabItem { Label("听书", systemImage: "headphones") }
                .tag(0)

            WebTabView(model: me)
                .tabItem { Label("我", systemImage: "person") }
                .tag(1)
        }
        .tint(orange)
    }
}

/// 单栏内容：网页 + 顶部橙色加载进度条 + 加载失败时的原生错误页。
struct WebTabView: View {
    @ObservedObject var model: WebTabModel

    var body: some View {
        ZStack(alignment: .top) {
            // 不忽略底部安全区：网页内容停在原生底栏上方，不被遮挡。
            WebViewContainer(webView: model.webView)

            if model.isLoading && model.progress < 1 {
                GeometryReader { geo in
                    Rectangle()
                        .fill(Color(red: 0.96, green: 0.45, blue: 0.08))
                        .frame(width: geo.size.width * max(0.05, model.progress),
                               height: 2.5)
                        .animation(.easeOut(duration: 0.2), value: model.progress)
                }
                .frame(height: 2.5)
                .allowsHitTesting(false)
            }

            if let message = model.errorMessage {
                VStack(spacing: 14) {
                    Image(systemName: "wifi.slash")
                        .font(.system(size: 40))
                        .foregroundStyle(.secondary)
                    Text("页面没打开")
                        .font(.headline)
                    Text(message)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Button("重试") { model.retry() }
                        .buttonStyle(.borderedProminent)
                        .tint(Color(red: 0.96, green: 0.45, blue: 0.08))
                }
                .padding(28)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(.systemBackground))
            }
        }
    }
}
