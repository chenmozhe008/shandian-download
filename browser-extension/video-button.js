// 视频上悬停出现「下载」按钮（照迅雷）：只在支持的视频站、只对足够大的视频显示，点了走工具栏面板同一条「下载这个视频」。
// 按钮放在独立的 Shadow DOM 里叠在页面上方，不改页面自己的元素和脚本（抖音会检查脚本被改动，见 douyin-hook.js）。
// 不引用 i18n.js：它加载时会翻译整页文字，只能给扩展自己的面板用。
(() => {
  const zh = (chrome.i18n?.getUILanguage?.() || "zh").toLowerCase().startsWith("zh");
  const words = {
    idle: zh ? "下载" : "Download",
    busy: zh ? "正在交给闪电…" : "Sending…",
    done: zh ? "已交给闪电全能下载" : "Sent to Shandian",
    fail: zh ? "未能添加，可点工具栏图标重试" : "Couldn't add. Retry from the toolbar icon",
  };
  const hostName = location.hostname.toLowerCase();
  const isBilibiliLiveHome = /(^|\.)live\.bilibili\.com$/.test(hostName) && !/^\/(?:blanc\/)?\d+(?:\/|$)/.test(location.pathname);
  if (isBilibiliLiveHome) return;
  const isStockSite = /(^|\.)(vjshi|pixabay)\.com$/.test(hostName);
  const isPixabay = /(^|\.)pixabay\.com$/.test(hostName);
  // 信息流里的小预览不出按钮（素材站卡片尺寸较小，允许 ≥ 180×100）
  const MIN_WIDTH = isStockSite ? 180 : 400, MIN_HEIGHT = isStockSite ? 100 : 225;
  const host = document.createElement("div");
  host.style.cssText = "all: initial; position: fixed; z-index: 2147483647; top: 0; left: 0; display: none; transform: translateX(-100%);";
  const root = host.attachShadow({ mode: "closed" });
  root.innerHTML = `<style>
    button { display: flex; align-items: center; gap: 5px; padding: 6px 12px; border: 0; border-radius: 8px; cursor: pointer;
      font: 600 13px "PingFang SC", -apple-system, sans-serif; color: #fff; background: rgba(224, 153, 47, .95);
      box-shadow: 0 2px 10px rgba(0, 0, 0, .3); white-space: nowrap; }
    button:hover { background: rgb(210, 135, 30); }
    button:disabled { cursor: default; opacity: .9; }
  </style><button type="button"></button>`;
  const button = root.querySelector("button");
  let video = null, busy = false, hideTimer = 0, lastMove = 0;

  const idle = () => { button.textContent = "⬇ " + words.idle; button.disabled = false; };
  idle();

  function isHeroBackgroundVideo(v, r) {
    if (!isStockSite) return false;
    if (v.closest && v.closest("header, [class*='hero'], [class*='banner'], [class*='bg-video'], [class*='background-video']")) return true;
    return v.autoplay && v.muted && v.loop && !v.controls && r.top < 120 && r.width > innerWidth * 0.72;
  }

  function stockCardInfo(v) {
    const srcs = [v.currentSrc, v.src, ...[...v.querySelectorAll("source")].map((s) => s.src)];
    const src = srcs.find((x) => x && /^https?:/i.test(x));
    if (!src) return null;
    const card = v.closest("article, figure, li, [class*='card'], [class*='item'], [class*='cell'], [class*='video']") || v.parentElement;
    const titleEl = card?.querySelector?.("[title], h1, h2, h3, [class*='title'], img[alt], a[aria-label]");
    const rawTitle = (titleEl?.getAttribute?.("title") || titleEl?.getAttribute?.("alt") || titleEl?.getAttribute?.("aria-label") || titleEl?.textContent || document.title || "")
      .replace(/\s+/g, " ").trim().slice(0, 80);
    return { src, title: rawTitle };
  }

  function largeVideoAt(x, y) {
    for (const v of document.querySelectorAll("video")) {
      const r = v.getBoundingClientRect();
      if (isHeroBackgroundVideo(v, r)) continue;
      if (r.width >= MIN_WIDTH && r.height >= MIN_HEIGHT && x >= r.left && x <= r.right && y >= r.top && y <= r.bottom) return v;
    }
    return null;
  }

  function isCoveredByHeader(x, y) {
    const prevDisplay = host.style.display;
    host.style.display = "none";
    const el = document.elementFromPoint(x, y);
    host.style.display = prevDisplay;
    if (!el || el === video || video.contains(el)) return false;
    if (el.closest && el.closest("ytd-masthead, #masthead-container, header, nav")) return true;
    let cur = el;
    for (let i = 0; cur && i < 6; i++, cur = cur.parentElement) {
      if (cur === document.body || cur === document.documentElement) break;
      const pos = getComputedStyle(cur).position;
      if ((pos === "fixed" || pos === "sticky") && !cur.contains(video)) return true;
    }
    return false;
  }

  function place() {
    if (!video?.isConnected) return hide(true);
    const r = video.getBoundingClientRect();
    const top = r.top + 12;
    const useLeft = isPixabay && r.width < 560;
    const anchorX = useLeft ? r.left + 12 : r.right - 12;
    if (r.width < MIN_WIDTH || r.height < MIN_HEIGHT || r.top < 0 || top > innerHeight - 48 || r.bottom < 60 || anchorX < 0 || anchorX > innerWidth) {
      return hide(true);
    }
    if (isCoveredByHeader(useLeft ? anchorX + 24 : Math.max(0, anchorX - 24), top + 12)) return hide(true);
    host.style.transform = useLeft ? "none" : "translateX(-100%)";
    host.style.top = top + "px";
    host.style.left = anchorX + "px";
    if (!host.isConnected) document.documentElement.appendChild(host);
    host.style.display = "block";
  }

  function hide(now) {
    if (busy) return;
    clearTimeout(hideTimer);
    const go = () => { host.style.display = "none"; video = null; };
    if (now) go(); else hideTimer = setTimeout(go, 500);
  }

  document.addEventListener("mousemove", (e) => {
    if (e.composedPath().includes(host)) { clearTimeout(hideTimer); return; }
    const now = Date.now();
    if (now - lastMove < 120) return;
    lastMove = now;
    const found = largeVideoAt(e.clientX, e.clientY);
    if (found) { clearTimeout(hideTimer); video = found; place(); } else if (video) hide(false);
  }, { capture: true, passive: true });
  addEventListener("scroll", () => { if (video) place(); }, { capture: true, passive: true });
  addEventListener("resize", () => { if (video) place(); }, { passive: true });

  button.addEventListener("click", async (e) => {
    e.preventDefault(); e.stopPropagation();
    if (busy) return;
    busy = true; button.disabled = true; button.textContent = words.busy;
    let ok = false;
    try {
      const card = isStockSite && video ? stockCardInfo(video) : null;
      if (card) {
        ok = (await chrome.runtime.sendMessage({
          type: "downloadMedia",
          item: { url: card.src, kind: "视频", ext: "mp4", title: card.title, referrer: location.href }
        }))?.ok === true;
      } else {
        ok = (await chrome.runtime.sendMessage({ type: "downloadPage", requireVideo: false }))?.ok === true;
      }
    } catch (_) {}
    button.textContent = ok ? "✓ " + words.done : words.fail;
    setTimeout(() => { busy = false; idle(); if (!video) hide(true); }, ok ? 2500 : 4000);
  });
})();
