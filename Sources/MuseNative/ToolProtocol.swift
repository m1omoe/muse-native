import Foundation

/// tools（function calling）协议适配，移植 czg app.py 的 build_tools_prompt /
/// parse_tool_calls（L905-1030）。
///
/// muse.ai 网页模型不会返回结构化 tool_calls，这层做的是尽力适配：
/// 请求带 tools 时把工具定义译成提示词里的【工具调用协议】，模型按协议输出
/// ```json {"name":..., "arguments": {...}} ``` 后，再解析回 OpenAI tool_calls。
/// 默认关闭（AuthConfig.toolProtocolEnabled）：关闭时传 tools 只做参数兼容，
/// 不注入、不解析。
enum ToolProtocol {

private static let protocolHead = """
你可以根据需要调用以下工具来协助用户完成任务。
若需调用工具，请直接输出如下格式的 JSON 代码块（不要包含其他多余解释）：
```json
{"name": "<工具名>", "arguments": {<参数>}}
```
如果需要调用多个工具，请输出包含多个对象的 JSON 数组。
如果无需调用工具，请直接用自然语言回答。

可用工具列表：
"""

// MARK: - build_tools_prompt

/// 把 tools 定义翻译成提示词片段（没有可用工具时返回空串）。
/// 同时兼容 Chat Completions 的 {"type":"function","function":{...}}
/// 与 Responses 的 {"type":"function","name":...,"parameters":...} 两种形态。
static func buildToolsPrompt(_ tools: [Any]?) -> String {
guard let tools = tools,!tools.isEmpty else { return ""}
var items: [String] = []
for raw in tools {
guard let tool = raw as? [String: Any] else { continue}
let fn = (tool["function"] as? [String: Any]) ?? tool
guard let name = fn["name"] as? String,!name.isEmpty else { continue}
let desc = (fn["description"] as? String) ?? ""
var head = "\(items.count + 1). \(name)"
if !desc.isEmpty { head += " — " + desc}
items.append(head + "\n   参数：\n" + describeParams(fn["parameters"]))
}
if items.isEmpty { return ""}
return protocolHead + "\n" + items.joined(separator: "\n") + "\n"
}

/// _describe_params 直译：把 JSON Schema 参数描述成多行文本。
/// 注：czg 按 dict 插入序输出，Swift 字典无序，这里按参数名排序保证输出稳定。
private static func describeParams(_ params: Any?) -> String {
guard let params = params as? [String: Any] else { return "      （无参数）"}
let props = (params["properties"] as? [String: Any]) ?? [:]
if props.isEmpty { return "      （无参数）"}
let required = Set(((params["required"] as? [Any]) ?? []).compactMap { $0 as? String})
var lines: [String] = []
for name in props.keys.sorted() {
let spec = (props[name] as? [String: Any]) ?? [:]
let type = (spec["type"] as? String) ?? "any"
let req = required.contains(name) ? "必填" : "可选"
var line = "      - \(name) (\(type), \(req))"
if let desc = spec["description"] as? String {
line += " " + desc
}
lines.append(line)
}
return lines.joined(separator: "\n")
}

// MARK: - parse_tool_calls

/// 从模型输出里抽出工具调用，返回 (tool_calls, 剩余文本)；抽不到返回 (nil, 原文)。
/// 支持 czg 的三种形态：1) ```json 代码块；2) 裸 JSON；3) 文本中内嵌的完整 JSON。
static func parseToolCalls(_ text: String) -> (calls: [[String: Any]]?, rest: String) {
if text.isEmpty { return (nil, text)}

// 1) 代码块：从最后一个往前找（czg reversed 口径）
if let fence = makeRegex("```(?:json|JSON)?\\s*([\\s\\S]*?)```") {
let matches = fence.matches(in: text, options: [],
range: NSRange(text.startIndex..., in: text))
for match in matches.reversed() {
guard let innerRange = Range(match.range(at: 1), in: text),
let fullRange = Range(match.range, in: text) else { continue}
let inner = String(text[innerRange])
.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines)
if let calls = asToolCalls(parseJSON(inner)) {
var rest = text
rest.removeSubrange(fullRange)
return (calls, rest.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines))
}
}
}

// 2) 裸 JSON（可带前导 ``` / json 关键字与尾随反引号）
let stripped = text.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines)
var clean = stripFencePrefix(stripped)
while clean.hasSuffix("`") { clean.removeLast()}
clean = clean.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines)
if clean.hasPrefix("{") || clean.hasPrefix("[") {
if let calls = asToolCalls(parseJSON(clean)) {
return (calls, "")
}
}

// 3) 文本中内嵌的完整 JSON 对象或数组
if let anyRe = makeRegex("(\\{[\\s\\S]*\\}|\\[[\\s\\S]*\\])"),
let match = anyRe.firstMatch(in: text, options: [],
range: NSRange(text.startIndex..., in: text)),
let range = Range(match.range(at: 1), in: text) {
let candidate = String(text[range])
if let calls = asToolCalls(parseJSON(candidate)) {
var rest = text
rest.removeSubrange(range)
let restTrimmed = rest.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines)
var probe = stripFencePrefix(restTrimmed)
while probe.hasSuffix("`") { probe.removeLast()}
probe = probe.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines)
return (calls, probe.isEmpty ? "" : restTrimmed)
}
}

return (nil, text)
}

/// _as_tool_calls 直译：不像工具调用就返回 nil。
private static func asToolCalls(_ obj: Any?) -> [[String: Any]]? {
guard let obj = obj else { return nil}
let raw: [Any] = (obj as? [Any]) ?? [obj]
if raw.isEmpty { return nil}
var out: [[String: Any]] = []
for item in raw {
guard let d = item as? [String: Any] else { return nil}
let name = (d["tool"] as? String) ?? (d["name"] as? String) ?? (d["function"] as? String)
guard let name = name,!name.isEmpty else { return nil}
var args: Any = d["arguments"] ?? d["parameters"] ?? d["args"] ?? [String: Any]()
if !(args is String) {
args = JSONUtil.stringify(args)
}
let callID = "call_" + String(UUID().uuidString
.replacingOccurrences(of: "-", with: "").lowercased().prefix(20))
out.append([
"id": callID,
"type": "function",
"function": ["name": name, "arguments": args],
])
}
return out.isEmpty ? nil : out
}

// MARK: - 工具

private static func parseJSON(_ text: String) -> Any? {
guard let data = text.data(using:.utf8) else { return nil}
return try? JSONSerialization.jsonObject(with: data, options: [.allowFragments])
}

private static func makeRegex(_ pattern: String) -> NSRegularExpression? {
return try? NSRegularExpression(pattern: pattern, options: [])
}

/// 去掉 czg 口径的前导 ``` / json 关键字：^```? (json|JSON)? \s*
private static func stripFencePrefix(_ text: String) -> String {
guard let re = makeRegex("^(?:```)?(?:json|JSON)?\\s*"),
let match = re.firstMatch(in: text, options: [],
range: NSRange(text.startIndex..., in: text)),
let range = Range(match.range, in: text) else { return text}
var out = text
out.removeSubrange(range)
return out
}
}
