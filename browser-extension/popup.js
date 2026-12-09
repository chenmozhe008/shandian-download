var T = globalThis.T || ((text, values) => text.replace(/\{(\w+)\}/g, (_, key) => values?.[key]));  // 测试环境没有 i18n.js
// 点扩展图标弹出的小面板：视频网站页面上直接「下载这个视频」；下面是接管下载的开关
const VIDEO_SITES = ["douyin.com", "xiaohongshu.com", "bilibili.com", "youtube.com", "x.com", "twitter.com", "weibo.com", "ixigua.com", "kuaishou.com", "vimeo.com", "xinpianchang.com", "facebook.com", "fb.watch", "instagram.com"];

const formatSize = (bytes) => {
  if (!bytes || bytes <= 0) return "";
  if (bytes < 1024) return `${bytes} B`;
  if (bytes < 1024 * 1024) return `${Math.round(bytes / 1024)} KB`;
  if (bytes < 1024 * 1024 * 1024) return `${(bytes / (1024 * 1024)).toFixed(1)} MB`;
  return `${(bytes / (1024 * 1024 * 1024)).toFixed(2)} GB`;
};

function setupHuggingFace(tabId) {
  document.body.classList.add("feishu-media-mode");
  const get = id => document.getElementById(id);
  for (const id of ["dl", "scan", "capture", "capture-note"]) get(id).hidden = true;
  const heading = get("feishu-heading");
  heading.hidden = false;
  const headingTitle = heading.querySelector("strong") || heading.firstElementChild;
  if (headingTitle) headingTitle.textContent = T("Hugging Face 模型文件");
  const rescan = get("feishu-rescan");
  const title = get("title");
  const list = get("results");
  const hint = get("hint");
  const actions = get("media-batch-actions");
  const selectAll = get("media-select-all");
  const count = get("feishu-selected");
  const download = get("media-download-selected");
  count.hidden = false;

  let rows = [];
  let repoName = "HuggingFace";
  let scanning = false, submitting = false, submitted = false;
  const selectedRows = () => rows.filter(({ check }) => check.checked);
  const update = () => {
    const sel = selectedRows();
    const totalBytes = sel.reduce((sum, r) => sum + (r.item.size || 0), 0);
    selectAll.checked = rows.length > 0 && sel.length === rows.length;
    selectAll.indeterminate = sel.length > 0 && sel.length < rows.length;
    selectAll.disabled = scanning || submitting;
    for (const { check } of rows) check.disabled = scanning || submitting;
    rescan.disabled = scanning || submitting;
    download.disabled = scanning || submitting || submitted || sel.length === 0;
    download.textContent = T(submitting ? "正在添加…" : sel.length === 1 ? "下载选中文件" : "批量下载到文件夹");
    const sizeNote = totalBytes > 0 ? ` · ${formatSize(totalBytes)}` : "";
    count.textContent = T("已选 {n} / {total}", { n: sel.length, total: rows.length }) + sizeNote;
  };
  const selectionChanged = () => { if (submitted) hint.textContent = ""; submitted = false; update(); };
  selectAll.onchange = () => { for (const { check } of rows) check.checked = selectAll.checked; selectionChanged(); };
  download.onclick = async () => {
    if (download.disabled) return;
    submitting = true; update();
    try {
      const items = selectedRows().map((r) => r.item);
      const r = await chrome.runtime.sendMessage({ type: "downloadHuggingFace", tabId, archiveName: repoName, items });
      submitted = r?.ok === true;
      hint.textContent = submitted ? T("已交给闪电全能下载，请在应用中查看进度。") : T("没能交给闪电全能下载，请确认应用已打开后重试。");
    } catch (_) {
      hint.textContent = T("没能交给闪电全能下载，请确认应用已打开后重试。");
    } finally { submitting = false; update(); }
  };
  rescan.onclick = async () => {
    scanning = true; rescan.textContent = T("正在扫描…"); hint.textContent = T("正在读取 Hugging Face 仓库文件树…"); update();
    try {
      const res = await chrome.runtime.sendMessage({ type: "scanHuggingFace", tabId });
      if (!res?.ok || !res.items?.length) {
        hint.textContent = T("未读取到可下载的模型文件，请确认页面是模型或数据集仓库。");
        return;
      }
      repoName = res.title || "HuggingFace";
      title.textContent = title.title = res.repo || repoName;
      list.replaceChildren();
      rows = [];
      // 按目录分组渲染，支持按文件夹一键勾选
      const groups = new Map();
      for (const item of res.items) {
        const slash = item.path.lastIndexOf("/");
        const dir = slash > 0 ? item.path.slice(0, slash) : "";
        if (!groups.has(dir)) groups.set(dir, []);
        groups.get(dir).push(item);
      }
      for (const [dir, items] of groups) {
        if (dir) {
          const folderRow = document.createElement("label");
          folderRow.className = "media-row";
          folderRow.style.fontWeight = "600";
          const folderCheck = document.createElement("input");
          folderCheck.type = "checkbox";
          folderCheck.checked = true;
          const folderLabel = document.createElement("span");
          folderLabel.textContent = `📁 ${dir}/ (${items.length})`;
          folderLabel.style.flex = "1";
          folderRow.append(folderCheck, folderLabel);
          list.appendChild(folderRow);
          const childChecks = [];
          folderCheck.onchange = () => { for (const c of childChecks) c.checked = folderCheck.checked; selectionChanged(); };
          for (const file of items) {
            const row = document.createElement("label");
            row.className = "media-row";
            row.style.paddingLeft = "22px";
            row.title = file.path;
            const check = document.createElement("input");
            check.type = "checkbox"; check.checked = true;
            check.onchange = () => {
              const checkedCount = childChecks.filter((c) => c.checked).length;
              folderCheck.checked = checkedCount === childChecks.length;
              folderCheck.indeterminate = checkedCount > 0 && checkedCount < childChecks.length;
              selectionChanged();
            };
            childChecks.push(check);
            const name = document.createElement("span");
            name.className = "media-name";
            name.textContent = file.path.slice(dir.length + 1);
            const meta = document.createElement("span");
            meta.className = "media-meta";
            meta.textContent = formatSize(file.size);
            row.append(check, name, meta);
            list.appendChild(row);
            rows.push({ item: file, check });
          }
        } else {
          for (const file of items) {
            const row = document.createElement("label");
            row.className = "media-row";
            row.title = file.path;
            const check = document.createElement("input");
            check.type = "checkbox"; check.checked = true;
            check.onchange = selectionChanged;
            const name = document.createElement("span");
            name.className = "media-name";
            name.textContent = file.path;
            const meta = document.createElement("span");
            meta.className = "media-meta";
            meta.textContent = formatSize(file.size);
            row.append(check, name, meta);
            list.appendChild(row);
            rows.push({ item: file, check });
          }
        }
      }
      actions.hidden = false;
      hint.textContent = T("共 {n} 个文件，可按文件夹勾选后一键下载。", { n: rows.length });
    } catch (_) {
      hint.textContent = T("读取仓库文件失败，请检查网络或代理后重试。");
    } finally {
      scanning = false; rescan.textContent = T("重新扫描"); update();
    }
  };
  rescan.onclick();
}

function setupFeishu(tabId) {
  document.body.classList.add("feishu-media-mode");
  const get = id => document.getElementById(id);
  for (const id of ["dl", "scan", "capture", "capture-note"]) get(id).hidden = true;
  get("feishu-heading").hidden = false;
  const scan = get("feishu-rescan");
  const title = get("title");
  const list = get("results");
  const hint = get("hint");
  const actions = get("media-batch-actions");
  const selectAll = get("media-select-all");
  const count = get("feishu-selected");
  const download = get("media-download-selected");
  count.hidden = false;

  let rows = [];
  let scanning = false;
  let submitting = false;
  let submitted = false;
  const selectedRows = () => rows.filter(({ check }) => check.checked);
  const update = () => {
    const selected = selectedRows().length;
    selectAll.checked = rows.length > 0 && selected === rows.length;
    selectAll.indeterminate = selected > 0 && selected < rows.length;
    selectAll.disabled = scanning || submitting;
    for (const { check } of rows) check.disabled = scanning || submitting;
    scan.disabled = scanning || submitting;
    download.disabled = scanning || submitting || submitted || selected === 0;
    download.textContent = T(submitting ? "正在添加…" : selected === 1 ? "下载原文件" : "下载到文件夹");
    count.textContent = T("已选 {n} / {total}", { n: selected, total: rows.length });
  };
  const selectionChanged = () => {
    if (submitted) hint.textContent = "";
    submitted = false;
    update();
  };
  selectAll.onchange = () => {
    for (const { check } of rows) check.checked = selectAll.checked;
    selectionChanged();
  };
  download.onclick = async () => {
    if (download.disabled) return;
    const ids = selectedRows().map(({ id }) => id);
    submitting = true;
    update();
    try {
      const response = await chrome.runtime.sendMessage({ type: "downloadFeishuMedia", tabId, ids });
      submitted = response?.ok === true;
      if (submitted) hint.textContent = T("已交给闪电全能下载，请在应用中查看进度。");
      else if (response?.busy) hint.textContent = T("闪电正在读取这篇文档，请稍后再试。");
      else if (response?.setup) hint.textContent = T("请先安装并授权飞书官方 lark-cli。");
      else throw new Error("handoff failed");
    } catch (_) {
      hint.textContent = T("没能交给闪电全能下载，请确认应用已打开后重试。");
    } finally {
      submitting = false;
      update();
    }
  };
  scan.onclick = async () => {
    scanning = true;
    scan.textContent = T("正在扫描…");
    hint.textContent = T("正在读取整篇飞书文档…");
    update();
    const previous = new Map(rows.map(({ id, check }) => [id, check.checked]));
    const defaultChecked = !rows.length || selectAll.checked;
    const fallback = T("请打开闪电全能下载，并确认 lark-cli 已授权访问这篇文档。");
    try {
      const response = await chrome.runtime.sendMessage({ type: "scanFeishuMedia", tabId });
      if (!response?.ok) {
        hint.textContent = response?.setup ? T("请先安装并授权飞书官方 lark-cli。") : fallback;
        return;
      }
      const items = response.items || [];
      if (items.some(file => !file.id)) {
        hint.textContent = T("请更新闪电全能下载后重新扫描。");
        return;
      }
      submitted = false;
      if (response.title) title.textContent = title.title = response.title;
      list.replaceChildren();
      rows = items.map(file => {
        const row = document.createElement("label");
        row.className = "media-row";
        row.title = file.name;
        const check = document.createElement("input");
        check.type = "checkbox";
        check.checked = previous.get(file.id) ?? defaultChecked;
        check.onchange = selectionChanged;
        const name = document.createElement("span");
        name.className = "media-info media-name";
        name.textContent = file.name;
        const size = document.createElement("span");
        size.className = "media-meta";
        size.textContent = formatSize(file.size);
        row.appendChild(check);
        row.appendChild(name);
        if (size.textContent) row.appendChild(size);
        list.appendChild(row);
        return { id: file.id, check };
      });
      actions.hidden = rows.length === 0;
      hint.textContent = rows.length ? "" : T("这篇文档没有原始音视频附件。");
    } catch (_) {
      hint.textContent = fallback;
    } finally {
      scanning = false;
      scan.textContent = T("重新扫描");
      update();
    }
  };
  void scan.onclick();
}

async function main() {
  const [tab] = await chrome.tabs.query({ active: true, currentWindow: true });
  let url;
  try { url = new URL(tab?.url || ""); } catch (_) {}
  const host = url?.hostname || "";
  const onVideoSite = VIDEO_SITES.some((d) => host === d || host.endsWith("." + d)) ||
    (host === "movie.douban.com" && /^\/trailer\/\d+\/?$/.test(url.pathname));
  const isWebPage = url && ["http:", "https:"].includes(url.protocol);
  const page = document.getElementById("page");
  let primaryMedia = null;
  if (host === "yuanbao.tencent.com") {
    const toggle = document.getElementById("wechat-toggle");
    const panel = document.getElementById("wechat");
    toggle.hidden = false;
    const dl = document.getElementById("dl");
    if (dl?.classList) { dl.classList.remove("main"); dl.classList.add("scan"); }
    toggle.onclick = () => { panel.hidden = !panel.hidden; toggle.textContent = panel.hidden ? T("下载视频号 ›") : T("收起视频号下载"); };
    const wechatButton = document.getElementById("wechat-download");
    wechatButton.onclick = async () => {
      const rawInput = document.getElementById("wechat-link").value.trim();
      const matched = rawInput.match(/https:\/\/weixin\.qq\.com\/sph\/[^\s]+/);
      const share = matched ? matched[0] : rawInput;
      const hintTitle = matched ? rawInput.replace(matched[0], "").replace(/[《》「」【】"'：:]/g, " ").replace(/\s+/g, " ").trim() : "";
      let parsed; try { parsed = new URL(share); } catch (_) {}
      if (!parsed || parsed.protocol !== "https:" || parsed.hostname !== "weixin.qq.com" || !parsed.pathname.startsWith("/sph/")) {
        page.querySelector("#hint").textContent = T("请粘贴完整的视频号分享链接。"); return;
      }
      wechatButton.disabled = true; wechatButton.textContent = T("正在解析…");
      try {
        const r = await chrome.runtime.sendMessage({ type: "downloadWeChat", tabId: tab.id, share, hintTitle });
        page.querySelector("#hint").textContent = r?.ok ? T("已交给闪电全能下载，请在应用中查看进度。") : r?.login ? T("请先登录腾讯元宝，再重新解析。") : T("解析或添加失败，请确认元宝已登录且闪电全能下载已打开。");
      } catch (_) { page.querySelector("#hint").textContent = T("解析失败，请重试。"); }
      finally { wechatButton.disabled = false; wechatButton.textContent = T("解析并下载视频号"); }
    };
  }
  const cloudShare = (() => {
    if (!url || !/^https?:$/.test(url.protocol)) return null;
    const h = host;
    const p = url.pathname || "/";
    if ((h === "pan.baidu.com" || h === "yun.baidu.com") && /^\/(s\/|share\/(link|init))/.test(p)) {
      const cleaned = new URL(url.href); cleaned.hash = "";
      return { name: "百度网盘", url: cleaned.toString() };
    }
    if (h === "pan.quark.cn" && /^\/s\/[^/]+/.test(p)) {
      const cleaned = new URL(url.href); cleaned.hash = "";
      return { name: "夸克网盘", url: cleaned.toString() };
    }
    if ((h === "www.alipan.com" || h === "alipan.com" || h === "www.aliyundrive.com" || h === "aliyundrive.com") && /^\/s\/[^/]+/.test(p)) {
      const cleaned = new URL(url.href); cleaned.hash = "";
      return { name: "阿里云盘", url: cleaned.toString(), supported: true };
    }
    if (h === "pan.xunlei.com") {
      const cleaned = new URL(url.href); cleaned.hash = "";
      return { name: "迅雷云盘", url: cleaned.toString(), supported: false, isShare: /^\/s\/[^/]+/.test(p) };
    }
    return null;
  })();
  if (host === "mypikpak.com") {
    // PikPak 网页上：把这里登录着的账号关联到闪电全能下载（云盘离线用）
    page.querySelector("#title").textContent = T("PikPak 云盘");
    const btn = page.querySelector("#dl");
    btn.textContent = T("关联到闪电全能下载");
    page.querySelector("#hint").textContent = T("关联后磁力太慢时会自动交给 PikPak 离线下载。这个网页会退出登录（同一份登录不能两边同时用）。");
    btn.onclick = async () => {
      btn.disabled = true; btn.textContent = T("正在关联…");
      const r = await chrome.runtime.sendMessage({ type: "linkPikPak", tabId: tab.id });
      btn.textContent = r?.ok ? T("已关联") : T("没找到登录信息");
      if (!r?.ok) page.querySelector("#hint").textContent = T("请先在这个网页里登录 PikPak，再点一次。");
    };
  } else if (cloudShare) {
    const btn = page.querySelector("#dl");
    if (cloudShare.supported === false) {
      const titleEl = page.querySelector("#title");
      if (titleEl) titleEl.style.display = "none";
      const notice = document.getElementById("cloud-notice");
      const noticeTitle = document.getElementById("cloud-notice-title");
      const noticeSteps = document.getElementById("cloud-notice-steps");
      if (notice && noticeTitle && noticeSteps) {
        notice.hidden = false;
        noticeTitle.textContent = T("迅雷云盘暂不支持闪电直接下载");
        noticeSteps.textContent = cloudShare.isShare
          ? T("点击页面底部「保存到云盘」，再使用迅雷客户端下载")
          : T("请在 Mac 迅雷客户端的「云盘」中下载此文件");
        btn.style.display = "none";
        page.querySelector("#hint").textContent = "";
      } else {
        btn.style.display = "none";
        page.querySelector("#hint").textContent = T("迅雷云盘暂不支持闪电直接下载，请点击页面底部「保存到云盘」后用迅雷下载。");
      }
    } else {
      page.querySelector("#title").textContent = tab.title || cloudShare.name;
      btn.textContent = T("用闪电下载这个{site}分享", { site: cloudShare.name });
      page.querySelector("#hint").textContent = T("点击后将在闪电全能下载中打开确认窗，可选择保存位置与自动清理临时转存。");
      btn.onclick = async () => {
        btn.disabled = true; btn.textContent = T("正在交给闪电全能下载…");
        const r = await chrome.runtime.sendMessage({ type: "downloadCloudShare", tabId: tab.id, url: cloudShare.url });
        btn.textContent = r?.ok ? T("已交给闪电全能下载") : T("未能添加分享");
        page.querySelector("#hint").textContent = r?.ok ? T("请在闪电全能下载的确认窗中开始下载。") : T("没能交给闪电全能下载，请确认应用已打开后重试。");
        if (!r?.ok) btn.disabled = false;
        if (r?.ok) setTimeout(() => window.close(), 1200);
      };
    }
  } else if (!isWebPage) {
    page.querySelector("#title").textContent = T("请先打开包含视频的网页");
    page.querySelector("#dl").style.display = "none";
    page.querySelector("#hint").textContent = T("浏览器设置等页面无法提取视频。");
  } else {
    page.querySelector("#title").textContent = tab.title || tab.url;
    const btn = page.querySelector("#dl");
    if (!onVideoSite) {
      btn.textContent = T("下载当前音视频");
      page.querySelector("#hint").textContent = T("播放网页中的音频或视频后，点此直接下载；识别不到时可先开启下方侦测。");
    }
    btn.onclick = async () => {
      btn.disabled = true; btn.textContent = T("正在交给闪电全能下载…");
      const r = await chrome.runtime.sendMessage(primaryMedia
        ? { type: "downloadMedia", tabId: tab.id, item: primaryMedia }
        : { type: "downloadPage", tabId: tab.id, requireVideo: !onVideoSite });
      btn.textContent = r?.ok ? T("已交给闪电全能下载") : (onVideoSite ? T("未能添加视频") : T("未能添加音视频"));
      page.querySelector("#hint").textContent = r?.ok ? T("在闪电全能下载里查看任务状态。") : r?.noVideo ? (onVideoSite ? T("没有找到可直接下载的视频，请先播放视频后重试。部分网站不支持此方式。") : T("没有找到正在播放的音视频。请先播放，或点击「侦测本页面音视频」后再试。")) : T("没能交给闪电全能下载，请确认应用已打开后重试。");
      if (!r?.ok) btn.disabled = false;
      if (r?.ok) setTimeout(() => window.close(), 1200);
    };
  }
  const scan = document.getElementById("scan");
  const onFeishuDoc = url?.protocol === "https:" && (host === "feishu.cn" || host.endsWith(".feishu.cn")) &&
    /^\/(wiki|docx)\/[a-z0-9]+\/?$/i.test(url.pathname);
  const hfSegs = (url?.pathname || "").split("/").filter(Boolean);
  const onHuggingFaceRepo = url?.protocol === "https:" && (host === "huggingface.co" || host.endsWith(".huggingface.co")) &&
    ((["datasets", "spaces"].includes(hfSegs[0]) && hfSegs.length >= 3) ||
     (hfSegs.length >= 2 && !["models", "docs", "blog", "posts", "papers", "collections", "settings", "login", "join"].includes(hfSegs[0])));
  if (onFeishuDoc) setupFeishu(tab.id);
  else if (onHuggingFaceRepo) setupHuggingFace(tab.id);
  const capture = document.getElementById("capture");
  const stopConfirm = document.getElementById("stop-confirm");
  const stopConfirmText = document.getElementById("stop-confirm-text");
  const stopCancel = document.getElementById("stop-cancel");
  const stopOk = document.getElementById("stop-ok");
  const results = document.getElementById("results");
  const mediaBatchBar = document.getElementById("media-batch-actions");
  const mediaSelectAll = document.getElementById("media-select-all");
  const mediaDownloadSelected = document.getElementById("media-download-selected");
  if (isWebPage && host !== "mypikpak.com" && !cloudShare && !onFeishuDoc && !onHuggingFaceRepo) {
    let capturing = false;
    let capturedCount = 0;
    let activePreviewBtn = null;
    let activeWaveBox = null;
    let previewPollTimer = null;
    const formatDuration = (sec) => {
      if (!Number.isFinite(sec) || sec <= 0) return "0:00";
      const total = Math.floor(sec);
      const m = Math.floor(total / 60);
      const s = total % 60;
      return `${m}:${String(s).padStart(2, "0")}`;
    };
    const buildWaveHeights = (seedText, count = 28) => {
      let h = 2166136261;
      for (const ch of seedText || "wave") h = Math.imul(h ^ ch.charCodeAt(0), 16777619);
      const out = [];
      for (let i = 0; i < count; i++) {
        h = Math.imul(h ^ (i + 17), 16777619) >>> 0;
        const env = Math.sin(((i + 0.5) / count) * Math.PI);
        const rnd = (h % 100) / 100;
        out.push(Math.round(24 + (0.35 + 0.65 * env) * rnd * 74));
      }
      return out;
    };
    const stopPreview = () => {
      if (previewPollTimer) { clearInterval(previewPollTimer); previewPollTimer = null; }
      if (activeWaveBox) { activeWaveBox.hidden = true; activeWaveBox = null; }
      if (activePreviewBtn) {
        activePreviewBtn.textContent = "▶";
        activePreviewBtn.classList?.remove("playing");
        activePreviewBtn = null;
        chrome.runtime.sendMessage({ type: "stopPreviewAudio", tabId: tab.id }).catch?.(() => {});
      }
    };
    const btn = page.querySelector("#dl");
    const updateMainButtonForMedia = (items, latestFirst) => {
      if (onVideoSite) return;
      const mediaList = items.filter((x) => x.kind === "音频" || x.kind === "视频");
      primaryMedia = mediaList[0] || null;
      if (!primaryMedia) btn.textContent = T("下载当前音视频");
      else if (primaryMedia.kind === "音频") {
        btn.textContent = T(mediaList.length === 1 ? "下载这条音频" : latestFirst ? "下载最新音频" : "下载第一条音频");
      } else {
        btn.textContent = T(mediaList.length === 1 ? "下载这个视频" : latestFirst ? "下载最新视频" : "下载第一个视频");
      }
    };
    const cleanFilePart = (s, fallback) => (s || "").replace(/[\\/:*?"<>|]/g, " ").replace(/\s+/g, " ").trim().slice(0, 70) || fallback;
    const renderMediaItems = (items, latestFirst = false) => {
      if (!results.replaceChildren || !document.createElement) return;
      stopPreview();
      results.replaceChildren();
      const canSaveToFolder = (item) => !item.stream && !["m3u8", "mpd"].includes(item.ext);
      const showBatch = items.filter(canSaveToFolder).length > 1 && mediaBatchBar && mediaSelectAll && mediaDownloadSelected;
      if (mediaBatchBar) mediaBatchBar.hidden = !showBatch;
      const rows = [];
      const syncBatchBar = () => {
        if (!showBatch) return;
        const checked = rows.filter((r) => r.checkbox.checked);
        mediaSelectAll.checked = rows.length > 0 && checked.length === rows.length;
        mediaDownloadSelected.disabled = checked.length === 0;
        if (checked.length >= 2) mediaDownloadSelected.textContent = T("下载到文件夹（{n} 个）", { n: checked.length });
        else if (checked.length === 1) mediaDownloadSelected.textContent = T("下载所选（{n}个）", { n: 1 });
        else mediaDownloadSelected.textContent = T("下载所选");
      };
      items.forEach((item, idx) => {
        const card = document.createElement("div"); card.className = "media-card";
        const row = document.createElement("div"); row.className = "media-row";
        const displayName = item.trackTitle || item.filename || item.title || T(item.kind);
        let checkbox = null;
        if (showBatch && canSaveToFolder(item)) {
          checkbox = document.createElement("input");
          checkbox.type = "checkbox";
          checkbox.checked = true;
          checkbox.onchange = syncBatchBar;
          row.appendChild(checkbox);
        }
        const info = document.createElement("div"); info.className = "media-info";
        const nameEl = document.createElement("div"); nameEl.className = "media-name";
        nameEl.textContent = displayName;
        nameEl.title = displayName;
        const metaEl = document.createElement("div"); metaEl.className = "media-meta";
        const parts = [];
        if (items.length > 1) parts.push(latestFirst && idx === 0 ? `#1 ${T("最新")}` : `#${idx + 1}`);
        parts.push(T(item.kind), item.ext.toUpperCase());
        if (item.size > 0) parts.push(formatSize(item.size));
        metaEl.textContent = parts.join(" · ");
        info.appendChild(nameEl);
        info.appendChild(metaEl);
        row.appendChild(info);
        let waveBox = null;
        if (item.kind === "音频" && !item.stream && !["m3u8", "mpd"].includes(item.ext)) {
          waveBox = document.createElement("div"); waveBox.className = "wave-player"; waveBox.hidden = true;
          const barsWrap = document.createElement("div"); barsWrap.className = "wave-bars";
          const heights = buildWaveHeights(item.url, 44);
          const barEls = heights.map((pct) => {
            const b = document.createElement("span");
            b.className = "wave-bar";
            b.style.height = `${pct}%`;
            barsWrap.appendChild(b);
            return b;
          });
          const cursorEl = document.createElement("span"); cursorEl.className = "wave-cursor";
          barsWrap.appendChild(cursorEl);
          const timeEl = document.createElement("span"); timeEl.className = "wave-time";
          timeEl.textContent = "0:00 / 0:00";
          let lastDuration = 0;
          const paintProgress = (cur, dur) => {
            if (dur > 0) lastDuration = dur;
            const ratio = lastDuration > 0 ? Math.max(0, Math.min(1, cur / lastDuration)) : 0;
            const playedCount = Math.floor(ratio * barEls.length);
            barEls.forEach((b, i) => {
              b.classList.toggle("played", ratio > 0 && i < playedCount);
            });
            cursorEl.style.left = `${(ratio * 100).toFixed(2)}%`;
            timeEl.textContent = lastDuration > 0
              ? `${formatDuration(cur)} / ${formatDuration(lastDuration)}`
              : formatDuration(cur);
          };
          barsWrap.onclick = (ev) => {
            if (lastDuration <= 0 || !barsWrap.getBoundingClientRect) return;
            const rect = barsWrap.getBoundingClientRect();
            const ratio = Math.max(0, Math.min(1, (ev.clientX - rect.left) / Math.max(1, rect.width)));
            const targetTime = ratio * lastDuration;
            paintProgress(targetTime, lastDuration);
            chrome.runtime.sendMessage({ type: "seekPreviewAudio", tabId: tab.id, time: targetTime }).catch?.(() => {});
          };
          waveBox.appendChild(barsWrap);
          waveBox.appendChild(timeEl);

          const playBtn = document.createElement("button"); playBtn.className = "media-preview";
          playBtn.textContent = "▶";
          playBtn.title = T("试听");
          playBtn.onclick = async () => {
            if (activePreviewBtn === playBtn) { stopPreview(); return; }
            stopPreview();
            activePreviewBtn = playBtn;
            activeWaveBox = waveBox;
            playBtn.textContent = "⏹";
            playBtn.classList?.add("playing");
            waveBox.hidden = false;
            paintProgress(0, 0);
            try {
              const res = await chrome.runtime.sendMessage({ type: "previewAudio", tabId: tab.id, url: item.url });
              if (!res?.ok && activePreviewBtn === playBtn) {
                stopPreview();
                page.querySelector("#hint").textContent = T("当前站点不支持扩展内试听，请直接下载。");
                return;
              }
              if (res?.duration > 0) paintProgress(0, res.duration);
              previewPollTimer = setInterval(async () => {
                if (activePreviewBtn !== playBtn) { clearInterval(previewPollTimer); return; }
                try {
                  const st = await chrome.runtime.sendMessage({ type: "previewAudioState", tabId: tab.id });
                  if (activePreviewBtn !== playBtn) return;
                  if (st?.ended) { stopPreview(); return; }
                  paintProgress(st?.currentTime || 0, st?.duration || lastDuration);
                } catch (_) {}
              }, 200);
            } catch (_) {
              if (activePreviewBtn === playBtn) {
                stopPreview();
                page.querySelector("#hint").textContent = T("当前站点不支持扩展内试听，请直接下载。");
              }
            }
          };
          row.appendChild(playBtn);
        }
        const dlBtn = document.createElement("button"); dlBtn.className = "media-dl";
        dlBtn.textContent = T("下载");
        const entry = { item, idx, checkbox, dlBtn, displayName };
        const doDownload = async (quiet = false) => {
          dlBtn.disabled = true;
          dlBtn.textContent = "…";
          try {
            const response = await chrome.runtime.sendMessage({ type: "downloadMedia", tabId: tab.id, item });
            dlBtn.disabled = false;
            if (response?.ok) {
              dlBtn.textContent = "✓";
              dlBtn.classList?.add("done");
              setTimeout(() => {
                dlBtn.textContent = T("下载");
                dlBtn.classList?.remove("done");
              }, 1500);
              if (!quiet) page.querySelector("#hint").textContent = T("已交给闪电全能下载。");
              return true;
            }
            dlBtn.textContent = T("重试");
            dlBtn.classList?.remove("done");
            if (!quiet) page.querySelector("#hint").textContent = T("没能交给闪电全能下载，请确认应用已打开后重试。");
            return false;
          } catch (_) {
            dlBtn.disabled = false;
            dlBtn.textContent = T("重试");
            dlBtn.classList?.remove("done");
            return false;
          }
        };
        dlBtn.onclick = () => doDownload(false);
        row.appendChild(dlBtn);
        card.appendChild(row);
        if (waveBox) card.appendChild(waveBox);
        results.appendChild(card);
        if (checkbox) rows.push({ ...entry, doDownload });
      });
      if (showBatch) {
        mediaSelectAll.onchange = () => {
          for (const r of rows) r.checkbox.checked = mediaSelectAll.checked;
          syncBatchBar();
        };
        mediaDownloadSelected.onclick = async () => {
          const targets = rows.filter((r) => r.checkbox.checked);
          if (!targets.length) return;
          if (targets.length === 1) {
            await targets[0].doDownload(false);
            return;
          }
          mediaDownloadSelected.disabled = true;
          mediaDownloadSelected.textContent = T("正在添加…");
          const archiveStem = cleanFilePart(tab.title, T("音视频合集"));
          const directItems = targets;
          let zipSent = false;
          if (directItems.length >= 2) {
            try {
              const res = await chrome.runtime.sendMessage({
                type: "downloadMediaZip",
                tabId: tab.id,
                archiveName: `${archiveStem} (${directItems.length}个)`,
                items: directItems.map((r) => r.item)
              });
              zipSent = !!res?.ok;
            } catch (_) {}
          }
          if (zipSent) {
            for (const r of directItems) {
              r.dlBtn.textContent = "✓";
              r.dlBtn.classList?.add("done");
              setTimeout(() => { r.dlBtn.textContent = T("下载"); r.dlBtn.classList?.remove("done"); }, 1500);
            }
            page.querySelector("#hint").textContent = T("已交给闪电全能下载，原文件将保存到同一个文件夹。");
          } else {
            page.querySelector("#hint").textContent = T("未能保存到文件夹，请确认闪电全能下载已打开后重试。");
          }
          syncBatchBar();
        };
        syncBatchBar();
      }
    };
    const setCaptureLabel = () => {
      capture.textContent = capturing ? T("侦测中 · 停止") : T("侦测本页面音视频");
      capture.classList?.toggle("capture-active", capturing);
      capture.classList?.toggle("capture-prominent", !capturing && !onVideoSite);
    };
    const performStopCapture = async () => {
      if (stopConfirm) stopConfirm.hidden = true;
      capture.disabled = true;
      try {
        const result = await chrome.runtime.sendMessage({ type: "stopCapture", tabId: tab.id });
        if (!result?.ok) throw new Error("停止失败");
        capturing = false;
        capturedCount = 0;
        stopPreview();
        results.replaceChildren();
        updateMainButtonForMedia([], false);
        if (mediaBatchBar) mediaBatchBar.hidden = true;
        page.querySelector("#hint").textContent = T("已停止侦测并清空记录。");
      } catch (_) {
        page.querySelector("#hint").textContent = T("侦测操作失败，请重新打开扩展后重试。");
      }
      finally { capture.disabled = false; setCaptureLabel(); }
    };
    if (stopCancel) stopCancel.onclick = () => { if (stopConfirm) stopConfirm.hidden = true; };
    if (stopOk) stopOk.onclick = performStopCapture;
    let captured = null;
    try { captured = await chrome.runtime.sendMessage({ type: "captureStatus", tabId: tab.id }); capturing = !!captured?.active; } catch (_) {}
    capturedCount = captured?.items?.length || 0;
    setCaptureLabel();
    if (capturing && capturedCount > 0) {
      const ordered = [...captured.items].reverse();
      updateMainButtonForMedia(ordered, true);
      renderMediaItems(ordered, true);
      page.querySelector("#hint").textContent = T("已捕获 {n} 条音视频（最新在最前），播放片刻即可下载完整文件。", { n: capturedCount });
    } else if (!onVideoSite && results.replaceChildren && document.createElement) {
      try {
        const scanned = await chrome.runtime.sendMessage({ type: "scanMedia", tabId: tab.id });
        const mediaItems = (scanned?.items || []).filter((x) => x.kind === "音频" || x.kind === "视频");
        if (mediaItems.length) {
          updateMainButtonForMedia(mediaItems, false);
          renderMediaItems(mediaItems);
          page.querySelector("#hint").textContent = T("已发现 {n} 条音视频，按页面顺序显示。", { n: mediaItems.length });
        } else {
          // 页面没有音视频时，自动检测本页中的网盘分享、磁力与下载直链，直接呈现一键下载列表
          const linkRes = await chrome.runtime.sendMessage({ type: "scanLinks", tabId: tab.id });
          const linkItems = Array.isArray(linkRes?.items) ? linkRes.items : [];
          if (linkItems.length) {
            const dlBtn = page.querySelector("#dl");
            const captureNote = document.getElementById("capture-note");
            const batchBtn = document.getElementById("batch");
            if (dlBtn) dlBtn.style.display = "none";
            if (capture) capture.style.display = "none";
            if (captureNote) captureNote.style.display = "none";
            if (scan) scan.style.display = "none";
            if (batchBtn) batchBtn.style.display = "none";
            results.replaceChildren();
            for (const item of linkItems.slice(0, 20)) {
              const card = document.createElement("div");
              card.className = "media-card";
              const row = document.createElement("div");
              row.className = "media-row";
              const info = document.createElement("div");
              info.className = "media-info";
              const nameEl = document.createElement("div");
              nameEl.className = "media-name";
              nameEl.textContent = item.title || item.kind;
              nameEl.title = item.url;
              const metaEl = document.createElement("div");
              metaEl.className = "media-meta";
              metaEl.textContent = item.passcode ? `${item.kind} · ${T("提取码")} ${item.passcode}` : item.kind;
              info.appendChild(nameEl);
              info.appendChild(metaEl);
              const act = document.createElement("button");
              act.className = item.cloud === "xunlei" ? "media-dl secondary" : "media-dl";
              act.textContent = item.cloud === "xunlei" ? T("网页打开") : (item.cloud ? T("闪电下载") : T("下载"));
              act.onclick = async () => {
                if (item.cloud === "xunlei") {
                  chrome.tabs?.create?.({ url: item.url });
                  return;
                }
                act.disabled = true;
                act.textContent = T("添加中…");
                const r = item.cloud
                  ? await chrome.runtime.sendMessage({ type: "downloadCloudShare", tabId: tab.id, url: item.url })
                  : await chrome.runtime.sendMessage({ type: "downloadLinks", tabId: tab.id, urls: [item.url] });
                if (r?.ok) {
                  act.textContent = T("已添加");
                  act.classList?.add("done");
                } else {
                  act.textContent = T("重试");
                  act.disabled = false;
                  page.querySelector("#hint").textContent = T("没能交给闪电全能下载，请确认应用已打开后重试。");
                }
              };
              row.appendChild(info);
              row.appendChild(act);
              card.appendChild(row);
              results.appendChild(card);
            }
            page.querySelector("#hint").textContent = T("本页发现 {n} 个下载资源，点右侧按钮即可直接交给闪电下载。", { n: linkItems.length });
          }
        }
      } catch (_) {}
    }
    capture.onclick = async () => {
      if (capturing) {
        if (capturedCount > 0 && stopConfirm) {
          if (stopConfirmText) stopConfirmText.textContent = T("停止侦测并清空这 {n} 条记录？", { n: capturedCount });
          stopConfirm.hidden = false;
          return;
        }
        await performStopCapture();
        return;
      }
      if (stopConfirm) stopConfirm.hidden = true;
      capture.disabled = true;
      try {
        // 浏览器只允许在用户点击时申请可选权限；不会在安装扩展时自动授予。
        const granted = await chrome.permissions.request({ permissions: ["webRequest"] });
        if (!granted) { page.querySelector("#hint").textContent = T("未授权网络侦测，其他下载功能仍可正常使用。"); return; }
        const result = await chrome.runtime.sendMessage({ type: "startCapture", tabId: tab.id });
        if (!result?.ok) { await chrome.permissions.remove({ permissions: ["webRequest"] }); throw new Error("启动失败"); }
        capturing = true;
        capturedCount = 0;
        page.querySelector("#hint").textContent = T("已开启侦测。现在播放网页中的音频或视频，稍后重新点开扩展即可下载。");
      } catch (_) {
        if (!capturing) try { await chrome.permissions.remove({ permissions: ["webRequest"] }); } catch (_) {}
        page.querySelector("#hint").textContent = T("侦测操作失败，请重新打开扩展后重试。");
      }
      finally { capture.disabled = false; setCaptureLabel(); }
    };
    scan.onclick = async () => {
      if (stopConfirm) stopConfirm.hidden = true;
      scan.disabled = true; scan.textContent = T("正在扫描…"); stopPreview(); results.replaceChildren(); document.body.classList.remove("batch-mode"); document.getElementById("batch-actions").hidden = true; if (mediaBatchBar) mediaBatchBar.hidden = true;
      updateMainButtonForMedia([], false);
      try {
        const response = await chrome.runtime.sendMessage({ type: "scanMedia", tabId: tab.id });
        const items = response?.items || [];
        page.querySelector("#hint").textContent = items.length ? T("已发现 {n} 条音视频或字幕，点击右侧按钮下载。", { n: items.length }) + (items.some(item => ["m3u8", "mpd"].includes(item.ext)) ? T("部分分片流需登录或受版权保护，可能无法下载。") : "") : T("未扫描到音视频或字幕，请先播放后重试，或开启「侦测本页面音视频」。");
        updateMainButtonForMedia(items, false);
        renderMediaItems(items);
      } catch (_) { page.querySelector("#hint").textContent = T("读取页面失败，请刷新页面后重试。"); }
      finally { scan.disabled = false; scan.textContent = T("重新扫描"); }
    };
  } else if (!onFeishuDoc && !onHuggingFaceRepo) {
    scan.style.display = "none";
    capture.style.display = "none";
    document.getElementById("capture-note").style.display = "none";
    const batchBtn = document.getElementById("batch");
    if (cloudShare && batchBtn) batchBtn.style.display = "none";
  }
  const box = document.getElementById("takeover");
  const { takeover = true } = await chrome.storage.local.get("takeover");
  box.checked = takeover;
  box.onchange = async () => {
    await chrome.storage.local.set({ takeover: box.checked });
    chrome.runtime.sendMessage({ type: "refreshBadge" });
  };
}
main();
