import Foundation

/// 接口设置：API Key 与协议开关，作为 App 内设置项存 UserDefaults。
///
/// 口径对齐 czg config.py / app.py 的 auth：
/// - apiKey 首次启动自动生成（`m2a_` 前缀，与 czg 启动自动生成一致），
///   在设置区可见、可轮换；/admin/apikey 与 /admin/apikey/rotate 与之联动。
/// - 鉴权校验规则照 czg auth()：x-api-key 优先，其次 Authorization: Bearer；
///   **未启用鉴权或 key 为空时不校验**。开关默认关——一期客户端已按无鉴权
///   接入本机回环，默认开启会直接打断现有调用；用户在设置里开启后才校验。
/// - toolProtocol 默认关（MUSE2API_TOOL_PROTOCOL=0）：实测 muse.ai 助手会
///   拒绝「伪工具调用」，默认只做参数兼容（传 tools 不报错、不注入不解析）。
/// - estimateUsage 默认关（MUSE2API_ESTIMATE_USAGE=0）：muse.ai 网页不返回
///   token 数，默认 usage 恒 0；开启后按字符粗估并带 X-Muse2api-Usage 头。
final class AuthConfig: ObservableObject {
    @Published var apiKey: String {
        didSet { defaults.set(apiKey, forKey: Keys.apiKey) }
    }
    @Published var authEnabled: Bool {
        didSet { defaults.set(authEnabled, forKey: Keys.authEnabled) }
    }
    @Published var toolProtocolEnabled: Bool {
        didSet { defaults.set(toolProtocolEnabled, forKey: Keys.toolProtocol) }
    }
    @Published var estimateUsageEnabled: Bool {
        didSet { defaults.set(estimateUsageEnabled, forKey: Keys.estimateUsage) }
    }

    private let defaults: UserDefaults

    private enum Keys {
        static let apiKey = "settings.apiKey"
        static let authEnabled = "settings.authEnabled"
        static let toolProtocol = "settings.toolProtocol"
        static let estimateUsage = "settings.estimateUsage"
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let saved = defaults.string(forKey: Keys.apiKey), !saved.isEmpty {
            self.apiKey = saved
        } else {
            let generated = AuthConfig.generateKey()
            self.apiKey = generated
            defaults.set(generated, forKey: Keys.apiKey)
        }
        self.authEnabled = defaults.bool(forKey: Keys.authEnabled)
        self.toolProtocolEnabled = defaults.bool(forKey: Keys.toolProtocol)
        self.estimateUsageEnabled = defaults.bool(forKey: Keys.estimateUsage)
    }

    /// 轮换 Key（/admin/apikey/rotate 调用）：生成新 Key 并立即生效。
    func rotateKey() {
        apiKey = AuthConfig.generateKey()
    }

    /// 与 czg 一致：`m2a_` + 24 字节随机数的 hex。
    static func generateKey() -> String {
        let hex = (0..<24).map { _ in
            String(format: "%02x", UInt8.random(in: UInt8.min...UInt8.max))
        }.joined()
        return "m2a_" + hex
    }
}
