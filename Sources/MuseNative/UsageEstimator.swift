import Foundation

/// usage 粗估，移植 czg app.py 的 estimate_tokens / _chat_usage（L1816-1837）。
///
/// muse.ai 网页不返回 token 数：开关关时恒为全 0；开时按字符粗估——
/// CJK 字符每字 1 个，其余每 4 个字符 1 个（向上取整）。不是真实计量，
/// 开启时响应头带 `X-Muse2api-Usage: estimated` 提醒下游。
enum UsageEstimator {
    static func estimateTokens(_ text: String?) -> Int {
        guard let text = text, !text.isEmpty else { return 0 }
        var cjk = 0
        var total = 0
        for scalar in text.unicodeScalars {
            total += 1
            let v = scalar.value
            if (v >= 0x3040 && v <= 0x30FF) || (v >= 0x3400 && v <= 0x4DBF)
                || (v >= 0x4E00 && v <= 0x9FFF) || (v >= 0xAC00 && v <= 0xD7AF)
                || (v >= 0xF900 && v <= 0xFAFF) {
                cjk += 1
            }
        }
        return cjk + (total - cjk + 3) / 4
    }

    /// _chat_usage 直译：enabled=false 时返回全 0。
    static func chatUsage(prompt: String, completion: String, enabled: Bool) -> [String: Int] {
        if !enabled {
            return ["prompt_tokens": 0, "completion_tokens": 0, "total_tokens": 0]
        }
        let p = estimateTokens(prompt)
        let c = estimateTokens(completion)
        return ["prompt_tokens": p, "completion_tokens": c, "total_tokens": p + c]
    }
}
