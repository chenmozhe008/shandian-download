var T = globalThis.T || ((text, values) => text.replace(/\{(\w+)\}/g, (_, key) => values?.[key]));  // 测试环境没有 i18n.js
importScripts("i18n.js", "facebook-media.js", "media-groups.js", "network-capture.js", "qingque-media.js", "flowmusic-media.js", "ali.js", "quark.js", "wechat-channel.js");

async function cloudDownloadTab(sender, tabId) {
  if (sender?.tab?.id) return sender.tab;
  if (tabId) return chrome.tabs.get(tabId);
  const [tab] = await chrome.tabs.query({ active: true, currentWindow: true });
  return tab;
}

async function launchApp() { return false; }

// 闪电全能下载浏览器扩展：把浏览器里的下载交给本机的闪电全能下载（127.0.0.1:6800）。
// App 没开时什么都不拦，浏览器照常下载；App 只认本扩展的来源（manifest 里的 key 固定了扩展 ID），不需要填密钥。

const APP = "http://127.0.0.1:6800/extension/add";
const PING = "http://127.0.0.1:6800/extension/ping";
const STATUS = "http://127.0.0.1:6800/extension/status";

const isQingqueAttachment = item => item?.source === "qingque-attachment";
const isFlowMusicTrack = item => item?.source === "flowmusic-track";

function mediaDownloadName(item) {
  const readableName = typeof isReadableFilename === "function" && isReadableFilename(item.filename) ? item.filename : "";
  const stem = (item.trackTitle || readableName || item.title || item.kind)
    .replace(/[\\/:*?"<>|\r\n]/g, " ").trim().slice(0, 80) || item.kind;
  return `${stem}.${item.ext}`;
}

// 告诉 App 扩展已装好（设置页显示「已连接」）。扩展版本不匹配时不能反复
// 调用 reload：浏览器可能加载的是另一份目录，重载也不会改变其版本。
async function ping() {
  try {
    const version = chrome.runtime.getManifest?.().version || "";
    await fetch(PING, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ version }),
    });
  } catch (_) {}
}
chrome.alarms.create("shandian-ping", { periodInMinutes: 10 });
chrome.alarms.onAlarm.addListener((a) => { if (a.name === "shandian-ping") ping(); });

async function enabled() {
  try {
    const { takeover = true } = await chrome.storage.local.get("takeover");
    return takeover;
  } catch (_) { return true; }
}

async function refreshBadge() {
  try {
    const on = await enabled();
    const snapshot = await chrome.storage.session?.get(null).catch(() => ({})) || {};
    const needsReview = Object.entries(snapshot).some(([key, value]) => key.startsWith("browser-handoff:") && value?.needsReview);
    await chrome.action.setBadgeText({ text: needsReview ? "!" : (on ? "" : T("关")) });
    await chrome.action.setBadgeBackgroundColor({ color: "#8E8E93" });
    await chrome.action.setTitle({ title: on ? T("闪电全能下载") : T("闪电全能下载：接管下载已关闭") });
  } catch (_) {}
}

// 网盘、登录后才能下的文件要带上浏览器的 Cookie、来源页和 UA，内核才能以同样身份下载
// YouTube 默认只使用公开信息，请求头永不带 Cookie。只有用户在 App 设置里开启「遇到人机验证时借用浏览器登录态重试」后，
// 才把 YouTube 登录态单独交给 App 存在本机，仅在人机验证失败后重试使用。
function isYouTubeTransfer(url, referrer) {
  return [url, referrer].some(value => {
    if (!value) return false;
    try {
      const host = new URL(value).hostname.toLowerCase().replace(/\.$/, "");
      return /(^|\.)(youtube\.com|youtube-nocookie\.com|youtu\.be|googlevideo\.com)$/.test(host);
    } catch (_) { return false; }
  });
}

async function headersFor(url, referrer) {
  const headers = { "User-Agent": navigator.userAgent };
  if (referrer) headers["Referer"] = referrer;
  if (isYouTubeTransfer(url, referrer)) return headers;
  try {
    const cookies = await chrome.cookies.getAll({ url });
    if (cookies.length) headers["Cookie"] = cookies.map((c) => `${c.name}=${c.value}`).join("; ");
  } catch (_) {}
  return headers;
}

// 抖音、小红书、新片厂、Vimeo 要登录才能拿到视频：把浏览器里这些站点的登录信息一起交给 App
const LOGIN_SITES = ["douyin.com", "xiaohongshu.com", "xinpianchang.com", "vimeo.com"];

async function youtubeLoginAssistEnabled() {
  try {
    const r = await fetch("http://127.0.0.1:6800/extension/ping", { method: "POST", signal: AbortSignal.timeout(1500) });
    return (await r.json()).youtubeLoginAssist === true;
  } catch (_) { return false; }
}

async function loginCookies(url, referrer) {
  if (isYouTubeTransfer(url, referrer)) {
    if (!(await youtubeLoginAssistEnabled())) return undefined;
    const cookies = await chrome.cookies.getAll({ domain: "youtube.com" });
    return cookies.map((c) => ({ domain: c.domain, path: c.path, secure: c.secure, expires: c.expirationDate, name: c.name, value: c.value }));
  }
  const host = new URL(referrer || url).hostname;
  const site = LOGIN_SITES.find((d) => host === d || host.endsWith("." + d));
  if (!site) return undefined;
  const cookies = await chrome.cookies.getAll({ domain: site });
  return cookies.map((c) => ({ domain: c.domain, path: c.path, secure: c.secure, expires: c.expirationDate, name: c.name, value: c.value }));
}

// 页面里正在播的视频：浏览器已经拿到了真实地址，直接下它，不用再让下载工具去解析页面
// （10-28 抖音网页加了签名校验，yt-dlp 拿不到；「精选」这类信息流页面地址里也没有视频编号）
function pickPlayingVideo(clickedDouyinID) {
  const area = (v) => {
    const r = v.getBoundingClientRect();
    const w = Math.max(0, Math.min(r.right, innerWidth) - Math.max(r.left, 0));
    const h = Math.max(0, Math.min(r.bottom, innerHeight) - Math.max(r.top, 0));
    return w * h;
  };
  // 抖音：douyin-hook.js 记下的页面接口返回里有无水印直链（播放器是 blob，下面的 <video> 找不到地址）
  if (/(^|\.)douyin\.com$/.test(location.hostname)) {
    const store = window.__shandianAweme || {};
    const q = new URLSearchParams(location.search);
    const pageID = location.pathname.match(/\/video\/(\d+)/)?.[1] || q.get("modal_id") || q.get("vid");
    const playingIDs = [...new Set([...document.querySelectorAll("video")]
      .filter(v => !v.paused && area(v) > 0)
      .map(v => v.closest("[data-e2e-vid]")?.getAttribute("data-e2e-vid"))
      .filter(id => /^\d+$/.test(id || "")))];
    const id = clickedDouyinID || pageID || (clickedDouyinID === null && playingIDs.length === 1 ? playingIDs[0] : "");
    const hit = /^\d+$/.test(id || "") ? store[id] : null;
    return hit?.url && /^https?:\/\//.test(hit.url) ? { src: hit.url, title: hit.title, author: hit.author, douyin: true } : null;
  }
  const vids = [...document.querySelectorAll("video")].sort((a, b) => (b.paused ? 0 : 1e9) + area(b) - ((a.paused ? 0 : 1e9) + area(a)));
  for (const v of vids) {
    if (area(v) === 0) continue;
    const srcs = [v.currentSrc, v.src, ...[...v.querySelectorAll("source")].map((s) => s.src)];
    const src = srcs.find((x) => x && /^https?:/.test(x));
    if (src) return { src, title: document.title };
  }
  const audios = [...document.querySelectorAll("audio")].sort((a, b) => ((b.paused ? 0 : 2) + (b.currentTime > 0 ? 1 : 0)) - ((a.paused ? 0 : 2) + (a.currentTime > 0 ? 1 : 0)));
  for (const a of audios) {
    const sources = [...a.querySelectorAll("source")];
    const srcs = [a.currentSrc, a.src, ...sources.map((s) => s.src)];
    const src = srcs.find((x) => x && /^https?:/.test(x));
    if (src) {
      let ext = "";
      try { ext = new URL(src).pathname.match(/\.([a-z0-9]{2,5})$/i)?.[1]?.toLowerCase() || ""; } catch (_) {}
      if (!["mp3", "m4a", "wav", "aac", "ogg", "flac", "webm"].includes(ext)) {
        const mime = (sources.find((s) => s.src === src)?.type || "").split(";")[0].trim().toLowerCase();
        ext = { "audio/mpeg": "mp3", "audio/mp3": "mp3", "audio/wav": "wav", "audio/x-wav": "wav", "audio/mp4": "m4a", "audio/x-m4a": "m4a", "audio/aac": "aac", "audio/ogg": "ogg", "audio/flac": "flac", "audio/webm": "webm" }[mime] || "mp3";
      }
      return { src, title: document.title, ext };
    }
  }
  // 新片场：页面有防爬校验，yt-dlp 直接请求会被 444/403 拦截；直接取已登录页面里当前播放器所选清晰度的直链与作品标题
  if (/(^|\.)xinpianchang\.com$/.test(location.hostname)) {
    const vids = [...document.querySelectorAll("video")].sort((a, b) => (b.paused ? 0 : 1e9) + area(b) - ((a.paused ? 0 : 1e9) + area(a)));
    for (const v of vids) {
      if (area(v) === 0) continue;
      const srcs = [v.currentSrc, v.src, ...[...v.querySelectorAll("source")].map((s) => s.src)];
      const src = srcs.find((x) => x && /^https?:/.test(x));
      if (src) return { src, title: document.title.replace(/\s*[-|–]\s*新片场.*$/, "").trim() || document.title };
    }
  }
  // 小红书：播放器是 blob，但页面数据里有视频直链（不用再等下载工具读 19 秒网页）
  try {
    const st = window.__INITIAL_STATE__;
    const map = st?.note?.noteDetailMap;
    const id = location.pathname.split("/").pop();
    const note = (map && (map[id] || Object.values(map)[0]))?.note;
    const streams = note?.video?.media?.stream;
    const list = [...(streams?.h264 || []), ...(streams?.h265 || [])];
    const best = list.sort((a, b) => (b.height || 0) - (a.height || 0))[0];
    const url = best?.masterUrl || best?.backupUrls?.[0];
    if (url) return { src: url.replace(/^http:/, "https:"), title: note.title || document.title };
  } catch (_) {}
  return null;
}

async function pickInTab(tabId, clickedDouyinID = null) {
  try {
    // MAIN：要读页面自己的变量（小红书的 __INITIAL_STATE__、抖音 douyin-hook.js 记下的数据）
    const [res] = await chrome.scripting.executeScript({ target: { tabId }, func: pickPlayingVideo, args: [clickedDouyinID], world: "MAIN" });
    return res?.result || null;
  } catch (_) {
    return null;
  }
}

// 用户主动扫描时只读取页面上已有的媒体标签，不监听浏览历史或后台网络。
function collectPageMedia() {
  const result = [];
  const seen = new Set();
  let truncated = false;
  const mimeToExt = {
    "audio/mpeg": "mp3", "audio/mp3": "mp3", "audio/wav": "wav", "audio/x-wav": "wav",
    "audio/mp4": "m4a", "audio/x-m4a": "m4a", "audio/aac": "aac", "audio/ogg": "ogg",
    "audio/flac": "flac", "audio/webm": "webm", "video/mp4": "mp4", "video/webm": "webm",
    "video/quicktime": "mov", "application/vnd.apple.mpegurl": "m3u8", "application/x-mpegurl": "m3u8",
    "application/dash+xml": "mpd"
  };
  const add = (src, kind, label, mime = "", fromElement = false, playerKey = null) => {
    if (!src) return;
    try {
      const url = new URL(src, location.href);
      if (!["http:", "https:"].includes(url.protocol)) return;
      if (/\.(m4s|ts|cmfv|cmfa)(?:$)/i.test(url.pathname)) return;
      let ext = url.pathname.match(/\.([a-z0-9]{2,5})$/i)?.[1]?.toLowerCase() || "";
      const allowed = kind === "字幕" ? ["vtt", "srt", "ass", "ssa", "ttml"] : ["mp4", "m4v", "webm", "mov", "mp3", "m4a", "aac", "ogg", "wav", "flac", "m3u8", "mpd"];
      if (!allowed.includes(ext)) {
        const cleanMime = (mime || "").split(";")[0].trim().toLowerCase();
        if (mimeToExt[cleanMime]) ext = mimeToExt[cleanMime];
        else if (fromElement && kind === "音频") ext = "mp3";
        else if (fromElement && kind === "视频") ext = "mp4";
        else return;
      }
      let filename = "";
      try {
        const base = decodeURIComponent(url.pathname.split("/").pop() || "");
        const candidate = base.replace(/\.[^.]+$/, "").replace(/[\\/:*?"<>|]/g, " ").trim().slice(0, 80);
        const readable = candidate.length >= 2 && (
          /[\u4e00-\u9fff]/.test(candidate) ||
          (!/^(play|stream|audio|video|media|index|master|playlist|get|download|file|preview|sound|music|track)$/i.test(candidate) &&
           !/^[0-9a-f_-]{6,}$/i.test(candidate) &&
           !(/^[a-z0-9_-]+$/i.test(candidate) && /\d{4,}/.test(candidate)) &&
           !/^[a-z0-9]{16,}$/i.test(candidate) &&
           /[a-z]{3,}/i.test(candidate))
        );
        if (readable) filename = candidate;
      } catch (_) {}
      url.hash = "";
      const exact = kind + ":" + url.href;
      if (seen.has(exact)) return;
      if (result.length >= 900) { truncated = true; return; }
      seen.add(exact);
      result.push({ url: url.href, referrer: location.href, kind, label, ext, title: document.title,
                    ...(playerKey ? { playerKey } : {}), ...(filename ? { filename } : {}) });
    } catch (_) {}
  };
  // 光厂单作品详情页（vjshi.com/watch/*.html）：只锁定主播放器视频，排除下方「相关推荐」卡片（.video-card__item）与 lmp4.vjshi.com 小预览
  const isVjshiWatch = /(^|\.)vjshi\.com$/i.test(location.hostname) && /^\/watch\/\d+\.html/i.test(location.pathname);
  if (isVjshiWatch) {
    const mainVideos = [...document.querySelectorAll("video")]
      .filter((v) => !v.closest(".video-card__item"))
      .sort((a, b) => {
        const ra = a.getBoundingClientRect(), rb = b.getBoundingClientRect();
        return (rb.width * rb.height) - (ra.width * ra.height);
      });
    const workTitle = document.querySelector("h1")?.textContent?.trim() || document.title;
    for (const element of mainVideos) {
      const sources = [...element.querySelectorAll("source")];
      const candidates = [
        { src: element.currentSrc, mime: "" },
        { src: element.src, mime: "" },
        ...sources.map((s) => ({ src: s.src, mime: s.type || "" })),
      ];
      const picked = candidates.find((c) => c.src && /^https?:/i.test(c.src));
      if (picked) {
        const size = element.videoHeight ? `${element.videoWidth}×${element.videoHeight}` : "";
        const label = ["视频", size].filter(Boolean).join(" · ");
        add(picked.src, "视频", label, picked.mime, true);
        if (result.length) {
          result[0].title = workTitle;
          result[0].trackTitle = workTitle;
          return { items: result.slice(0, 1), truncated: false };
        }
      }
    }
  }
  let playerIndex = 0;
  for (const element of document.querySelectorAll("video, audio")) {
    const playerKey = String(playerIndex++);
    const kind = element.tagName.toLowerCase() === "audio" ? "音频" : "视频";
    const size = element.videoHeight ? `${element.videoWidth}×${element.videoHeight}` : "";
    const label = [kind, size].filter(Boolean).join(" · ");
    // Same player: selected source first, alternative sources and tracks grouped together.
    const sources = [...element.querySelectorAll("source")].slice(0, 8);
    const candidates = [
      { src: element.currentSrc, mime: "" },
      { src: element.src, mime: "" },
      ...sources.map((s) => ({ src: s.src, mime: s.type || "" })),
    ];
    const start = result.length;
    for (const candidate of candidates) {
      add(candidate.src, kind, label, candidate.mime, true, playerKey);
    }
    const attached = result.length > start ? playerKey : null;
    for (const track of [...element.querySelectorAll("track[src]")].slice(0, 8)) {
      add(track.src, "字幕", ["字幕", track.label || track.srclang || ""].filter(Boolean).join(" · "), "", false, attached);
    }
  }
  // 识别内嵌的 Vimeo / YouTube 播放器（包括作品集、博客等第三方网站里的 iframe），避免只扫到字幕文件
  const embedded = [];
  const embeddedSeen = new Set();
  const addEmbedded = (raw) => {
    if (!raw) return;
    try {
      const u = new URL(raw, location.href);
      const h = u.hostname.toLowerCase();
      let match;
      if (h === "player.vimeo.com" && (match = u.pathname.match(/^\/video\/(\d+)/))) {
        const id = match[1];
        const page = `https://vimeo.com/${id}`;
        if (embeddedSeen.has(page)) return;
        embeddedSeen.add(page);
        embedded.push({ url: page, referrer: page, kind: "视频", label: "视频 · Vimeo", ext: "vimeo", stream: true,
                        title: `Vimeo 视频 ${id}`, trackTitle: `Vimeo 视频 ${id}` });
      } else if ((h === "www.youtube.com" || h === "youtube.com" || h === "www.youtube-nocookie.com" || h === "youtube-nocookie.com") &&
                 (match = u.pathname.match(/^\/embed\/([A-Za-z0-9_-]{6,})/))) {
        const id = match[1];
        const page = `https://www.youtube.com/watch?v=${id}`;
        if (embeddedSeen.has(page)) return;
        embeddedSeen.add(page);
        embedded.push({ url: page, referrer: page, kind: "视频", label: "视频 · YouTube", ext: "yt", stream: true,
                        title: `YouTube 视频 ${id}`, trackTitle: `YouTube 视频 ${id}` });
      }
    } catch (_) {}
  };
  addEmbedded(location.href);
  for (const frame of document.querySelectorAll("iframe[src], iframe[data-src]")) {
    if (frame?.tagName?.toLowerCase() !== "iframe") continue;
    addEmbedded(frame.getAttribute?.("src"));
    addEmbedded(frame.getAttribute?.("data-src"));
  }
  if (embedded.length) result.unshift(...embedded);
  // 播放器可能通过 JS 动态加载清单、new Audio() 或 fetch 拉取音视频；只在手动扫描时读取本页已有资源。
  for (const entry of performance.getEntriesByType("resource")) {
    try {
      const url = new URL(entry.name, location.href);
      if (isVjshiWatch && url.hostname.toLowerCase() === "lmp4.vjshi.com") continue;
      if (/\.(m3u8|mpd)$/i.test(url.pathname)) add(url.href, "视频", "视频 · 分片流");
      else if (/\.(mp3|m4a|wav|aac|ogg|flac)$/i.test(url.pathname)) add(url.href, "音频", "音频 · 页面资源");
      else if (/\.(mp4|m4v|webm|mov)$/i.test(url.pathname)) add(url.href, "视频", "视频 · 页面资源");
    } catch (_) {}
  }
  return { items: result, truncated };
}

async function scanPageMedia(tabId, pageURL = "") {
  try {
    if (/^https:\/\/docs\.qingque\.cn\/d\/home\//.test(pageURL) && typeof collectQingqueMedia === "function") {
      const [frame] = await chrome.scripting.executeScript({
        target: { tabId },
        func: collectQingqueMedia
      }).catch(() => []);
      if (frame?.result?.length) return mergeMediaGroups(frame.result);
    }
    if (/^https:\/\/(?:www\.)?flowmusic\.app\//.test(pageURL) && typeof collectFlowMusicMedia === "function") {
      const [frame] = await chrome.scripting.executeScript({
        target: { tabId },
        func: collectFlowMusicMedia
      }).catch(() => []);
      if (frame?.result?.length) return mergeMediaGroups(frame.result);
    }
    let frames;
    try {
      frames = await chrome.scripting.executeScript({ target: { tabId, allFrames: true }, func: collectPageMedia });
    } catch (_) {
      // 部分嵌入页面可能禁止扩展访问，至少尝试主页面。
      frames = await chrome.scripting.executeScript({ target: { tabId }, func: collectPageMedia });
    }
    const entries = [];
    let truncated = false;
    for (const [index, frame] of frames.entries()) {
      const result = frame.result;
      const rows = Array.isArray(result) ? result : result?.items || [];
      truncated ||= !!result?.truncated;
      for (const item of rows) {
        if (entries.length >= 1800) { truncated = true; break; }
        entries.push(item.playerKey == null ? item : { ...item, playerKey: (frame.frameId ?? index) + ":" + item.playerKey });
      }
    }
    return { ...mergeMediaGroups(entries, truncated), accessError: !frames.some(f => f.result != null) };
  } catch (_) { return { items: [], truncated: false, accessError: true }; }
}

// 只在用户点击时读取当前页面的链接，不监听或遍历其他页面。
function collectDownloadLinks() {
  const extensions = new Set(["torrent", "zip", "rar", "7z", "gz", "tgz", "bz2", "xz", "dmg", "pkg", "exe", "msi", "iso", "img", "apk", "ipa", "mp4", "mkv", "avi", "mov", "m4v", "ts", "flv", "wmv", "webm", "mp3", "flac", "wav", "m4a", "aac"]);
  const passRe = /(?:提取码|访问码|密码|口令)\s*[:：]?\s*([A-Za-z0-9]{4})(?![A-Za-z0-9])/;
  const toolLinkRe = /(?:使用.{0,12}(?:迅雷|utorrent|qbittorrent|bitcomet|aria2|idm|motrix|播放器|解压)|^(?:早期版本)?(?:迅雷\s*[\d.]*|utorrent|qbittorrent|potplayer|vlc|bandizip|7-?zip|winrar)(?:\s*(?:下载|安装包|绿色版|精简版|客户端))?$|(?:下载工具|下载软件|播放器下载|解压软件|客户端下载|下载客户端|下载桌面端|下载移动端|app\s*下载|下载\s*app))/i;
  const detectCloud = (url) => {
    const h = url.hostname.toLowerCase();
    const p = url.pathname || "/";
    if ((h === "pan.baidu.com" || h === "yun.baidu.com") && /^\/(s\/[^/]+|share\/(link|init))/.test(p)) {
      return { kind: "百度网盘", cloud: "baidu" };
    }
    if (h === "pan.quark.cn" && /^\/s\/[^/]+/.test(p)) {
      return { kind: "夸克网盘", cloud: "quark" };
    }
    if ((h === "www.alipan.com" || h === "alipan.com" || h === "www.aliyundrive.com" || h === "aliyundrive.com") && /^\/s\/[^/]+/.test(p)) {
      return { kind: "阿里云盘", cloud: "alipan" };
    }
    if (h === "pan.xunlei.com" && /^\/s\/[^/]+/.test(p)) {
      return { kind: "迅雷云盘", cloud: "xunlei" };
    }
    return null;
  };
  const normalizeCloud = (rawUrl, nearbyText, labelText) => {
    try {
      const url = new URL(rawUrl, location.href);
      if (!["http:", "https:"].includes(url.protocol)) return null;
      const info = detectCloud(url);
      if (!info) return null;
      url.hash = "";
      let pwd = url.searchParams.get("pwd") || url.searchParams.get("passcode") || url.searchParams.get("code") || "";
      if (!pwd && nearbyText) {
        const m = nearbyText.match(passRe);
        if (m) {
          pwd = m[1];
          url.searchParams.set("pwd", pwd);
        }
      }
      const cleanLabel = (labelText || "").replace(/https?:\/\/\S+/gi, "").replace(/\s+/g, " ").trim();
      if (cleanLabel && toolLinkRe.test(cleanLabel)) return null;
      return { url: url.toString(), title: info.kind, kind: info.kind, cloud: info.cloud, passcode: pwd || undefined };
    } catch (_) {
      return null;
    }
  };

  const found = [];
  for (const anchor of document.querySelectorAll("a[href]")) {
    const href = anchor.href;
    let kind;
    if (/^magnet:\?/i.test(href)) kind = "磁力";
    else if (/^ed2k:\/\//i.test(href)) kind = "电驴";
    else {
      if (anchor.closest?.("header, footer, nav")) continue;
      const nearby = ((anchor.parentElement?.innerText || anchor.parentElement?.textContent || "")).slice(0, 240);
      const cloudItem = normalizeCloud(href, nearby, anchor.textContent || anchor.getAttribute("title") || "");
      if (cloudItem) {
        found.push(cloudItem);
        if (found.length >= 500) break;
        continue;
      }
      try {
        const url = new URL(href, location.href);
        if (!["http:", "https:"].includes(url.protocol)) continue;
        const ext = url.pathname.match(/\.([a-z0-9]+)$/i)?.[1]?.toLowerCase();
        if (!extensions.has(ext)) continue;
        kind = ext === "torrent" ? "种子" : "直链";
      } catch (_) { continue; }
    }
    let title = (anchor.textContent || anchor.getAttribute("title") || "").replace(/\s+/g, " ").trim();
    if (kind === "直链" && title && toolLinkRe.test(title)) continue;
    if (!title && kind === "磁力") {
      try { title = new URL(href).searchParams.get("dn") || ""; } catch (_) {}
    }
    if (!title) {
      try { title = decodeURIComponent(new URL(href).pathname.split("/").pop()) || kind; } catch (_) { title = kind; }
    }
    found.push({ url: href, title: title.slice(0, 180), kind });
    if (found.length >= 500) break;
  }

  // 顺手扫正文里的纯文本网盘分享链接（很多资源站不加超链接，只贴纯文本链接 + 提取码）
  const bodyText = (document.body?.innerText || "").slice(0, 120000);
  if (bodyText) {
    const cloudUrlRe = /https?:\/\/(?:pan\.baidu\.com|yun\.baidu\.com|pan\.quark\.cn|(?:www\.)?alipan\.com|(?:www\.)?aliyundrive\.com|pan\.xunlei\.com)\/(?:s\/|share\/(?:link|init))[^\s"'<>）)】》」』,，。;；!！]+/gi;
    let m;
    while ((m = cloudUrlRe.exec(bodyText)) !== null && found.length < 500) {
      const raw = m[0];
      const tail = bodyText.slice(m.index + raw.length, m.index + raw.length + 100);
      const head = bodyText.slice(Math.max(0, m.index - 40), m.index).split(/\r?\n/).pop() || "";
      const cloudItem = normalizeCloud(raw, tail, head.replace(/[:：]\s*$/, ""));
      if (cloudItem) found.push(cloudItem);
    }
  }
  return found;
}

async function scanDownloadLinks(tabId) {
  let frames;
  try { frames = await chrome.scripting.executeScript({ target: { tabId, allFrames: true }, func: collectDownloadLinks }); }
  catch (_) { frames = await chrome.scripting.executeScript({ target: { tabId }, func: collectDownloadLinks }); }
  const unique = new Map();
  for (const frame of frames) for (const item of frame.result || []) {
    let key = item.url;
    if (item.kind === "磁力") {
      try { key = new URL(item.url).searchParams.getAll("xt").find(x => /^urn:btih:/i.test(x))?.toLowerCase() || key; } catch (_) {}
    } else if (item.cloud) {
      try {
        const u = new URL(item.url);
        key = `${u.hostname.toLowerCase()}${u.pathname}`;
      } catch (_) {}
    }
    const existing = unique.get(key);
    if (!existing || (!existing.passcode && item.passcode)) {
      unique.set(key, item);
    }
  }
  const rank = (item) => {
    if (item.cloud === "baidu" || item.cloud === "quark" || item.cloud === "alipan") return 0;
    if (!item.cloud) return 1;
    return 2; // xunlei 等暂不支持直接解析的排在后面
  };
  return [...unique.values()].sort((a, b) => rank(a) - rank(b)).slice(0, 100);
}

async function extensionBatchRequest(path, data) {
  const response = await fetch("http://127.0.0.1:6800/extension/" + path, {
    method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(data)
  });
  if (!response.ok) throw new Error("交接失败");
  return response.json();
}

// 刷新标签页并等它加载完，再多等一会儿让页面把视频数据请求回来
async function reloadAndWait(tabId, extraMs) {
  await new Promise((resolve) => {
    const done = (id, info) => { if (id === tabId && info.status === "complete") { chrome.tabs.onUpdated.removeListener(done); resolve(); } };
    chrome.tabs.onUpdated.addListener(done);
    chrome.tabs.reload(tabId);
    setTimeout(resolve, 20000);
  });
  await new Promise((r) => setTimeout(r, extraMs));
}

async function scanFacebookInTab(tab, includeLabel = false) {
  const page = facebookVideoSelection(tab.url);
  if (!page.facebook || (page.url && !includeLabel)) return page;
  try {
    const [probe] = await chrome.scripting.executeScript({
      target: { tabId: tab.id }, func: facebookVideoSelection, args: [tab.url, "active-document"],
      // Run only in the active tab's main frame and isolated extension world.
    });
    if (page.url && probe?.result?.url !== page.url) return page;
    return probe?.result?.facebook ? probe.result : { ...page, accessError: true };
  } catch (_) { return page.url ? page : { ...page, accessError: true }; }
}

function rememberFacebookSelection(tab, selection) {
  const active = rememberFacebookSelection.active ??= new Map();
  const now = Date.now();
  for (const [id, proof] of active) if (proof.expires <= now) active.delete(id);
  if (selection?.url) active.set(tab.id, { page: tab.url, selection, expires: now + 90000 });
  else if (selection === null) active.delete(tab.id);
  const proof = active.get(tab.id);
  if (!proof || proof.page !== tab.url) return null;
  return proof.selection;
}

// A double click or a second browser control may arrive while the first
// handoff is pending; share that single result. Only a success gets a short cooldown.
async function handoffFacebookVideo(tab, url, metadata) {
  const recent = handoffFacebookVideo.recent ??= new Map();
  const key = tab.id + ":" + url;
  const before = recent.get(key);
  if (before && before.until > Date.now()) return before.promise;
  for (const [oldKey, entry] of recent) if (entry.until <= Date.now()) recent.delete(oldKey);
  const entry = { until: Infinity };
  entry.promise = Promise.resolve().then(() => sendToApp(url, url, facebookSelectedName(metadata) || undefined, tab.id)).then(ok => {
    if (ok === true) entry.until = Date.now() + 3000;
    else if (recent.get(key) === entry) recent.delete(key);
    return ok;
  }, error => {
    if (recent.get(key) === entry) recent.delete(key);
    throw error;
  });
  recent.set(key, entry);
  return entry.promise;
}

function douyinFileStem(title, author) {
  const clean = (value, max) => Array.from(String(value || "").normalize("NFKC")
    .replace(/https?:\/\/\S+/gi, " ").replace(/#[^\s#]+/gu, " ")
    .replace(/[\\/:*?"<>|\u0000-\u001f]/g, " ").replace(/\s+/g, " ")
    .trim().replace(/^[. ]+|[. ]+$/g, "")).slice(0, max).join("").trim();
  const meaningful = value => value && !/^(?:抖音(?:视频)?|登录抖音|douyin|[\d_-]+|(?=[A-Za-z0-9_-]{8,}$)(?=.*\d)(?=.*[a-z])[A-Za-z0-9_-]+)$/i.test(value);
  const body = clean(title, 58);
  const by = clean(author, 20);
  return [meaningful(body) ? body : T("抖音视频"), meaningful(by) ? by : ""].filter(Boolean).join(" · ");
}

async function downloadVideoInTab(tab, requireVideo = false, clickedDouyinID = null, clickedXPostURL = null, clickedTargetURL = null, suggestedName = null) {
  // Facebook posts are handled by their exact permalink; raw feed fetches can
  // be audio-only, init chunks, or ranges from a completely different video.
  if (typeof facebookVideoSelection === "function" && facebookVideoSelection(tab.url).facebook) {
    const selected = await scanFacebookInTab(tab);
    return selected.url ? handoffFacebookVideo(tab, selected.url, selected) : null;
  }
  const xStatusPattern = /^https?:\/\/(?:[\w-]+\.)*(?:x|twitter)\.com\/(?:\w+\/status|i\/web\/status)\/\d+(?:\/video\/\d+)?\/?(?:[?#]|$)/i;
  if (clickedXPostURL && xStatusPattern.test(clickedXPostURL)) {
    return requireVideo ? null : sendToApp(clickedXPostURL, clickedXPostURL, suggestedName || undefined, tab.id);
  }
  if (clickedTargetURL && (
    /^https?:\/\/(?:[\w-]+\.)*youtube\.com\/(?:watch\?.*v=|shorts\/|live\/)/i.test(clickedTargetURL) ||
    /^https?:\/\/(?:[\w-]+\.)*vimeo\.com\/\d+(?:\/|$|\?|#)/i.test(clickedTargetURL)
  )) {
    return requireVideo ? null : sendToApp(clickedTargetURL, clickedTargetURL, undefined, tab.id);
  }
  // Send the post permalink, never a stream from a reply or an advertisement.
  if (xStatusPattern.test(tab.url)) {
    return requireVideo ? null : sendToApp(tab.url, tab.url, undefined, tab.id);
  }
  if (/^https?:\/\/movie\.douban\.com\/trailer\/\d+\/?(?:[?#]|$)/i.test(tab.url)) {
    return requireVideo ? null : sendToApp(tab.url, tab.url, undefined, tab.id);
  }
  if (/^https?:\/\/(?:[\w-]+\.)*vimeo\.com\/\d+(?:\/|$|\?|#)/i.test(tab.url)) {
    return requireVideo ? null : sendToApp(tab.url, tab.url, undefined, tab.id);
  }
  const picked = await pickInTab(tab.id, clickedDouyinID);
  if (/(^|\.)douyin\.com$/.test(new URL(tab.url).hostname)) {
    // 只交所选作品；不拿整页、推荐视频或网络检测里最后一条充数。
    if (!picked?.douyin) return null;
    return sendToApp(picked.src, tab.url, douyinFileStem(picked.title, picked.author) + ".mp4", tab.id);
  }
  if (!picked && typeof capturedForTab === "function") {
    const captured = await capturedForTab(tab.id).catch(() => ({ active: false, items: [] }));
    const latest = captured.active ? captured.items[captured.items.length - 1] : null;
    if (latest) {
      if (latest.stream || ["m3u8", "mpd"].includes(latest.ext)) {
        return sendToApp(latest.url, latest.referrer || tab.url, undefined, tab.id, "stream");
      }
      const stem = (latest.trackTitle || latest.filename || latest.title || tab.title || latest.kind || "媒体").replace(/[\\/:*?"<>|]/g, " ").trim().slice(0, 80) || "媒体";
      return sendToApp(latest.url, latest.referrer || tab.url, stem + "." + latest.ext, tab.id);
    }
  }
  if (!picked && requireVideo) {
    const scanned = (await scanPageMedia(tab.id, tab.url)).items.filter((x) => x.kind === "音频" || x.kind === "视频");
    const latest = scanned[scanned.length - 1];
    if (latest) {
      if (["m3u8", "mpd"].includes(latest.ext)) {
        return sendToApp(latest.url, latest.referrer || tab.url, undefined, tab.id, "stream");
      }
      const stem = (latest.trackTitle || latest.filename || latest.title || tab.title || latest.kind || "媒体").replace(/[\\/:*?"<>|]/g, " ").trim().slice(0, 80) || "媒体";
      return sendToApp(latest.url, latest.referrer || tab.url, stem + "." + latest.ext, tab.id);
    }
  }
  if (picked && /\.(m3u8|mpd)$/i.test(new URL(picked.src).pathname)) {
    return sendToApp(picked.src, tab.url, undefined, tab.id);
  }
  if (picked) {
    const ext = picked.ext || "mp4";
    const title = (picked.title || "视频").replace(/\s*[-|]\s*(抖音|小红书|哔哩哔哩.*|YouTube)\s*$/, "").trim().slice(0, 80) || "视频";
    return sendToApp(picked.src, tab.url, title.replace(/[\\/:*?"<>|]/g, " ") + "." + ext, tab.id);
  }
  if (requireVideo) return null; // 普通网页找不到视频时，不把网页误当文件下载
  return sendToApp(videoPageURL(tab.url), tab.url, undefined, tab.id);   // 已支持的网站交给 yt-dlp
}

// 抖音网页版看视频时地址常是 ?modal_id=…，换成视频页地址下载工具才认
function videoPageURL(url) {
  const u = new URL(url);
  const id = u.searchParams.get("modal_id") || u.searchParams.get("vid");
  if (u.hostname.endsWith("douyin.com") && id) return `https://www.douyin.com/video/${id}`;
  return url;
}

async function appReady() {
  try {
    const r = await fetch(PING, { method: "POST" });
    return (await r.json()).ready !== false;
  } catch (_) {
    return false;
  }
}

// 用户主动点的（面板按钮、右键菜单）App 没开就把它打开：在当前标签页打开 shandian://open，
// 浏览器会问一次「要打开闪电全能下载吗」，勾「始终允许」后不再问；然后等内核就绪（最多 20 秒）
async function launchApp(tabId) {
  if (await appReady()) return true;
  try { await chrome.tabs.update(tabId, { url: "shandian://open" }); } catch (_) { return false; }
  for (let i = 0; i < 40; i++) {
    await new Promise((r) => setTimeout(r, 500));
    if (await appReady()) return true;
  }
  return false;
}

// tabId：传了就表示是用户主动点的，App 没开时自动打开它；浏览器自动接管的下载不传，App 没开就让浏览器自己下
async function sendToApp(url, referrer, name, tabId, mediaType, size) {
  globalThis.__shandianLastSendError = null;
  const headers = url.startsWith("http") ? await headersFor(url, referrer) : {};
  const cookies = url.startsWith("http") ? await loginCookies(url, referrer) : undefined;
  const body = { url, headers, cookies, name, mediaType };
  if (Number.isSafeInteger(size) && size > 0) body.size = size;
  const postOnce = async () => {
    const signal = typeof AbortSignal !== "undefined" && typeof AbortSignal.timeout === "function"
      ? AbortSignal.timeout(5000)
      : undefined;
    const r = await fetch(APP, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(body),
      ...(signal ? { signal } : {}),
    });
    if (r.ok) { globalThis.__shandianLastSendError = null; return true; }
    globalThis.__shandianLastSendError = "rejected";
    return false;
  };
  const postWithRetry = async () => {
    try {
      return await postOnce();
    } catch (err) {
      const isTimeout = err?.name === "TimeoutError" || err?.name === "AbortError";
      globalThis.__shandianLastSendError = isTimeout ? "timeout" : "offline";
      // 本机网关偶发休眠唤醒抖动时静默重试一次
      await new Promise((r) => setTimeout(r, 250));
      try {
        return await postOnce();
      } catch (err2) {
        const retryTimeout = err2?.name === "TimeoutError" || err2?.name === "AbortError";
        globalThis.__shandianLastSendError = retryTimeout ? "timeout" : "offline";
        throw err2;
      }
    }
  };
  try {
    return await postWithRetry();
  } catch (_) {
    // App 没开或本机服务暂不可达
    if (tabId === undefined || !(await launchApp(tabId))) return false;
    return postOnce().catch(() => false);
  }
}

// Automatic takeover requires a durable receipt on the running App.
async function automaticHandoffReady() {
  try {
    const r = await fetch(PING, { method: "POST", signal: AbortSignal.timeout(2500) });
    if (!r.ok) return false;
    const info = await r.json();
    return info.ready === true && info.browserHandoffVersion === 1 && typeof info.browserHandoffEpoch === "string" ? info.browserHandoffEpoch : null;
  } catch (_) { return false; }
}

async function postBrowserHandoff(url, referrer, name, size, browserHandoffId, browserHandoffEpoch, { directPackage = false } = {}) {
  const headers = await headersFor(url, referrer);
  const cookies = directPackage ? undefined : await loginCookies(url, referrer);
  const body = { url, headers, cookies, name, browserHandoffId, browserHandoffEpoch };
  if (Number.isSafeInteger(size) && size > 0) body.size = size;
  // Retry the same ID once: losing the HTTP response is not a refusal.
  let ambiguous = false;
  for (let attempt = 0; attempt < 2; attempt++) {
    try {
      const r = await fetch(APP, { method: "POST", headers: { "Content-Type": "application/json" },
        body: JSON.stringify(body), signal: AbortSignal.timeout(3000) });
      if (r.ok) return "accepted";
      if (directPackage && r.status === 409 && !ambiguous) return "existing";
      if (!ambiguous && (!directPackage || [400, 401, 403, 422, 503].includes(r.status))) return "rejected";
      break;
    } catch (_) { ambiguous = true; }
  }
  return "unknown";
}

// 图片、网页、文本、GitHub 2FA 恢复码和已知很小的文件留给浏览器：多连接快不了，一次性敏感文件也不应被拦截
const SMALL = 5 * 1024 * 1024;
function isSensitiveBrowserOnlyDownload(item) {
  const rawUrl = (item.finalUrl || item.url || "").toLowerCase();
  const filename = (item.filename || "").toLowerCase();
  return filename.includes("github-recovery-codes")
    || rawUrl.includes("github-recovery-codes")
    || /github\.com\/settings\/auth\/recovery-codes/i.test(rawUrl);
}
// 种子文件只有几十 KB，但点了就该交给 App（照迅雷：点种子弹软件），不受 5 MB 门槛限制
function isTorrent(item) {
  const path = (() => { try { return new URL(item.finalUrl || item.url).pathname; } catch (_) { return ""; } })();
  return /\.torrent$/i.test(path) || /\.torrent$/i.test(item.filename || "") || (item.mime || "").toLowerCase() === "application/x-bittorrent";
}
function worthTakingOver(item) {
  if (isSensitiveBrowserOnlyDownload(item)) return false;
  if (isTorrent(item)) return true;
  const mime = (item.mime || "").toLowerCase();
  if (/^(image|text)\//.test(mime) || mime === "application/xhtml+xml") return false;
  const size = item.totalBytes > 0 ? item.totalBytes : item.fileSize;
  return !(size > 0 && size < SMALL);
}

// 失败后交回浏览器重下的链接：浏览器再建下载时不再拦
const handedBack = new Set();

// 浏览器的下载项没有用户手势字段。结合「链接点击」与「同页近期受信任交互」接管现代网页触发的下载。
const downloadClicks = new Map();
const pageActions = new Map();
const CLICK_WINDOW = 10_000;
const ACTION_WINDOW = 15_000;

function httpDownloadURL(value) {
  try {
    const url = new URL(value);
    if (!["http:", "https:"].includes(url.protocol) || url.username || url.password) return null;
    url.hash = "";
    return url.href;
  } catch (_) { return null; }
}

function rememberDownloadClick(msg, sender) {
  const now = Date.now();
  const url = httpDownloadURL(msg.url);
  const page = httpDownloadURL(sender.url);
  if (!sender.tab || !url || !page || !Number.isFinite(msg.time) || msg.time > now || now - msg.time > CLICK_WINDOW) return;
  for (const [key, click] of downloadClicks) if (now - click.time > CLICK_WINDOW) downloadClicks.delete(key);
  downloadClicks.set(JSON.stringify([url, page, sender.tab.incognito]), { url, page, incognito: sender.tab.incognito, time: msg.time });
}

function rememberPageAction(msg, sender) {
  const now = Date.now();
  const page = httpDownloadURL(sender.url);
  if (!sender.tab || !page || !Number.isFinite(msg.time) || msg.time > now || now - msg.time > ACTION_WINDOW) return;
  for (const [key, action] of pageActions) if (now - action.time > ACTION_WINDOW) pageActions.delete(key);
  pageActions.set(JSON.stringify([page, sender.tab.incognito]), {
    page,
    origin: new URL(page).origin,
    incognito: sender.tab.incognito,
    time: msg.time
  });
}

function consumeDownloadClick(item) {
  const url = httpDownloadURL(item.url); // 跳转下载匹配用户点击的原始链接
  const referrer = httpDownloadURL(item.referrer);
  const start = Date.parse(item.startTime);
  const now = Date.now();
  if (!url || !Number.isFinite(start) || item.byExtensionId) return false;
  if (item.referrer && !referrer) return false;
  if (referrer) {
    const clicks = [...downloadClicks].reverse();
    for (const [key, click] of clicks) {
      if (now - click.time > CLICK_WINDOW) {
        downloadClicks.delete(key);
        continue;
      }
      if (click.time <= start && click.url === url && click.incognito === item.incognito &&
          (click.page === referrer || new URL(click.page).origin + "/" === referrer)) {
        downloadClicks.delete(key);
        return true;
      }
    }
    const refOrigin = new URL(referrer).origin;
    const actions = [...pageActions].reverse();
    for (const [key, action] of actions) {
      if (now - action.time > ACTION_WINDOW) {
        pageActions.delete(key);
        continue;
      }
      if (action.time <= start && action.incognito === item.incognito &&
          (action.page === referrer || action.origin === refOrigin)) {
        return true;
      }
    }
    return false;
  }
  // 部分站点（no-referrer / 新标签下载）不带 referrer：仅匹配 5 秒内同一无痕状态下的近期交互
  const actions = [...pageActions].reverse();
  for (const [key, action] of actions) {
    if (now - action.time > ACTION_WINDOW) {
      pageActions.delete(key);
      continue;
    }
    if (action.time <= start && start - action.time <= 5000 && action.incognito === item.incognito) {
      return true;
    }
  }
  return false;
}

// 同一链接 2 分钟内只接一次，第二次交给浏览器自己下，任何来源都不会再循环。
const recentTakeovers = new Map();
const REPEAT_WINDOW = 2 * 60 * 1000;
function firstTakeover(url, now) {
  for (const [key, time] of recentTakeovers) if (now - time > REPEAT_WINDOW) recentTakeovers.delete(key);
  if (recentTakeovers.has(url)) return false;
  recentTakeovers.set(url, now);
  return true;
}

async function restoreBrowserDownload(downloadId, url) {
  if (downloadId !== undefined) {
    try {
      await chrome.downloads.resume(downloadId);
      return;
    } catch (_) {}
  }
  handedBack.add(url);
  try { await chrome.downloads.download({ url }); } catch (_) { handedBack.delete(url); }
}

async function cancelBrowserDownload(downloadId) {
  if (downloadId === undefined) return;
  try { await chrome.downloads.cancel(downloadId); } catch (_) {}
  try { await chrome.downloads.erase({ id: downloadId }); } catch (_) {}
}

// 接管期间隐藏浏览器自己的下载气泡 / 下载栏：浏览器原任务只是暂时暂停等闪电接手，不该让用户看到
// （需要 downloads.ui 权限；多个接管同时进行时，等最后一个结束才恢复显示）
let uiHolds = 0;
async function setBrowserDownloadUI(enabled) {
  try { await chrome.downloads.setUiOptions?.({ enabled }); } catch (_) {}
}
async function holdBrowserDownloadUI() {
  uiHolds += 1;
  if (uiHolds === 1) await setBrowserDownloadUI(false);
}
async function releaseBrowserDownloadUI() {
  uiHolds = Math.max(0, uiHolds - 1);
  if (uiHolds === 0) await setBrowserDownloadUI(true);
}
// 后台脚本被回收重启后，上一次可能没来得及恢复，先恢复一次
setBrowserDownloadUI(true);

// 后台无感防丢接管：先暂停浏览器原任务，等闪电真正收到字节（receiving / done）后才取消浏览器原任务；
// 若闪电失败则优先恢复浏览器原任务，保底重新交给浏览器下。
const HANDOFF_PREFIX = "browser-handoff:";
const activeHandoffs = new Set();
const releasedBrowserHandoffs = new Set();
const nativeOwnedHandoffs = new Set();
chrome.downloads.onChanged.addListener(delta => {
  if (!activeHandoffs.has(delta.id) || nativeOwnedHandoffs.has(delta.id)) return;
  if ((delta.paused?.previous === true && delta.paused.current === false) || delta.state?.current === "complete") {
    releasedBrowserHandoffs.add(delta.id);
  }
});
const handoffKey = id => HANDOFF_PREFIX + id;
async function trackHandoff(id, entry) {
  try { await chrome.storage.session.set({ [handoffKey(id)]: entry }); } catch (_) {}
}
async function forgetHandoff(id) {
  activeHandoffs.delete(id);
  releasedBrowserHandoffs.delete(id);
  nativeOwnedHandoffs.delete(id);
  try { await chrome.storage.session.remove(handoffKey(id)); } catch (_) {}
  void refreshBadge().catch(() => {});
}
async function restoreHandoffWatchers() {
  if (!chrome.storage?.session) return;
  const records = await chrome.storage.session.get(null);
  for (const [key, entry] of Object.entries(records)) {
    if (!key.startsWith(HANDOFF_PREFIX) || !entry?.url || !httpDownloadURL(entry.url)) continue;
    const id = Number(key.slice(HANDOFF_PREFIX.length));
    if (!Number.isSafeInteger(id) || activeHandoffs.has(id)) continue;
    activeHandoffs.add(id);
    const [item] = await chrome.downloads.search({ id }).catch(() => []);
    // Don't claim or restart a browser download the user already resumed or finished.
    if (!entry.browserCancelled && !item?.paused) { await forgetHandoff(id); continue; }
    void watchHandOverInner(entry.url, id, !!entry.browserCancelled, entry.browserHandoffId, !!entry.accepted, entry.browserHandoffEpoch, !!entry.needsReview).finally(() => forgetHandoff(id));
  }
}
void restoreHandoffWatchers().catch(() => {});

async function watchHandOverInner(url, downloadId, browserCancelled = false, browserHandoffId, accepted = false, browserHandoffEpoch, needsReview = false) {
  let outages = 0;
  let unknown = 0;
  if (browserCancelled) nativeOwnedHandoffs.add(downloadId);
  const markReview = async (next) => {
    if (next === needsReview) return;
    needsReview = next;
    await trackHandoff(downloadId, { url, browserCancelled, browserHandoffId, browserHandoffEpoch, accepted, needsReview });
    void refreshBadge().catch(() => {});
  };
  // Keep waiting while the app reports an open confirmation. Only transfer
  // ownership once Shandian has actually received data.
  for (let i = 0; ; i++) {
    if (releasedBrowserHandoffs.has(downloadId)) return;
    const interval = needsReview || browserCancelled ? Math.min(25_000, 5000 + (i * 1000)) : i < 15 ? 1000 : 5000;
    await new Promise((r) => setTimeout(r, interval));
    if (releasedBrowserHandoffs.has(downloadId)) return;
    await chrome.runtime.getPlatformInfo();
    let state;
    try {
      const r = await fetch(STATUS, { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ url, browserHandoffId, browserHandoffEpoch }), signal: AbortSignal.timeout(3000) });
      state = r.ok ? (await r.json()).state : "none";
      outages = 0;
      if (releasedBrowserHandoffs.has(downloadId)) return;
    } catch (_) {
      if (++outages < 3) continue;
      if (browserHandoffId) {
        if (!browserCancelled) await markReview(true);
        continue;
      }
      if (!browserCancelled) await restoreBrowserDownload(downloadId, url);
      return;
    }
    const known = ["pending", "running", "waiting", "receiving", "done", "cancelled", "failed"].includes(state);
    if (known) { unknown = 0; await markReview(false); }
    else unknown++;
    if (browserHandoffId && !accepted && ["pending", "running", "waiting", "receiving", "done"].includes(state)) {
      accepted = true;
      await trackHandoff(downloadId, { url, browserCancelled, browserHandoffId, browserHandoffEpoch, accepted });
    }
    if ((state === "receiving" || state === "done") && !browserCancelled) {
      browserCancelled = true;
      nativeOwnedHandoffs.add(downloadId);
      await cancelBrowserDownload(downloadId);
      await trackHandoff(downloadId, { url, browserCancelled, browserHandoffId, browserHandoffEpoch, accepted });
    }
    if (state === "cancelled") {
      if (!browserCancelled) await cancelBrowserDownload(downloadId);
      return;
    }
    if (state === "failed") {
      await restoreBrowserDownload(browserCancelled ? undefined : downloadId, url);
      return;
    }
    if (state === "done") return;
    if (!known && unknown >= 12) {
      if (!browserHandoffId || (!accepted && state === "notAccepted")) {
        if (!browserCancelled) await restoreBrowserDownload(downloadId, url);
        return;
      }
      if (!browserCancelled) await markReview(true);
    }
  }
}

function browserHandoffFilename(filename) {
  const leaf = typeof filename === "string" ? filename.split(/[\\/]/).pop()?.trim() : "";
  if (!leaf || /\.(?:crdownload|part|tmp)$/i.test(leaf)) return undefined;
  return /[^.]\.[a-z0-9]{1,8}$/i.test(leaf) ? leaf : undefined;
}

chrome.downloads.onCreated.addListener(async (item) => {
  const url = item.finalUrl || item.url;
  if (handedBack.delete(url) || handedBack.delete(item.url)) return;
  if (!httpDownloadURL(url) || item.byExtensionId || !worthTakingOver(item) || !(await enabled())) return;
  if (!consumeDownloadClick(item)) return;
  if (!firstTakeover(url, Date.now())) return;
  // Ask only when the desktop app is actually available, so launching it is
  // never an additional browser prompt in the automatic path.
  const browserHandoffEpoch = await automaticHandoffReady();
  if (!browserHandoffEpoch) return;
  const browserHandoffId = crypto.randomUUID();
  const knownSize = item.totalBytes > 0 ? item.totalBytes : (item.fileSize > 0 ? item.fileSize : undefined);
  const name = browserHandoffFilename(item.filename);
  let paused = false;
  let dispatched = false;
  let preserveReview = false;
  let releasedUI = false;
  const restoreUI = async () => {
    if (releasedUI) return;
    releasedUI = true;
    await releaseBrowserDownloadUI();
  };
  await holdBrowserDownloadUI();
  // This setting is browser-wide. Suppress the initial duplicate notification
  // but never leave unrelated downloads hidden while the app awaits a user.
  const uiTimeout = setTimeout(() => { void restoreUI(); }, 2500);
  try {
    // If Chrome already finished or couldn't pause this item, leave it alone.
    activeHandoffs.add(item.id);
    await trackHandoff(item.id, { url, browserCancelled: false, browserHandoffId, browserHandoffEpoch });
    await chrome.downloads.pause(item.id);
    paused = true;
    dispatched = true;
    const receipt = await postBrowserHandoff(url, item.referrer, name, knownSize, browserHandoffId, browserHandoffEpoch);
    if (receipt === "rejected") await restoreBrowserDownload(item.id, url);
    else {
      const accepted = receipt === "accepted";
      if (accepted) await trackHandoff(item.id, { url, browserCancelled: false, browserHandoffId, browserHandoffEpoch, accepted });
      await watchHandOverInner(url, item.id, false, browserHandoffId, accepted, browserHandoffEpoch);
    }
  } catch (_) {
    if (paused && !releasedBrowserHandoffs.has(item.id)) {
      if (!dispatched) await restoreBrowserDownload(item.id, url);
      else {
        // An unexpected API error after dispatch says nothing about App ownership.
        preserveReview = true;
        await trackHandoff(item.id, { url, browserHandoffId, browserHandoffEpoch, needsReview: true });
        void refreshBadge().catch(() => {});
      }
    }
  } finally {
    clearTimeout(uiTimeout);
    await restoreUI();
    if (preserveReview) activeHandoffs.delete(item.id);
    else await forgetHandoff(item.id);
  }
});

chrome.contextMenus.onClicked.addListener(async (info, tab) => {
  if (info.menuItemId === "shandian-page") {
    await downloadVideoInTab(tab);
    return;
  }
  // 在视频画面上右键：抖音、小红书的视频是 blob: 地址，抖音的 <video> 即使有地址也不是最高画质。
  // 这几家和所有 blob 视频都走「取页面里的视频」，不能交页面地址（yt-dlp 下不了抖音；10-29 用户右键视频没下成）
  const url = info.linkUrl || info.srcUrl;
  const pageSite = /(^|\.)(douyin|xiaohongshu|xinpianchang|vimeo)\.com$/.test(new URL(info.pageUrl || tab.url).hostname);
  if (!url || url.startsWith("blob:") || (info.mediaType === "video" && pageSite)) {
    await downloadVideoInTab(tab);
    return;
  }
  await sendToApp(url, info.pageUrl, undefined, tab?.id);
});

// Confirm known GitHub release assets before the browser creates a download row.
const directGitHubPackages = new Set();
function githubPackageContext(raw, sender, now = Date.now()) {
  if (!sender.tab || sender.tab.incognito || sender.frameId !== 0 ||
      !Number.isFinite(raw.time) || raw.time > now || now - raw.time > 5000) return null;
  try {
    const page = new URL(sender.url);
    const url = new URL(raw.url);
    if (page.origin !== "https://github.com" || url.origin !== page.origin || url.search ||
        url.hash || url.username || url.password) return null;
    const a = url.pathname.slice(1).split("/").map(decodeURIComponent);
    const p = page.pathname.slice(1).split("/").map(decodeURIComponent);
    if (a.length !== 6 || a.some(x => !x || x.length > 240 || /[\/\\\u0000-\u001f\u007f]/.test(x)) ||
        p[2] !== "releases" || a[2] !== "releases" || a[3] !== "download" ||
        p[0]?.toLowerCase() !== a[0].toLowerCase() || p[1]?.toLowerCase() !== a[1].toLowerCase() ||
        !/\.(?:zip|tgz|tar\.(?:gz|xz|bz2|zst)|dmg|pkg|exe|msi|7z|rar|AppImage|deb|rpm)$/i.test(a[5])) return null;
    return { url: url.href, page: page.origin + page.pathname, name: a[5] };
  } catch (_) { return null; }
}

async function handleGitHubPackage(raw, sender) {
  const asset = githubPackageContext(raw, sender);
  if (!asset) return { handled: false };
  const { url, page, name } = asset;
  if (directGitHubPackages.has(url)) return { handled: true };
  directGitHubPackages.add(url);
  try {
    const epoch = await enabled().catch(() => false) ? await automaticHandoffReady() : null;
    if (epoch) {
      const receipt = await postBrowserHandoff(url, page, name, undefined, crypto.randomUUID(), epoch, { directPackage: true });
      if (receipt === "accepted" || receipt === "existing") return { handled: true };
      // A lost receipt is not proof that the native app rejected the request.
      if (receipt !== "rejected") return { handled: false };
    }
    await chrome.downloads.download({ url });
    return { handled: true };
  } catch (_) {
    return { handled: false };
  } finally {
    directGitHubPackages.delete(url);
  }
}

// 弹出面板发来的请求
chrome.runtime.onMessage.addListener((msg, _sender, reply) => {
  if (msg.type === "githubReleasePackage") {
    void handleGitHubPackage(msg, _sender).then(reply);
    return true;
  }
  if (msg.type === "downloadLinkClick") {
    rememberDownloadClick(msg, _sender);
    return;
  }
  if (msg.type === "downloadUserAction") {
    rememberPageAction(msg, _sender);
    return;
  }
  if (msg.type === "startWeChatHandoff" || msg.type === "continueWeChatHandoff") {
    return handleWeChatHandoff(msg, _sender, reply);
  }
  if (msg.type === "downloadWeChat") {
    if (_sender.url !== chrome.runtime.getURL("popup.html")) return false;
    manualWeChatDownload(msg).then(reply, () => reply({ ok: false }));
    return true;
  }
  if (msg.type === "downloadCloudShare") {
    const resolveURL = async () => {
      let raw = typeof msg.url === "string" ? msg.url.trim() : "";
      if (!raw) {
        const tab = await chrome.tabs.get(msg.tabId ?? _sender.tab?.id);
        raw = tab?.url || "";
      }
      if (!raw) return false;
      try {
        const parsed = new URL(raw);
        if (parsed.protocol !== "http:" && parsed.protocol !== "https:") return false;
        parsed.hash = "";
        return sendToApp(parsed.toString(), raw);
      } catch {
        return false;
      }
    };
    resolveURL().then((ok) => reply({ ok: ok === true })).catch(() => reply({ ok: false }));
    return true;
  }
  if (msg.type === "scanFacebookVideo") {
    chrome.tabs.get(msg.tabId).then(async tab => {
      const selected = await scanFacebookInTab(tab, true);
      rememberFacebookSelection(tab, selected.url ? selected : null);
      return selected;
    }).then(reply, () => reply({ facebook: true, url: null, accessError: true }));
    return true;
  }
  if (msg.type === "downloadFacebookVideo") {
    (async () => {
      const senderTab = _sender.tab;
      const isPopup = _sender.url === chrome.runtime.getURL("popup.html");
      if (!senderTab?.id && !isPopup) return { ok: false, noVideo: true };
      const tab = await chrome.tabs.get(senderTab?.id ?? msg.tabId);
      if (!facebookVideoSelection(tab.url).facebook) return { ok: false, noVideo: true };
      const exact = facebookVideoSelection(msg.url);
      if (!exact.url || exact.url !== msg.url) return { ok: false, noVideo: true };
      const remembered = !senderTab?.id ? rememberFacebookSelection(tab) : null;
      const selected = senderTab?.id
        ? { ...exact, title: msg.title, author: msg.author } // hover already attached to the exact DOM element
        : remembered?.url === exact.url ? remembered      // preserve the popup's explicit choice when playback changes
        : await scanFacebookInTab(tab);
      if (!selected.url || selected.url !== exact.url) return { ok: false, noVideo: true };
      return { ok: (await handoffFacebookVideo(tab, selected.url, selected)) === true };
    })().then(reply, () => reply({ ok: false }));
    return true;
  }
  if (msg.type === "downloadPage") {
    // 工具栏面板会带 tabId；视频上的「下载」按钮从页面里发来，用发送它的标签页
    globalThis.__shandianLastSendError = null;
    chrome.tabs.get(msg.tabId ?? _sender.tab?.id)
      .then((tab) => downloadVideoInTab(tab, msg.requireVideo, msg.douyinID, msg.xPostURL, msg.targetURL, msg.suggestedName))
      .then((ok) => reply({
        ok: ok === true,
        noVideo: ok === null,
        reason: ok === true ? undefined : (ok === null ? "no_video" : (globalThis.__shandianLastSendError || "app_error")),
      }))
      .catch(() => reply({ ok: false, reason: "tab_error" }));
    return true; // 异步回复
  }
  if (msg.type === "startCapture") {
    chrome.tabs.get(msg.tabId).then(tab => facebookVideoSelection(tab.url).facebook
      ? false : startNetworkCapture(tab.id, tab.url, tab.title)).then(ok => reply({ ok })).catch(() => reply({ ok: false }));
    return true;
  }
  if (msg.type === "stopCapture") {
    stopNetworkCapture({ keep: true, tabId: msg.tabId }).then(() => reply({ ok: true })).catch(() => reply({ ok: false }));
    return true;
  }
  if (msg.type === "clearCapture") {
    clearNetworkCapture(msg.tabId).then(() => reply({ ok: true })).catch(() => reply({ ok: false }));
    return true;
  }
  if (msg.type === "captureStatus") {
    capturedForTab(msg.tabId).then(reply).catch(() => reply({ active: false, items: [] }));
    return true;
  }
  if (msg.type === "scanLinks") {
    scanDownloadLinks(msg.tabId).then(async items => {
      let known = [], checked = false;
      if (items.length) try { const result = await extensionBatchRequest("known", { urls: items.map(x => x.url) }); known = result.known || []; checked = true; } catch (_) {}
      reply({ items, known, checked });
    }).catch(() => reply({ error: true }));
    return true;
  }
  if (msg.type === "downloadLinks") {
    chrome.tabs.get(msg.tabId).then(async tab => {
      // 不用当前标签页打开自定义协议，避免覆盖用户正在查看的网页。
      if (!(await appReady())) return { ok: false };
      return extensionBatchRequest("batch", { urls: msg.urls, referrer: tab.url });
    }).then(reply).catch(() => reply({ ok: false }));
    return true;
  }
  if (msg.type === "scanMedia") {
    chrome.tabs.get(msg.tabId).then(async tab => {
      // Do not pass retained range entries from a previous extension/session.
      if (facebookVideoSelection(tab.url).facebook) {
        const found = await scanFacebookInTab(tab);
        return { items: [], truncated: false, captureActive: false, ...found };
      }
      const [scan, captured] = await Promise.all([scanPageMedia(tab.id, tab.url), capturedForTab(tab.id)]);
      if (scan.items.some(item => isQingqueAttachment(item) || isFlowMusicTrack(item))) return { ...scan, captureActive: captured.active };
      const merged = mergeMediaGroups([...scan.items, ...captured.items], scan.truncated || captured.truncated);
      return { ...merged, captureActive: captured.active, accessError: scan.accessError };
    }).then(reply).catch(() => reply({ items: [], accessError: true, truncated: false }));
    return true;
  }
  if (msg.type === "scanFeishuMedia" || msg.type === "downloadFeishuMedia") {
    chrome.tabs.get(msg.tabId).then(tab => {
      const url = new URL(tab.url);
      if (url.protocol !== "https:" || !(url.hostname === "feishu.cn" || url.hostname.endsWith(".feishu.cn")) ||
          !/^\/(wiki|docx)\/[a-z0-9]+\/?$/i.test(url.pathname)) return { ok: false };
      if (msg.type === "downloadFeishuMedia") {
        return extensionBatchRequest("feishu-media/download", { url: url.href, ids: msg.ids });
      }
      return extensionBatchRequest("feishu-media", { url: url.href });
    }).then(reply).catch(() => reply({ ok: false }));
    return true;
  }
  if (msg.type === "previewAudio") {
    if (!msg.tabId || !/^https?:/i.test(msg.url || "")) { reply({ ok: false }); return; }
    chrome.scripting.executeScript({
      target: { tabId: msg.tabId },
      args: [msg.url],
      func: async (url) => {
        try {
          if (window.__shandianPreview) {
            try { window.__shandianPreview.pause(); window.__shandianPreview.src = ""; } catch (_) {}
          }
          const audio = new Audio(url);
          window.__shandianPreview = audio;
          await audio.play();
          return { ok: true, duration: Number.isFinite(audio.duration) ? audio.duration : 0 };
        } catch (_) {
          return { ok: false };
        }
      }
    }).then((frames) => reply(frames?.[0]?.result || { ok: false })).catch(() => reply({ ok: false }));
    return true;
  }
  if (msg.type === "previewAudioState") {
    if (!msg.tabId) { reply({ playing: false, ended: true, currentTime: 0, duration: 0 }); return; }
    chrome.scripting.executeScript({
      target: { tabId: msg.tabId },
      func: () => {
        const a = window.__shandianPreview;
        if (!a) return { playing: false, ended: true, currentTime: 0, duration: 0 };
        return {
          playing: !a.paused && !a.ended,
          ended: !!a.ended,
          currentTime: Number.isFinite(a.currentTime) ? a.currentTime : 0,
          duration: Number.isFinite(a.duration) ? a.duration : 0
        };
      }
    }).then((frames) => reply(frames?.[0]?.result || { playing: false, ended: true, currentTime: 0, duration: 0 })).catch(() => reply({ playing: false, ended: true, currentTime: 0, duration: 0 }));
    return true;
  }
  if (msg.type === "seekPreviewAudio") {
    if (!msg.tabId || typeof msg.time !== "number") { reply({ ok: false }); return; }
    chrome.scripting.executeScript({
      target: { tabId: msg.tabId },
      args: [msg.time],
      func: (t) => {
        const a = window.__shandianPreview;
        if (!a || !Number.isFinite(a.duration) || a.duration <= 0) return false;
        a.currentTime = Math.max(0, Math.min(a.duration, t));
        return true;
      }
    }).then((frames) => reply({ ok: !!frames?.[0]?.result })).catch(() => reply({ ok: false }));
    return true;
  }
  if (msg.type === "stopPreviewAudio") {
    if (!msg.tabId) { reply({ ok: true }); return; }
    chrome.scripting.executeScript({
      target: { tabId: msg.tabId },
      func: () => {
        if (window.__shandianPreview) {
          try { window.__shandianPreview.pause(); window.__shandianPreview.src = ""; } catch (_) {}
          window.__shandianPreview = null;
        }
      }
    }).then(() => reply({ ok: true })).catch(() => reply({ ok: false }));
    return true;
  }
  if (msg.type === "downloadMediaZip") {
    const rawItems = Array.isArray(msg.items) && msg.items.length <= MEDIA_GROUP_LIMIT ? msg.items : [];
    const valid = rawItems.filter((item) => item && /^https?:/i.test(item.url) && ["视频", "音频", "字幕"].includes(item.kind) && /^[a-z0-9]{2,5}$/.test(item.ext) && !["vimeo", "yt"].includes(item.ext));
    if (valid.length < 2) { reply({ ok: false }); return; }
    (async () => {
      const payloadItems = [];
      for (const item of valid) {
        const headers = await headersFor(item.url, item.referrer);
        const entry = { url: item.url, name: mediaDownloadName(item), headers };
        if (isQingqueAttachment(item) && Number.isSafeInteger(item.size) && item.size > 0) entry.expectedBytes = item.size;
        payloadItems.push(entry);
      }
      const post = () => fetch("http://127.0.0.1:6800/extension/zip", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ archiveName: msg.archiveName || T("音频合集"), items: payloadItems })
      }).then((r) => r.ok);
      try {
        return { ok: await post() };
      } catch (_) {
        if (msg.tabId === undefined || !(await launchApp(msg.tabId))) return { ok: false };
        return { ok: await post().catch(() => false) };
      }
    })().then(reply).catch(() => reply({ ok: false }));
    return true;
  }
  if (msg.type === "downloadMedia") {
    const item = msg.item;
    if (!item || !/^https?:/i.test(item.url) || !["视频", "音频", "字幕"].includes(item.kind) || !/^[a-z0-9]{2,5}$/.test(item.ext)) { reply({ ok: false, reason: "rejected" }); return; }
    globalThis.__shandianLastSendError = null;
    if (item.ext === "vimeo" || item.ext === "yt") {
      sendToApp(item.url, item.url, undefined, msg.tabId)
        .then(ok => reply({ ok, reason: ok ? undefined : (globalThis.__shandianLastSendError || "app_error") }))
        .catch(() => reply({ ok: false, reason: "app_error" }));
      return true;
    }
    const stream = item.stream === true || ["m3u8", "mpd"].includes(item.ext);
    const name = stream ? undefined : mediaDownloadName(item);
    sendToApp(item.url, item.referrer, name, msg.tabId, stream ? "stream" : undefined)
      .then(ok => reply({ ok, reason: ok ? undefined : (globalThis.__shandianLastSendError || "app_error") }))
      .catch(() => reply({ ok: false, reason: "app_error" }));
    return true;
  }
  if (msg.type === "scanHuggingFace") {
    (async () => {
      const tab = await chrome.tabs.get(msg.tabId);
      const u = new URL(tab.url);
      if (!/(^|\.)huggingface\.co$/i.test(u.hostname)) return { ok: false };
      const segs = u.pathname.split("/").filter(Boolean);
      let apiType = "models", urlPrefix = "", repo = "", rest = [];
      if (["datasets", "spaces"].includes(segs[0]) && segs.length >= 3) {
        apiType = segs[0]; urlPrefix = `${segs[0]}/`; repo = `${segs[1]}/${segs[2]}`; rest = segs.slice(3);
      } else if (segs.length >= 2 && !["models", "docs", "blog", "posts", "papers", "collections", "settings", "login", "join"].includes(segs[0])) {
        repo = `${segs[0]}/${segs[1]}`; rest = segs.slice(2);
      } else {
        return { ok: false };
      }
      const rev = (rest[0] === "tree" || rest[0] === "blob") && rest[1] ? rest[1] : "main";
      const subPath = rest[0] === "tree" && rest.length > 2 ? rest.slice(2).join("/") : "";
      const apiPath = subPath ? `/${subPath}` : "";
      const res = await fetch(`https://huggingface.co/api/${apiType}/${repo}/tree/${encodeURIComponent(rev)}${apiPath}?recursive=true`);
      if (!res.ok) return { ok: false };
      const list = await res.json();
      if (!Array.isArray(list)) return { ok: false };
      const items = list
        .filter((x) => x && x.type === "file" && typeof x.path === "string")
        .map((x) => {
          const encoded = x.path.split("/").map(encodeURIComponent).join("/");
          return {
            path: x.path,
            size: Number.isSafeInteger(x.lfs?.size) ? x.lfs.size : (Number.isSafeInteger(x.size) ? x.size : 0),
            url: `https://huggingface.co/${urlPrefix}${repo}/resolve/${encodeURIComponent(rev)}/${encoded}`,
          };
        })
        .sort((a, b) => a.path.localeCompare(b.path));
      return { ok: true, title: repo.split("/").pop() || repo, repo, items };
    })().then(reply).catch(() => reply({ ok: false }));
    return true;
  }
  if (msg.type === "downloadHuggingFace") {
    (async () => {
      const files = Array.isArray(msg.items) ? msg.items.filter((f) => f && /^https:\/\/huggingface\.co\//i.test(f.url)) : [];
      if (!files.length) return { ok: false };
      const tab = msg.tabId ? await chrome.tabs.get(msg.tabId).catch(() => null) : null;
      if (files.length === 1) {
        const f = files[0];
        const ok = await sendToApp(f.url, tab?.url, f.path.split("/").pop(), msg.tabId, undefined, f.size);
        return { ok };
      }
      const payloadItems = [];
      for (const f of files.slice(0, 100)) {
        const headers = await headersFor(f.url, tab?.url);
        const entry = { url: f.url, name: f.path, headers };
        if (Number.isSafeInteger(f.size) && f.size > 0) entry.expectedBytes = f.size;
        payloadItems.push(entry);
      }
      const post = () => fetch("http://127.0.0.1:6800/extension/zip", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ archiveName: msg.archiveName || "HuggingFace", items: payloadItems }),
      }).then((r) => r.ok);
      try {
        return { ok: await post() };
      } catch (_) {
        if (msg.tabId === undefined || !(await launchApp(msg.tabId))) return { ok: false };
        return { ok: await post().catch(() => false) };
      }
    })().then(reply).catch(() => reply({ ok: false }));
    return true;
  }
  if (msg.type === "refreshBadge") { refreshBadge().catch?.(() => {}); }
  if (msg.type === "linkPikPak") {
    linkPikPak(msg.tabId).then((ok) => reply({ ok })).catch(() => reply({ ok: false }));
    return true;
  }
});

async function restoreGitHubDownloadClickListeners() {
  const tabs = await chrome.tabs.query({ url: "https://github.com/*" });
  await Promise.allSettled(tabs.filter(tab => Number.isInteger(tab.id)).map(tab =>
    chrome.scripting.executeScript({ target: { tabId: tab.id }, files: ["download-click.js"] })
  ));
}

chrome.runtime.onInstalled.addListener(async (details) => {
  void restoreGitHubDownloadClickListeners().catch(() => {});
  if (details?.reason === "install" || details?.reason === "update") {
    void refreshOpenVideoButtonTabs().catch(() => {});
  }
  try { await chrome.contextMenus.removeAll(); } catch (_) {}   // 更新扩展时旧菜单还在，先清掉再建
  const swallowMenuError = () => { void chrome.runtime?.lastError; };
  try {
    chrome.contextMenus.create({ id: "shandian", title: T("用闪电全能下载"), contexts: ["link", "video", "audio"] }, swallowMenuError);
    // 抖音、小红书页面上任何地方右键都有，不用找视频元素
    chrome.contextMenus.create({
      id: "shandian-page", title: T("用闪电全能下载这个视频"), contexts: ["page", "frame", "image"],
      documentUrlPatterns: ["*://*.douyin.com/*", "*://*.xiaohongshu.com/*", "*://*.xinpianchang.com/*", "*://*.vimeo.com/*"],
    }, swallowMenuError);
  } catch (_) {}
  refreshBadge().catch?.(() => {});
  ping().catch?.(() => {});
  if (details?.reason === "install") {
    try { await chrome.tabs.create({ url: chrome.runtime.getURL("welcome.html") }); } catch (_) {}
  }
});
chrome.runtime.onStartup.addListener(() => {
  void restoreGitHubDownloadClickListeners().catch(() => {});
  refreshBadge().catch?.(() => {});
  ping().catch?.(() => {});
});

// 把浏览器里已经登录着的 PikPak 关联到闪电全能下载（App 用 mypikpak.com/drive/#shandian-link 打开这个页面）。
// 取走网页存的登录信息后删掉网页那份：同一份登录两边都刷新会互相作废，所以之后网页端会变成未登录
function grabPikPakSession() {
  const k = Object.keys(localStorage).find((k) => k.startsWith("credentials_"));
  if (!k) return null;
  const c = JSON.parse(localStorage.getItem(k) || "{}");
  if (!c.access_token || !c.refresh_token) return null;
  return { key: k, c, device: localStorage.getItem("deviceid") || "" };
}

// PikPak 网页一打开会自己跳到 /drive/all，地址里的 #shandian-link 会丢：记住是哪个标签页
const linkTabs = new Set();

async function ensureXVideoButton(tabId, url) {
  if (!/^https?:\/\/(?:[\w-]+\.)*(?:x|twitter)\.com\//i.test(url || "")) return;
  try {
    await chrome.scripting.executeScript({ target: { tabId }, files: ["video-button.js"] });
  } catch (_) {}
}

chrome.tabs.onUpdated.addListener(async (tabId, change, tab) => {
  const currentURL = change.url || tab.url || "";
  if (change.status === "complete" || change.url) {
    ensureXVideoButton(tabId, currentURL);
  }
  if (currentURL.includes("#shandian-link")) linkTabs.add(tabId);
  if (change.status !== "complete" || !linkTabs.has(tabId) || !tab.url || !tab.url.startsWith("https://mypikpak.com/")) return;
  if (await linkPikPak(tabId)) linkTabs.delete(tabId);
});

const VIDEO_BUTTON_URLS = [
  "*://*.douyin.com/*", "*://*.xiaohongshu.com/*", "*://*.bilibili.com/*",
  "*://*.youtube.com/*", "*://*.youtube-nocookie.com/*",
  "*://x.com/*", "*://*.x.com/*", "*://twitter.com/*", "*://*.twitter.com/*",
  "*://*.weibo.com/*", "*://*.ixigua.com/*", "*://*.kuaishou.com/*",
  "*://*.vimeo.com/*", "*://*.xinpianchang.com/*", "*://*.facebook.com/*",
  "*://*.instagram.com/*", "*://*.vjshi.com/*", "*://*.pixabay.com/*",
  "*://movie.douban.com/trailer/*",
];

async function refreshVideoButton(tabId) {
  try {
    await chrome.scripting.executeScript({ target: { tabId, allFrames: true }, files: ["facebook-media.js", "video-button.js"] });
  } catch (_) {}
}

async function refreshOpenVideoButtonTabs() {
  const tabs = await chrome.tabs.query({ url: VIDEO_BUTTON_URLS });
  await Promise.allSettled(tabs.filter((t) => Number.isInteger(t.id)).map((t) => refreshVideoButton(t.id)));
}

async function linkPikPak(tabId) {
  for (let i = 0; i < 10; i++) {   // 网页登录信息可能稍后才写好
    const [res] = await chrome.scripting.executeScript({ target: { tabId }, func: grabPikPakSession }).catch(() => [null]);
    const s = res?.result;
    if (s) {
      const ok = await fetch("http://127.0.0.1:6800/extension/pikpak", {
        method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(s),
      }).then(async (r) => r.ok && (await r.json()).ok === true).catch(() => false);
      if (ok) {
        await chrome.scripting.executeScript({ target: { tabId }, func: (key, access) => {
          const value = localStorage.getItem(key);
          try { if (value && JSON.parse(value).access_token === access) localStorage.removeItem(key); } catch (_) {}
        }, args: [s.key, s.c.access_token] }).catch(() => {});
      }
      await chrome.scripting.executeScript({ target: { tabId }, func: (title, message) => {   // 这段在网页里跑，用不了 T，文字由参数带进去
        document.title = title;
        alert(message);
      }, args: ok ? [T("已关联到闪电全能下载"), T("PikPak 已关联到闪电全能下载，可以关掉这个页面了。")] : [T("关联失败"), T("没能交给闪电全能下载，请确认闪电全能下载已打开。")] });
      return ok;
    }
    await new Promise((r) => setTimeout(r, 1000));
  }
  return false;   // 没登录：留在页面上让用户登录，登录后再点一次关联
}
