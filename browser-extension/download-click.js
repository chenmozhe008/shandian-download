(() => {
  // The manifest and update-time injection may both run on a newly opened tab.
  if (globalThis.shandianDownloadClickInstalled) return;
  globalThis.shandianDownloadClickInstalled = true;

  // 记录用户真实点击和受信任的页面操作（现代网页按钮常在 JS 获取签名链接后触发下载）。
  let lastActionSentAt = 0;

  function githubReleasePackage(link) {
    if (window.top !== window || chrome.extension?.inIncognitoContext || location.origin !== "https://github.com" ||
        link.origin !== location.origin || link.search || link.hash ||
        (link.target && link.target !== "_self")) return false;
    const page = location.pathname.split("/");
    let asset;
    try { asset = link.pathname.split("/").map(decodeURIComponent); } catch (_) { return false; }
    if (asset.slice(1).some(x => !x || x.length > 240 || /[\/\\\u0000-\u001f\u007f]/.test(x))) return false;
    return page[3] === "releases" && asset.length === 7 &&
      page[1]?.toLowerCase() === asset[1]?.toLowerCase() &&
      page[2]?.toLowerCase() === asset[2]?.toLowerCase() &&
      asset[3] === "releases" && asset[4] === "download" && !!asset[5] &&
      /\.(?:zip|tgz|tar\.(?:gz|xz|bz2|zst)|dmg|pkg|exe|msi|7z|rar|AppImage|deb|rpm)$/i.test(asset[6]);
  }

  function showUncertainHandoff() {
    const note = document.createElement("div");
    note.setAttribute("role", "status");
    note.style.cssText = "position:fixed;bottom:22px;right:22px;z-index:2147483647;background:#24292f;color:white;border-radius:8px;padding:12px 16px;max-width:340px;font:14px system-ui;cursor:pointer";
    note.textContent = navigator.language.startsWith("zh")
      ? "未能确认闪电是否已接收。先看闪电任务，避免重复下载。"
      : "Could not confirm the handoff. Check Shandian before downloading again.";
    note.addEventListener("click", () => note.remove(), { once: true });
    document.body?.appendChild(note);
    setTimeout(() => note.remove(), 6000);
  }

  function detach() {
    document.removeEventListener?.("click", rememberDownloadClick, true);
    document.removeEventListener?.("auxclick", rememberDownloadClick, true);
    document.removeEventListener?.("keydown", rememberDownloadKey, true);
  }

  const isContextDead = (err) => /Extension context invalidated/i.test(String(err?.message || err));

  function safeSend(message) {
    try {
      chrome.runtime.sendMessage(message)?.catch?.((err) => {
        if (isContextDead(err)) detach();
      });
    } catch (err) {
      if (isContextDead(err)) detach();
    }
  }

  function rememberDownloadClick(event) {
    if (!event.isTrusted || (event.type === "click" ? event.button !== 0 : event.button !== 1)) return;
    const now = Date.now();
    const link = event.composedPath().find(node => node instanceof HTMLAnchorElement && node.hasAttribute("href"));
    if (link && event.type === "click" && !event.defaultPrevented && !event.metaKey &&
        !event.ctrlKey && !event.shiftKey && !event.altKey && githubReleasePackage(link)) {
      event.preventDefault();
      event.stopImmediatePropagation();
      try {
        void chrome.runtime.sendMessage({ type: "githubReleasePackage", url: link.href, time: now })
          .then(result => { if (!result?.handled) showUncertainHandoff(); })
          .catch((err) => { if (isContextDead(err)) detach(); showUncertainHandoff(); });
      } catch (err) {
        if (isContextDead(err)) detach();
        showUncertainHandoff();
      }
      return;
    }
    if (link && /^https?:/i.test(link.href)) {
      safeSend({ type: "downloadLinkClick", url: link.href, time: now });
    }
    if (now - lastActionSentAt >= 300) {
      lastActionSentAt = now;
      safeSend({ type: "downloadUserAction", time: now });
    }
  }

  function rememberDownloadKey(event) {
    if (!event.isTrusted || (event.key !== "Enter" && event.key !== " ")) return;
    const now = Date.now();
    if (now - lastActionSentAt >= 300) {
      lastActionSentAt = now;
      safeSend({ type: "downloadUserAction", time: now });
    }
  }

  document.addEventListener("click", rememberDownloadClick, true);
  document.addEventListener("auxclick", rememberDownloadClick, true);
  document.addEventListener("keydown", rememberDownloadKey, true);
})();
