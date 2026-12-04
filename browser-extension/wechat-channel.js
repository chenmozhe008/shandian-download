const WECHAT_BRIDGE = "http://127.0.0.1:6800/wechat-channel";
const YUANBAO_ORIGIN = "https://yuanbao.tencent.com";

function pageOrigin(value) {
  try { return new URL(value).origin; } catch (_) { return ""; }
}

function isWeChatBridge(value) {
  return typeof value === "string" && value.split("#")[0] === WECHAT_BRIDGE;
}

async function waitForYuanbao(tabId) {
  return new Promise((resolve, reject) => {
    const finish = tab => {
      clearTimeout(timer);
      chrome.tabs.onUpdated.removeListener(updated);
      chrome.tabs.onRemoved.removeListener(removed);
      if (tab) resolve(tab); else reject(new Error("Yuanbao tab unavailable"));
    };
    const updated = (id, info, tab) => {
      if (id === tabId && info.status === "complete") {
        finish(pageOrigin(tab.url) === YUANBAO_ORIGIN ? tab : null);
      }
    };
    const removed = id => { if (id === tabId) finish(null); };
    const timer = setTimeout(() => finish(null), 10000);
    chrome.tabs.onUpdated.addListener(updated);
    chrome.tabs.onRemoved.addListener(removed);
    chrome.tabs.get(tabId).then(tab => {
      if (!tab.discarded && tab.status === "complete") finish(pageOrigin(tab.url) === YUANBAO_ORIGIN ? tab : null);
    }).catch(() => finish(null));
  });
}

async function yuanbaoTab(sourceTab) {
  const tabs = await chrome.tabs.query({ url: YUANBAO_ORIGIN + "/*" });
  const candidates = tabs.filter(tab => tab.incognito === sourceTab.incognito && !tab.discarded && !tab.frozen);
  const existing = candidates.find(tab => tab.status === "complete") || candidates[0];
  const tab = existing || await chrome.tabs.create({ url: YUANBAO_ORIGIN + "/", active: false, windowId: sourceTab.windowId });
  return { tab: await waitForYuanbao(tab.id), temporary: !existing };
}

async function parseWeChatInTab(tabId, share) {
  const tab = await chrome.tabs.get(tabId);
  if (pageOrigin(tab.url) !== YUANBAO_ORIGIN) return {};
  const [result] = await chrome.scripting.executeScript({
    target: { tabId }, world: "MAIN", args: [share, YUANBAO_ORIGIN],
    func: async (share, origin) => {
      if (location.origin !== origin) return {};
      const response = await fetch("/api/weixin/get_parse_result", {
        method: "POST", credentials: "include", signal: AbortSignal.timeout(10000),
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ type: "video_channel_url", url: share, scene: 1 })
      });
      if (response.status === 401 || response.redirected) return { login: true };
      if (!response.ok) return {};
      const result = await response.json();
      const code = String(result?.code ?? result?.ret ?? "");
      if (code === "401") return { login: true };
      const data = result?.data;
      const title = [data?.title, data?.desc, data?.description, data?.feed_desc, data?.nickname]
        .find(value => typeof value === "string" && value.trim())?.trim() || "";
      return { playable: data?.playable_url, title };
    }
  });
  return result?.result || {};
}

async function showWeChatContinue(tab, bridgeId, ticket) {
  await chrome.tabs.update(tab.id, { active: true });
  await chrome.windows.update(tab.windowId, { focused: true }).catch(() => {});
  const messages = {
    login: T("请登录腾讯元宝，然后继续下载这个视频。"),
    retry: T("继续下载视频号"),
    running: T("正在解析…"),
    done: T("已交给闪电全能下载，请在应用中查看进度。"),
    failed: T("腾讯元宝暂时未能解析此视频，可继续下载重试。"),
    expired: T("请求已过期，请回到闪电重新点击下载。")
  };
  await chrome.scripting.executeScript({
    target: {tabId: tab.id}, args: [ticket, bridgeId, messages],
    func: (ticket, bridgeId, messages) => {
      if (location.origin !== "https://yuanbao.tencent.com") return;
      document.getElementById("shandian-wechat-continue")?.remove();
      const panel = document.createElement("aside");
      panel.id = "shandian-wechat-continue";
      panel.style.cssText = "position:fixed;bottom:24px;right:24px;z-index:2147483647;padding:14px 17px;border-radius:12px;background:#252525;color:#fff;font:14px system-ui;box-shadow:0 4px 24px #0004";
      const status = document.createElement("p");
      status.setAttribute("role", "status");
      status.textContent = messages.login;
      const button = document.createElement("button");
      button.type = "button";
      button.textContent = messages.retry;
      button.style.cssText = "cursor:pointer;padding:6px 12px;border:0;border-radius:6px;background:#efad3b;color:#21180a";
      button.addEventListener("click", async event => {
        if (!event.isTrusted || button.disabled) return;
        button.disabled = true;
        status.textContent = messages.running;
        let result;
        try { result = await chrome.runtime.sendMessage({type:"continueWeChatHandoff", ticket, bridgeId}); }
        catch (_) {}
        status.textContent = result?.ok ? messages.done : result?.login ? messages.login : result?.retry ? messages.failed : messages.expired;
        button.hidden = !!result?.ok;
        button.disabled = !result?.retry;
      });
      panel.append(status, button);
      document.body.append(panel);
    }
  }).catch(() => {});
}

async function runWeChatHandoff(ticket, sourceTab, bridgeId, continuing) {
  let claim;
  try { claim = await extensionBatchRequest("wechat-handoff", { action: "claim", ticket }); }
  catch (_) { return { ok: false }; }
  if (!claim.ok || !claim.share) return { ok: false };

  let parser, parsed;
  try {
    parser = continuing ? { tab: sourceTab, temporary: false } : await yuanbaoTab(sourceTab);
    parsed = await parseWeChatInTab(parser.tab.id, claim.share);
    if (parsed.playable) {
      const result = await extensionBatchRequest("wechat", { ticket, share: claim.share, playable: parsed.playable, title: parsed.title });
      if (result.ok) {
        if (parser.temporary) {
          const current = await chrome.tabs.get(parser.tab.id).catch(() => null);
          if (current?.active === false && pageOrigin(current.url) === YUANBAO_ORIGIN) {
            await chrome.tabs.remove(current.id).catch(() => {});
          }
        }
        const bridge = await chrome.tabs.get(bridgeId).catch(() => null);
        if (isWeChatBridge(bridge?.url)) await chrome.tabs.remove(bridgeId).catch(() => {});
      }
      return result;
    }
  } catch (_) {}

  const login = !!parsed?.login;
  try {
    const result = await extensionBatchRequest("wechat-handoff", { action: login ? "login" : "retry", ticket });
    if (!result.ok) return { ok: false };
    if (login && !continuing) await showWeChatContinue(parser.tab, bridgeId, ticket).catch(() => {});
    return { ok: false, retry: true, login };
  } catch (_) { return { ok: false }; }
}

function handleWeChatHandoff(msg, sender, reply) {
  if (!["startWeChatHandoff", "continueWeChatHandoff"].includes(msg.type)) return false;
  const continuing = msg.type === "continueWeChatHandoff";
  const validPage = continuing ? pageOrigin(sender.url) === YUANBAO_ORIGIN : isWeChatBridge(sender.url);
  const bridgeId = continuing ? msg.bridgeId : sender.tab?.id;
  if (!validPage || !sender.tab || sender.frameId !== 0 || !Number.isInteger(bridgeId)
      || !/^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i.test(msg.ticket || "")) {
    reply({ ok: false });
    return false;
  }
  runWeChatHandoff(msg.ticket, sender.tab, bridgeId, continuing).then(reply, () => reply({ ok: false }));
  return true;
}

async function manualWeChatDownload(msg) {
  let share;
  try { share = new URL(msg.share); } catch (_) { return { ok: false }; }
  if (share.origin !== "https://weixin.qq.com" || share.username || share.password ||
      !/^\/sph\/[a-z0-9_-]{1,128}\/?$/i.test(share.pathname)) return { ok: false };
  const parsed = await parseWeChatInTab(msg.tabId, share.href);
  if (!parsed.playable) return { ok: false, login: !!parsed.login };
  const title = parsed.title || (typeof msg.hintTitle === "string" ? msg.hintTitle.trim() : "");
  return extensionBatchRequest("wechat", { share: share.href, playable: parsed.playable, title });
}
