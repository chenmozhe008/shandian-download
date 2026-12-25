var T = globalThis.T || ((text, values) => text.replace(/\{(\w+)\}/g, (_, key) => values?.[key]));  // 测试环境没有 i18n.js
// 点扩展图标弹出的小面板：视频网站页面上直接「下载这个视频」；下面是接管下载的开关
function isVideoDetail(url) {
  if (!url || !/^https?:$/.test(url.protocol)) return false;
  const h = url.hostname.toLowerCase(), p = url.pathname, sub = domain => h === domain || h.endsWith("." + domain);
  if (sub("youtube.com") || h === "youtube-nocookie.com" || sub("youtube-nocookie.com"))
    return (p === "/watch" && /^[A-Za-z0-9_-]{11}$/.test(url.searchParams.get("v") || "")) ||
      /^\/(shorts|live|embed)\/[A-Za-z0-9_-]{11}\/?$/.test(p);
  if (h === "youtu.be") return /^\/[A-Za-z0-9_-]{11}\/?$/.test(p);
  if (sub("bilibili.com")) return /^\/(?:video\/(?:BV\w+|av\d+)|bangumi\/play\/(?:ep|ss)\d+)\/?$/i.test(p)
      || (h === "live.bilibili.com" && /^\/\d+\/?$/.test(p));
  if (h === "b23.tv" || h === "fb.watch")
    return /^\/(?:[A-Za-z]\/)?[A-Za-z0-9_\-]{3,}\/?$/.test(p);
  if (h === "movie.douban.com") return /^\/trailer\/\d+\/?$/.test(p);
  if (sub("douyin.com")) return /^\/video\/\d+\/?$/.test(p);
  if (sub("x.com") || sub("twitter.com")) return /^\/(?:[^/]+\/status|i\/web\/status)\/\d+\/video\/\d+\/?$/.test(p);
  if (sub("weibo.com")) return /^\/tv\/show\/[^/]+\/?$/.test(p);
  if (sub("ixigua.com")) return /^\/\d{6,}\/?$/.test(p);
  if (sub("kuaishou.com")) return /^\/(?:short-video|fw\/photo)\/[^/]+\/?$/.test(p);
  if (sub("vimeo.com")) return /^\/(?:video\/)?\d+(?:\/[a-z0-9]+)?\/?$/i.test(p);
  if (sub("xinpianchang.com")) return /^\/(?:a\d+|video\/\d+)\/?$/.test(p);
  if (sub("instagram.com")) return /^\/reels?\/[\w-]+\/?$/.test(p);
  if (sub("facebook.com")) return /\/(?:videos|reel)\/\d+\/?$/.test(p) || (/^\/watch\/?$/.test(p) && /^\d+$/.test(url.searchParams.get("v") || ""));
  return false;
}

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

function setupFacebookVideo(tab) {
  const get = id => document.getElementById(id);
  const scan = get("scan"), btn = get("dl");
  const hint = get("hint"), count = get("media-count"), note = get("capture-note");
  const detailCard = get("media-status"), detailAction = get("media-status-action");
  const title = get("title");
  get("batch").hidden = true;
  get("capture").hidden = true; // Facebook detail selection is not a network capture session.
  btn.hidden = true;
  scan.textContent = T("重新识别当前视频");
  note.hidden = true;
  let candidate = null, checkID = 0, submitting = false;

  const present = (found, pending) => {
    if (detailCard) detailCard.hidden = true;
    if (detailAction) detailAction.onclick = null;
    const url = found?.facebook && facebookVideoSelection(found.url).url;
    candidate = url && url === found.url ? found : null;
    btn.hidden = !candidate;
    btn.textContent = T("下载这个视频");
    title.textContent = candidate ? facebookSelectedName(candidate, T("Facebook 视频")) || T("Facebook 视频") : "Facebook";
    title.title = title.textContent;
    count.hidden = false;
    count.textContent = T("可下载视频：{n} 条", { n: candidate ? 1 : 0 });
    scan.hidden = Boolean(candidate);
    hint.textContent = candidate ? T("已选中此视频，可直接下载。")
      : pending ? T("正在识别当前视频…")
      : found?.accessError ? T("无法读取当前页面，请检查扩展权限后重试。")
      : found?.reason === "missingLink" ? T("未找到这条视频的详情链接。请打开它的详情页，或复制它的分享链接。")
      : T("需要先确认你要下载哪条视频。请播放它，再点「重新识别当前视频」。");
  };

  const look = async (retainDetail = false) => {
    const id = ++checkID;
    scan.disabled = true;
    if (!retainDetail) present(null, true);
    let found, timeout;
    try {
      found = await Promise.race([
        chrome.runtime.sendMessage({ type: "scanFacebookVideo", tabId: tab.id }),
        new Promise(resolve => { timeout = setTimeout(() => resolve(null), 1600); })
      ]);
    } catch (_) { found = { accessError: true }; }
    finally { clearTimeout(timeout); }
    if (id !== checkID) return;
    scan.disabled = false;
    if (!submitting && (!retainDetail || found?.url === candidate?.url)) present(found, false);
  };

  scan.onclick = () => look();
  btn.onclick = async () => {
    const requested = candidate?.url;
    if (!requested || submitting) return;
    ++checkID; // a pending label lookup may not replace the selected task
    submitting = true;
    if (detailCard) detailCard.hidden = true;
    btn.disabled = true;
    btn.textContent = T("正在交给闪电全能下载…");
    hint.textContent = T("正在提交这条视频…");
    const response = await chrome.runtime.sendMessage({ type: "downloadFacebookVideo", tabId: tab.id, url: requested }).catch(() => null);
    btn.disabled = false;
    submitting = false;
    if (response?.ok) {
      btn.textContent = T("已交给闪电全能下载");
      hint.textContent = T("在闪电全能下载里查看任务状态。");
      setTimeout(() => window.close(), 1200);
    } else if (response?.noVideo) {
      present({ reason: "missingLink" }, false);
    } else {
      btn.textContent = T("下载这个视频");
      hint.textContent = T("没能交给闪电全能下载，请确认应用已打开后重试。");
      if (detailCard && detailAction && candidate?.url === requested) {
        get("media-status-title").textContent = T("已找到视频详情");
        get("media-status-body").textContent = T("可以先打开这条视频的详情页，再点下载。");
        detailAction.textContent = T("打开这条视频的详情");
        detailAction.hidden = false;
        detailAction.onclick = () => {
          if (candidate?.url !== requested || facebookVideoSelection(requested).url !== requested) return;
          chrome.tabs.create({ url: requested }).catch(() => {});
        };
        detailCard.hidden = false;
      }
    }
  };
  const detail = facebookVideoSelection(tab.url);
  if (detail.url) {
    present(detail, false);
    void look(true); // optional display title only; clicking Download never waits.
  } else {
    void look();
  }
}

async function main() {
  const [tab] = await chrome.tabs.query({ active: true, currentWindow: true });
  let url;
  try { url = new URL(tab?.url || ""); } catch (_) {}
  const host = url?.hostname || "";
  const onDouyin = /(^|\.)douyin\.com$/.test(host);
  let onVideoSite = isVideoDetail(url) || onDouyin;
  const onFacebook = typeof facebookVideoSelection === "function" && facebookVideoSelection(url?.href).facebook;
  // X embeds the player on the post itself. Do not pick a video from replies.
  const post = /(^|\.)(x|twitter)\.com$/i.test(host) && /^\/(?:[\w]+\/status|i\/web\/status)\/(\d+)\/?$/.exec(url.pathname);
  if (post && /^https?:$/.test(url.protocol) && chrome.scripting) {
    const [probe] = await chrome.scripting.executeScript({
      target: { tabId: tab.id }, args: [post[1]],
      func: id => {
        for (const article of document.querySelectorAll("article")) {
          const link = article.querySelector('a[href*="/status/"] time')?.closest("a");
          if (!link || !link.pathname.replace(/\/$/, "").endsWith("/status/" + id)) continue;
          return !!article.querySelector('video, [data-testid="videoPlayer"], [data-testid="videoComponent"], a[href*="/status/' + id + '/video/"]');
        }
        return null;
      }
    }).catch(() => []);
    onVideoSite = probe?.result !== false;
  }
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
    btn.hidden = false;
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
    btn.hidden = false;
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
  } else if (onFacebook) {
    setupFacebookVideo(tab);
  } else if (!isWebPage) {
    page.querySelector("#title").textContent = T("请先打开包含视频的网页");
    page.querySelector("#dl").style.display = "none";
    page.querySelector("#hint").textContent = T("浏览器设置等页面无法提取视频。");
  } else {
    page.querySelector("#title").textContent = tab.title || tab.url;
    const btn = page.querySelector("#dl");
    btn.hidden = !onVideoSite;
    if (onVideoSite) btn.textContent = T("下载这个视频");
    const mediaStatus = document.getElementById("media-status");
    const statusAction = document.getElementById("media-status-action");
    const showMediaStatus = (reply) => {
      const noVideo = !!reply?.noVideo;
      const restricted = !!(reply?.accessError || reply?.login || reply?.permissionDenied);
      document.getElementById("media-status-title").textContent = T(noVideo ? "未检测到音视频" : restricted ? "需要登录或网页访问权限" : "未连接到闪电全能下载");
      document.getElementById("media-status-body").textContent = T(noVideo ? (onDouyin ? "请先播放想下载的视频，或打开该视频的详情页后重试。网页提示时请先登录抖音。" : "可先开始播放检测，再播放想下载的内容。") : restricted ? "确认网页能正常播放，或允许扩展访问后重试。" : "如果 App 没打开，请先打开，再回到这里重试。");
      statusAction.hidden = noVideo || restricted;
      statusAction.textContent = T("重试交给 App");
      statusAction.onclick = () => btn.click();
      if (noVideo && !onDouyin) btn.hidden = true;
      mediaStatus.hidden = false;
      if (!statusAction.hidden) statusAction.focus();
    };
    btn.onclick = async () => {
      if (btn.hidden) return;
      mediaStatus.hidden = true;
      btn.disabled = true;
      btn.textContent = T("正在交给闪电全能下载…");
      const r = await chrome.runtime.sendMessage(primaryMedia && !onDouyin
        ? { type: "downloadMedia", tabId: tab.id, item: primaryMedia }
        : { type: "downloadPage", tabId: tab.id, requireVideo: !onVideoSite }).catch(() => null);
      btn.textContent = r?.ok ? T("已交给闪电全能下载") : T(onVideoSite ? "下载这个视频" : "下载当前音视频");
      page.querySelector("#hint").textContent = r?.ok ? T("在闪电全能下载里查看任务状态。") : "";
      if (r?.ok) setTimeout(() => window.close(), 1200);
      else { btn.disabled = false; showMediaStatus(r); }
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
  const clearCapture = document.getElementById("clear-capture");
  const filterBox = document.getElementById("media-filter");
  const searchMedia = document.getElementById("media-search");
  const typeMedia = document.getElementById("media-type");
  const showMore = document.getElementById("media-more");
  const countMedia = document.getElementById("media-count");
  const batchConfirm = document.getElementById("media-confirm");
  const batchConfirmText = document.getElementById("media-confirm-text");
  const batchConfirmOK = document.getElementById("media-confirm-ok");
  const batchConfirmCancel = document.getElementById("media-confirm-cancel");
  const results = document.getElementById("results");
  const resultsWrap = document.getElementById("results-wrap");
  const mediaBatchBar = document.getElementById("media-batch-actions");
  const mediaSelectAll = document.getElementById("media-select-all");
  const mediaDownloadSelected = document.getElementById("media-download-selected");
  if (!onFacebook && isWebPage && host !== "mypikpak.com" && !cloudShare && !onFeishuDoc && !onHuggingFaceRepo) {
    let capturing = false;
    const firstPage = 30, nextPage = 30;
    let allMedia = [], shown = firstPage, selectedMedia = new Set();
    let latestOrder = false, resultsTruncated = false, hasRetained = false;
    let submittingMedia = false;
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
    const updateMainButtonForMedia = (items) => {
      const mediaList = items.filter((x) => x.kind === "音频" || x.kind === "视频");
      // A known detail URL is itself a selectable resource, never a placeholder on a list page.
      primaryMedia = (onVideoSite || post) ? null : (mediaList.length === 1 && items.length === 1 ? mediaList[0] : null);
      btn.hidden = !((onVideoSite && (post || onDouyin || items.length <= 1)) || primaryMedia);
      if (!btn.hidden) btn.textContent = T(primaryMedia?.kind === "音频" ? "下载这条音频" : "下载这个视频");
      else document.getElementById("media-status").hidden = true;
    };
    const displayItemName = item => item.trackTitle || item.filename || item.title || T(item.kind);
    const visibleMedia = () => {
      const type = typeMedia?.value || "";
      const query = (searchMedia?.value || "").trim().toLocaleLowerCase();
      return allMedia.filter(item => {
        const options = [item, ...(item.variants || [])];
        return options.some(entry => (!type || entry.kind === type) &&
          (!query || [displayItemName(entry), entry.kind, entry.ext, displayItemName(item)].join(" ").toLocaleLowerCase().includes(query)));
      });
    };
    const syncScrollFade = () => {
      if (!resultsWrap?.classList || !results) return;
      const overflow = (results.scrollHeight || 0) - (results.clientHeight || 0);
      const hasMoreBelow = overflow > 8 && ((results.scrollTop || 0) + (results.clientHeight || 0) < (results.scrollHeight || 0) - 8);
      resultsWrap.classList.toggle("has-more-below", hasMoreBelow);
    };
    const renderCurrent = () => {
      const matches = visibleMedia();
      const visibleCount = Math.min(shown, matches.length);
      const remaining = Math.max(0, matches.length - visibleCount);
      if (filterBox) filterBox.hidden = allMedia.length < 2 && !resultsTruncated;
      if (countMedia) {
        countMedia.hidden = allMedia.length < 2 && !resultsTruncated;
        const count = remaining > 0
          ? T("显示 {visible} / {total} 条", { visible: visibleCount, total: matches.length })
          : T("共 {total} 条", { total: matches.length });
        const limit = latestOrder ? T("仅保留最近 100 条") : T("仅保留前 100 条");
        countMedia.textContent = resultsTruncated ? count + " · " + limit : count;
      }
      if (showMore) {
        showMore.hidden = remaining === 0;
        if (remaining > 0) {
          showMore.textContent = T("继续加载（已加载 {visible} / {total} 条，还有 {remaining} 条）", {
            visible: visibleCount,
            total: matches.length,
            remaining
          });
        }
      }
      renderMediaItems(matches.slice(0, shown), latestOrder);
      if (typeof requestAnimationFrame === "function") requestAnimationFrame(syncScrollFade);
      else syncScrollFade();
    };
    if (results?.addEventListener) {
      results.addEventListener("scroll", () => {
        syncScrollFade();
        const matches = visibleMedia();
        if (matches.length > shown && results.scrollTop + results.clientHeight >= results.scrollHeight - 24) {
          shown += nextPage;
          renderCurrent();
        }
      });
    }
    const replaceMedia = (items, latestFirst, truncated) => {
      allMedia = (Array.isArray(items) ? items : []).slice(0, 100);
      shown = firstPage;
      latestOrder = latestFirst;
      resultsTruncated = !!truncated || items?.length > 100;
      selectedMedia = new Set();
      if (batchConfirm) batchConfirm.hidden = true;
      updateMainButtonForMedia(allMedia);
      renderCurrent();
    };
    if (searchMedia) searchMedia.oninput = () => { shown = firstPage; if (batchConfirm) batchConfirm.hidden = true; renderCurrent(); };
    if (typeMedia) typeMedia.onchange = () => { shown = firstPage; if (batchConfirm) batchConfirm.hidden = true; renderCurrent(); };
    if (showMore) showMore.onclick = () => { shown += nextPage; renderCurrent(); };
    const cleanFilePart = (s, fallback) => (s || "").replace(/[\\/:*?"<>|]/g, " ").replace(/\s+/g, " ").trim().slice(0, 70) || fallback;
    const renderMediaItems = (items, latestFirst = false) => {
      if (!results.replaceChildren || !document.createElement) return;
      stopPreview();
      results.replaceChildren();
      const canSaveToFolder = (item) => !item.stream && !["m3u8", "mpd"].includes(item.ext);
      const showBatch = items.some(canSaveToFolder) && allMedia.filter(canSaveToFolder).length > 1 && mediaBatchBar && mediaSelectAll && mediaDownloadSelected;
      if (mediaBatchBar) mediaBatchBar.hidden = !showBatch;
      const rows = [];
      const syncBatchBar = () => {
        if (!showBatch) return;
        const checked = rows.filter((r) => r.checkbox.checked);
        mediaSelectAll.checked = rows.length > 0 && checked.length === rows.length;
        mediaSelectAll.indeterminate = checked.length > 0 && checked.length < rows.length;
        mediaDownloadSelected.disabled = checked.length === 0;
        if (checked.length >= 2) mediaDownloadSelected.textContent = T("打包下载 ({n})", { n: checked.length });
        else if (checked.length === 1) mediaDownloadSelected.textContent = T("下载所选 ({n})", { n: 1 });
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
          checkbox.checked = selectedMedia.has(item.url);
          checkbox.onchange = () => {
            if (checkbox.checked) selectedMedia.add(item.url); else selectedMedia.delete(item.url);
            if (batchConfirm) batchConfirm.hidden = true;
            syncBatchBar();
          };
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
        if (btn.hidden || !primaryMedia || allMedia.length !== 1) row.appendChild(dlBtn);
        card.appendChild(row);
        if (waveBox) card.appendChild(waveBox);
        if (Array.isArray(item.variants) && item.variants.length) {
          const options = document.createElement("details"); options.className = "media-variants";
          const summary = document.createElement("summary");
          summary.textContent = T("其他版本（{n} 项）", { n: item.variants.length });
          options.appendChild(summary);
          for (const variant of item.variants) {
            const alternate = document.createElement("button"); alternate.className = "media-dl secondary";
            alternate.textContent = [T(variant.kind), (variant.ext || "").toUpperCase(), variant.quality || variant.trackTitle || variant.filename || ""].filter(Boolean).join(" · ");
            alternate.onclick = async () => {
              alternate.disabled = true;
              try {
                const r = await chrome.runtime.sendMessage({ type: "downloadMedia", tabId: tab.id, item: variant });
                page.querySelector("#hint").textContent = T(r?.ok ? "已交给闪电全能下载。" : "没能交给闪电全能下载，请确认应用已打开后重试。");
              } catch (_) {
                page.querySelector("#hint").textContent = T("没能交给闪电全能下载，请确认应用已打开后重试。");
              } finally { alternate.disabled = false; }
            };
            options.appendChild(alternate);
          }
          card.appendChild(options);
        }
        results.appendChild(card);
        if (checkbox) rows.push({ ...entry, doDownload });
      });
      if (showBatch) {
        mediaSelectAll.onchange = () => {
          for (const r of rows) {
            r.checkbox.checked = mediaSelectAll.checked;
            if (r.checkbox.checked) selectedMedia.add(r.item.url); else selectedMedia.delete(r.item.url);
          }
          if (batchConfirm) batchConfirm.hidden = true;
          syncBatchBar();
        };
        const submitBatch = async targets => {
          if (submittingMedia) return;
          submittingMedia = true;
          if (batchConfirm) batchConfirm.hidden = true;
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
          submittingMedia = false;
          syncBatchBar();
        };
        mediaDownloadSelected.onclick = async () => {
          const targets = rows.filter(r => r.checkbox.checked);
          if (!targets.length || submittingMedia) return;
          if (targets.length === 1) { await targets[0].doDownload(false); return; }
          if (!batchConfirm || !batchConfirmOK) return;
          batchConfirmText.textContent = T("将下载选中的 {n} 条到同一文件夹。", { n: targets.length });
          batchConfirm.hidden = false;
          batchConfirmOK.onclick = () => submitBatch(targets);
          batchConfirmCancel.onclick = () => { batchConfirm.hidden = true; };
        };
        syncBatchBar();
      }
    };
    const hint = page.querySelector("#hint");
    const setCaptureLabel = () => {
      capture.textContent = capturing ? T("停止检测") : T("开始播放检测");
      capture.classList?.toggle("capture-active", capturing);
      capture.classList?.toggle("capture-prominent", !capturing && btn.hidden);
      if (clearCapture) clearCapture.hidden = !hasRetained;
    };
    const snapshotCapture = async () => {
      const captured = await chrome.runtime.sendMessage({ type: "captureStatus", tabId: tab.id });
      capturing = !!captured?.active;
      const retained = captured?.items || [];
      hasRetained = retained.length > 0;
      if (hasRetained) replaceMedia([...retained].reverse(), true, captured.truncated);
      setCaptureLabel();
      return captured;
    };
    if (clearCapture) clearCapture.onclick = async () => {
      clearCapture.disabled = true;
      try {
        const r = await chrome.runtime.sendMessage({ type: "clearCapture", tabId: tab.id });
        if (!r?.ok) throw new Error();
        hasRetained = false;
        if (latestOrder) replaceMedia([], false, false);
        hint.textContent = T("已清空检测结果。");
      } catch (_) { hint.textContent = T("检测操作失败，请重新打开扩展后重试。"); }
      finally { clearCapture.disabled = false; setCaptureLabel(); }
    };
    try { await snapshotCapture(); } catch (_) { setCaptureLabel(); }
    const isXFeed = (host === "x.com" || host.endsWith(".x.com") || host === "twitter.com" || host.endsWith(".twitter.com")) && !onVideoSite;
    if (hasRetained && capturing && !resultsTruncated) {
      hint.textContent = T("正在检测当前页，最新资源排在最前。");
    } else if (!hasRetained && isXFeed) {
      hint.textContent = T("悬停在任意视频上即可直接下载，或点进帖子详情页下载全部视频。");
    } else if (!hasRetained && !onVideoSite && results.replaceChildren && document.createElement) {
      try {
        const scanned = await chrome.runtime.sendMessage({ type: "scanMedia", tabId: tab.id });
        const mediaItems = scanned?.items || [];
        if (mediaItems.length) {
          replaceMedia(mediaItems, false, scanned.truncated);
          hint.textContent = resultsTruncated ? "" : T("已发现 {n} 条音视频或字幕。", { n: Math.min(mediaItems.length, 100) });
        } else {
          // If the scan was denied, retain the distinction from a successful empty scan.
          hint.textContent = T(scanned?.accessError ? "无法读取当前页面，请检查扩展权限后重试。" : "未检测到音视频");
          // 页面没有音视频时，自动检测本页中的网盘分享、磁力与下载直链，直接呈现一键下载列表
          const linkRes = await chrome.runtime.sendMessage({ type: "scanLinks", tabId: tab.id });
          const linkItems = Array.isArray(linkRes?.items) ? linkRes.items : [];
          if (linkItems.length) {
            const dlBtn = page.querySelector("#dl");
            if (dlBtn) dlBtn.hidden = true;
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
      } catch (_) { hint.textContent = T("无法读取当前页面，请检查扩展权限后重试。"); }
    }
    capture.onclick = async () => {
      capture.disabled = true;
      try {
        if (capturing) {
          const stopped = await chrome.runtime.sendMessage({ type: "stopCapture", tabId: tab.id });
          if (!stopped?.ok) throw new Error();
          capturing = false;
          await snapshotCapture();
          hint.textContent = T(hasRetained ? "已停止检测，结果仍可下载。" : "已停止检测。");
          return;
        }
        const granted = await chrome.permissions.request({ permissions: ["webRequest"] });
        if (!granted) { hint.textContent = T("未授权播放检测，其他下载功能仍可使用。"); return; }
        const started = await chrome.runtime.sendMessage({ type: "startCapture", tabId: tab.id });
        if (!started?.ok) { await chrome.permissions.remove({ permissions: ["webRequest"] }); throw new Error(); }
        capturing = true;
        hint.textContent = T("正在检测当前页。播放想下载的内容后，重新打开扩展即可查看结果。");
      } catch (_) {
        if (capturing) try { await snapshotCapture(); } catch (_) {}
        hint.textContent = T("检测操作失败，请重新打开扩展后重试。");
      } finally { capture.disabled = false; setCaptureLabel(); }
    };
    scan.onclick = async () => {
      scan.disabled = true; scan.textContent = T("正在扫描…"); stopPreview();
      document.body.classList.remove("batch-mode"); document.getElementById("batch-actions").hidden = true;
      try {
        const response = await chrome.runtime.sendMessage({ type: "scanMedia", tabId: tab.id });
        const items = response?.items || [];
        if (response?.accessError && !items.length) {
          hint.textContent = T("无法读取当前页面，请检查扩展权限后重试。");
          return;
        }
        replaceMedia(items, false, response?.truncated);
        hint.textContent = items.length && !response?.truncated
          ? T("已发现 {n} 条音视频或字幕。", { n: Math.min(items.length, 100) })
          : items.length ? "" : T("未检测到音视频");
      } catch (_) { hint.textContent = T("读取页面失败，请刷新页面后重试。"); }
      finally { scan.disabled = false; scan.textContent = T("扫描本页"); setCaptureLabel(); }
    };
  } else if (!onFacebook && !onFeishuDoc && !onHuggingFaceRepo) {
    scan.style.display = "none";
    capture.style.display = "none";
    document.getElementById("capture-note").style.display = "none";
    const batchBtn = document.getElementById("batch");
    if (cloudShare && batchBtn) batchBtn.style.display = "none";
  }
  const handoffSnapshot = await chrome.storage.session?.get(null).catch(() => ({})) || {};
  if (Object.entries(handoffSnapshot).some(([key, value]) => key.startsWith("browser-handoff:") && value?.needsReview)) {
    document.getElementById("handoff-review").hidden = false;
    document.getElementById("handoff-browser").onclick = () => chrome.tabs.create({ url: "chrome://downloads/" }).catch(() => {});
  }
  const box = document.getElementById("takeover");
  const { takeover = true, showVideoButton = true } = await chrome.storage.local.get(["takeover", "showVideoButton"]);
  box.checked = takeover;
  box.onchange = async () => {
    await chrome.storage.local.set({ takeover: box.checked });
    chrome.runtime.sendMessage({ type: "refreshBadge" })?.catch?.(() => {});
  };
  const videoButtonBox = document.getElementById("video-button");
  if (videoButtonBox) {
    videoButtonBox.checked = showVideoButton;
    videoButtonBox.onchange = async () => {
      await chrome.storage.local.set({ showVideoButton: videoButtonBox.checked });
    };
  }
}
main();
