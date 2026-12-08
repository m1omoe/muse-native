import Combine
import Foundation
import WebKit

/// bridge 消息中转：必须在 WKWebView 创建之前注册到 WKUserContentController，
/// 所以独立成一个小对象，由 WebViewStore 持有并转发给 ChatDriver。
final class BridgeRelay: NSObject, WKScriptMessageHandler {
    var onMessage: (([String: Any]) -> Void)?

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        guard message.name == "bridge",
              let body = message.body as? [String: Any] else { return }
        let handler = onMessage
        DispatchQueue.main.async { handler?(body) }
    }
}

/// 持有唯一的 WKWebView：持久化 data store（登录态跨重启不丢）、
/// UA 伪装成 Safari、装载 muse-bridge.js、打开 muse.ai 供用户登录。
final class WebViewStore: NSObject, ObservableObject {
    @Published var currentURLString: String = ""
    @Published var isLoading: Bool = false
    @Published var pageTitle: String = ""

    let webView: WKWebView
    private let relay: BridgeRelay

    /// JS 桥消息出口，由 ChatDriver 在 init 时接上。
    var onBridgeMessage: (([String: Any]) -> Void)? {
        get { relay.onMessage }
        set { relay.onMessage = newValue }
    }

    static let homeURL = URL(string: "https://muse.ai/")!
    static let newThreadURL = URL(string: "https://muse.ai/thread/new")!

    override init() {
        let relay = BridgeRelay()
        self.relay = relay

        let config = WKWebViewConfiguration()
        // .default() 是持久化存储（Cookie / localStorage 落盘），登录态不丢；
        // 不要用 .nonPersistent()，那是无痕模式。
        config.websiteDataStore = .default()
        config.allowsInlineMediaPlayback = true

        let ucc = WKUserContentController()
        ucc.add(relay, name: "bridge")
        if let jsURL = Bundle.main.url(forResource: "muse-bridge", withExtension: "js"),
           let js = try? String(contentsOf: jsURL, encoding: .utf8) {
            ucc.addUserScript(WKUserScript(source: js,
                                           injectionTime: .atDocumentEnd,
                                           forMainFrameOnly: true))
        }
        config.userContentController = ucc

        let wv = WKWebView(frame: .zero, configuration: config)
        self.webView = wv
        super.init()

        wv.navigationDelegate = self
        // 伪装成 iPhone Safari（与 MuseLite 的做法一致，避免被 muse.ai 当成非常规客户端）
        wv.customUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) "
            + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1"
        wv.load(URLRequest(url: WebViewStore.homeURL))
    }

    func loadHome() {
        webView.load(URLRequest(url: WebViewStore.homeURL))
    }

    func loadNewThread() {
        webView.load(URLRequest(url: WebViewStore.newThreadURL))
    }
}

extension WebViewStore: WKNavigationDelegate {
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        isLoading = true
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isLoading = false
        currentURLString = webView.url?.absoluteString ?? ""
        pageTitle = webView.title ?? ""
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        isLoading = false
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
                 withError error: Error) {
        isLoading = false
    }
}
