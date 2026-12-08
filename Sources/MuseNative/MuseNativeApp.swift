import SwiftUI

/// App 环境：组装 WebView / 对话驱动 / 本地服务 / 保活 / 心跳，
/// 并在启动时拉起服务与保活。
final class AppEnvironment: ObservableObject {
    let webViewStore: WebViewStore
    let chatDriver: ChatDriver
    let server: LocalServer
    let authConfig: AuthConfig
    let audioKeepAlive: SilentAudioKeepAlive
    let locationKeepAlive: LocationKeepAlive
    let heartbeat: Heartbeat

    init() {
        let store = WebViewStore()
        self.webViewStore = store
        let driver = ChatDriver(store: store)
        self.chatDriver = driver
        let auth = AuthConfig()
        self.authConfig = auth
        let server = LocalServer()
        server.chatHandler = { prompt, onDelta, completion in
            driver.chat(prompt: prompt, onDelta: onDelta, completion: completion)
        }
        server.authConfig = auth
        server.pageReadyProvider = { store.webView.url != nil }
        self.server = server
        self.audioKeepAlive = SilentAudioKeepAlive()
        self.locationKeepAlive = LocationKeepAlive()
        self.heartbeat = Heartbeat()

        server.start()
        audioKeepAlive.start()
        heartbeat.start()
    }
}

@main
struct MuseNativeApp: App {
    @StateObject private var env = AppEnvironment()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(env)
                .environmentObject(env.server)
                .environmentObject(env.authConfig)
                .environmentObject(env.heartbeat)
                .environmentObject(env.audioKeepAlive)
        }
    }
}
