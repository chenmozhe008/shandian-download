(() => {
  // The manifest and update-time injection may both run on a newly opened tab.
  if (globalThis.shandianDownloadClickInstalled) return;
  globalThis.shandianDownloadClickInstalled = true;

  // 记录用户真实点击和受信任的页面操作（现代网页按钮常在 JS 获取签名链接后触发下载）。
  let lastActionSentAt = 0;

  function rememberDownloadClick(event) {
    if (!event.isTrusted || (event.type === "click" ? event.button !== 0 : event.button !== 1)) return;
    const now = Date.now();
    const link = event.composedPath().find(node => node instanceof HTMLAnchorElement && node.hasAttribute("href"));
    if (link && /^https?:/i.test(link.href)) {
      chrome.runtime.sendMessage({ type: "downloadLinkClick", url: link.href, time: now }).catch(() => {});
    }
    if (now - lastActionSentAt >= 300) {
      lastActionSentAt = now;
      chrome.runtime.sendMessage({ type: "downloadUserAction", time: now }).catch(() => {});
    }
  }

  function rememberDownloadKey(event) {
    if (!event.isTrusted || (event.key !== "Enter" && event.key !== " ")) return;
    const now = Date.now();
    if (now - lastActionSentAt >= 300) {
      lastActionSentAt = now;
      chrome.runtime.sendMessage({ type: "downloadUserAction", time: now }).catch(() => {});
    }
  }

  document.addEventListener("click", rememberDownloadClick, true);
  document.addEventListener("auxclick", rememberDownloadClick, true);
  document.addEventListener("keydown", rememberDownloadKey, true);
})();
