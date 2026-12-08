import Foundation
import WebKit

/// 驱动 WebView 完成一次文字对话，对外提供回调式接口：
/// chat(prompt:onDelta:completion:) —— 增量文本经 onDelta 回调，结束走 completion。
///
/// 串行执行：同一时刻只跑一轮对话（czg 单页面引擎同样串行），
/// 后到请求 FIFO 排队。全部状态只在主队列上访问，避免并发问题。
///
/// 流程（对应 czg engine.py 的 ensure_page/reset_thread/chat_stream 宿主侧部分）：
///   1. 不在 muse.ai 域名 -> 先导航过去并等页面就绪
///   2. checkThread() 判定需要新会话 -> load /thread/new 并等就绪
///   3. readyState() 轮询直到 'ready'（15s 超时）
///   4. runChat(id, prompt)，增量经 JS 桥回传，Swift 侧 330s 看门狗兜底
final class ChatDriver {
    enum ChatError: Error, LocalizedError {
        case bridgeMissing
        case pageNotReady(String)
        case bridgeError(String)
        case timeout

        var errorDescription: String? {
            switch self {
            case .bridgeMissing: return "muse-bridge.js 未注入（页面不在 muse.ai 或脚本未装载）"
            case .pageNotReady(let state): return "页面未就绪：\(state)（未登录时请先在界面里登录 muse.ai）"
            case .bridgeError(let msg): return "页面侧错误：\(msg)"
            case .timeout: return "对话超时"
            }
        }
    }

    private struct Job {
        let prompt: String
        let onDelta: (String) -> Void
        let completion: (Result<String, Error>) -> Void
    }

    private struct Session {
        let id: String
        let job: Job
        var fullText: String = ""
        var watchdog: DispatchWorkItem?
    }

    private let store: WebViewStore
    private var jobs: [Job] = []
    private var session: Session?

    init(store: WebViewStore) {
        self.store = store
        store.onBridgeMessage = { [weak self] msg in
            self?.handleBridgeMessage(msg)
        }
    }

    // MARK: - 对外接口

    func chat(prompt: String,
              onDelta: @escaping (String) -> Void,
              completion: @escaping (Result<String, Error>) -> Void) {
        let job = Job(prompt: prompt, onDelta: onDelta, completion: completion)
        DispatchQueue.main.async { [weak self] in
            self?.jobs.append(job)
            self?.pump()
        }
    }

    // MARK: - 队列

    private func pump() {
        guard session == nil, !jobs.isEmpty else { return }
        let job = jobs.removeFirst()
        let id = UUID().uuidString
        var s = Session(id: id, job: job)
        let watchdog = DispatchWorkItem { [weak self] in
            self?.finish(id: id, result: .failure(ChatError.timeout))
        }
        s.watchdog = watchdog
        session = s
        // czg 总超时 300s（JS 侧），Swift 侧放宽到 330s 兜底
        DispatchQueue.main.asyncAfter(deadline: .now() + 330, execute: watchdog)
        prepareThread { [weak self] result in
            guard let self = self, self.session?.id == id else { return }
            switch result {
            case .failure(let error):
                self.finish(id: id, result: .failure(error))
            case .success:
                self.startRunChat(id: id, prompt: job.prompt)
            }
        }
    }

    private func finish(id: String, result: Result<String, Error>) {
        guard let s = session, s.id == id else { return }
        s.watchdog?.cancel()
        session = nil
        if case .failure = result {
            // 通知页面侧停掉可能还在跑的轮询
            callJS("if (window.__museNative) { window.__museNative.cancelChat(id); }",
                   arguments: ["id": id]) { _ in }
        }
        s.job.completion(result)
        pump()
    }

    // MARK: - 准备会话（对应 czg reset_thread 的宿主侧导航部分）

    private func prepareThread(completion: @escaping (Result<Void, Error>) -> Void) {
        // 1. 不在 muse.ai 就先导航过去
        let host = store.webView.url?.host ?? ""
        if host != "muse.ai" {
            store.loadNewThread()
            waitReady(deadlineSeconds: 25) { [weak self] result in
                guard let self = self else { return }
                switch result {
                case .failure(let e): completion(.failure(e))
                case .success: self.checkAndMaybeNavigate(completion: completion)
                }
            }
            return
        }
        checkAndMaybeNavigate(completion: completion)
    }

    private func checkAndMaybeNavigate(completion: @escaping (Result<Void, Error>) -> Void) {
        callJS("return (window.__museNative && window.__museNative.checkThread) "
               + "? window.__museNative.checkThread() : null;") { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .failure(let e):
                completion(.failure(e))
            case .success(let value):
                guard let dict = value as? [String: Any] else {
                    completion(.failure(ChatError.bridgeMissing))
                    return
                }
                // for_chat=true 时 JS 侧判定即最终结论（engine.py L793-797）：
                // 需要导航才 load /thread/new，否则直接复用当前热页面。
                let needsNav = (dict["needsNav"] as? Bool) ?? false
                if needsNav {
                    self.store.loadNewThread()
                }
                self.waitReady(deadlineSeconds: 15, completion: completion)
            }
        }
    }

    /// 轮询 readyState() 直到 'ready' 或超时（czg _wait_ws_ready 的宿主侧轮询，L748-769）。
    private func waitReady(deadlineSeconds: Double,
                           completion: @escaping (Result<Void, Error>) -> Void) {
        let deadline = Date().addingTimeInterval(deadlineSeconds)
        func poll() {
            callJS("return (window.__museNative && window.__museNative.readyState) "
                   + "? window.__museNative.readyState() : 'no-bridge';") { [weak self] result in
                guard let self = self else { return }
                let state = (result.successValue as? String) ?? "error"
                if state == "ready" {
                    completion(.success(()))
                } else if Date() > deadline {
                    completion(.failure(ChatError.pageNotReady(state)))
                } else {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { poll() }
                }
            }
        }
        poll()
    }

    // MARK: - 发起对话

    private func startRunChat(id: String, prompt: String) {
        callJS("if (window.__museNative) { window.__museNative.runChat(id, prompt); } return true;",
               arguments: ["id": id, "prompt": prompt]) { [weak self] result in
            if case .failure(let e) = result {
                self?.finish(id: id, result: .failure(e))
            }
        }
    }

    // MARK: - JS 桥消息

    private func handleBridgeMessage(_ msg: [String: Any]) {
        guard let type = msg["type"] as? String else { return }
        switch type {
        case "delta":
            guard let s = session,
                  (msg["id"] as? String) == s.id,
                  let text = msg["text"] as? String else { return }
            session?.fullText += text
            s.job.onDelta(text)
        case "done":
            guard let s = session, (msg["id"] as? String) == s.id else { return }
            let text = s.fullText.isEmpty ? ((msg["text"] as? String) ?? "") : s.fullText
            finish(id: s.id, result: .success(text))
        case "error":
            guard let s = session, (msg["id"] as? String) == s.id else { return }
            let message = (msg["message"] as? String) ?? "unknown"
            finish(id: s.id, result: .failure(ChatError.bridgeError(message)))
        default:
            break // 'ready' 等通知类消息一期不处理
        }
    }

    // MARK: - JS 调用工具

    private func callJS(_ body: String,
                        arguments: [String: Any] = [:],
                        completion: @escaping (Result<Any?, Error>) -> Void) {
        store.webView.callAsyncJavaScript(body, arguments: arguments,
                                          in: nil, in: .page) { result in
            switch result {
            case .success(let value): completion(.success(value))
            case .failure(let error): completion(.failure(error))
            }
        }
    }
}

private extension Result where Success == Any?, Failure == Error {
    var successValue: Any? {
        if case .success(let v) = self { return v }
        return nil
    }
}
