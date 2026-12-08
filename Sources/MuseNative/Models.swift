import Foundation

/// JSON 序列化小工具（tool_calls、工具参数等场景共用）。
enum JSONUtil {
    static func stringify(_ obj: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let text = String(data: data, encoding: .utf8) else { return "" }
        return text
    }
}

/// 模型与别名表，整表移植 czg app.py 的 MODELS / MODEL_ALIASES / resolve_model。
///
/// muse.ai 网页是自动路由的 agent，没有可枚举的模型清单，能稳定调用的只有
/// 三条真实能力：muse-spark（文本）/ muse-image（生图）/ muse-video（生视频）。
/// 别名只是让下游客户端不用改配置。一期的 muse-chat 在 czg 口径里只是别名。
enum Models {
    static let spark = "muse-spark"
    static let image = "muse-image"
    static let video = "muse-video"

    /// GET /v1/models 的返回项（与 czg MODELS 逐字段一致）。
    static let all: [[String: Any]] = [
        ["id": "muse-spark", "object": "model", "owned_by": "muse",
         "description": "Muse Spark —— 文本 / 代码对话（网页免费额度，支持流式）"],
        ["id": "muse-image", "object": "model", "owned_by": "muse",
         "description": "Muse Image —— 文生图 / 图像编辑（网页免费额度）"],
        ["id": "muse-video", "object": "model", "owned_by": "muse",
         "description": "Muse Video —— 文生视频 / 图生视频（网页免费额度）"],
    ]

    /// MODEL_ALIASES 整表（app.py L341-366）。
    static let aliases: [String: String] = [
        // 文本 / 代码 -> muse-spark
        "muse-text": "muse-spark", "muse-chat": "muse-spark", "muse-llm": "muse-spark",
        "koda": "muse-spark",
        "gpt-3.5-turbo": "muse-spark", "gpt-4": "muse-spark", "gpt-4-turbo": "muse-spark",
        "gpt-4o": "muse-spark", "gpt-4o-mini": "muse-spark", "gpt-4.1": "muse-spark",
        "gpt-4.1-mini": "muse-spark", "gpt-5": "muse-spark", "gpt-5-codex": "muse-spark",
        "o1": "muse-spark", "o1-mini": "muse-spark", "o3": "muse-spark",
        "o3-mini": "muse-spark", "o4-mini": "muse-spark",
        "codex": "muse-spark", "codex-mini-latest": "muse-spark",
        "claude-3-5-sonnet": "muse-spark", "claude-3-5-sonnet-latest": "muse-spark",
        "claude-3-7-sonnet": "muse-spark", "claude-sonnet-4": "muse-spark",
        "claude-opus-4": "muse-spark", "claude-3-opus": "muse-spark",
        "claude-3-haiku": "muse-spark",
        "deepseek-chat": "muse-spark", "deepseek-coder": "muse-spark",
        "deepseek-reasoner": "muse-spark", "qwen-coder": "muse-spark",
        "gemini-2.5-pro": "muse-spark", "gemini-2.5-flash": "muse-spark",
        // 生图 -> muse-image
        "muse-img": "muse-image", "dall-e": "muse-image", "dall-e-3": "muse-image",
        "gpt-image-1": "muse-image", "flux": "muse-image", "midjourney": "muse-image",
        // 生视频 -> muse-video
        "muse-vid": "muse-video", "muse-videos": "muse-video",
        "sora": "muse-video", "sora-2": "muse-video", "veo": "muse-video",
        "veo-3": "muse-video", "kling": "muse-video", "runway": "muse-video",
    ]

    /// resolve_model 直译：小写归一后查表，未命中原样返回，空名用 default。
    static func resolve(_ name: String?, default fallback: String = "muse-image") -> String {
        let n = (name ?? "").trimmingCharacters(in: CharacterSet.whitespacesAndNewlines).lowercased()
        if let hit = aliases[n] { return hit }
        return n.isEmpty ? fallback : n
    }
}
