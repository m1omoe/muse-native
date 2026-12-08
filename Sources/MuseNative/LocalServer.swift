import Combine
import Foundation
import Network

/// 本机 OpenAI 兼容服务：NWListener 监听 127.0.0.1:18610（仅回环，一期不对外）。
///
/// 接口：
/// GET /healthz -> {"status":"ok"}
/// GET /v1/models -> 静态模型列表（只有 muse-chat）
/// POST /v1/chat/completions -> stream 与非 stream；请求经 ChatDriver 驱动 WebView 对话
///
/// HTTP 解析为手写最小实现：一个连接一个请求，读满 Content-Length 后处理；
/// 流式响应用 Transfer-Encoding: chunked 逐块发 SSE。
final class LocalServer: ObservableObject {
@Published var isRunning: Bool = false
@Published var lastError: String?

static let port: NWEndpoint.Port = 18610
static let modelID = "muse-chat"

/// 由 App 层注入：把 prompt 交给 ChatDriver。
var chatHandler: ((String, @escaping (String) -> Void,
@escaping (Result<String, Error>) -> Void) -> Void)?

private var listener: NWListener?
private let queue = DispatchQueue(label: "app.musenative.localserver")
private var connections: [ObjectIdentifier: HTTPConnection] = [:]

func start() {
guard listener == nil else { return}
let params = NWParameters.tcp
params.allowLocalEndpointReuse = true
// 只绑回环地址，不暴露到局域网（二期再做开关）
params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: LocalServer.port)
params.requiredInterfaceType = .loopback
do {
let listener = try NWListener(using: params)
listener.stateUpdateHandler = { [weak self] state in
DispatchQueue.main.async {
switch state {
case.ready:
self?.isRunning = true
self?.lastError = nil
case.failed(let error):
self?.isRunning = false
self?.lastError = error.localizedDescription
case.cancelled:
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

// MARK: - 路由

private func route(_ request: HTTPRequest, responder: HTTPResponder) {
switch (request.method, request.path) {
case ("GET", "/healthz"):
responder.sendJSON(status: 200, object: ["status": "ok"])
case ("GET", "/v1/models"):
responder.sendJSON(status: 200, object: [
"object": "list",
"data": [[
"id": LocalServer.modelID,
"object": "model",
"created": 0,
"owned_by": "muse-native",
]],
])
case ("POST", "/v1/chat/completions"):
handleChatCompletions(request, responder: responder)
default:
responder.sendError(status: 404, message: "not found: \(request.method) \(request.path)")
}
}

private func handleChatCompletions(_ request: HTTPRequest, responder: HTTPResponder) {
guard let body = request.body,
let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
let messages = json["messages"] as? [[String: Any]] else {
responder.sendError(status: 400, message: "invalid JSON body: messages required")
return
}
let prompt = PromptBuilder.build(messages: messages)
guard !prompt.isEmpty else {
responder.sendError(status: 400, message: "empty prompt")
return
}
guard let chatHandler = chatHandler else {
responder.sendError(status: 500, message: "chat driver not ready")
return
}
let stream = (json["stream"] as? Bool) ?? false
let completionID = "chatcmpl-" + UUID().uuidString
let created = Int(Date().timeIntervalSince1970)

if stream {
responder.beginChunked(status: 200, contentType: "text/event-stream")
responder.sendChunk(LocalServer.sseData(LocalServer.chunkObject(
id: completionID, created: created,
delta: ["role": "assistant"], finishReason: nil)))
chatHandler(prompt, { delta in
responder.sendChunk(LocalServer.sseData(LocalServer.chunkObject(
id: completionID, created: created,
delta: ["content": delta], finishReason: nil)))
}, { result in
switch result {
case.success:
responder.sendChunk(LocalServer.sseData(LocalServer.chunkObject(
id: completionID, created: created,
delta: [:], finishReason: "stop")))
case.failure(let error):
responder.sendChunk(LocalServer.sseData([
"error": ["message": error.localizedDescription,
"type": "server_error"],
]))
}
responder.sendChunk("data: [DONE]\n\n")
responder.endChunked()
})
} else {
chatHandler(prompt, { _ in }, { result in
switch result {
case.success(let text):
responder.sendJSON(status: 200, object: [
"id": completionID,
"object": "chat.completion",
"created": created,
"model": LocalServer.modelID,
"choices": [[
"index": 0,
"message": ["role": "assistant", "content": text],
"finish_reason": "stop",
]],
// muse.ai 网页不返回 token 数，与 czg 版一致恒为 0
"usage": ["prompt_tokens": 0, "completion_tokens": 0, "total_tokens": 0],
])
case.failure(let error):
responder.sendError(status: 500, message: error.localizedDescription)
}
})
}
}

// MARK: - SSE 工具

private static func chunkObject(id: String, created: Int,
delta: [String: String],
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
"model": modelID,
"choices": [choice],
]
}

private static func sseData(_ object: [String: Any]) -> String {
guard let data = try? JSONSerialization.data(withJSONObject: object),
let text = String(data: data, encoding:.utf8) else { return ""}
return "data: \(text)\n\n"
}
}

// MARK: - messages -> 单段 prompt

/// 移植 czg app.py 的 build_chat_prompt（L860-901）简化版：
/// 单轮 user 且无 system -> 原文直发；否则 system 拼成「背景与任务设定：」，
/// 其余轮次拼成「用户：/助手：」段落。tool 角色按 czg 口径转成用户提供的工具结果。
enum PromptBuilder {
static func build(messages: [[String: Any]]) -> String {
var system: [String] = []
var turns: [(role: String, text: String)] = []
for m in messages {
let role = ((m["role"] as? String) ?? "").lowercased()
let text = contentText(m["content"]).trimmingCharacters(in: CharacterSet.whitespacesAndNewlines)
if role == "tool" {
if !text.isEmpty { turns.append(("user", "\n" + text))}
continue
}
if text.isEmpty { continue}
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
parts.append("背景与任务设定：\n" + system.joined(separator: "\n\n"))
}
for turn in turns {
let label = turn.role == "assistant" ? "助手" : "用户"
parts.append("\(label)：\n\(turn.text)")
}
return parts.joined(separator: "\n\n")
}

private static func contentText(_ content: Any?) -> String {
if let s = content as? String { return s}
if let arr = content as? [[String: Any]] {
// OpenAI 多模态 content 数组：一期只取 text 部分
return arr.compactMap { part -> String? in
guard (part["type"] as? String) == "text" else { return nil}
return part["text"] as? String
}.joined(separator: "\n")
}
return ""
}
}

// MARK: - 最小 HTTP 连接

struct HTTPRequest {
let method: String
let path: String
let headers: [String: String]
let body: Data?
}

/// 响应写出器：非流式一次性 JSON；流式用 chunked 分块。写操作串行排队。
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

func sendJSON(status: Int, object: [String: Any]) {
let body = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
var head = "HTTP/1.1 \(status) \(HTTPResponder.reason(status))\r\n"
head += "Content-Type: application/json\r\n"
head += "Content-Length: \(body.count)\r\n"
head += "Connection: close\r\n\r\n"
enqueue(Data(head.utf8))
enqueue(body)
closeAfterWrites()
}

func sendError(status: Int, message: String) {
sendJSON(status: status, object: [
"error": ["message": message, "type": "invalid_request_error"],
])
}

func beginChunked(status: Int, contentType: String) {
var head = "HTTP/1.1 \(status) \(HTTPResponder.reason(status))\r\n"
head += "Content-Type: \(contentType)\r\n"
head += "Cache-Control: no-cache\r\n"
head += "Transfer-Encoding: chunked\r\n"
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

func endChunked() {
enqueue(Data("0\r\n\r\n".utf8))
closeAfterWrites()
}

// MARK: 串行写

private func enqueue(_ data: Data) {
queue.async { [weak self] in
guard let self = self, !self.closed else { return }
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
guard !sending, !pending.isEmpty else { return }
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
case 400: return "Bad Request"
case 404: return "Not Found"
case 500: return "Internal Server Error"
default: return "Status"
}
}
}

/// 一个连接读一个请求：攒够 header + Content-Length 的 body 后回调路由。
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
if let data = data, !data.isEmpty {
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
let request = HTTPRequest(method: String(requestLine[0]),
path: String(requestLine[1]),
headers: headers, body: body)
let responder = HTTPResponder(connection: connection, queue: queue)
handler(request, responder)
}
}
