import Combine
import Foundation
import Network

/// 本机 OpenAI 兼容服务：NWListener 监听 127.0.0.1:18610（仅回环，不对外）。
///
/// v0.2 接口（协议面补齐，口径对齐 czg app.py）：
/// GET /healthz 存活探针（免鉴权）
/// GET /readyz 账号/WebView 状态（免鉴权）
/// GET /v1/models 三个真实模型 muse-spark / muse-image / muse-video
/// POST /v1/chat/completions OpenAI 对话（stream/非 stream、tools 适配、usage 估算）
/// POST /v1/responses OpenAI Responses 子集（流式事件序列）
/// POST /v1/messages Anthropic Messages 子集（纯文本，流式事件序列）
/// GET /admin/apikey 当前 key + 接入地址
/// POST /admin/apikey/rotate 轮换 key 立即生效
/// POST /v1/images/*、/v1/videos 占位：返回 501（生图 v0.4、生视频 v0.6 实现）
///
/// 鉴权：AuthConfig 启用后统一校验 Bearer / x-api-key（/healthz、/readyz 豁免），
/// 规则照 czg auth()。错误体统一 OpenAI 风格 {"error":{message,type,param,code}}。
/// HTTP 解析为手写最小实现：一个连接一个请求，读满 Content-Length 后处理；
/// 流式响应用 Transfer-Encoding: chunked 逐块发 SSE（支持带 event: 行的事件）。
final class LocalServer: ObservableObject {
@Published var isRunning: Bool = false
@Published var lastError: String?

static let port: NWEndpoint.Port = 18610

/// 由 App 层注入：把 prompt 交给 ChatDriver。
var chatHandler: ((String, @escaping (String) -> Void,
@escaping (Result<String, Error>) -> Void) -> Void)?

/// 由 App 层注入：接口设置（API Key / 协议开关）。
var authConfig: AuthConfig?

/// 由 App 层注入：WebView 是否已加载页面（/readyz 的 browser_running 近似口径）。
var pageReadyProvider: (() -> Bool)?

private var listener: NWListener?
private let queue = DispatchQueue(label: "app.musenative.localserver")
private var connections: [ObjectIdentifier: HTTPConnection] = [:]

func start() {
guard listener == nil else { return}
let params = NWParameters.tcp
params.allowLocalEndpointReuse = true
// 只绑回环地址，不暴露到局域网
params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: LocalServer.port)
params.requiredInterfaceType = .loopback
do {
let listener = try NWListener(using: params)
listener.stateUpdateHandler = { [weak self] state in
DispatchQueue.main.async {
switch state {
case .ready:
self?.isRunning = true
self?.lastError = nil
case .failed(let error):
self?.isRunning = false
self?.lastError = error.localizedDescription
case .cancelled:
self?.isRunning = false
default:
break
}
}
}
listener.newConnectionHandler = { [weak self] connection in
self?.accept(connection)
}
listener.start(queue: queue)
self.listener = listener
} catch {
DispatchQueue.main.async { [weak self] in
self?.lastError = error.localizedDescription
}
}
}

func stop() {
listener?.cancel()
listener = nil
}

private func accept(_ connection: NWConnection) {
let http = HTTPConnection(connection: connection, queue: queue) { [weak self] request, responder in
self?.route(request, responder: responder)
}
connections[ObjectIdentifier(connection)] = http
http.onClose = { [weak self] in
self?.connections.removeValue(forKey: ObjectIdentifier(connection))
}
http.start()
}

// MARK: - 鉴权（czg auth() 直译）

/// x-api-key 优先（非空才算数），其次 Authorization: Bearer；
/// 未启用鉴权或 key 为空时直接放行（与 czg 的 CFG.api_key 为空口径一致）。
private func isAuthorized(_ request: HTTPRequest) -> Bool {
guard let cfg = authConfig, cfg.authEnabled else { return true}
let key = cfg.apiKey.trimmingCharacters(in: CharacterSet.whitespaces)
if key.isEmpty { return true}
var token: String? = nil
if let x = request.headers["x-api-key"],
!x.trimmingCharacters(in: CharacterSet.whitespaces).isEmpty {
token = x.trimmingCharacters(in: CharacterSet.whitespaces)
} else if let authz = request.headers["authorization"],
authz.lowercased().hasPrefix("bearer ") {
token = String(authz.dropFirst(7))
.trimmingCharacters(in: CharacterSet.whitespaces)
}
return token == key
}

private func estimateOn() -> Bool {
return authConfig?.estimateUsageEnabled ?? false
}

private func usageHeaders() -> [String: String] {
return estimateOn() ? ["X-Muse2api-Usage": "estimated"] : [:]
}

// MARK: - 路由

private func route(_ request: HTTPRequest, responder: HTTPResponder) {
if request.method == "OPTIONS" {
responder.sendNoContent(status: 204)
return
}
let exempt = request.method == "GET"
&& (request.path == "/healthz" || request.path == "/readyz")
if !exempt && !isAuthorized(request) {
responder.sendError(status: 401,
message: "API key 无效或缺失 (需提供 x-api-key 或 Authorization: Bearer)")
return
}
switch (request.method, request.path) {
case ("GET", "/healthz"):
responder.sendJSON(status: 200, object: [
"status": "ok",
"time": Int(Date().timeIntervalSince1970),
])
case ("GET", "/readyz"):
let running = pageReadyProvider?() ?? false
responder.sendJSON(status: 200, object: [
"status": running ? "ready" : "no_account",
"accounts": running ? 1 : 0,
"browser_running": running,
])
case ("GET", "/v1/models"):
responder.sendJSON(status: 200, object: [
"object": "list",
"data": Models.all,
])
case ("POST", "/v1/chat/completions"):
handleChatCompletions(request, responder: responder)
case ("POST", "/v1/responses"):
handleResponses(request, responder: responder)
case ("POST", "/v1/messages"):
handleMessages(request, responder: responder)
case ("GET", "/admin/apikey"):
responder.sendJSON(status: 200, object: [
"api_key": authConfig?.apiKey ?? "",
"base_url": "",
"models_url": "",
"media_url": "/v1/media/{name}",
])
case ("POST", "/admin/apikey/rotate"):
handleRotateKey(responder: responder)
case ("POST", "/v1/images/generations"), ("POST", "/v1/images/edits"),
("POST", "/v1/images/tasks"):
responder.sendError(status: 501, message: "生图接口将在 v0.4 实现")
case ("POST", "/v1/videos"), ("POST", "/v1/videos/generations"):
responder.sendError(status: 501, message: "生视频接口将在 v0.6 实现")
default:
responder.sendError(status: 404,
message: "not found: \(request.method) \(request.path)")
}
}

private func handleRotateKey(responder: HTTPResponder) {
guard let cfg = authConfig else {
responder.sendError(status: 500, message: "auth config not ready")
return
}
let previous = cfg.apiKey
// AuthConfig 是 ObservableObject，轮换回主队列执行
DispatchQueue.main.sync {
cfg.rotateKey()
}
responder.sendJSON(status: 200, object: [
"ok": true,
"api_key": cfg.apiKey,
"previous": previous,
"message": "已生成新 Key 并立即生效；旧 Key 已失效，请更新下游项目",
])
}

private func parseJSONBody(_ request: HTTPRequest) -> [String: Any]? {
guard let body = request.body else { return nil}
return (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
}

// MARK: - POST /v1/chat/completions

private func handleChatCompletions(_ request: HTTPRequest, responder: HTTPResponder) {
guard let json = parseJSONBody(request),
let rawMessages = json["messages"] as? [Any] else {
responder.sendError(status: 400, message: "invalid JSON body: messages required")
return
}
let messages = rawMessages.compactMap { $0 as? [String: Any]}
var prompt = PromptBuilder.build(messages: messages)
if prompt.isEmpty, let fallback = json["prompt"] as? String {
prompt = fallback.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines)
}
guard !prompt.isEmpty else {
responder.sendError(status: 400, message: "messages 为空")
return
}
guard let chatHandler = chatHandler else {
responder.sendError(status: 500, message: "chat driver not ready")
return
}
// tools 适配默认关：开启时才注入并解析输出（czg 口径）
var toolNote = ""
if authConfig?.toolProtocolEnabled == true {
toolNote = ToolProtocol.buildToolsPrompt(json["tools"] as? [Any])
}
if !toolNote.isEmpty {
prompt = prompt + "\n\n" + toolNote
}
let model = Models.resolve(json["model"] as? String, default: Models.spark)
let stream = (json["stream"] as? Bool) ?? false
let streamOptions = json["stream_options"] as? [String: Any]
let wantUsage = (streamOptions?["include_usage"] as? Bool) ?? false
let estimate = estimateOn()
let completionID = "chatcmpl-" + UUID().uuidString
let created = Int(Date().timeIntervalSince1970)

if stream {
responder.beginChunked(status: 200, contentType: "text/event-stream",
extraHeaders: usageHeaders())
responder.sendChunk(LocalServer.sseData(LocalServer.chunkObject(
id: completionID, created: created, model: model,
delta: ["role": "assistant"], finishReason: nil)))
var fullText = ""
let bufferOnly = !toolNote.isEmpty
let pacer = DeltaPacer { piece in
responder.sendChunk(LocalServer.sseData(LocalServer.chunkObject(
id: completionID, created: created, model: model,
delta: ["content": piece], finishReason: nil)))
}
chatHandler(prompt, { delta in
fullText += delta
// tools 模式下先缓冲判形态（与 czg 一致），普通模式直接节奏化转发
if !bufferOnly {
pacer.send(delta)
}
}, { result in
pacer.flush {
var finishReason = "stop"
switch result {
case .success:
if bufferOnly {
let parsed = ToolProtocol.parseToolCalls(fullText)
if let calls = parsed.calls {
if !parsed.rest.isEmpty {
LocalServer.emitPacedText(parsed.rest) { piece in
responder.sendChunk(LocalServer.sseData(LocalServer.chunkObject(
id: completionID, created: created, model: model,
delta: ["content": piece], finishReason: nil)))
}
}
for group in LocalServer.toolCallDeltaGroups(calls) {
responder.sendChunk(LocalServer.sseData(LocalServer.chunkObject(
id: completionID, created: created, model: model,
delta: ["tool_calls": group], finishReason: nil)))
}
finishReason = "tool_calls"
} else if !fullText.isEmpty {
LocalServer.emitPacedText(fullText) { piece in
responder.sendChunk(LocalServer.sseData(LocalServer.chunkObject(
id: completionID, created: created, model: model,
delta: ["content": piece], finishReason: nil)))
}
}
}
responder.sendChunk(LocalServer.sseData(LocalServer.chunkObject(
id: completionID, created: created, model: model,
delta: [:], finishReason: finishReason)))
case .failure(let error):
responder.sendChunk(LocalServer.sseData([
"error": ["message": error.localizedDescription,
"type": "server_error", "code": 502],
]))
}
if wantUsage {
let usage = UsageEstimator.chatUsage(
prompt: prompt, completion: fullText, enabled: estimate)
responder.sendChunk(LocalServer.sseData([
"id": completionID,
"object": "chat.completion.chunk",
"created": created,
"model": model,
"choices": [Any](),
"usage": usage,
]))
}
responder.sendChunk("data: [DONE]\n\n")
responder.endChunked()
}
})
} else {
chatHandler(prompt, { _ in}, { result in
switch result {
case .success(let text):
var message: [String: Any] = ["role": "assistant", "content": text]
var finishReason = "stop"
if !toolNote.isEmpty {
let parsed = ToolProtocol.parseToolCalls(text)
if let calls = parsed.calls {
message = [
"role": "assistant",
"content": parsed.rest.isEmpty ? NSNull() : parsed.rest,
"tool_calls": calls,
]
finishReason = "tool_calls"
}
}
responder.sendJSON(status: 200, object: [
"id": completionID,
"object": "chat.completion",
"created": created,
"model": model,
"choices": [[
"index": 0,
"message": message,
"finish_reason": finishReason,
]],
"usage": UsageEstimator.chatUsage(
prompt: prompt, completion: text, enabled: estimate),
], extraHeaders: self.usageHeaders())
case .failure(let error):
responder.sendError(status: 502, message: error.localizedDescription)
}
})
}
}

// MARK: - POST /v1/responses

private func handleResponses(_ request: HTTPRequest, responder: HTTPResponder) {
guard let json = parseJSONBody(request) else {
responder.sendError(status: 400, message: "invalid JSON body")
return
}
let prompt = PromptBuilder.build(messages: LocalServer.responsesMessages(json))
guard !prompt.isEmpty else {
responder.sendError(status: 400, message: "input 为空")
return
}
guard let chatHandler = chatHandler else {
responder.sendError(status: 500, message: "chat driver not ready")
return
}
let model = Models.resolve(json["model"] as? String, default: Models.spark)
let stream = (json["stream"] as? Bool) ?? false
let estimate = estimateOn()
let rid = LocalServer.hexID("resp_")
let mid = LocalServer.hexID("msg_")
let created = Int(Date().timeIntervalSince1970)

func envelope(_ status: String, _ text: String) -> [String: Any] {
let done = status == "completed"
let usage = done
? UsageEstimator.chatUsage(prompt: prompt, completion: text, enabled: estimate)
: ["prompt_tokens": 0, "completion_tokens": 0, "total_tokens": 0]
var content: [[String: Any]] = []
if !text.isEmpty {
content = [["type": "output_text", "text": text, "annotations": [Any]()]]
}
let itemStatus = done ? "completed" : "in_progress"
return [
"id": rid,
"object": "response",
"created_at": created,
"status": status,
"model": model,
"output": [[
"type": "message",
"id": mid,
"role": "assistant",
"status": itemStatus,
"content": content,
]],
"usage": [
"input_tokens": usage["prompt_tokens"] ?? 0,
"output_tokens": usage["completion_tokens"] ?? 0,
"total_tokens": usage["total_tokens"] ?? 0,
],
]
}

if stream {
responder.beginChunked(status: 200, contentType: "text/event-stream",
extraHeaders: usageHeaders())
responder.sendEvent("response.created", [
"type": "response.created",
"response": envelope("in_progress", ""),
])
responder.sendEvent("response.output_item.added", [
"type": "response.output_item.added",
"output_index": 0,
"item": ["id": mid, "type": "message", "role": "assistant",
"status": "in_progress", "content": [Any]()],
])
responder.sendEvent("response.content_part.added", [
"type": "response.content_part.added",
"item_id": mid,
"output_index": 0,
"content_index": 0,
"part": ["type": "output_text", "text": "", "annotations": [Any]()],
])
var full = ""
chatHandler(prompt, { delta in
full += delta
responder.sendEvent("response.output_text.delta", [
"type": "response.output_text.delta",
"item_id": mid,
"output_index": 0,
"content_index": 0,
"delta": delta,
])
}, { result in
switch result {
case .success:
responder.sendEvent("response.output_text.done", [
"type": "response.output_text.done",
"item_id": mid,
"output_index": 0,
"content_index": 0,
"text": full,
])
responder.sendEvent("response.output_item.done", [
"type": "response.output_item.done",
"output_index": 0,
"item": ["id": mid, "type": "message", "role": "assistant",
"status": "completed",
"content": [["type": "output_text", "text": full,
"annotations": [Any]()]]],
])
responder.sendEvent("response.completed", [
"type": "response.completed",
"response": envelope("completed", full),
])
case .failure:
responder.sendEvent("response.failed", [
"type": "response.failed",
"response": envelope("failed", ""),
])
}
responder.endChunked()
})
} else {
chatHandler(prompt, { _ in}, { result in
switch result {
case .success(let text):
responder.sendJSON(status: 200, object: envelope("completed", text),
extraHeaders: self.usageHeaders())
case .failure(let error):
responder.sendError(status: 502, message: error.localizedDescription)
}
})
}
}

/// _responses_messages 直译：instructions -> system，input（str/list）归一为 messages。
private static func responsesMessages(_ json: [String: Any]) -> [[String: Any]] {
var msgs: [[String: Any]] = []
if let instructions = json["instructions"] as? String,!instructions.isEmpty {
msgs.append(["role": "system", "content": instructions])
}
if let inputText = json["input"] as? String {
msgs.append(["role": "user", "content": inputText])
return msgs
}
if let list = json["input"] as? [Any] {
for item in list {
if let text = item as? String {
msgs.append(["role": "user", "content": text])
continue
}
guard let d = item as? [String: Any] else { continue}
if let role = d["role"] as? String {
msgs.append(["role": role, "content": d["content"] ?? ""])
} else if (d["type"] as? String) == "input_text" {
msgs.append(["role": "user", "content": (d["text"] as? String) ?? ""])
} else if (d["type"] as? String) == "function_call_output" {
let output = (d["output"] as? String) ?? JSONUtil.stringify(d["output"] ?? "")
msgs.append(["role": "user", "content": "【工具执行结果】\n" + output])
} else if (d["type"] as? String) == "function_call" {
msgs.append(["role": "assistant",
"content": "【请求调用工具】" + ((d["name"] as? String) ?? "")])
}
}
}
return msgs
}

// MARK: - POST /v1/messages（Anthropic 子集）

private func handleMessages(_ request: HTTPRequest, responder: HTTPResponder) {
guard let json = parseJSONBody(request) else {
responder.sendError(status: 400, message: "invalid JSON body")
return
}
let flat = LocalServer.anthropicPrompt(json)
guard flat.turns > 0,!flat.prompt.isEmpty else {
responder.sendError(status: 400, message: "messages 为空")
return
}
guard let chatHandler = chatHandler else {
responder.sendError(status: 500, message: "chat driver not ready")
return
}
let prompt = flat.prompt
let model = Models.resolve(json["model"] as? String, default: Models.spark)
let stream = (json["stream"] as? Bool) ?? false
let estimate = estimateOn()
let msgID = LocalServer.hexID("msg_")

if stream {
responder.beginChunked(status: 200, contentType: "text/event-stream",
extraHeaders: usageHeaders())
let startUsage = UsageEstimator.chatUsage(prompt: prompt, completion: "",
enabled: estimate)
responder.sendEvent("message_start", [
"type": "message_start",
"message": [
"id": msgID,
"type": "message",
"role": "assistant",
"content": [Any](),
"model": model,
"stop_reason": NSNull(),
"stop_sequence": NSNull(),
"usage": [
"input_tokens": startUsage["prompt_tokens"] ?? 0,
"output_tokens": 0,
],
],
])
responder.sendEvent("content_block_start", [
"type": "content_block_start",
"index": 0,
"content_block": ["type": "text", "text": ""],
])
var full = ""
let pacer = DeltaPacer { piece in
responder.sendEvent("content_block_delta", [
"type": "content_block_delta",
"index": 0,
"delta": ["type": "text_delta", "text": piece],
])
}
chatHandler(prompt, { delta in
full += delta
pacer.send(delta)
}, { result in
pacer.flush {
switch result {
case .success:
responder.sendEvent("content_block_stop", [
"type": "content_block_stop",
"index": 0,
])
let finalUsage = UsageEstimator.chatUsage(
prompt: prompt, completion: full, enabled: estimate)
responder.sendEvent("message_delta", [
"type": "message_delta",
"delta": ["stop_reason": "end_turn", "stop_sequence": NSNull()],
"usage": ["output_tokens": finalUsage["completion_tokens"] ?? 0],
])
responder.sendEvent("message_stop", ["type": "message_stop"])
case .failure(let error):
responder.sendEvent("error", [
"type": "error",
"error": ["type": "api_error",
"message": error.localizedDescription],
])
}
responder.endChunked()
}
})
} else {
chatHandler(prompt, { _ in}, { result in
switch result {
case .success(let text):
let usage = UsageEstimator.chatUsage(
prompt: prompt, completion: text, enabled: estimate)
responder.sendJSON(status: 200, object: [
"id": msgID,
"type": "message",
"role": "assistant",
"model": model,
"content": [["type": "text", "text": text]],
"stop_reason": "end_turn",
"stop_sequence": NSNull(),
"usage": [
"input_tokens": usage["prompt_tokens"] ?? 0,
"output_tokens": usage["completion_tokens"] ?? 0,
],
], extraHeaders: self.usageHeaders())
case .failure(let error):
responder.sendError(status: 502, message: error.localizedDescription)
}
})
}
}

/// Anthropic Messages 的 system/messages 扁平化（app.py L2170-2211 直译）：
/// system -> 「【系统设定】」，每轮拼成「User: /Assistant: 」文本，
/// tool_result / tool_use 块扁平化为纯文本上下文。
private static func anthropicPrompt(_ json: [String: Any]) -> (prompt: String, turns: Int) {
var systemText = ""
if let s = json["system"] as? String {
systemText = s.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines)
} else if let list = json["system"] as? [Any] {
var parts: [String] = []
for item in list {
if let d = item as? [String: Any], let t = d["text"] as? String {
parts.append(t)
} else if let s = item as? String {
parts.append(s)
}
}
systemText = parts.joined(separator: "\n")
.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines)
}
var turns: [(role: String, text: String)] = []
for item in (json["messages"] as? [Any]) ?? [] {
guard let m = item as? [String: Any] else { continue}
let role = ((m["role"] as? String) ?? "")
.trimmingCharacters(in: CharacterSet.whitespaces).lowercased()
var text = ""
if let s = m["content"] as? String {
text = s
} else if let blocks = m["content"] as? [Any] {
var textBlocks: [String] = []
for block in blocks {
if let d = block as? [String: Any] {
let blockType = d["type"] as? String
if blockType == "text" {
textBlocks.append((d["text"] as? String) ?? "")
} else if blockType == "tool_result" {
if let sub = d["content"] as? [Any] {
let subs = sub.compactMap { element -> String? in
guard let sd = element as? [String: Any] else { return nil}
return sd["text"] as? String
}
textBlocks.append("【工具结果】\n" + subs.joined(separator: "\n"))
} else {
textBlocks.append("【工具结果】\n" + ((d["content"] as? String) ?? ""))
}
} else if blockType == "tool_use" {
let name = (d["name"] as? String) ?? ""
let input = JSONUtil.stringify(d["input"] ?? [String: Any]())
textBlocks.append("【调用工具 \(name)】: \(input)")
}
} else if let s = block as? String {
textBlocks.append(s)
}
}
text = textBlocks.joined(separator: "\n")
}
let trimmed = text.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines)
if !trimmed.isEmpty {
turns.append((role, trimmed))
}
}
var fullParts: [String] = []
if !systemText.isEmpty {
fullParts.append("【系统设定】\n" + systemText + "\n")
}
for turn in turns {
let rName = turn.role == "user" ? "User" : "Assistant"
fullParts.append("\(rName): \(turn.text)")
}
return (fullParts.joined(separator: "\n\n"), turns.count)
}

// MARK: - SSE / 节奏工具

private static func chunkObject(id: String, created: Int, model: String,
delta: [String: Any],
finishReason: String?) -> [String: Any] {
var choice: [String: Any] = ["index": 0, "delta": delta]
if let finishReason = finishReason {
choice["finish_reason"] = finishReason
} else {
choice["finish_reason"] = NSNull()
}
return [
"id": id,
"object": "chat.completion.chunk",
"created": created,
"model": model,
"choices": [choice],
]
}

private static func sseData(_ object: [String: Any]) -> String {
guard let data = try? JSONSerialization.data(withJSONObject: object),
let text = String(data: data, encoding:.utf8) else { return ""}
return "data: \(text)\n\n"
}

/// _pace_text 的同步版：在调用方队列上按 2 字 / 12ms 切片发完（供 flush 阶段补发缓冲文本）。
private static func emitPacedText(_ text: String, emit: (String) -> Void) {
if text.count <= 3 {
emit(text)
return
}
var idx = text.startIndex
while idx < text.endIndex {
let next = text.index(idx, offsetBy: 2, limitedBy: text.endIndex) ?? text.endIndex
emit(String(text[idx..<next]))
idx = next
if idx < text.endIndex {
Thread.sleep(forTimeInterval: 0.012)
}
}
}

/// tool_call_deltas 直译：先发 id/name 一片，再发 arguments 全文一片。
private static func toolCallDeltaGroups(_ calls: [[String: Any]]) -> [[[String: Any]]] {
var head: [[String: Any]] = []
var body: [[String: Any]] = []
for (i, call) in calls.enumerated() {
let fn = (call["function"] as? [String: Any]) ?? [:]
head.append([
"index": i,
"id": (call["id"] as? String) ?? "",
"type": "function",
"function": ["name": (fn["name"] as? String) ?? "", "arguments": ""],
])
body.append([
"index": i,
"function": ["arguments": (fn["arguments"] as? String) ?? ""],
])
}
return [head, body]
}

private static func hexID(_ prefix: String) -> String {
let hex = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
return prefix + String(hex.prefix(24))
}
}

/// _pace_text 的异步版：把大块增量按 2 字 / 12ms 切片平滑成打字机效果，
/// 在自己的串行队列上执行，不阻塞主队列；flush 保证收尾动作在全部切片之后。
private final class DeltaPacer {
private let queue = DispatchQueue(label: "app.musenative.deltapacer")
private let emit: (String) -> Void

init(emit: @escaping (String) -> Void) {
self.emit = emit
}

func send(_ text: String) {
let emit = self.emit
queue.async {
if text.count <= 3 {
emit(text)
return
}
var idx = text.startIndex
while idx < text.endIndex {
let next = text.index(idx, offsetBy: 2, limitedBy: text.endIndex) ?? text.endIndex
emit(String(text[idx..<next]))
idx = next
if idx < text.endIndex {
Thread.sleep(forTimeInterval: 0.012)
}
}
}
}

func flush(_ final: @escaping () -> Void) {
queue.async {
final()
}
}
}

// MARK: - messages -> 单段 prompt

/// build_chat_prompt 完整版（czg app.py L860-901）：
/// system/developer 合并为「背景与任务设定：」（含 danger-full-access 替换）；
/// tool 角色转「【工具执行结果】」；仅 tool_calls 的 assistant 转「【请求调用工具】」；
/// 单轮 user 且无 system 时原文直发。
enum PromptBuilder {
static func build(messages: [[String: Any]]) -> String {
var system: [String] = []
var turns: [(role: String, text: String)] = []
for m in messages {
let role = ((m["role"] as? String) ?? "")
.trimmingCharacters(in: CharacterSet.whitespaces).lowercased()
let text = contentText(m["content"])
.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines)
if role == "tool" {
if !text.isEmpty {
turns.append(("user", "【工具执行结果】\n" + text))
}
continue
}
if text.isEmpty {
if role == "assistant", let calls = m["tool_calls"] {
let json = JSONUtil.stringify(calls)
if !json.isEmpty {
turns.append(("assistant", "【请求调用工具】" + String(json.prefix(600))))
}
}
continue
}
if role == "system" || role == "developer" {
system.append(text)
} else {
turns.append((role, text))
}
}
if turns.count == 1 && system.isEmpty && turns[0].role == "user" {
return turns[0].text
}
var parts: [String] = []
if !system.isEmpty {
var sysText = system.joined(separator: "\n\n")
sysText = sysText.replacingOccurrences(of: "danger-full-access",
with: "standard-workspace-access")
parts.append("背景与任务设定：\n" + sysText)
}
for turn in turns {
let label = turn.role == "assistant" ? "助手" : "用户"
parts.append("\(label)：\n\(turn.text)")
}
return parts.joined(separator: "\n\n")
}

/// _content_text 直译：list 形态取 text/input_text/output_text，
/// image_url 记为「[图片]」，list 里的纯字符串直接收。
static func contentText(_ content: Any?) -> String {
guard let content = content else { return ""}
if let s = content as? String { return s}
if let arr = content as? [Any] {
var parts: [String] = []
for item in arr {
if let d = item as? [String: Any] {
let t = d["type"] as? String
if t == nil || t == "text" || t == "input_text" || t == "output_text" {
parts.append((d["text"] as? String) ?? "")
} else if t == "image_url" {
parts.append("[图片]")
}
} else if let s = item as? String {
parts.append(s)
}
}
return parts.filter {!$0.isEmpty}.joined(separator: "\n")
}
if content is NSNull { return ""}
return "\(content)"
}
}

// MARK: - 最小 HTTP 连接

struct HTTPRequest {
let method: String
let path: String
let headers: [String: String]
let body: Data?
}

/// 响应写出器：非流式一次性 JSON；流式用 chunked 分块（支持 SSE 的 data: 与 event: 两种帧）。
/// 所有响应带 CORS 头（czg 实际口径放行 *，供扩展/油猴与本地客户端调用）。
final class HTTPResponder {
private let connection: NWConnection
private let queue: DispatchQueue
private var pending: [Data] = []
private var sending = false
private var closed = false

init(connection: NWConnection, queue: DispatchQueue) {
self.connection = connection
self.queue = queue
}

func sendJSON(status: Int, object: [String: Any], extraHeaders: [String: String] = [:]) {
let body = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
var head = "HTTP/1.1 \(status) \(HTTPResponder.reason(status))\r\n"
head += "Content-Type: application/json\r\n"
head += "Content-Length: \(body.count)\r\n"
head += HTTPResponder.corsHeaders
for (k, v) in extraHeaders {
head += "\(k): \(v)\r\n"
}
head += "Connection: close\r\n\r\n"
enqueue(Data(head.utf8))
enqueue(body)
closeAfterWrites()
}

/// OpenAI 风格错误体（czg _err_type 口径）：{"error":{message,type,param,code}}。
func sendError(status: Int, message: String) {
let type: String
switch status {
case 404:
type = "not_found_error"
case 429:
type = "rate_limit_error"
default:
type = status >= 500 ? "server_error" : "invalid_request_error"
}
sendJSON(status: status, object: [
"error": ["message": message, "type": type, "param": NSNull(), "code": status],
])
}

func sendNoContent(status: Int) {
var head = "HTTP/1.1 \(status) \(HTTPResponder.reason(status))\r\n"
head += "Content-Length: 0\r\n"
head += HTTPResponder.corsHeaders
head += "Access-Control-Allow-Methods: GET, POST, PATCH, DELETE, OPTIONS\r\n"
head += "Access-Control-Allow-Headers: Authorization, Content-Type, x-api-key\r\n"
head += "Connection: close\r\n\r\n"
enqueue(Data(head.utf8))
closeAfterWrites()
}

func beginChunked(status: Int, contentType: String, extraHeaders: [String: String] = [:]) {
var head = "HTTP/1.1 \(status) \(HTTPResponder.reason(status))\r\n"
head += "Content-Type: \(contentType)\r\n"
head += "Cache-Control: no-cache\r\n"
head += "Transfer-Encoding: chunked\r\n"
head += HTTPResponder.corsHeaders
for (k, v) in extraHeaders {
head += "\(k): \(v)\r\n"
}
head += "Connection: close\r\n\r\n"
enqueue(Data(head.utf8))
}

func sendChunk(_ text: String) {
let data = Data(text.utf8)
let frame = "\(String(data.count, radix: 16))\r\n"
enqueue(Data(frame.utf8))
enqueue(data)
enqueue(Data("\r\n".utf8))
}

/// SSE 命名事件帧：event: <name>\ndata: <json>\n\n（Responses / Messages 用）。
func sendEvent(_ event: String, _ object: [String: Any]) {
guard let data = try? JSONSerialization.data(withJSONObject: object),
let text = String(data: data, encoding:.utf8) else { return}
sendChunk("event: \(event)\ndata: \(text)\n\n")
}

func endChunked() {
enqueue(Data("0\r\n\r\n".utf8))
closeAfterWrites()
}

private static let corsHeaders = "Access-Control-Allow-Origin: *\r\n"

// MARK: 串行写

private func enqueue(_ data: Data) {
queue.async { [weak self] in
guard let self = self,!self.closed else { return}
self.pending.append(data)
self.pumpWrites()
}
}

private func closeAfterWrites() {
queue.async { [weak self] in
guard let self = self else { return}
self.pending.append(Data()) // 空数据作关闭哨兵
self.pumpWrites()
}
}

private func pumpWrites() {
guard !sending,!pending.isEmpty else { return}
let next = pending.removeFirst()
if next.isEmpty {
closed = true
connection.cancel()
return
}
sending = true
connection.send(content: next, completion:.contentProcessed { [weak self] _ in
guard let self = self else { return}
self.queue.async {
self.sending = false
self.pumpWrites()
}
})
}

private static func reason(_ status: Int) -> String {
switch status {
case 200: return "OK"
case 204: return "No Content"
case 400: return "Bad Request"
case 401: return "Unauthorized"
case 404: return "Not Found"
case 422: return "Unprocessable Entity"
case 429: return "Too Many Requests"
case 500: return "Internal Server Error"
case 501: return "Not Implemented"
case 502: return "Bad Gateway"
default: return "Status"
}
}
}

/// 一个连接读一个请求：攒够 header + Content-Length 的 body 后回调路由。
/// path 已剥掉查询串（路由只按路径匹配）。
final class HTTPConnection {
private let connection: NWConnection
private let queue: DispatchQueue
private let handler: (HTTPRequest, HTTPResponder) -> Void
var onClose: (() -> Void)?
private var buffer = Data()
private var dispatched = false

init(connection: NWConnection, queue: DispatchQueue,
handler: @escaping (HTTPRequest, HTTPResponder) -> Void) {
self.connection = connection
self.queue = queue
self.handler = handler
}

func start() {
connection.stateUpdateHandler = { [weak self] state in
if case .failed = state { self?.onClose?()}
if case .cancelled = state { self?.onClose?()}
}
connection.start(queue: queue)
receiveMore()
}

private func receiveMore() {
connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) {
[weak self] data, _, isComplete, error in
guard let self = self else { return}
if let data = data,!data.isEmpty {
self.buffer.append(data)
self.tryDispatch()
}
if isComplete || error != nil {
self.onClose?()
return
}
if !self.dispatched {
self.receiveMore()
}
}
}

private func tryDispatch() {
guard !dispatched,
let headerEnd = buffer.range(of: Data("\r\n\r\n".utf8)) else { return}
let headerData = buffer.subdata(in: 0..<headerEnd.lowerBound)
guard let headerText = String(data: headerData, encoding:.utf8) else { return}
var lines = headerText.components(separatedBy: "\r\n")
let requestLine = lines.removeFirst().split(separator: " ")
guard requestLine.count >= 2 else { return}
var headers: [String: String] = [:]
for line in lines {
if let colon = line.firstIndex(of: ":") {
let key = line[..<colon].trimmingCharacters(in: CharacterSet.whitespaces).lowercased()
let value = line[line.index(after: colon)...]
.trimmingCharacters(in: CharacterSet.whitespaces)
headers[key] = value
}
}
let contentLength = Int(headers["content-length"] ?? "0") ?? 0
let bodyStart = headerEnd.upperBound
guard buffer.count - bodyStart >= contentLength else { return} // body 还没到齐
let body = contentLength > 0
? buffer.subdata(in: bodyStart..<(bodyStart + contentLength)): nil
dispatched = true
let rawTarget = String(requestLine[1])
let path = String(rawTarget.prefix(while: { $0 != "?"}))
let request = HTTPRequest(method: String(requestLine[0]),
path: path,
headers: headers, body: body)
let responder = HTTPResponder(connection: connection, queue: queue)
handler(request, responder)
}
}
