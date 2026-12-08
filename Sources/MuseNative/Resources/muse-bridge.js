// muse-bridge.js — WKWebView 注入脚本（WKUserScript, atDocumentEnd, main frame）
//
// 移植自 czg86389-hub/muse2api 的 engine.py（文字对话链路）。
// czg 原版用 CDP `Runtime.evaluate` 在宿主侧轮询执行这些 JS 片段；
// WebView 版把同一套 JS 搬进页面内执行，结果通过
//   window.webkit.messageHandlers.bridge.postMessage(...)
// 回传 Swift。逐函数的原版出处行号见各函数注释与 STATUS.md 的移植映射表。
//
// Swift 侧调用入口（window.__museNative）：
//   readyState()          -> string   页面就绪状态
//   checkThread()         -> object   是否需要导航到 /thread/new
//   pollChat()            -> object   当前最后一个助手气泡快照
//   runChat(id, prompt)   -> void     发起一次对话，增量经 bridge 回传
//   cancelChat(id)        -> void     取消进行中的对话
//
// bridge 回传消息格式：
//   {type:'ready', url}                 本脚本在新页面装载完成
//   {type:'delta', id, text}            增量文本
//   {type:'done',  id, text}            生成结束，text 为全文
//   {type:'error', id, message}         出错

(function () {
  'use strict';
  if (window.__museNative && window.__museNative.version) return;

  // 超时常量与 czg 对齐：engine.py chat_stream()（L1614-1681）
  var FIRST_TOKEN_TIMEOUT_MS = 40000;  // 首字截止 = 发送后 40s（L1627）
  var CHAT_TIMEOUT_MS = 300000;        // 总截止 = chat_timeout 默认 300s（L1621）
  var POLL_MS = 60;                    // czg 宿主侧 60ms 轮询（L1636/L1657），页面内沿用

  function sleep(ms) { return new Promise(function (r) { setTimeout(r, ms); }); }

  function post(obj) {
    try {
      if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.bridge) {
        window.webkit.messageHandlers.bridge.postMessage(obj);
      }
    } catch (e) { /* 桥未装载（如桌面 Safari 调试）时静默 */ }
  }

  // ---- 发送按钮定位 ----
  // 移植 _SEND_BUTTON_JS（engine.py L1105-1137）：从当前 textarea 向上逐层找，
  // 绝不全文档搜索（历史预览里可能也有 "send" 字样）。
  function visible(e) {
    return e.getClientRects().length > 0
      && getComputedStyle(e).visibility !== 'hidden';
  }

  function findSendButton() {
    var ta = document.activeElement;
    if (!ta || !ta.matches('textarea') || !visible(ta)) {
      ta = Array.from(document.querySelectorAll('textarea')).find(visible);
    }
    if (!ta) return null;
    var label = /^(?:send(?:\s+message)?|发送(?:消息)?|發送(?:訊息)?|傳送(?:訊息)?|送出)$/i;
    var testId = /^(?:hatch-composer-send-button|composer-send-button|send-button)$/i;
    function isSend(b) {
      if (!visible(b) || b.closest('aside,nav,[role="navigation"],'
        + 'div[class*="chat-user-bubble"],div[class*="group/msg"],'
        + 'div[class*="hatch-chat-groupable-bubble"]')) return false;
      return label.test((b.getAttribute('aria-label') || '').trim())
        || testId.test((b.getAttribute('data-testid') || '').trim())
        || label.test((b.innerText || '').trim());
    }
    for (var r = ta.parentElement; r && r !== document.body; r = r.parentElement) {
      var b = Array.from(r.querySelectorAll('button,[role="button"]')).find(isSend);
      if (b) return b;
      if (r.matches('form,main,[role="main"]')) break;
    }
    return null;
  }

  // 移植 _SEND_DISABLED_JS（engine.py L1138-1141）
  function sendDisabled(b) {
    return b.disabled || b.matches(':disabled')
      || b.getAttribute('aria-disabled') === 'true' || !!b.closest('[inert]');
  }

  // 移植 _CLICK_SEND_JS（engine.py L1147-1152）
  function clickSend() {
    var b = findSendButton();
    if (!b) return 'no-button';
    if (sendDisabled(b)) return 'disabled';
    b.click();
    return 'clicked';
  }

  // ---- 页面就绪 ----
  // 移植 _wait_ws_ready 的单次检查（engine.py L752-766）：
  // readyState complete + textarea 存在 + hydration 完成 + 无 Connecting... + 输入框可用。
  // czg 在宿主侧每 100ms 轮询本检查；WebView 版由 Swift 侧轮询调用。
  function readyState() {
    if (document.readyState !== 'complete') return 'loading';
    var ta = document.querySelector('textarea');
    if (!ta) return 'no-ta';
    var h = document.querySelector('[data-hatch-shell-hydration-state]');
    if (h && h.getAttribute('data-hatch-shell-hydration-state') !== 'hydrated') return 'hydrating';
    var b = document.body ? (document.body.innerText || '') : '';
    if (b.indexOf('Connecting...') !== -1) return 'connecting';
    if (ta.disabled) return 'input-disabled';
    return 'ready';
  }

  // ---- 会话状态检查 ----
  // 移植 reset_thread(for_chat=true) 的判定 JS（engine.py L778-803）：
  // 先关残留弹窗，再判断页面是否干净到可以复用热连接。
  // 与 czg 的差别：czg 在同一函数里直接 Page.navigate；WebView 里导航会销毁
  // 页面 JS 上下文，所以这里只返回判定结果，导航由 Swift 侧 webView.load 完成。
  function checkThread() {
    var d = document.querySelector('[role="dialog"]');
    if (d) {
      var cb = d.querySelector('button[aria-label*="close" i], button');
      if (cb) cb.click();
    }
    var scope = document.querySelector('main,[class*="chat-scroll"],[class*="hatch-chat-scroll"]') || document.body;
    var bubbleCount = scope ? scope.querySelectorAll('div[class*="hatch-chat-groupable-bubble"]').length : 0;
    var hasAtts = document.querySelectorAll('[data-testid^="hatch-chat-attachment-presentation-"]').length > 0;
    var hasStop = !!(document.querySelector('[data-testid="hatch-composer-stop-button"]')
      || document.querySelector('button[aria-label*="Stop" i]')
      || document.querySelector('button[aria-label*="停止"]'));
    var bodyTxt = document.body ? (document.body.innerText || '') : '';
    var hasStuck = bodyTxt.indexOf('Still sending') !== -1 || bodyTxt.indexOf('Connecting...') !== -1;
    var needsNav;
    if (hasStop || hasStuck || hasAtts) needsNav = true;
    else needsNav = bubbleCount >= 24;  // for_chat=true 分支：气泡 <24 直接复用热页面
    return {
      needsNav: needsNav, bubbleCount: bubbleCount,
      hasStop: hasStop, hasStuck: hasStuck, hasAtts: hasAtts,
      path: window.location.pathname
    };
  }

  // ---- 气泡快照 ----
  // 移植 _POLL_CHAT_JS（engine.py L1569-1583）：先把聊天滚动容器滚到底
  // （虚拟列表不滚到底新消息不在 DOM 里），再取最后一个非空助手气泡的
  // innerText 与 Stop 按钮存在性。cnt = 非空助手气泡数。
  function pollChat() {
    var els = [...document.querySelectorAll('*')].filter(function (e) {
      var s = getComputedStyle(e);
      return (s.overflowY === 'auto' || s.overflowY === 'scroll')
        && e.scrollHeight > e.clientHeight + 100;
    });
    els.sort(function (a, b) { return b.scrollHeight - a.scrollHeight; });
    if (els[0]) els[0].scrollTop = els[0].scrollHeight;
    var scope = document.querySelector('main,[class*="chat-scroll"],[class*="hatch-chat-scroll"]') || document.body;
    var bs = [].slice.call(scope.querySelectorAll('div[class*="hatch-chat-groupable-bubble"]'))
      .filter(function (b) { return /hatch-agent-bubble-bg/.test(b.className || ''); });
    var nonEmpty = bs.filter(function (b) { return ((b.innerText || '').trim().length) > 0; });
    var txt = nonEmpty.length ? (nonEmpty[nonEmpty.length - 1].innerText || '').trim() : '';
    var stop = !!(document.querySelector('[data-testid="hatch-composer-stop-button"]')
      || document.querySelector('button[aria-label*="Stop" i]')
      || document.querySelector('button[aria-label*="停止"]'));
    return { cnt: nonEmpty.length, total: bs.length, txt: txt, stop: stop };
  }

  // ---- 填入提示词 ----
  // 移植 _send 的填字部分（engine.py L1183-1193）：走 HTMLTextAreaElement
  // 原型 value setter + input/change 事件，React 才认（直接改 .value 不触发状态）。
  function setComposerText(t) {
    var ta = document.querySelector('textarea');
    if (!ta) return 0;
    ta.focus();
    var s = Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, 'value').set;
    s.call(ta, t);
    ta.dispatchEvent(new Event('input', { bubbles: true }));
    ta.dispatchEvent(new Event('change', { bubbles: true }));
    return (ta.value || '').length;
  }

  // 移植 _send 前段（engine.py L1154-1180）：滚动到输入框、聚焦、填字。
  // 差别：czg 用 CDP Input.dispatchMouseEvent 发真实鼠标点击；WebView 无此
  // 等价物，用 ta.focus() + ta.click() 代替（合成事件 isTrusted=false，
  // muse.ai 的 composer 只靠 focus + React 状态工作，预计无碍，真机待验）。
  function fillComposer(prompt) {
    var ta = document.querySelector('textarea');
    if (!ta) return 'no-textarea';
    ta.scrollIntoView({ block: 'center', inline: 'nearest' });
    ta.focus();
    ta.click();
    if (!setComposerText(prompt)) return 'empty';
    return 'filled';
  }

  // 回车发送兜底，移植 _send 末段（engine.py L1206-1225）：
  // czg 用 CDP 发可信按键（先 Ctrl+Enter 再 Enter），每组等 1s 后检查输入框是否清空。
  // WebView 只能发合成 KeyboardEvent（不可信），能否触发 muse.ai 发送真机待验；
  // 主路径仍是点发送按钮（与 czg 相同）。
  async function enterFallback() {
    var ta = document.querySelector('textarea');
    if (!ta) return false;
    var combos = [{ ctrlKey: true }, {}];
    for (var i = 0; i < combos.length; i++) {
      ta.focus();
      var opts = {
        key: 'Enter', code: 'Enter', keyCode: 13, which: 13,
        bubbles: true, cancelable: true,
        ctrlKey: !!combos[i].ctrlKey, metaKey: false, shiftKey: false, altKey: false
      };
      ta.dispatchEvent(new KeyboardEvent('keydown', opts));
      ta.dispatchEvent(new KeyboardEvent('keypress', opts));
      ta.dispatchEvent(new KeyboardEvent('keyup', opts));
      await sleep(1000);
      var cur = document.querySelector('textarea');
      if (!cur || !(cur.value || '')) return true;
    }
    return false;
  }

  // ---- 一次完整对话 ----
  // 移植 chat_stream（engine.py L1614-1681）的状态机，改为页面内运行：
  // 基线快照 -> 填字发送 -> 60ms 轮询快照 -> 增量经 bridge 回传 ->
  // 结束判定与 czg 一致：无 Stop 按钮且文本连续 3 次不变 = 结束；
  // Stop 仍在时连续 80 次（约 5s）不变才收尾防卡死。
  var active = null;  // {id, cancelled}

  async function runChat(id, prompt) {
    if (active) { post({ type: 'error', id: id, message: 'busy' }); return; }
    var state = { id: id, cancelled: false };
    active = state;
    try {
      var base = pollChat();
      var filled = fillComposer(prompt);
      if (filled !== 'filled') throw new Error('fill-failed:' + filled);

      // 等发送按钮出现并点击，最多 3s（engine.py L1196-1204）
      var clicked = false;
      var clickDeadline = Date.now() + 3000;
      while (Date.now() < clickDeadline) {
        if (clickSend() === 'clicked') { clicked = true; break; }
        await sleep(80);
      }
      if (!clicked) {
        if (!(await enterFallback())) throw new Error('send-failed');
      }

      var tSent = Date.now();
      var deadline = tSent + CHAT_TIMEOUT_MS;
      var firstDeadline = Math.min(deadline, tSent + FIRST_TOKEN_TIMEOUT_MS);
      var sent = '', last = null, stable = 0, gotFirst = false;

      // 阶段 1：等首字（engine.py L1631-1652）
      while (Date.now() < firstDeadline) {
        if (state.cancelled) return;
        await sleep(POLL_MS);
        var s = pollChat();
        if (!s.txt || (s.cnt <= base.cnt && s.txt === base.txt)) {
          if (Date.now() - tSent > 14000) {
            var tail = document.body ? (document.body.innerText || '').slice(-500) : '';
            if (tail.indexOf('Still sending') !== -1 || tail.indexOf('Connecting...') !== -1) {
              throw new Error('vm-connect-timeout');
            }
          }
          continue;
        }
        var delta = s.txt.indexOf(sent) === 0 ? s.txt.slice(sent.length) : s.txt;
        if (delta) {
          sent = s.txt;
          post({ type: 'delta', id: id, text: delta });
          last = s.txt;
          gotFirst = true;
          break;
        }
      }
      if (!gotFirst) throw new Error('first-token-timeout');

      // 阶段 2：持续增量直到稳定（engine.py L1654-1679）
      while (Date.now() < deadline) {
        if (state.cancelled) return;
        await sleep(POLL_MS);
        var s2 = pollChat();
        if (!s2.txt) continue;
        if (s2.txt !== last) {
          var d2 = s2.txt.indexOf(sent) === 0 ? s2.txt.slice(sent.length) : s2.txt;
          if (d2) {
            sent = s2.txt;
            post({ type: 'delta', id: id, text: d2 });
          }
          last = s2.txt;
          stable = 0;
        } else {
          stable += 1;
          if (!s2.stop && stable >= 3) { post({ type: 'done', id: id, text: sent }); return; }
          if (s2.stop && stable >= 80) { post({ type: 'done', id: id, text: sent }); return; }
        }
      }
      throw new Error('chat-timeout');
    } catch (e) {
      post({ type: 'error', id: id, message: String((e && e.message) || e) });
    } finally {
      if (active === state) active = null;
    }
  }

  function cancelChat(id) {
    if (active && active.id === id) { active.cancelled = true; active = null; }
  }

  window.__museNative = {
    version: '0.1.0',
    readyState: readyState,
    checkThread: checkThread,
    pollChat: pollChat,
    clickSend: clickSend,
    fillComposer: fillComposer,
    runChat: runChat,
    cancelChat: cancelChat
  };

  post({ type: 'ready', url: window.location.href });
})();
