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

---

## v0.2 协议补齐（2026-12-08，代码完成；未推 GitHub、未构建）

按 PORT-MAP-v2.md 的 v0.2 排期补齐协议面：全部是 LocalServer 路由层与纯逻辑移植，零页面改动（muse-bridge.js 未动），对话仍走一期 ChatDriver 链路。

| 项 | 文件 | 内容 |
|---|---|---|
| 模型与别名 | 新增 `Models.swift` | /v1/models 改报 3 个真实模型（见下）；MODEL_ALIASES 整表移植并已脚本核对与 czg 逐条一致（47 条：文本 33、图 6、视频 8）；resolve_model 直译（小写归一、空名用 default）；一期的 muse-chat 降为别名，仍可用 |
| 对话端点增强 | `LocalServer.swift` | build_chat_prompt 完整版（tool 角色转【工具执行结果】、assistant 仅 tool_calls 转【请求调用工具】并截 600 字、content list 取 input_text/output_text、image_url 记「[图片]」、system 里 danger-full-access 替换）；顶层 prompt 字段兜底；_pace_text 节奏（普通流式走 DeltaPacer 按 2 字/12ms 切片，tools 缓冲模式在 flush 时同步切片补发）；stream_options.include_usage 时在 [DONE] 前补 usage 分片；驱动失败状态码改 502（对齐 czg 的生成错误映射） |
| /v1/responses | `LocalServer.swift` | instructions/input 归一（_responses_messages 直译，含 function_call / function_call_output 扁平化）后走同一 prompt 链路；非流式 envelope（usage 用 input_tokens/output_tokens 口径）；流式事件链 response.created → output_item.added → content_part.added → output_text.delta → output_text.done → output_item.done → response.completed，失败发 response.failed；SSE 帧新增 event: 行支持（HTTPResponder.sendEvent） |
| /v1/messages | `LocalServer.swift` | Anthropic 子集：system（str/list）与 messages 的 text/tool_result/tool_use 块扁平化（【系统设定】、User:/Assistant:、【工具结果】、【调用工具】）后走同一链路；非流式返回 Anthropic message 体（stop_reason=end_turn）；流式事件链 message_start → content_block_start → content_block_delta → content_block_stop → message_delta → message_stop，失败发 error 事件；req.tools 不处理、不返回结构化 tool_use（czg 同口径） |
| tools 适配（默认关） | 新增 `ToolProtocol.swift` | build_tools_prompt / parse_tool_calls / _as_tool_calls / _describe_params 直译（解析三形态：代码块倒序找、裸 JSON、内嵌 JSON）；开关在 AuthConfig（对应 MUSE2API_TOOL_PROTOCOL，默认关）；开启后 chat/completions 注入协议提示词并把输出解析回 tool_calls（finish_reason=tool_calls，流式分两片发 id/name 与 arguments）。与 czg 的两处差异：参数描述按参数名排序输出（Swift 字典无序，为输出稳定）；流式 tools 模式全量缓冲后一次解析，不做 czg 的「判为文本后转直流」 |
| usage 估算（默认关） | 新增 `UsageEstimator.swift` | estimate_tokens 直译（CJK 每字 1、其余每 4 字符 1、向上取整）；开关对应 MUSE2API_ESTIMATE_USAGE，默认关；开启后三端点 usage 为估算值且响应带 X-Muse2api-Usage: estimated 头，关闭时恒 0（与一期一致） |
| 鉴权与 Key 管理 | 新增 `AuthConfig.swift`；改 `ContentView.swift`、`MuseNativeApp.swift` | Key 首次启动自动生成（m2a_ 前缀）存 UserDefaults 设置项；界面状态条下新增「接口设置」折叠区（Key 展示/轮换 + 鉴权、tools、usage 三开关）；校验规则照 czg auth()：x-api-key 优先、其次 Authorization: Bearer；**鉴权开关默认关**（未启用或 key 为空不校验，一期客户端已按无鉴权接入回环，默认开启会打断现有调用，与任务口径「未设置则不校验」一致）；/admin/apikey 与 /admin/apikey/rotate 已实现（rotate 回主队列轮换、立即生效）。与 czg 的差异：Key 存 UserDefaults 而非 .env/Keychain（回环场景，后续可迁 Keychain） |
| 错误体与 CORS | `LocalServer.swift` | 错误统一 OpenAI 风格 {error:{message,type,param,code}}（type 按 czg _err_type 映射：404 not_found_error、429 rate_limit_error、5xx server_error、其余 invalid_request_error）；全部响应带 Access-Control-Allow-Origin: *；新增 OPTIONS 预检（204 + Allow-Methods/Headers）；请求 path 剥查询串后再路由 |
| /readyz | `LocalServer.swift` | 返回 {status, accounts, browser_running}：单账号口径 accounts=1；browser_running 近似为 WebView 已加载页面（AppEnvironment 注入 pageReadyProvider），未加载时 status=no_account |
| 生图/生视频占位 | `LocalServer.swift` | POST /v1/images/generations、/v1/images/edits、/v1/images/tasks 与 /v1/videos、/v1/videos/generations 显式返回 501（文案注明实现期次 v0.4/v0.6），不再落 404 |
| 版本 | `project.yml` | MARKETING_VERSION 与 CFBundleShortVersionString 升 0.2.0，build 升 2；project.yml 的 sources 按目录收集，新增 4 个 Swift 文件自动纳入，无需登记 |

### /v1/models 现在返回什么

```json
{"object": "list", "data": [
  {"id": "muse-spark", "object": "model", "owned_by": "muse", "description": "Muse Spark —— 文本 / 代码对话（网页免费额度，支持流式）"},
  {"id": "muse-image", "object": "model", "owned_by": "muse", "description": "Muse Image —— 文生图 / 图像编辑（网页免费额度）"},
  {"id": "muse-video", "object": "model", "owned_by": "muse", "description": "Muse Video —— 文生视频 / 图生视频（网页免费额度）"}
]}
```

模型字段处理：chat/responses/messages 入口都先 resolve_model（默认 muse-spark）；图/视频别名误入对话端点时与 czg 一致——照常走网页助手对话，响应 model 字段回解析后的名字。

### v0.2 未做（按排期在后续版本）

/readyz 的真实登录态判定（现为近似口径）、/v1/media 与 HTTP Range（v0.3）、生图（v0.4）、参考图（v0.5）、视频（v0.6）、账号池（v0.7）、/admin 其余接口与 admin.html 托管（v0.3/v0.7）。已知保留问题：手写 HTTP 层仍是一连接一请求后 close（keep-alive 未支持），与 PORT-MAP v0.2 风险项一致，待主流客户端兼容性验证后再定。

### 写入损坏记录（重要，下轮构建前必看）

本轮 muse.write 写入 `LocalServer.swift`、`ToolProtocol.swift` 时发生与一期构建事故同源的字节级损坏：全文件缩进被剥、三元表达式空格粘连（`x? "a": "b"` 会被当可选链）、`if !`/`guard !`/`case .` 的空格被吞、【】包裹的中文串整段丢失、字符串内多空格序列被压成单空格。已用脚本逐项修复并复验：粘连扫描 CLEAN、【】串计数与 czg 原文一致、别名表与 czg 逐条比对一致。`Models.swift`、`AuthConfig.swift`、`UsageEstimator.swift` 未受影响。**后续推送 GitHub 前，务必对这两个文件再跑一次同样的粘连/【】扫描**；若同步链路再次损坏，构建会重现一期的空格类报错。
