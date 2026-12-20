// 视频上悬停出现「下载」按钮（照迅雷）：只在支持的视频站、只对足够大的视频显示，点了走工具栏面板同一条「下载这个视频」。
// 按钮放在独立的 Shadow DOM 里叠在页面上方，不改页面自己的元素和脚本（抖音会检查脚本被改动，见 douyin-hook.js）。
// 不引用 i18n.js：它加载时会翻译整页文字，只能给扩展自己的面板用。
(() => {
  let ver = "1";
  let zh = true;
  try {
    if (!chrome.runtime?.id) return;
    ver = chrome.runtime.getManifest?.()?.version || "1";
    zh = (chrome.i18n?.getUILanguage?.() || "zh").toLowerCase().startsWith("zh");
  } catch (_) {
    return;
  }
  if (document.documentElement?.dataset?.shandianVideoBtn === ver) return;
  if (document.documentElement) document.documentElement.dataset.shandianVideoBtn = ver;
  const words = {
    idle: zh ? "下载" : "Download",
    busy: zh ? "正在交给闪电…" : "Sending…",
    done: zh ? "已交给闪电全能下载" : "Sent to Shandian",
    fail: zh ? "未能添加，请刷新网页或点右上角图标重试" : "Couldn't add. Refresh page or use toolbar icon",
    stale: zh ? "扩展已更新，请刷新网页后重试" : "Extension updated. Refresh this page",
    offline: zh ? "未连上闪电全能下载，请确认软件已打开" : "Can't reach Shandian. Make sure the app is open",
    timeout: zh ? "连接超时，请确认软件已打开或再试一次" : "Connection timed out. Check Shandian and retry",
    worker: zh ? "扩展刚唤醒未响应，请再点一次或用右上角图标" : "Extension is waking up. Retry or use toolbar icon",
    noVideo: zh ? "未找到可下载视频，请刷新网页或先播放" : "No video found. Refresh or play first",
  };
  let dead = false;
  const isAlive = () => {
    try { return Boolean(chrome.runtime?.id); } catch (_) { return false; }
  };
  const isContextDead = (err) => !isAlive() || /Extension context invalidated/i.test(String(err?.message || err));
  const isTransientMsgError = (err) => /Receiving end does not exist|message port closed|Could not establish connection/i.test(String(err?.message || err));
  const retire = () => {
    if (dead) return;
    dead = true;
    clearTimeout(hideTimer);
    clearTimeout(fallbackTimer);
    cancelSettle();
    if (document.documentElement?.dataset?.shandianVideoBtn === ver) delete document.documentElement.dataset.shandianVideoBtn;
    host.remove();
  };
  async function sendWithRetry(payload) {
    if (!isAlive()) throw new Error("Extension context invalidated");
    try {
      return await chrome.runtime.sendMessage(payload);
    } catch (err) {
      if (isContextDead(err) || !isTransientMsgError(err)) throw err;
      await new Promise((r) => setTimeout(r, 180));
      if (!isAlive()) throw new Error("Extension context invalidated");
      return await chrome.runtime.sendMessage(payload);
    }
  }
  const hostName = location.hostname.toLowerCase();
  const isBilibiliLiveHome = /(^|\.)live\.bilibili\.com$/.test(hostName) && !/^\/(?:blanc\/)?\d+(?:\/|$)/.test(location.pathname);
  if (isBilibiliLiveHome) return;
  const isStockSite = /(^|\.)(vjshi|pixabay)\.com$/.test(hostName);
  const isPixabay = /(^|\.)pixabay\.com$/.test(hostName);
  const isX = /(^|\.)(x|twitter)\.com$/.test(hostName);
  const isYouTube = /(^|\.)(youtube|youtube-nocookie)\.com$/.test(hostName);
  const isVimeoEmbed = hostName === "player.vimeo.com" && /^\/video\/\d+/.test(location.pathname);
  const isYouTubeEmbed = isYouTube && /^\/embed\/[A-Za-z0-9_-]{6,}/.test(location.pathname);
  const isEmbedPlayer = isVimeoEmbed || isYouTubeEmbed;
  const isXinpianchang = /(^|\.)xinpianchang\.com$/.test(hostName);
  const isFacebook = typeof facebookVideoSelection === "function" && facebookVideoSelection(location.href).facebook;
  const facebookDetailHelp = zh ? "未确认这条视频，请打开详情或复制分享链接" : "Video unconfirmed. Open its details or copy its share link";
  const facebookDetailAction = zh ? "打开这条视频的详情" : "Open this video's detail page";

  // 信息流里的小预览不出按钮（素材站卡片尺寸较小，允许 ≥ 180×100；X 多视频并排卡片允许 ≥ 240×160）
  const MIN_WIDTH = isStockSite ? 180 : isX ? 240 : 400, MIN_HEIGHT = isStockSite ? 100 : isX ? 160 : 225;
  let buttonEnabled = true;
  try {
    chrome.storage?.local?.get?.("showVideoButton")?.then?.((res) => {
      if (res?.showVideoButton === false) { buttonEnabled = false; hide(true); }
    })?.catch?.(() => {});
    chrome.storage?.onChanged?.addListener?.((changes, area) => {
      if (!isAlive()) { retire(); return; }
      if (area !== "local" || !changes.showVideoButton) return;
      buttonEnabled = changes.showVideoButton.newValue !== false;
      if (!buttonEnabled) hide(true);
    });
  } catch (_) {}
  const host = document.createElement("div");
  host.style.cssText = "all: initial; position: fixed; z-index: 2147483647; top: 0; left: 0; display: none; transform: translateX(-100%);";
  const root = host.attachShadow({ mode: "closed" });
  const style = document.createElement("style");
  style.textContent = `
    button { display: flex; align-items: center; gap: 5px; padding: 6px 12px; border: 0; border-radius: 8px; cursor: pointer;
      font: 600 13px "PingFang SC", -apple-system, sans-serif; color: #fff; background: rgba(224, 153, 47, .95);
      box-shadow: 0 2px 10px rgba(0, 0, 0, .3); white-space: nowrap; }
    button:hover { background: rgb(210, 135, 30); }
    button:disabled { cursor: default; opacity: .9; }
  `;
  const button = document.createElement("button");
  button.type = "button";
  if (isXinpianchang) {
    button.title = zh
      ? "按网页当前清晰度下载；如需更高画质，请先在播放器切换后再点下载"
      : "Downloads at the player's current quality. Switch quality first for higher resolution.";
  }
  root.append(style, button);
  let video = null, busy = false, hideTimer = 0, lastMove = 0, facebookFallback = null, fallbackTimer = 0;

  const idle = () => {
    facebookFallback = null;
    clearTimeout(fallbackTimer);
    button.textContent = "⬇ " + words.idle;
    button.disabled = false;
  };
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

  function xQuoteCardFor(el, article) {
    if (!article || !el) return null;
    const outerUser = article.querySelector('[data-testid="User-Name"]');
    let cur = el.parentElement;
    while (cur && cur !== article) {
      if (outerUser && cur.contains(outerUser)) break;
      const cardUser = cur.querySelector?.('[data-testid="User-Name"]');
      if (cardUser && cardUser !== outerUser) {
        // 引用卡片的作者必须排在当前视频前面，且不能落在不包含该视频的兄弟卡片里
        // （否则外层发视频、下面引用一组图片时，会把外层视频误认成引用图片帖）
        const userBeforeVideo = typeof cardUser.compareDocumentPosition === "function"
          ? Boolean(cardUser.compareDocumentPosition(el) & Node.DOCUMENT_POSITION_FOLLOWING)
          : true;
        const nestedLink = cardUser.closest?.('[role="link"]');
        const siblingCard = nestedLink && cur.contains(nestedLink) && !nestedLink.contains(el);
        if (userBeforeVideo && !siblingCard) return cur;
      }
      cur = cur.parentElement;
    }
    return null;
  }

  function xQuoteTextAndAuthor(quoteCard) {
    if (!quoteCard) return null;
    const clean = (s, max) => (s || "").replace(/https?:\/\/\S+/gi, "").replace(/\s+/g, " ").trim().slice(0, max);
    const userEl = quoteCard.querySelector('[data-testid="User-Name"]');
    let author = "";
    if (userEl) {
      const firstLine = (userEl.innerText || userEl.textContent || "").split(/\r?\n/).map((x) => x.trim()).find((x) => x && !x.startsWith("@") && x !== "·");
      author = clean(firstLine, 32);
    }
    const textEl = quoteCard.querySelector('[data-testid="tweetText"]');
    // 保留足够正文交给 App 的智能命名（AI 提炼或规则收口），不在扩展里粗暴截成半句话
    const text = clean(textEl?.innerText || textEl?.textContent || "", 300);
    if (!text) return null;
    return author ? `${text} - ${author}` : text;
  }

  function xVideoSlotURL(scope, el, base) {
    if (!scope || !el) return `${base}/video/1`;
    let slots = [...scope.querySelectorAll('[data-testid="videoComponent"]')];
    if (slots.length === 0) slots = [...scope.querySelectorAll('[data-testid="videoPlayer"]')];
    slots = slots.filter((slot) => !slots.some((other) => other !== slot && other.contains(slot)));
    if (slots.length > 0) {
      const idx = slots.findIndex((slot) => slot === el || slot.contains(el) || el.contains(slot));
      if (idx >= 0) return `${base}/video/${idx + 1}`;
    }
    return `${base}/video/1`;
  }

  function xVideoAttributionFor(el, article, outerBase) {
    const slot = el?.closest?.('[data-testid="videoComponent"], [data-testid="videoPlayer"]');
    if (!slot) return null;
    const statusPattern = /^https?:\/\/(?:[\w-]+\.)*(?:x|twitter)\.com\/((?:[^/]+\/status|i\/web\/status)\/\d+)/i;
    const reserved = new Set(["home", "explore", "notifications", "messages", "i", "search", "settings", "compose", "hashtag", "tos", "privacy"]);
    const clean = (s, max) => (s || "").replace(/https?:\/\/\S+/gi, "").replace(/\s+/g, " ").trim().slice(0, max);
    const scopes = [slot, slot.parentElement].filter((s) => s && s !== article && (!article || article.contains(s)));
    for (const scope of scopes) {
      for (const a of scope.querySelectorAll("a[href]")) {
        const href = a.getAttribute("href") || "";
        try {
          const u = new URL(href, location.origin);
          if (!/(^|\.)(x|twitter)\.com$/i.test(u.hostname)) continue;
          const m = u.href.match(statusPattern);
          if (m) {
            const candidate = `https://x.com/${m[1]}`;
            if (candidate !== outerBase) {
              const label = clean((a.innerText || a.textContent || "").split(/\r?\n/).find((x) => x.trim()), 36);
              return { statusURL: candidate, author: label && !/^\d+:\d+/.test(label) ? label : "" };
            }
            continue;
          }
          const profile = u.pathname.match(/^\/([A-Za-z0-9_]{1,30})\/?$/);
          if (profile && !reserved.has(profile[1].toLowerCase())) {
            const label = clean((a.innerText || a.textContent || "").split(/\r?\n/).map((x) => x.trim()).find((x) => x && !x.startsWith("@") && x !== "·" && !/^\d+:\d+/.test(x)), 36);
            if (label) return { statusURL: null, author: label };
          }
        } catch (_) {}
      }
    }
    return null;
  }

  function xQuoteInfoFor(el) {
    if (!isX) return { url: null, suggestedName: null };
    const statusPattern = /^https?:\/\/(?:[\w-]+\.)*(?:x|twitter)\.com\/((?:[^/]+\/status|i\/web\/status)\/\d+)/i;
    const normalize = (href) => {
      if (!href) return null;
      try {
        const u = new URL(href, location.origin);
        const m = u.href.match(statusPattern);
        return m ? `https://x.com/${m[1]}` : null;
      } catch (_) { return null; }
    };
    const pickStatus = (scope) => {
      if (!scope) return null;
      const timeLink = scope.querySelector('a[href*="/status/"] time')?.closest?.("a");
      let url = normalize(timeLink?.getAttribute("href"));
      if (url) return url;
      for (const a of scope.querySelectorAll('a[href*="/status/"]')) {
        url = normalize(a.getAttribute("href"));
        if (url) return url;
      }
      return null;
    };
    const article = el?.closest?.("article");
    const quoteCard = xQuoteCardFor(el, article);
    if (quoteCard) {
      const quotedBase = pickStatus(quoteCard);
      const suggestedName = xQuoteTextAndAuthor(quoteCard);
      if (quotedBase) {
        return { url: xVideoSlotURL(quoteCard, el, quotedBase), suggestedName };
      }
      const outerBase = pickStatus(article) || normalize(location.href);
      return { url: outerBase ? xVideoSlotURL(quoteCard, el, outerBase) : null, suggestedName };
    }
    let base = pickStatus(article);
    if (!base) base = normalize(location.href);
    if (!base) return { url: null, suggestedName: null };
    const attribution = xVideoAttributionFor(el, article, base);
    if (attribution) {
      if (attribution.statusURL) {
        return { url: `${attribution.statusURL}/video/1`, suggestedName: null };
      }
      if (attribution.author) {
        const textEl = article?.querySelector?.('[data-testid="tweetText"]');
        const text = (textEl?.innerText || textEl?.textContent || "").replace(/https?:\/\/\S+/gi, "").replace(/\s+/g, " ").trim().slice(0, 300);
        const suggestedName = text ? `${text} - ${attribution.author}` : null;
        return { url: article && el ? xVideoSlotURL(article, el, base) : base, suggestedName };
      }
    }
    if (article && el) return { url: xVideoSlotURL(article, el, base), suggestedName: null };
    const pageVideo = location.href.match(/^https?:\/\/(?:[\w-]+\.)*(?:x|twitter)\.com\/(?:[^/]+\/status|i\/web\/status)\/\d+\/video\/(\d+)/i);
    return { url: pageVideo ? `${base}/video/${pageVideo[1]}` : base, suggestedName: null };
  }

  function embeddedVimeoURL() {
    if (!isVimeoEmbed) return null;
    const m = location.pathname.match(/^\/video\/(\d+)/);
    return m ? `https://vimeo.com/${m[1]}` : null;
  }

  function youtubeVideoURLFor(el) {
    if (!isYouTube) return null;
    const isVideoRoute = (href) => {
      try {
        const u = new URL(href, location.origin);
        if (!/(^|\.)(youtube|youtube-nocookie)\.com$/i.test(u.hostname)) return null;
        if (u.pathname === "/watch" && u.searchParams.get("v")) return u.href;
        if (/^\/(?:shorts|live)\/[^/?#]+/i.test(u.pathname)) return u.href;
        const embed = u.pathname.match(/^\/embed\/([A-Za-z0-9_-]{6,})/);
        if (embed) return `https://www.youtube.com/watch?v=${embed[1]}`;
      } catch (_) {}
      return null;
    };
    const fromPage = isVideoRoute(location.href);
    if (fromPage) return fromPage;
    const card = el?.closest?.("ytd-video-preview, ytd-rich-item-renderer, ytd-video-renderer, ytd-grid-video-renderer, ytd-compact-video-renderer, #video-preview");
    if (card) {
      for (const a of card.querySelectorAll('a[href*="/watch?v="], a[href*="/shorts/"], a[href*="/live/"]')) {
        const matched = isVideoRoute(a.getAttribute("href"));
        if (matched) return matched;
      }
    }
    return null;
  }

  function visibleRect(el) {
    const base = el.getBoundingClientRect();
    let left = base.left, top = base.top, right = base.right, bottom = base.bottom;
    let cur = el.parentElement;
    for (let i = 0; cur && i < 32; i++, cur = cur.parentElement) {
      if (cur === document.body || cur === document.documentElement) break;
      const st = getComputedStyle(cur);
      const clipX = /^(hidden|clip|scroll|auto)$/.test(st.overflowX);
      const clipY = /^(hidden|clip|scroll|auto)$/.test(st.overflowY);
      const isXBound = isX && (cur.tagName === "ARTICLE" || cur.getAttribute?.("data-testid") === "primaryColumn");
      if (!clipX && !clipY && !isXBound) continue;
      const cr = cur.getBoundingClientRect();
      if (clipX || isXBound) { left = Math.max(left, cr.left); right = Math.min(right, cr.right); }
      if (clipY || isXBound) { top = Math.max(top, cr.top); bottom = Math.min(bottom, cr.bottom); }
    }
    if (isX) {
      for (const sel of ['article', '[data-testid="primaryColumn"]', '[role="dialog"]', '[aria-modal="true"]']) {
        const bound = el.closest?.(sel);
        if (!bound) continue;
        const br = bound.getBoundingClientRect();
        if (br.width > 0 && br.height > 0) {
          left = Math.max(left, br.left);
          right = Math.min(right, br.right);
          top = Math.max(top, br.top);
          bottom = Math.min(bottom, br.bottom);
        }
      }
    }
    left = Math.max(left, 0);
    top = Math.max(top, 0);
    right = Math.min(right, innerWidth);
    bottom = Math.min(bottom, innerHeight);
    return { left, top, right, bottom, width: Math.max(0, right - left), height: Math.max(0, bottom - top) };
  }

  function activeXModal() {
    if (!isX) return null;
    const dialogs = [...document.querySelectorAll('[role="dialog"], [aria-modal="true"]')];
    for (let i = dialogs.length - 1; i >= 0; i--) {
      const d = dialogs[i];
      const r = d.getBoundingClientRect();
      if (r.width >= MIN_WIDTH && r.height >= MIN_HEIGHT) return d;
    }
    return null;
  }

  function largeVideoAt(x, y) {
    const modal = activeXModal();
    const scope = modal || document;
    const selector = isX
      ? 'video, [data-testid="videoComponent"], [data-testid="videoPlayer"]'
      : isEmbedPlayer
        ? "video, #player, .player, .html5-video-player"
        : "video";
    for (const v of scope.querySelectorAll(selector)) {
      const r = visibleRect(v);
      if (isHeroBackgroundVideo(v, r)) continue;
      if (isYouTube && !youtubeVideoURLFor(v)) continue;
      if (r.width >= MIN_WIDTH && r.height >= MIN_HEIGHT && x >= r.left && x <= r.right && y >= r.top && y <= r.bottom) return v;
    }
    return null;
  }

  function isCoveredByHeader(x, y) {
    if (isEmbedPlayer) return false;
    const prevDisplay = host.style.display;
    host.style.display = "none";
    const el = document.elementFromPoint(x, y);
    host.style.display = prevDisplay;
    if (!el || el === video || video.contains(el)) return false;
    if (isX && video.closest?.("article, [role='dialog'], [aria-modal='true']")?.contains(el)) return false;
    const coveringDialog = el.closest?.('[role="dialog"], [aria-modal="true"]');
    if (coveringDialog && !coveringDialog.contains(video)) return true;
    if (isX && el.closest?.('[data-testid="sidebarColumn"]')) return true;
    if (el.closest && el.closest("ytd-masthead, #masthead-container, header, nav")) return true;
    let cur = el;
    for (let i = 0; cur && i < 6; i++, cur = cur.parentElement) {
      if (cur === document.body || cur === document.documentElement) break;
      const pos = getComputedStyle(cur).position;
      if ((pos === "fixed" || pos === "sticky") && !cur.contains(video)) return true;
    }
    return false;
  }

  let settleRAF = 0;
  function cancelSettle() {
    if (settleRAF) { cancelAnimationFrame(settleRAF); settleRAF = 0; }
  }

  function schedulePlace(target) {
    cancelSettle();
    if (!target?.isConnected || dead || !buttonEnabled) return;
    let last = target.getBoundingClientRect();
    let stableFrames = 0;
    const started = performance.now();
    const check = () => {
      if (dead || !buttonEnabled || video !== target || !target.isConnected) { settleRAF = 0; return; }
      const cur = target.getBoundingClientRect();
      const steady = Math.abs(cur.left - last.left) <= 2
        && Math.abs(cur.top - last.top) <= 2
        && Math.abs(cur.width - last.width) <= 2
        && Math.abs(cur.height - last.height) <= 2;
      last = cur;
      stableFrames = steady ? stableFrames + 1 : 0;
      if (stableFrames >= 2 || performance.now() - started >= 700) {
        settleRAF = 0;
        place();
        return;
      }
      settleRAF = requestAnimationFrame(check);
    };
    settleRAF = requestAnimationFrame(check);
  }

  function place() {
    if (!video?.isConnected) return hide(true);
    const modal = activeXModal();
    if (modal && !modal.contains(video)) return hide(true);
    const st = getComputedStyle(video);
    if (st.display === "none" || st.visibility === "hidden" || parseFloat(st.opacity) === 0) return hide(true);
    const r = visibleRect(video);
    const minTop = isX ? 64 : 12;
    const top = Math.max(r.top + 12, minTop);
    const useLeft = isPixabay && r.width < 560;
    const anchorX = useLeft ? r.left + 12 : r.right - 12;
    if (r.width < MIN_WIDTH || r.height < MIN_HEIGHT || r.bottom < top + 40 || top > innerHeight - 48 || anchorX < 0 || anchorX > innerWidth) {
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
    cancelSettle();
    const go = () => { host.style.display = "none"; video = null; };
    if (now) go(); else hideTimer = setTimeout(go, 500);
  }

  document.addEventListener("mousemove", (e) => {
    if (dead) return;
    if (!isAlive()) { retire(); return; }
    if (!buttonEnabled) return;
    if (e.composedPath().includes(host)) { clearTimeout(hideTimer); return; }
    const now = Date.now();
    if (now - lastMove < 120) return;
    lastMove = now;
    const found = largeVideoAt(e.clientX, e.clientY);
    if (found) {
      clearTimeout(hideTimer);
      if (facebookFallback && video !== found) idle();
      const switched = video !== found || host.style.display === "none";
      video = found;
      if (switched) schedulePlace(found);
      else place();
    } else if (video) hide(false);
  }, { capture: true, passive: true });
  addEventListener("scroll", () => { if (dead) return; if (!isAlive()) { retire(); return; } if (video) place(); }, { capture: true, passive: true });
  addEventListener("resize", () => { if (dead) return; if (!isAlive()) { retire(); return; } if (video) place(); }, { passive: true });
  if (isEmbedPlayer) document.addEventListener("mouseleave", () => { if (!dead) hide(false); }, { passive: true });
  // 全站通用：点击关闭按钮 / 遮罩 / 导航切换 / 按 Esc 时逐帧检测弹窗关闭与缩放动画，
  // 一旦视频节点被移除、地址变化或出现大幅缩放位移，首帧立即收起下载按钮，不再满屏乱跑。
  {
    let transitionRAF = 0;
    const stopTransition = () => { if (transitionRAF) { cancelAnimationFrame(transitionRAF); transitionRAF = 0; } };
    const startTransitionWatch = () => {
      if (dead || busy || !video) return;
      stopTransition();
      const prevVideo = video;
      const prevHref = location.href;
      const base = prevVideo.getBoundingClientRect();
      const baseCX = base.left + base.width / 2;
      const baseCY = base.top + base.height / 2;
      const started = performance.now();
      const step = () => {
        if (dead || busy || video !== prevVideo) { transitionRAF = 0; return; }
        const modal = activeXModal();
        if (!prevVideo.isConnected || location.href !== prevHref || (modal && !modal.contains(prevVideo))) {
          hide(true); transitionRAF = 0; return;
        }
        const st = getComputedStyle(prevVideo);
        if (st.display === "none" || st.visibility === "hidden" || parseFloat(st.opacity) < 0.9) {
          hide(true); transitionRAF = 0; return;
        }
        const cur = prevVideo.getBoundingClientRect();
        const curCX = cur.left + cur.width / 2;
        const curCY = cur.top + cur.height / 2;
        const shrank = base.width > 0 && base.height > 0 && (cur.width < base.width * 0.85 || cur.height < base.height * 0.85);
        const jumped = Math.abs(curCX - baseCX) > 60 || Math.abs(curCY - baseCY) > 60;
        if (shrank || jumped) {
          hide(true); transitionRAF = 0; return;
        }
        place();
        if (performance.now() - started < 650) {
          transitionRAF = requestAnimationFrame(step);
        } else {
          transitionRAF = 0;
        }
      };
      transitionRAF = requestAnimationFrame(step);
    };
    document.addEventListener("click", (e) => {
      if (dead || busy || e.composedPath().includes(host)) return;
      startTransitionWatch();
    }, { capture: true, passive: true });
    document.addEventListener("keydown", (e) => {
      if (e.key === "Escape") startTransitionWatch();
    }, { capture: true, passive: true });
    addEventListener("popstate", () => { if (!dead && !busy && video) hide(true); }, { passive: true });
    addEventListener("hashchange", () => { if (!dead && !busy && video) hide(true); }, { passive: true });
  }

  button.addEventListener("click", async (e) => {
    e.preventDefault(); e.stopPropagation();
    if (busy) return;
    if (facebookFallback) {
      const known = facebookFallback;
      const match = video && video === known.video ? facebookVideoSelection(location.href, document, video) : null;
      idle();
      if (match?.url === known.url) window.open(known.url, "_blank", "noopener,noreferrer");
      return;
    }
    busy = true; button.disabled = true; button.textContent = words.busy;
    let ok = false, needsDetails = false, knownPost = null, failText = words.fail;
    try {
      const card = isStockSite && video ? stockCardInfo(video) : null;
      if (isFacebook) {
        const match = facebookVideoSelection(location.href, document, video);
        if (!match.url) needsDetails = true;
        else {
          knownPost = { video, url: match.url };
          const response = await sendWithRetry({ type: "downloadFacebookVideo", url: match.url, title: match.title, author: match.author });
          ok = response?.ok === true;
          needsDetails = response?.noVideo === true;
        }
      } else if (card) {
        const response = await sendWithRetry({
          type: "downloadMedia",
          item: { url: card.src, kind: "视频", ext: "mp4", title: card.title, referrer: location.href }
        });
        ok = response?.ok === true;
        if (!ok) failText = response?.reason === "offline" ? words.offline : response?.reason === "timeout" ? words.timeout : words.fail;
      } else {
        const isDouyin = /(^|\.)douyin\.com$/.test(location.hostname);
        const douyinID = isDouyin ? video?.closest("[data-e2e-vid]")?.getAttribute("data-e2e-vid") || "" : null;
        const xInfo = xQuoteInfoFor(video);
        const targetURL = embeddedVimeoURL() || youtubeVideoURLFor(video);
        const response = await sendWithRetry({
          type: "downloadPage",
          requireVideo: false,
          douyinID,
          xPostURL: xInfo.url,
          targetURL,
          suggestedName: xInfo.suggestedName,
        });
        ok = response?.ok === true;
        needsDetails = response?.noVideo === true || response?.reason === "no_video";
        if (!ok && !needsDetails) {
          failText = response?.reason === "offline" ? words.offline : response?.reason === "timeout" ? words.timeout : words.fail;
        }
      }
    } catch (err) {
      if (isContextDead(err)) {
        failText = words.stale;
        setTimeout(retire, 5200);
      } else if (isTransientMsgError(err)) {
        failText = words.worker;
      }
    }
    if (!ok && knownPost && video === knownPost.video) {
      facebookFallback = knownPost;
      busy = false;
      button.disabled = false;
      button.textContent = facebookDetailAction;
      fallbackTimer = setTimeout(idle, 8000);
      return;
    }
    button.textContent = ok
      ? "✓ " + words.done
      : needsDetails
        ? (isFacebook ? facebookDetailHelp : words.noVideo)
        : failText;
    setTimeout(() => { busy = false; if (dead) return; idle(); if (!video) hide(true); }, ok ? 2500 : 5000);
  });
})();
