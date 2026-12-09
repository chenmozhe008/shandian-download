// 百度网盘分享页的快捷入口：在工具栏「下载」「保存至网盘」旁放一个「闪电下载」，一点就交给闪电全能下载弹出确认窗。
// 不主动弹出打扰窗；页面结构变化找不到工具栏时静默跳过，用户仍可点浏览器右上角闪电图标下载。
(() => {
  if (window.top !== window) return;
  const ID = "shandian-baidu-btn";
  const LABEL = "闪电下载";
  const LOGO = "data:image/png;base64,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";

  let clearFailure = () => {};
  function showFailure(message) {
    clearFailure();
    const button = document.getElementById(ID);
    if (window.ShFeedback) clearFailure = window.ShFeedback.show(button, message);
    else if (button) { button.querySelector("span").textContent = "请先打开闪电"; button.title = message; }
  }

  function isSharePage() {
    const p = location.pathname || "/";
    return /^\/(s|share\/(link|init))(\/|$)/.test(p);
  }

  function cleanShareURL() {
    try {
      const u = new URL(location.href);
      u.hash = "";
      return u.toString();
    } catch {
      return location.href.split("#")[0];
    }
  }

  function findAnchorButton() {
    const helper = document.querySelector(".pl-button");
    if (helper && helper.offsetParent) return { anchor: helper, isHelper: true };
    const candidates = [...document.querySelectorAll('button, a, [role="button"], .g-button, [class*="u-button"]')]
      .filter((el) => {
        if (el.id === ID || !el.offsetParent) return false;
        const rect = el.getBoundingClientRect();
        if (rect.width < 36 || rect.height < 22 || rect.top < 40 || rect.top > 420) return false;
        const text = (el.innerText || el.textContent || "").replace(/\s+/g, "").trim();
        return /^(下载|保存至网盘|保存到网盘|高速下载)$/.test(text);
      })
      .sort((a, b) => a.getBoundingClientRect().left - b.getBoundingClientRect().left);
    return candidates[0] ? { anchor: candidates[0], isHelper: false } : null;
  }

  function build() {
    const b = document.createElement("button");
    b.id = ID;
    b.type = "button";
    b.title = "交给闪电全能下载处理这个百度网盘分享";
    b.innerHTML = `<img src="${LOGO}" alt="" style="width:16px;height:16px;border-radius:4px;display:block;flex-shrink:0;object-fit:contain"><span style="display:block;line-height:1;margin:0;padding:0"></span>`;
    const label = b.querySelector("span");
    label.textContent = LABEL;
    b.style.cssText = "display:inline-flex;align-items:center;justify-content:center;gap:6px;margin:0 8px 0 0;width:max-content;min-width:max-content;height:32px;padding:0 14px;border:1px solid rgba(235,134,19,.35);border-radius:16px;background:rgba(245,158,11,.14);color:#b45309;font-size:13px;font-weight:600;line-height:1;box-sizing:border-box;white-space:nowrap;cursor:pointer;flex:none;vertical-align:middle;transition:background .12s;";
    b.addEventListener("mouseenter", () => { if (!b.disabled) b.style.background = "rgba(245,158,11,.22)"; });
    b.addEventListener("mouseleave", () => { if (!b.disabled) b.style.background = "rgba(245,158,11,.14)"; });
    b.addEventListener("click", async (e) => {
      e.preventDefault();
      e.stopPropagation();
      b.disabled = true;
      label.textContent = "正在交给闪电…";
      let text = "交接失败";
      let detail = "";
      try {
        const r = await chrome.runtime.sendMessage({ type: "downloadCloudShare", url: cleanShareURL() });
        if (r?.ok) {
          text = "已交给闪电";
          clearFailure();
        } else {
          text = "请先打开闪电";
          detail = "没能连接到闪电全能下载，请确认应用已打开后重试。";
        }
      } catch {
        text = "请刷新页面";
        detail = "扩展连接已失效，请刷新当前网盘页面后重试。";
      }
      label.textContent = text;
      b.title = detail || text;
      if (detail) showFailure(detail);
      setTimeout(() => {
        label.textContent = LABEL;
        b.title = "交给闪电全能下载处理这个百度网盘分享";
        b.disabled = false;
      }, 2500);
    });
    return b;
  }

  function mount() {
    const old = document.getElementById(ID);
    if (!isSharePage()) { old?.remove(); return; }
    const found = findAnchorButton();
    if (!found) return;
    const { anchor } = found;
    if (old && anchor.previousElementSibling === old) return;
    const b = old || build();
    const s = getComputedStyle(anchor);
    const h = Math.min(44, Math.max(26, Math.round(anchor.getBoundingClientRect().height || parseFloat(s.height) || 32)));
    b.style.setProperty("height", `${h}px`, "important");
    b.style.setProperty("border-radius", s.borderRadius && s.borderRadius !== "0px" ? s.borderRadius : "16px", "important");
    b.style.setProperty("display", "inline-flex", "important");
    b.style.setProperty("align-items", "center", "important");
    b.style.setProperty("justify-content", "center", "important");
    b.style.setProperty("white-space", "nowrap", "important");
    anchor.before(b);
  }

  mount();
  new MutationObserver(mount).observe(document.documentElement, { childList: true, subtree: true });
})();
