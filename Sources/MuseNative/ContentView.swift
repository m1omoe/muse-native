import SwiftUI
import WebKit

struct WebViewContainer: UIViewRepresentable {
    let webView: WKWebView

    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

/// 主界面：上方状态条（服务地址 / 保活状态 / 最近心跳），下方全屏 WebView。
/// 用户在 WebView 里像平时一样登录 muse.ai；登录后本机 API 即可用。
struct ContentView: View {
    @EnvironmentObject var env: AppEnvironment
    @EnvironmentObject var server: LocalServer
    @EnvironmentObject var heartbeat: Heartbeat
    @EnvironmentObject var audioKeepAlive: SilentAudioKeepAlive
    @State private var locationOn: Bool = false

    var body: some View {
        VStack(spacing: 0) {
            statusBar
            Divider()
            WebViewContainer(webView: env.webViewStore.webView)
        }
    }

    private var statusBar: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Circle()
                    .fill(server.isRunning ? Color.green : Color.red)
                    .frame(width: 9, height: 9)
                Text(server.isRunning
                     ? "API: http://127.0.0.1:18610/v1"
                     : "API 未启动")
                    .font(.footnote)
                    .monospaced()
                Spacer()
                Button("新会话") { env.webViewStore.loadNewThread() }
                    .font(.footnote)
                Button("首页") { env.webViewStore.loadHome() }
                    .font(.footnote)
            }
            HStack(spacing: 12) {
                Text("音频保活 \(audioKeepAlive.isRunning ? "开" : "关")")
                Text("心跳 \(heartbeatText)")
                Spacer()
                Toggle("定位保活", isOn: $locationOn)
                    .font(.footnote)
                    .labelsHidden()
                Text("定位保活")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            if let error = server.lastError {
                Text("服务错误：\(error)")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .onChange(of: locationOn) { _, on in
            if on { env.locationKeepAlive.start() } else { env.locationKeepAlive.stop() }
        }
    }

    private var heartbeatText: String {
        guard let last = heartbeat.lastBeat else { return "-" }
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter.string(from: last)
    }
}
