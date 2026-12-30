import SwiftUI
import WebKit
import UIKit
import AVFoundation

/// 一栏网页的长期持有者：WKWebView 实例只创建一次，
/// 切栏、视图重建都不销毁它，播放和页面状态得以保留。
/// 两栏都用默认 WKWebsiteDataStore，cookie / localStorage 互通，
/// 在一栏登录，另一栏就是登录状态。
final class WebTabModel: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate {
    @Published var progress: Double = 0
    @Published var isLoading: Bool = false
    @Published var errorMessage: String?
    /// 已打开过页面后加载失败的轻量提示（胶囊条），不盖全屏错误页。
    @Published var bannerMessage: String?
    private var bannerWorkItem: DispatchWorkItem?

    let webView: WKWebView
    private let homeURL: URL
    private var progressObservation: NSKeyValueObservation?
    private var hasLoadedOnce = false
    private let audioHandler: WeakScriptHandler

    /// 站内但不开放的路径：影视 / 短剧 / 聊天。
    private static let blockedPaths = ["/movie", "/short-drama", "/chat"]

    init(homeURL: URL) {
        self.homeURL = homeURL
        let handler = WeakScriptHandler()
        self.audioHandler = handler

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        // 网页开始/暂停播放时通知原生激活/释放音频会话，锁屏不断播靠它。
        config.userContentController.add(handler, name: "jutingAudio")
        config.userContentController.addUserScript(
            WKUserScript(source: InjectionScript.source,
                         injectionTime: .atDocumentStart,
                         forMainFrameOnly: true)
        )

        webView = WKWebView(frame: .zero, configuration: config)
        super.init()
        audioHandler.delegate = self

        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        webView.backgroundColor = .systemBackground
        webView.scrollView.backgroundColor = .systemBackground

        // 下拉刷新直接挂在网页的 scrollView 上（SwiftUI refreshable 对 WKWebView 无效）。
        let refresh = UIRefreshControl()
        refresh.tintColor = .jutingOrange
        refresh.addTarget(self, action: #selector(handleRefresh), for: .valueChanged)
        webView.scrollView.refreshControl = refresh

        progressObservation = webView.observe(\.estimatedProgress, options: [.new]) { [weak self] _, change in
            guard let value = change.newValue else { return }
            DispatchQueue.main.async { self?.progress = value }
        }

        webView.load(URLRequest(url: homeURL))
    }

    @objc private func handleRefresh() {
        if webView.url == nil {
            webView.load(URLRequest(url: homeURL))
        } else {
            webView.reload()
        }
    }

    func retry() {
        errorMessage = nil
        if webView.url == nil {
            webView.load(URLRequest(url: homeURL))
        } else {
            webView.reload()
        }
    }

    /// 再点当前底栏时回顶部：只滚不重载，不打断播放。
    func scrollToTop() {
        webView.scrollView.setContentOffset(
            CGPoint(x: 0, y: -webView.scrollView.adjustedContentInset.top),
            animated: true)
    }

    /// 网页音频播放状态（JS 桥回调）：播放时激活音频会话保后台/锁屏，
    /// 暂停时释放并通知其他 App 恢复。
    func handleAudioState(_ state: String) {
        let session = AVAudioSession.sharedInstance()
        if state == "playing" {
            try? session.setCategory(.playback, mode: .default)
            try? session.setActive(true)
        } else {
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    /// 网页进程被系统回收（内存压力）时自动重载，不留白屏。
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        hasLoadedOnce = false
        webView.reload()
    }

    private func showBanner(_ message: String) {
        bannerMessage = message
        bannerWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.bannerMessage = nil }
        bannerWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
    }

    private func endRefreshing() {
        webView.scrollView.refreshControl?.endRefreshing()
    }

    // MARK: - 导航策略

    private static func isBlocked(_ url: URL) -> Bool {
        blockedPaths.contains { url.path == $0 || url.path.hasPrefix($0 + "/") }
    }

    private static func isSiteHost(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        return host == "tingyouba.com" || host.hasSuffix(".tingyouba.com")
    }

    private static func isAppStore(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        return host == "apps.apple.com" || host == "itunes.apple.com"
    }

    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.allow)
            return
        }
        let scheme = url.scheme?.lowercased() ?? ""

        // about: / data: / blob: 等网页内部地址放行。
        if ["about", "data", "blob", "javascript"].contains(scheme) {
            decisionHandler(.allow)
            return
        }
        // 电话、邮件等交给系统。
        if scheme != "http" && scheme != "https" {
            UIApplication.shared.open(url)
            decisionHandler(.cancel)
            return
        }
        // App Store 跳转直接拦下（网站「下载APP」多半跳这里）。
        if Self.isAppStore(url) {
            decisionHandler(.cancel)
            return
        }
        if Self.isSiteHost(url) {
            // 影视 / 短剧 / 聊天不开放，留在当前页。
            if Self.isBlocked(url) {
                decisionHandler(.cancel)
                return
            }
            // target=_blank 的站内链接在当前栏打开，不丢页。
            if navigationAction.targetFrame == nil {
                webView.load(navigationAction.request)
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
            return
        }
        // 站外链接：用户点开的用系统浏览器；子框架（验证码等）和程序化跳转放行，
        // 避免打断登录之类的流程。
        let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? true
        if isMainFrame && navigationAction.navigationType == .linkActivated {
            UIApplication.shared.open(url)
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    /// window.open / target=_blank：不新建窗口，站内在当前栏打开，站外交系统浏览器。
    func webView(_ webView: WKWebView,
                 createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = navigationAction.request.url {
            if Self.isAppStore(url) || Self.isBlocked(url) {
                // 拦下，不做任何事。
            } else if Self.isSiteHost(url) {
                webView.load(navigationAction.request)
            } else if url.scheme == "http" || url.scheme == "https" {
                UIApplication.shared.open(url)
            }
        }
        return nil
    }

    // MARK: - 加载状态

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        isLoading = true
        errorMessage = nil
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isLoading = false
        hasLoadedOnce = true
        errorMessage = nil
        endRefreshing()
        // SPA 换页后补扫一遍隐藏规则（脚本内也有 MutationObserver 兜底）。
        webView.evaluateJavaScript("window.__jutingClean && window.__jutingClean()",
                                   completionHandler: nil)
    }

    func webView(_ webView: WKWebView,
                 didFailProvisionalNavigation navigation: WKNavigation!,
                 withError error: Error) {
        handleFailure(error)
    }

    func webView(_ webView: WKWebView,
                 didFail navigation: WKNavigation!,
                 withError error: Error) {
        handleFailure(error)
    }

    private func handleFailure(_ error: Error) {
        isLoading = false
        endRefreshing()
        let nsError = error as NSError
        // 导航被拦截 / 主动取消会触发的错误不算失败。
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled { return }
        if nsError.domain == "WebKitErrorDomain" && nsError.code == 102 { return }
        if !hasLoadedOnce {
            errorMessage = "检查一下网络，再点重试。\n（\(nsError.localizedDescription)）"
        } else {
            // 已经打开过页面时只给胶囊提示，不盖住正在听的页面；
            // 下拉刷新或点链接可重试。
            showBanner("页面没加载出来，下拉刷新试试")
        }
    }

    // MARK: - 网页弹窗（alert / confirm / prompt）

    private func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let windows = scenes.flatMap { $0.windows }
        let window = windows.first { $0.isKeyWindow }
            ?? windows.first { !$0.isHidden && $0.alpha > 0 }
        var top = window?.rootViewController
        while let presented = top?.presentedViewController {
            top = presented
        }
        return top
    }

    /// 呈现网页弹窗；已有弹窗在呈现时延后重试，避免 UIKit 报错丢回调。
    private func present(_ alert: UIAlertController, attempt: Int = 0,
                         fallback: @escaping () -> Void) {
        guard let presenter = topViewController() else {
            if attempt < 10 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                    self?.present(alert, attempt: attempt + 1, fallback: fallback)
                }
            } else {
                fallback()
            }
            return
        }
        if presenter is UIAlertController && attempt < 10 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.present(alert, attempt: attempt + 1, fallback: fallback)
            }
            return
        }
        presenter.present(alert, animated: true)
    }

    func webView(_ webView: WKWebView,
                 runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping () -> Void) {
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "好", style: .default) { _ in completionHandler() })
        present(alert) { completionHandler() }
    }

    func webView(_ webView: WKWebView,
                 runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (Bool) -> Void) {
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in completionHandler(false) })
        alert.addAction(UIAlertAction(title: "确定", style: .default) { _ in completionHandler(true) })
        present(alert) { completionHandler(false) }
    }

    func webView(_ webView: WKWebView,
                 runJavaScriptTextInputPanelWithPrompt prompt: String,
                 defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (String?) -> Void) {
        let alert = UIAlertController(title: nil, message: prompt, preferredStyle: .alert)
        alert.addTextField { $0.text = defaultText }
        alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in completionHandler(nil) })
        alert.addAction(UIAlertAction(title: "确定", style: .default) { _ in
            completionHandler(alert.textFields?.first?.text)
        })
        present(alert) { completionHandler(nil) }
    }
}

/// 把模型持有的 WKWebView 挂进 SwiftUI。视图重建时挂的还是同一个实例。
struct WebViewContainer: UIViewRepresentable {
    let webView: WKWebView

    func makeUIView(context: Context) -> WKWebView {
        webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        // 不重载、不改状态，避免切栏打断播放。
    }
}

/// JS 桥的弱引用代理：WKUserContentController 强持有 handler，
/// 直接传模型会与模型持有的 webView 形成循环引用，故隔一层弱引用。
final class WeakScriptHandler: NSObject, WKScriptMessageHandler {
    weak var delegate: WebTabModel?

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        guard message.name == "jutingAudio",
              let state = message.body as? String else { return }
        delegate?.handleAudioState(state)
    }
}
