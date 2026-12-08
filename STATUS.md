# Muse Native（一期）STATUS

把 muse.ai 网页端包装成本机 OpenAI 兼容 API 的 iOS 原生 App。
不用 Chromium/CDP，改用 WKWebView + 注入 JS 桥驱动页面；
页面自动化逻辑移植自 czg86389-hub/muse2api 的 engine.py（参考源码在 `../ref-czg/`，未改动）。

- Bundle ID：`app.cyan4457.coral6346.muse`，最低 iOS 17
- 构建：XcodeGen（`project.yml`）+ GitHub Actions（`.github/workflows/build.yml`，macos-15，无签名 archive 出 IPA）
- 本机为 Linux 无 Xcode，代码未编译验证，按「iOS 17 公开 API + 保守写法」编写，首次 CI 编译结果待确认

## 一期做了什么

| 模块 | 文件 | 内容 |
|---|---|---|
| JS 桥 | `Sources/MuseNative/Resources/muse-bridge.js` | WKUserScript 注入；czg 文字对话链路 JS 的 WebView 版：页面就绪检查、会话复用判定、气泡快照轮询、原型 setter 填字、发送按钮定位/点击、回车兜底、流式状态机（增量经 `window.webkit.messageHandlers.bridge` 回传 Swift） |
| WebView | `WebViewStore.swift` | 持久化 `WKWebsiteDataStore.default()`（登录态跨重启不丢）、UA 伪装 iPhone Safari、打开 muse.ai 供用户登录 |
| 对话驱动 | `ChatDriver.swift` | 串行队列驱动一轮对话：不在 muse.ai 先导航 → checkThread 判定 → 必要时 load `/thread/new` → readyState 轮询 → runChat → 桥消息收增量；330s 看门狗 |
| 本地服务 | `LocalServer.swift` | NWListener 只绑 127.0.0.1:18610（requiredLocalEndpoint + requiredInterfaceType=.loopback）；`GET /healthz`、`GET /v1/models`（仅 `muse-chat`）、`POST /v1/chat/completions`（stream 走 chunked SSE，非 stream 走整包 JSON）；messages 拼 prompt 的逻辑移植 app.py `build_chat_prompt`（L860-901）简化版：单轮 user 直发，否则「背景与任务设定：/用户：/助手：」拼接 |
| 保活 | `KeepAlive.swift`、`Info.plist` | Info.plist 声明 `audio` + `location` 后台模式；静音音频保活（AVAudioSession playback + silence.wav 无限循环）默认开；定位保活（低精度 + 后台更新）默认关、界面手动开（会弹授权） |
| 心跳 | `Heartbeat.swift` | 每 30s 往 Documents/heartbeat.log 记一行（时间/App 状态/可用内存），界面显示最近心跳；日志 >512KB 自动重开；开了文件共享，可在「文件」App 里导出看 |
| 界面 | `MuseNativeApp.swift`、`ContentView.swift` | 状态条（API 地址、保活、心跳、新会话/首页按钮、定位保活开关）+ 全屏 WebView |

## czg 对话链路 JS 移植映射表

原版出处为 `../ref-czg/engine.py`（行号按当前版本），JS 移植在 `muse-bridge.js`。

| 环节 | czg 原版（CDP） | WebView 版 | 备注 |
|---|---|---|---|
| 执行 JS | `CDP.js()` = `Runtime.evaluate`（cdp.py L41-49） | 页面内直接执行（WKUserScript 注入）；Swift 侧一次性调用走 `callAsyncJavaScript` | 语义等价，无需中转进程 |
| 页面就绪 | `_wait_ws_ready` 宿主每 100ms 轮询检查 JS（L748-769，检查体 L752-766） | 检查体原样移植为 `readyState()`，由 Swift 每 250ms 轮询 | readyState complete + textarea + hydration=hydrated + 无 Connecting... + 输入框未禁用 |
| 新会话判定 | `reset_thread(for_chat=true)` 判定 JS（L778-803） | 原样移植为 `checkThread()`，只返回判定 | 关弹窗、气泡数、附件、Stop 按钮、Still sending 全沿用 |
| 导航新会话 | `Page.navigate` 到 `https://muse.ai/thread/new`（L798）后宿主轮询等待 | Swift 侧 `webView.load()` 后轮询 `readyState()` | 导航会销毁页面 JS 上下文，所以判定与导航必须拆开（原版 CDP 无此问题） |
| 聚焦输入框 | `Input.dispatchMouseEvent` 真实鼠标点击（L1171-1178） | `ta.focus()` + `ta.click()` | **合成事件 isTrusted=false**，是移植里最不确定的一处，真机待验 |
| 填提示词 | 原型 value setter + input/change 事件（`_SETTER_JS`，L1183-1193） | `setComposerText()` 原样移植 | React 受控组件必须走原型 setter，两边一致 |
| 填字兜底 | 短文本 setter 失败时 `Input.insertText`（L1195-1197） | 未移植 | WebView 无等价物；setter 在 WebKit 同样有效，预计用不上 |
| 点发送 | `_SEND_BUTTON_JS` 从 textarea 向上逐层找按钮（L1105-1137）+ `_SEND_DISABLED_JS`（L1138-1141）+ `_CLICK_SEND_JS`（L1147-1152），宿主 3s 内重试点击（L1199-1204） | `findSendButton()`/`sendDisabled()`/`clickSend()` 原样移植，页面内 3s 重试 | 选择器、aria-label 正则（含中文「发送」）、排除规则全沿用 |
| 回车兜底 | `Input.dispatchKeyEvent` 可信按键，先 Ctrl+Enter 后 Enter（L1206-1225） | `enterFallback()` 发合成 KeyboardEvent，同顺序同等待 | **合成按键不可信**，muse.ai 是否认账真机待验；主路径仍是点按钮 |
| 气泡快照 | `_POLL_CHAT_JS`（L1569-1583）：先滚到底（虚拟列表）再取最后非空助手气泡 innerText + Stop 状态 | `pollChat()` 原样移植 | 滚动逻辑内嵌在快照里，与原版一致 |
| 流式状态机 | `chat_stream` 宿主 60ms 轮询（L1614-1681）：基线快照 → 首字 40s 截止（14s 查 Still sending）→ 增量 = 前缀差 → 结束判定（无 Stop 且稳定 3 次 / 有 Stop 稳定 80 次）→ 总超时 300s | `runChat()` 把同一状态机搬进页面内 setInterval(60ms) 运行，增量经 bridge 回传；Swift 另设 330s 看门狗 | 判定阈值逐项对齐，未改 |
| Cookie 注入/续期 | `_apply_cookies`/`renew_session_http` 等一整套（L580-747） | **整套不需要**：用户直接在 WebView 里登录，登录态由 WebKit 持久存储保管 | 这是原生路线相对 czg 版最大的简化 |

## 还没做（二期）

- 生图 / 生视频（含取原图、媒体下载、参考图上传——其中程序化塞文件进 file input 在 WebView 无等价物，需另找路）
- 多账号（多 WKWebsiteDataStore 隔离 + 账号池调度；czg 的每号独立代理在 iOS 无公开 API，做不了）
- 局域网监听开关（一期只绑 127.0.0.1；放开需加 API Key 鉴权后再开）
- `/v1/responses`、Anthropic `/v1/messages`、tools/function calling 协议适配（app.py 有实现，未移植）
- API Key 鉴权（一期回环无鉴权）、管理面板、用量/额度查询
- App 图标、正式名称与签名发布流程

## 真机要验证的点（按重要性）

1. **后台节流（头号未知数）**：App 切后台/锁屏后，页面内 setInterval(60ms) 轮询和 muse.ai 的长连接是否被 WebKit 节流或挂起——决定流式对话在后台能不能跑完。验证法：前台发起一轮长回答后立刻锁屏，等回答完再看；并对照 heartbeat.log 里后台时段的心跳间隔（远大于 30s = 进程被挂起过）。
2. **合成事件是否被 muse.ai 接受**：`ta.click()` 聚焦、合成 KeyboardEvent 回车兜底这两处不可信事件；主路径（原型 setter 填字 + 点发送按钮）先验，兜底次之。
3. **登录流程**：muse.ai 在 WKWebView 里的登录（Meta 账号跳转、可能的弹窗/新窗口）能否走通，WKWebView 默认不开新窗口，登录若依赖 window.open 需补 `WKUIDelegate`。
4. **首字与整轮延迟**：与 Swipterm/Chromium 路线对比首字时间（预期原生更快，但要实测数字）。
5. **保活实际存活时长**：仅音频保活、音频+定位保活两种配置下，锁屏静置后 `/healthz` 还通不通、心跳断档多长；被 jetsam 杀掉后无自启手段（系统限制），只能靠压内存降低概率。
6. **长回答稳定性**：虚拟列表滚动渲染下 `pollChat()` 取的 innerText 是否完整（超长代码块、表格），增量前缀差算法在文本被页面重排时会整段重发（czg 原版同行为），下游客户端是否接受。
7. **CI 首次编译**：本机无 Xcode 未编译过，首次 Actions 构建若报错按日志修。
