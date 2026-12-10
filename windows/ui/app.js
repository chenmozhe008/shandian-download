// 前端逻辑。不引 React/Vue，直接操作 DOM —— 界面就这么多，上框架的开销大于收益。
//
// 布局对齐 Mac 版 MainView：侧栏分组 + 数量、顶部大速度卡（带速度曲线）、
// 任务行（缩略图 / 片名 / 类型 + 大小 / 进度 / 右侧速度）、底部粘贴框。
// 与 Rust 侧通过 Tauri invoke 通信（tauri.conf.json 里开了 withGlobalTauri）。

const nativeInvoke = window.__TAURI__?.core?.invoke;
const CREATE_COMMANDS = new Set(["add_task", "add_multi", "trash_redownload", "multi_task_redownload", "wechat_confirm"]);
const invoke = nativeInvoke ? (command, args) => !DIALOG && CREATE_COMMANDS.has(command) ? invokeCreatingTask(command, args) : nativeInvoke(command, args) : null;
// 新建框、确认框的独立窗口也跑这份脚本：只让用户填，投任务和排队都回主窗口做
const DIALOG = new URLSearchParams(location.search).has("dialog");
let dialogShown=false;
// 独立窗口不用跟着轮询任务、速度
const setInterval = DIALOG ? () => 0 : window.setInterval.bind(window);

const $ = (id) => document.getElementById(id);
const state = {
  view: "all",
  tasks: [],
  creatingTasks: new Map(),
  transferActions: new Map(),
  trash: [],
  engineRunning: false,
  busy: false,
  settings: null,
  query: "",
  // 速度采样点 [{t: 毫秒时间戳, v: 字节/秒}]，横轴按真时间摆位置
  speedPts: [],
  seenDone: new Set(),
  firstLoad: true,
  selId: null, // 键盘/单击选中的任务行（对齐 Mac 的 selectedID）
  // 多选：Ctrl/⌘ 点选、Shift 范围选。selId 仍表示「键盘焦点锚点」那一条
  selIds: new Set(),
  selAnchor: null,
};

// 所有来源的建任务请求先进入同一份列表，沿用现有行渲染；后端结果到达后原位接替。
let creatingSequence = 0;
function mergeCreatingTasks(tasks) {
  const real = tasks.filter(t => !t.creating);
  const ids = new Set(real.map(t => t.id));
  for (const [key, task] of state.creatingTasks) if (ids.has(task.id)) state.creatingTasks.delete(key);
  return [...state.creatingTasks.values(), ...real];
}
async function invokeCreatingTask(command, args = {}) {
  const key = `creating:${++creatingSequence}`;
  const old = state.tasks.find(t => t.id === args.id) || state.trash.find(t => t.id === args.id);
  let name = args.name || old?.name || old?.title || "新下载";
  if (!args.name && args.url) {
    try { const u = new URL(args.url); name = u.protocol === "magnet:" ? u.searchParams.get("dn") || "磁力下载" : decodeURIComponent(u.pathname.split("/").pop()) || name; } catch {}
  }
  const task = { id:key, creating:true, status:"preparing", name, kind:old?.kind || (args.url ? ndKind(args.url) : ""), created:Date.now(), progress:{downloaded:0,speed:0}, meta:{req:{url:args.url || ""},res:{name,size:0,files:[]}} };
  state.creatingTasks.set(key, task);
  state.tasks = mergeCreatingTasks(state.tasks);
  switchView("all");
  let id = null;
  try {
    const result = await nativeInvoke(command, args);
    id = typeof result === "string" && result ? result : command === "multi_task_redownload" ? args.id : null;
    if (id) task.id = id;
    return result;
  } finally {
    if (!id) state.creatingTasks.delete(key);
    state.tasks = mergeCreatingTasks(state.tasks);
    renderAll();
  }
}

// WebView2 会给文本框弹「保存的信息」（浏览器自动填充），和我们自己的下拉叠在一起。
// 后加的、动态生成的输入框也算上：获得焦点前统一关掉
const NO_AUTOFILL = 'input:not([type]), input[type="text"], input[type="search"], input[type="url"]';
document.querySelectorAll(NO_AUTOFILL).forEach((el) => el.setAttribute("autocomplete", "off"));
document.addEventListener("focusin", (e) => e.target.matches?.(NO_AUTOFILL) && e.target.setAttribute("autocomplete", "off"), true);

// ---------- 分类 / 文案 ----------

// 任务类型 → 资料库分类（Rust 侧按链接推出的 kind 标签）
const CAT_OF = {
  磁力: "movie",
  种子文件: "movie",
  ed2k: "movie",
  视频网站: "video",
  直链: "other",
};

/// 任务属于资料库哪一栏。视频网站任务后端给的 kind 是具体站点名
/// （Bilibili / YouTube / 小红书…），拿它查 CAT_OF 永远查不到，
/// 所以视频这一类按 protocol 认
// 网盘和 PikPak 的下载域名（和 Mac 版 panHosts 一样）
// 筛选里的「云盘」：国内外网盘的直链和 PikPak 云盘离线都算
const CLOUD_HOST = /baidupcs\.com|baidu\.com|quark\.cn|aliyundrive|alipan|123pan|123684|189\.cn|ctyunxs|139\.com|uc\.cn|xunlei\.com|pikpak|dropbox|drive\.google\.com|drive\.usercontent\.google\.com|1drv\.ms|onedrive|sharepoint\.com|mega\.nz/i;
function isCloud(t) {
  if (/^(?:nas:)?(?:pp:|cloud:)/.test(String(t.id))) return true;
  // 多文件任务都来自网盘
  if (String(t.meta?.req?.url || "").startsWith("shandian-multi:")) return true;
  try {
    const u = new URL(t.meta?.req?.url || "");
    return /^https?:$/.test(u.protocol) && CLOUD_HOST.test(u.hostname);
  } catch {
    return false;
  }
}

/// 从视频站页面取到的视频（地址是 CDN）由后端按来源页标上站名，也算视频
// 和后端 videos::site_name 的站名一致
const VIDEO_SITE_KINDS = new Set(["B 站", "YouTube", "抖音", "小红书", "快手", "微博", "西瓜视频", "Vimeo", "X", "新片场", "豆瓣", "微信视频号", "微信公众号"]);
function catOf(t) {
  if (t.protocol === "video" || VIDEO_SITE_KINDS.has(String(t.kind || "").replace(/^NAS · /, ""))) return "video";
  if (isCloud(t)) return "cloud";
  const c = CAT_OF[t.kind];
  if (c) return c;
  return "other";
}

const TITLE = {
  all: "下载中",
  done: "已完成",
  trash: "下载历史",
  movie: "电影",
  video: "视频",
  cloud: "云盘",
  other: "其他文件",
  "local-subtitle": "生成字幕",
  settings: "设置",
};

const STATUS = {
  running: "下载中",
  ready: "等待中",
  wait: "等待中",
  pause: "已暂停",
  done: "已完成",
  error: "出错",
  closed: "已关闭",
};

const ACTIVE = new Set(["running", "wait", "ready"]);

const THUMB_ICON = { 磁力: "#i-bolt", 种子文件: "#i-doc", ed2k: "#i-cloud", 视频网站: "#i-play", 直链: "#i-link" };

// ---------- 格式化 ----------

function bytes(n) {
  if (!n) return "0 B";
  const u = ["B", "KB", "MB", "GB", "TB"];
  let v = n, i = 0;
  while (v >= 1024 && i < u.length - 1) { v /= 1024; i++; }
  return (v >= 100 ? v.toFixed(0) : v >= 10 ? v.toFixed(1) : v.toFixed(2)) + " " + u[i];
}

const speed = (n) => (n < 1024 ? "0 KB/s" : bytes(n) + "/s");

/// 大号速度拆成「数字 + 单位」两段，跟 Mac 版 hero 一样单位小一号
function speedParts(n) {
  if (!n || n < 1024) return ["0", "KB/s"];
  const u = ["KB", "MB", "GB", "TB"];
  let v = n / 1024, i = 0;
  while (v >= 1024 && i < u.length - 1) { v /= 1024; i++; }
  return [v >= 100 ? v.toFixed(0) : v.toFixed(1), u[i] + "/s"];
}

function remaining(sec) {
  if (!isFinite(sec) || sec <= 0) return "";
  const s = Math.round(sec);
  // 快下完时 (total-done)/speed 会算出 0.4 秒这种，四舍五入成「剩余 0 秒」很怪，直接不显示
  if (s < 1) return "";
  if (s < 60) return `剩余 ${s} 秒`;
  if (s < 3600) return `剩余 ${Math.floor(s / 60)} 分钟`;
  if (s >= 30 * 86400) return "遥遥无期"; // 再往上的数字没有意义
  // 一小时以上只说小时：带上分钟或天，数字跳得厉害
  return `剩余 ${Math.round(s / 3600)} 小时`;
}

/// 算剩余时间用的平滑速度：id -> { v, at }。瞬时速度一抖时间就乱跳，尤其是 BT。
/// 显示的速度仍是瞬时值，只有时间用它
const smoothSpeed = {};
function updateSmoothSpeed() {
  const now = performance.now();
  const alive = new Set();
  for (const t of state.tasks) {
    if (t.status !== "running") continue;
    alive.add(t.id);
    const v = t.progress?.speed || 0;
    const s = smoothSpeed[t.id];
    if (!s) {
      if (v > 0) smoothSpeed[t.id] = { v, at: now };
      continue;
    }
    // 时间常数 8 秒，和刷新频率无关
    s.v += (v - s.v) * (1 - Math.exp(-(now - s.at) / 8000));
    s.at = now;
  }
  for (const id of Object.keys(smoothSpeed)) if (!alive.has(id)) delete smoothSpeed[id];
}

/// 全部任务还要多久。按总速度算（空出来的带宽会让给别人，排队的也算进去）和
/// 最慢任务自己要多久（它慢可能是源少，别人下完也快不了）取较长的：宁可说久一点。
/// 大小未知或还没速度的任务算不进去，这时只能说「至少」
function etaAll(tasks) {
  let left = 0, speedSum = 0, slowest = 0, partial = false;
  for (const t of tasks) {
    const total = t.meta?.res?.size || 0;
    const rest = Math.max(0, total - (t.progress?.downloaded || 0));
    const spd = smoothSpeed[t.id]?.v || 0;
    if (!total) partial = true;
    left += rest;
    speedSum += spd;
    if (spd > 0) slowest = Math.max(slowest, rest / spd);
    else if (rest > 0 && t.status === "running") partial = true;
  }
  if (!speedSum || !left) return null;
  return { sec: Math.max(left / speedSum, slowest), partial };
}

function escapeHtml(s) {
  return String(s).replace(/[&<>"]/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;" }[c]));
}

let toastTimer, toastHide;
let inlineToastClose=()=>{};
window.ShFeedback?.track();
/// 把文本送进剪贴板。WebView2 里 navigator.clipboard 有时要额外授权，异步等待还可能丢掉用户手势；
/// 先用同步的 execCommand 真正写系统剪贴板，失败再退回异步 API。
function execCopy(text) {
  const active = document.activeElement;
  const ta = document.createElement("textarea");
  ta.value = text;
  ta.setAttribute("readonly", "");
  ta.style.cssText = "position:fixed;top:0;left:0;width:1px;height:1px;padding:0;border:0;opacity:0;";
  document.body.appendChild(ta);
  let ok = false;
  try {
    ta.focus({ preventScroll: true });
    ta.select();
    ta.setSelectionRange(0, text.length);
    ok = document.execCommand("copy");
  } catch (_) {}
  ta.remove();
  // 复制完把焦点还给原来的输入框（新建框里用户可能正在改名字）
  try { active?.focus?.({ preventScroll: true }); } catch (_) {}
  return ok;
}
async function copyText(text) {
  const t = String(text ?? "");
  if (!t) return false;
  if (execCopy(t)) return true;
  try {
    await invoke("clipboard_write_text", { text:t });
    return true;
  } catch (_) {
    return false;
  }
}

/// 提示条。「已复制」这种一眼看完的很快收走，说明原因的话要留够读的时间；点一下提前关。
/// opts.action = { label, run } 放主操作，opts.dismissLabel 可增加一个只关闭当前提示的按钮
let toastSequence = 0;
function toast(msg, opts = {}) {
  const sequence = ++toastSequence;
  const el = $("toast");
  const text = String(msg);
  inlineToastClose();inlineToastClose=()=>{};
  const feedback=window.ShFeedback,ctx=opts.anchor?feedback?.context(opts.anchor):null;
  const inlineClose=!opts.action && !opts.dismissLabel && feedback?.inline(ctx?.anchor,text);
  if(inlineClose){
    clearTimeout(toastTimer);clearTimeout(toastHide);el.hidden=true;
    inlineToastClose=inlineClose;
    return ()=>{if(sequence===toastSequence)inlineClose()};
  }
  if(feedback)feedback.reset(el);
  el.textContent = "";
  // 长文字自动换行显示全，不再给提示条套悬停提示
  const body = document.createElement("span");
  body.className = "toast-text";
  body.textContent = text;
  el.append(body);
  const close = () => {
    if (sequence !== toastSequence) return;
    clearTimeout(toastTimer); clearTimeout(toastHide);
    el.hidden = true; el.classList.remove("out");
  };
  const addButton = (parent, label, run, secondary = false) => {
    const button = document.createElement("button");
    button.type = "button";
    button.className = secondary ? "toast-act toast-dismiss" : "toast-act";
    button.textContent = label;
    button.onclick = (event) => {
      event.stopPropagation();
      if (sequence !== toastSequence || el.hidden) return;
      close();
      run?.();
    };
    parent.append(button);
  };
  const actions = opts.dismissLabel ? document.createElement("div") : el;
  if (opts.dismissLabel) {
    actions.className = "toast-actions";
    addButton(actions, opts.dismissLabel, null, true);
    el.append(actions);
  }
  if (opts.action) addButton(actions, opts.action.label, opts.action.run);
  const ms = opts.action || opts.dismissLabel || text.length > 40 ? 15000 : text.length > 10 ? 9000 : 3000;
  el.classList.remove("out");
  el.hidden = false;
  // 连续提示时让入场动画重新播一遍：先掐掉再强制回流
  el.style.animation = "none";
  void el.offsetWidth;
  el.style.animation = "";
  if(ctx)feedback.position(el,ctx);
  clearTimeout(toastTimer);
  clearTimeout(toastHide);
  toastTimer = setTimeout(() => {
    el.classList.add("out");
    // 等淡出动画走完再真的藏起来，不然直接消失会很生硬
    toastHide = setTimeout(() => {
      el.hidden = true;
      el.classList.remove("out");
    }, 200);
  }, ms);
  return close;
}
$("toast").addEventListener("click", () => {
  clearTimeout(toastTimer);
  clearTimeout(toastHide);
  $("toast").hidden = true;
});

// ---------- 悬浮说明 ----------

// 设置卡片的解释文字平时不占版面，收在标题旁边的小 i 里（data-tip），鼠标移上去才出。
// 文字短、只做补充说明；真正的配置值（网关地址、密钥那些）仍然留在卡片里让人看得见。
const tipEl = $("tip");
let buttonHoverHints = true;

function isButtonTip(el) {
  return el.dataset.tipKind !== "content" &&
    !el.matches(".task-name, .fd-file-entry, .cf-file .n") &&
    !!el.closest('button, [role="button"], input[type="button"], input[type="submit"], a.ghost, a.primary, .download-empty-sources > li, .subtitle-source-check');
}

function applyButtonHoverHints(value) {
  const enabled = value !== false;
  if (buttonHoverHints !== enabled) hideTip();
  buttonHoverHints = enabled;
  if (state.settings) state.settings.settings.buttonHoverHints = enabled;
  setSwitch("sw-button-hover-hints", enabled);
}

function promoteTitle(el) {
  const value = el.getAttribute("title")?.trim();
  el.removeAttribute("title");
  if (!value) return;
  if (!el.dataset.tip) el.dataset.tip = value;
  if (isButtonTip(el) && !el.hasAttribute("aria-label") && !el.hasAttribute("aria-labelledby") && !el.textContent.trim()) {
    el.setAttribute("aria-label", value);
  }
}
/// 页内卡片提示：钉在被说明的元素上（居中于它下方），不跟鼠标。
/// 跟着指针动的那种，鼠标从按钮左侧滑到右侧时提示会跟着跑，看着像在抖；
/// 钉在按钮上才稳，箭头也指得准。（独立 tip 窗口曾在命令线程建窗导致主界面卡死，已停用。）
/// 有下拉菜单开着时不出悬停提示：菜单已经在眼前，提示只会叠在上面挡内容
function menuOpen() {
  return !!document.querySelector(".ctx-menu:not([hidden]), .select-menu:not([hidden]), .acc-pop:not([hidden])");
}
function showTip(el) {
  const text = el.dataset.tip || "";
  const menu = el.hasAttribute("data-tip-in-menu") ? el.closest(".ctx-menu:not([hidden])") : null;
  if (!text || !tipEl || (!menu && menuOpen()) || (!buttonHoverHints && isButtonTip(el))) return;
  if (el.classList.contains("task-name") && el.scrollWidth <= el.clientWidth) return;
  tipEl.textContent = text;
  tipEl.hidden = false;
  tipEl.classList.remove("tip-up", "tip-menu-left", "tip-menu-right");
  tipEl.style.removeProperty("max-width");
  delete tipEl.dataset.tipOwner;
  const r = el.getBoundingClientRect();
  if (menu) {
    tipEl.dataset.tipOwner = "menu";
    const popup = menu.getBoundingClientRect();
    const gap = 12, margin = 6;
    const roomRight = window.innerWidth - popup.right - gap - margin;
    const roomLeft = popup.left - gap - margin;
    const onRight = roomRight >= tipEl.offsetWidth || roomRight >= roomLeft;
    const room = onRight ? roomRight : roomLeft;
    if (room >= 112) {
      tipEl.style.maxWidth = Math.min(320, room) + "px";
      const middle = r.top + r.height / 2;
      const height = tipEl.offsetHeight;
      const y = Math.min(Math.max(margin, middle - height / 2), window.innerHeight - height - margin);
      tipEl.classList.add(onRight ? "tip-menu-right" : "tip-menu-left");
      tipEl.style.left = Math.round(onRight ? popup.right + gap : popup.left - gap - tipEl.offsetWidth) + "px";
      tipEl.style.top = Math.round(y) + "px";
      tipEl.style.setProperty("--tip-arrow-y", Math.round(Math.max(8, Math.min(height - 8, middle - y))) + "px");
      return;
    }
  }
  const tw = tipEl.offsetWidth;
  const th = tipEl.offsetHeight;
  // 左右别贴边出界
  let x = r.left + r.width / 2 - tw / 2;
  x = Math.min(Math.max(6, x), window.innerWidth - tw - 6);
  // 选项行和来源胶囊的间距较小，提示靠近一点。
  const rowGap = el.closest(".grab-row") ? 8 : 14;
  let y = r.bottom + (el.closest(".download-empty-sources") ? 8 : rowGap);
  const preferAbove = el.dataset.tipSide === "above" && r.top - th >= 16;
  if (preferAbove || y + th > window.innerHeight - 4) {
    y = r.top - th - 10;
    tipEl.classList.add("tip-up");
  }
  tipEl.style.left = `${Math.round(x)}px`;
  tipEl.style.top = `${Math.round(y)}px`;
  // 箭头对准元素中心（卡片被边界挤过之后，箭头得跟着修正）
  const arrowX = Math.round(r.left + r.width / 2 - x);
  tipEl.style.setProperty("--tip-arrow-x", `${arrowX}px`);
}
function hideTip() { if (tipEl) tipEl.hidden = true; }
// 点开菜单时鼠标还停在按钮上，不会再有 mouseover，已经出来的提示要在这里收掉
document.addEventListener("click", () => { if (menuOpen()) hideTip(); });
document.addEventListener("contextmenu", () => setTimeout(() => { if (menuOpen()) hideTip(); }));
document.addEventListener("mouseover", (e) => {
  const title = e.target.closest?.("[title]");
  // Dynamic buttons and task names are added after the initial title migration.
  if (title && (isButtonTip(title) || title.classList.contains("task-name"))) promoteTitle(title);
  const el = e.target.closest?.("[data-tip]");
  if (el) { showTip(el); return; }
  // 元素自带的 title 会由 WebView2 画成白底黑框的系统提示，和这套界面完全不是一回事。
  // 这里把 title 收编成 data-tip：先摘掉 title（不摘原生白框还会弹），再走自己的卡片提示。
  const tt = e.target.closest?.("[title]");
  if (tt) {
    // 文件名、路径说明：正文已经可读，摘掉 title 别再弹一层
    if (tt.classList.contains("set-path") || tt.classList.contains("set-hint")) {
      tt.removeAttribute("title");
      return;
    }
    // 文字没被省略就没必要再弹一层
    if (!tt.closest("button") && tt.scrollWidth <= tt.clientWidth && tt.scrollHeight <= tt.clientHeight + 1) {
      return;
    }
    const text = tt.getAttribute("title");
    if (text && text.trim()) {
      tt.removeAttribute("title");
      tt.dataset.tip = text;
      showTip(tt);
    } else {
      tt.removeAttribute("title");
    }
  }
});
document.addEventListener("mouseout", (e) => {
  if (e.target.closest?.("[data-tip]")) hideTip();
});
// 切视图、滚动、点按钮时收掉，免得提示留在原地
document.addEventListener("click", hideTip);
window.addEventListener("scroll", hideTip, true);

// 启动时把残留的 title 全部收成 data-tip：WebView2 对 title 会画系统白框，
// 和自绘 tip 同时出现（用户反馈设置页里双重提示就是这么来的）。
// 空 title、.set-path（正文已经把路径显示出来了，再弹 tip 是重复）一律只摘掉。
(function migrateTitles() {
  document.querySelectorAll("[title]").forEach((el) => {
    // 路径/说明正文本身就完整可读，悬浮再弹一遍等于双重提示
    if (el.classList.contains("set-path") || el.classList.contains("set-hint")) {
      el.removeAttribute("title");
      return;
    }
    promoteTitle(el);
  });
})();
window.__TAURI__?.event?.listen("button-hover-hints-changed", ({ payload }) => applyButtonHoverHints(payload));

// ---------- 主题 ----------

// Mac 版用 NSColor.adaptive 跟随系统；这里多给一个手动开关（设置 › 外观），
// 三种取值里 system 时才看系统偏好，否则固定用选的那套。
// theme.js 已在首帧应用 Rust 注入的偏好。主窗口负责修改和缓存偏好。
let themePref = window.__sdTheme || "system";

function applyTheme() {
  if (DIALOG) return;
  window.__sdSetTheme(themePref);
  // 记一份到本地：下次启动 head 里的内联脚本靠它决定第一帧的深浅，不然深色用户会先白一下
  try { localStorage.setItem("sd.theme", themePref); } catch (e) {}
  document.querySelectorAll("[data-theme-set]").forEach((b) => {
    b.classList.toggle("on", b.dataset.themeSet === themePref);
  });
  // 标题栏是系统画的，得让 Tauri 一起改，否则手动选深色时会出现白标题栏
  invoke?.("set_app_theme", { theme: themePref }).catch(() => {});
}

function setTheme(v) {
  themePref = v;
  applyTheme();
}

/// 有新版时要不要弹提示（圆点 + 启动 toast）。
/// 发布源尚未接入，自动和手动检查都保持关闭。

/// 进程内启动时刻：启动头几秒任务状态还没稳，别急着显示「连接中」的转圈
const BOOT_AT = performance.now();

// ---------- 速度曲线 ----------

// 内核每 ~400ms 才刷新一次 progress（实测：0/100/200/300ms 同一个数，400ms 才动），
// 所以采样 200ms 刚好，1 秒一次会丢掉一半变化。
const SPARK_TICK = 200;
const SPARK_SPAN = 60000;   // 横轴 1 分钟
const SPARK_KEEP = 65000;   // 多留 5 秒余量给左端淡出

let sparkRaf = 0;      // 逐帧循环句柄
let sparkMaxNow = 1;   // 显示用的纵轴上限，缓慢跟随峰值
let sparkLastAt = 0;   // 上一帧时刻
let sparkIdleAt = 0;   // 所有任务停下的时刻；几秒后整条淡出
let sparkCtx = null;   // canvas 上下文
let sparkColor = "";   // --tint 的实际颜色（canvas 吃不到 CSS 变量）
let sparkTheme = "";   // 上次取色时的主题
let sparkDrawnAt = 0;  // 上一帧真正重绘的时刻（30fps 节流用）

/// 给 rgb(...) 套一个透明度
function withAlpha(color, a) {
  const m = /rgba?\(([^)]+)\)/.exec(color);
  if (!m) return color;
  const n = m[1].split(/[,\s\/]+/).filter(Boolean);
  return `rgba(${n[0]}, ${n[1]}, ${n[2]}, ${a})`;
}

/// 每帧重画。三条规矩：
///   1. 横轴是真时间轴，右端对齐「现在」，整条线连续左移，不是每秒跳一格
///   2. 画过的点数值写死不动——只有最右那个点还在往新值长，别整条一起变形
///   3. 右端 15% 以外渐隐渐细，滚出画面的旧数据自然淡掉
function drawSpark() {
  const cv = $("spark");
  if (!cv) { sparkRaf = 0; return; }
  // 30fps 足够：曲线每秒只左移 15px，30 帧下每帧 0.5px，肉眼看不出来；
  // 60fps 白烧一倍 CPU（实测曲线本身占 11% 单核，砍半后约 5%）
  const tNow = performance.now();
  if (tNow - sparkDrawnAt < 32) {
    sparkRaf = requestAnimationFrame(drawSpark);
    return;
  }
  sparkDrawnAt = tNow;
  const ctx = sparkCtx || (sparkCtx = cv.getContext("2d"));
  const pts = state.speedPts;

  let peak = 0;
  for (let i = 0; i < pts.length; i++) if (pts[i].v > peak) peak = pts[i].v;

  const now = performance.now();
  const active = state.tasks.some((t) => ACTIVE.has(t.status));
  if (active) sparkIdleAt = 0;
  else if (!sparkIdleAt) sparkIdleAt = now;
  const fade = sparkIdleAt ? Math.max(0, 1 - Math.max(0, now - sparkIdleAt - 5000) / 1000) : 1;

  if (!pts.length || peak <= 0 || fade <= 0) {
    cv.style.opacity = "0";
    drawCompactSpark(pts, now, 1, "", 0);
    sparkRaf = 0;
    if (fade <= 0 && pts.length) {
      pts.length = 0;
      sparkIdleAt = 0;
      sparkMaxNow = 1;
    }
    return;
  }
  const op = (0.95 * fade).toFixed(3);
  if (cv.dataset.op !== op) {
    cv.style.opacity = op;
    cv.dataset.op = op;
  }

  const W = Math.max(120, Math.round(cv.clientWidth || 460));
  const H = Math.max(40, Math.round(cv.clientHeight || 96));
  const dpr = Math.min(3, window.devicePixelRatio || 1);
  const pw = Math.round(W * dpr);
  const ph = Math.round(H * dpr);
  if (cv.width !== pw || cv.height !== ph) {
    cv.width = pw;
    cv.height = ph;
  }
  ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
  ctx.clearRect(0, 0, W, H);

  const dt = sparkLastAt ? Math.min(0.2, (now - sparkLastAt) / 1000) : 0.016;
  sparkLastAt = now;

  // 只有最后一个点还在动：从上一个点的高度长到新值，长完就定住
  const head = pts[pts.length - 1];
  if (head.y == null) head.y = pts.length > 1 ? pts[pts.length - 2].v : head.v;
  head.y += (head.v - head.y) * (1 - Math.exp(-9 * dt));

  // 纵轴上限：先把峰值量化到 5% 一档再跟。速度每秒都在 ±2% 地抖，
  // 上限跟着抖就等于整条曲线（连同下面那块渐变）在缩放，看着就是「细微的抖」。
  // 量化之后 5% 以内的波动完全不动它，跨档时才用慢速缓动过去
  const q = Math.max(1, peak * 0.05);
  const target = Math.ceil(peak / q) * q * 1.12;
  const k = target > sparkMaxNow ? 0.5 : 0.35;
  sparkMaxNow += (target - sparkMaxNow) * (1 - Math.exp(-k * dt));
  // 上面的缓动追不上突然的高速：上限不能低于正在画的最高点，不然圆点会冲出画布上缘。
  // 用缓动后的 y，不用目标值，所以这里跟着圆点走，不会一下子跳
  for (let i = 0; i < pts.length; i++) {
    const drawn = (pts[i].y ?? pts[i].v) * 1.03;
    if (drawn > sparkMaxNow) sparkMaxNow = drawn;
  }
  const max = Math.max(sparkMaxNow, 1);

  const drawW = W - 8;
  const xOf = (t) => drawW - ((now - t) / SPARK_SPAN) * drawW;
  const padY = 9;
  const ys = (v) => H - padY - (v / max) * (H - padY * 2);

  const themeKey = document.documentElement.dataset.theme || "";
  if (!sparkColor || sparkTheme !== themeKey) {
    sparkTheme = themeKey;
    sparkColor = getComputedStyle(cv).color;
  }
  const color = sparkColor;
  drawCompactSpark(pts, now, max, color, fade);
  if (!cv.clientWidth) { sparkRaf = requestAnimationFrame(drawSpark); return; }

  // 先攒成一条完整路径（点已全部筛掉左边界外的），再按段上色
  // 从「第一个有速度的点」往前两格起笔：下载开始前那一长串 0 会画成一条贴底的直线，
  // 又长又没意义，左下角那片空白其实都是它
  let begin = 0;
  for (let i = 0; i < pts.length; i++) {
    if (pts[i].v > 0) {
      begin = Math.max(0, i - 2);
      break;
    }
  }

  const xs = [];
  const pm = new Path2D();
  let started = false;
  let px = 0;
  let py = 0;
  let firstX = 0;
  for (let i = begin; i < pts.length; i++) {
    const x = xOf(pts[i].t);
    if (x < -6) continue;
    const y = ys(pts[i].y ?? pts[i].v);
    if (!started) {
      pm.moveTo(x, y);
      firstX = x;
      started = true;
    } else {
      const mx = (px + x) / 2;
      pm.bezierCurveTo(mx, py, mx, y, x, y);
    }
    xs.push({ x, y });
    px = x;
    py = y;
  }
  if (!started) {
    sparkRaf = requestAnimationFrame(drawSpark);
    return;
  }

  paintSpeedTrend(ctx,pm,xs,firstX,W,H,drawW,ys(head.y),color,4);

  sparkRaf = requestAnimationFrame(drawSpark);
}

// 顶栏曲线共用已有采样、纵轴上限和动画循环；隐藏时不绘制。
// Both sizes use the same fill, fade, line profile and endpoint rendering.
function paintSpeedTrend(ctx, pm, xs, firstX, W, H, drawW, headY, color, radius) {
  // 线下面的渐变面：右边界钉在画布上，只有形状在变
  const area = new Path2D(pm);
  // 铺到卡片右边缘，圆点右边没有竖着的切口
  area.lineTo(W, headY);
  area.lineTo(W, H);
  area.lineTo(Math.max(0, firstX), H);
  area.closePath();
  const grad = ctx.createLinearGradient(0, 0, 0, H);
  grad.addColorStop(0, withAlpha(color, 0.2));
  grad.addColorStop(1, withAlpha(color, 0));
  ctx.fillStyle = grad;
  ctx.fill(area);

  // 面的左边界现在是一刀切的竖线，很扎眼。这里用「擦除」把靠近起点的那段擦成透明，
  // 叠在卡片底色上就是自然淡出（直接调 fill 的渐变做不到两个方向同时渐变）
  const gx0 = Math.max(0, firstX);
  const gx1 = gx0 + Math.min(drawW * 0.4, 180);
  const cut = ctx.createLinearGradient(gx0, 0, gx1, 0);
  cut.addColorStop(0, "rgba(0,0,0,1)");
  cut.addColorStop(1, "rgba(0,0,0,0)");
  ctx.save();
  ctx.globalCompositeOperation = "destination-out";
  ctx.fillStyle = cut;
  ctx.fillRect(0, 0, drawW, H);
  ctx.restore();

  // 线：实线只留右端 15%，往左变细变淡（用户要求）。分段描边时半透明的接头会叠出一节一节，
  // 按线长算比例时一个尖峰又会让整条线变样。所以按 x 算，整条线铺成一块带状图形一次填完
  const lineLeft = Math.max(0, firstX);
  const fadeSpan = Math.max(1, (drawW - lineLeft) * 0.85);
  const fadeAt = (x) => {
    const u = Math.min(1, Math.max(0, (x - lineLeft) / fadeSpan));
    return u * u * (3 - 2 * u);
  };
  const line = xs.length ? [xs[0]] : [];
  for (let i = 1; i < xs.length; i++) {
    const a = xs[i - 1];
    const b = xs[i];
    const mx = (a.x + b.x) / 2;
    const steps = Math.min(12, Math.max(2, Math.ceil(Math.hypot(b.x - a.x, b.y - a.y) / 3)));
    for (let s = 1; s <= steps; s++) {
      const u = s / steps;
      const v = 1 - u;
      line.push({
        x: v * v * v * a.x + 3 * v * u * (v + u) * mx + u * u * u * b.x,
        y: (v * v * v + 3 * v * v * u) * a.y + (3 * v * u * u + u * u * u) * b.y,
      });
    }
  }
  if (line.length > 1) {
    const upper = [];
    const lower = [];
    for (let i = 0; i < line.length; i++) {
      const p = line[Math.max(0, i - 1)];
      const n = line[Math.min(line.length - 1, i + 1)];
      const dx = n.x - p.x;
      const dy = n.y - p.y;
      const len = Math.hypot(dx, dy) || 1;
      const t = fadeAt(line[i].x);
      const half = 0.3 + 0.8 * t * t;
      upper.push(line[i].x - (dy / len) * half, line[i].y + (dx / len) * half);
      lower.push(line[i].x + (dy / len) * half, line[i].y - (dx / len) * half);
    }
    ctx.beginPath();
    ctx.moveTo(upper[0], upper[1]);
    for (let i = 2; i < upper.length; i += 2) ctx.lineTo(upper[i], upper[i + 1]);
    for (let i = lower.length - 2; i >= 0; i -= 2) ctx.lineTo(lower[i], lower[i + 1]);
    ctx.closePath();
    const lineGrad = ctx.createLinearGradient(lineLeft, 0, lineLeft + fadeSpan, 0);
    for (let k = 0; k <= 8; k++) {
      const u = k / 8;
      lineGrad.addColorStop(u, withAlpha(color, 0.02 + 0.98 * u * u * (3 - 2 * u)));
    }
    ctx.fillStyle = lineGrad;
    ctx.fill();
  }

  // 末端圆点钉在右边缘：它是「现在」，不该跟着采样点漂
  ctx.beginPath();
  ctx.arc(drawW, headY, radius, 0, Math.PI * 2);
  ctx.fillStyle = color;
  ctx.fill();

}

function drawCompactSpark(pts, now, max, color, fade) {
  const cv = $("top-spark");
  if (!cv || !cv.clientWidth) return;
  const W = cv.clientWidth, H = cv.clientHeight;
  const dpr = Math.min(3, window.devicePixelRatio || 1);
  if (cv.width !== Math.round(W*dpr) || cv.height !== Math.round(H*dpr)) {
    cv.width = Math.round(W*dpr); cv.height = Math.round(H*dpr);
  }
  const ctx = cv.getContext("2d");
  ctx.setTransform(dpr,0,0,dpr,0,0);ctx.clearRect(0,0,W,H);
  if (!fade || !pts.length) return;
  const path=new Path2D(),points=[],drawW=W-4;
  let previous=null,firstX=0;
  for(const point of pts){
    const x=drawW-((now-point.t)/SPARK_SPAN)*drawW;
    if(x < -6)continue;
    const y=H-5-Math.min(1,(point.y ?? point.v)/max)*(H-10);
    if(previous){const mid=(previous.x+x)/2;path.bezierCurveTo(mid,previous.y,mid,y,x,y);}
    else{path.moveTo(x,y);firstX=x;}
    points.push({x,y});previous={x,y};
  }
  if(!previous)return;
  ctx.save();ctx.globalAlpha=fade;
  paintSpeedTrend(ctx,path,points,firstX,W,H,drawW,previous.y,color,2.3);
  ctx.restore();
}

/// 启动逐帧循环（已经在跑就什么都不做）
function ensureSparkLoop() {
  if (!sparkRaf) sparkRaf = requestAnimationFrame(drawSpark);
}

window.addEventListener("resize", () => ensureSparkLoop());

// ---------- 侧栏 ----------

function renderSidebar() {
  const visibleTasks = state.tasks.filter(taskVisibleAfterRemove);
  const t = visibleTasks;
  const isDone = (x) => x.status === "done";
  const cat = (c) => t.filter((x) => catOf(x) === c).length;
  $("c-all").textContent = t.filter((x) => !isDone(x)).length || "";
  $("c-done").textContent = t.filter(isDone).length || "";
  $("c-trash").textContent = state.trash.length || "";
  $("c-movie").textContent = cat("movie") || "";
  $("c-video").textContent = cat("video") || "";
  $("c-cloud").textContent = cat("cloud") || "";
  $("c-other").textContent = cat("other") || "";
}

// ---------- 任务列表 ----------

// ---------- 筛选 ----------
const FILTER_TYPES = [["video", "视频"], ["app", "安装包"], ["image", "图片"], ["audio", "音频"], ["zip", "压缩包"], ["bt", "BT 种子"], ["doc", "文档"], ["other", "其他"]];
const filterState = { sources: new Set(), types: new Set() };
try {
  const f = JSON.parse(localStorage.getItem("sd.filter") || "{}");
  filterState.sources = new Set(f.sources || []);
  filterState.types = new Set(f.types || []);
} catch (_) {}
function typeOfName(name) {
  const ext = (String(name || "").match(/\.([a-z0-9]{1,8})$/i)?.[1] || "").toLowerCase();
  if (/^(mp4|mkv|avi|mov|flv|wmv|webm|m4v|ts|m2ts|rmvb|mpg|mpeg)$/.test(ext)) return "video";
  if (/^(exe|msi|dmg|pkg|apk|deb|rpm|appimage|msix)$/.test(ext)) return "app";
  if (/^(jpg|jpeg|png|gif|webp|bmp|svg|heic|tif|tiff|exr|hdr)$/.test(ext)) return "image";
  if (/^(mp3|flac|wav|aac|m4a|ogg|oga|opus|ape|wma|aif|aiff|amr|ac3|dts|mka|mid|midi)$/.test(ext)) return "audio";
  if (/^(zip|rar|7z|tar|gz|bz2|xz|tgz|iso|cab)$/.test(ext)) return "zip";
  if (/^(pdf|docx?|xlsx?|pptx?|txt|md|epub|csv)$/.test(ext)) return "doc";
  return "other";
}
// 后端按链接标的来源名（netdisk_label），GitHub 不算网盘
const CLOUD_KINDS = new Set(["百度网盘", "夸克网盘", "迅雷云盘", "阿里云盘", "115 网盘", "天翼云盘", "移动云盘", "123 云盘", "UC 网盘", "光鸭云盘", "蓝奏云", "PikPak", "Dropbox", "Google Drive", "OneDrive", "MEGA", "网盘", "云盘离线"]);
function filterHit(id, link, name, isVideo, isTorrent, fileNames, kind) {
  const f = filterState;
  if (f.sources.size) {
    const sid = String(id);
    // 一条任务可以同时属于两个来源：NAS 上下的网盘文件既算 NAS 也算云盘
    const srcs = new Set([sid.startsWith("xl:") ? "thunder" : sid.startsWith("nas:") ? "nas" : "local"]);
    if (/^(?:nas:)?(?:pp:|cloud:)/.test(sid) || String(link || "").startsWith("shandian-multi:") || CLOUD_HOST.test(link || "") || CLOUD_KINDS.has(String(kind || "").replace(/^NAS · /, ""))) srcs.add("cloud");
    if (srcs.has("cloud") && srcs.has("local")) srcs.delete("local");
    if (![...srcs].some((x) => f.sources.has(x))) return false;
  }
  if (f.types.size) {
    if (isTorrent && f.types.has("bt")) return true;
    if (isVideo && f.types.has("video")) return true;
    const names = fileNames?.length ? fileNames : [name];
    if (!names.some((n) => f.types.has(typeOfName(n)))) return false;
  }
  return true;
}
function filterTask(t) {
  return filterHit(t.id, t.meta?.req?.url || "", t.name || t.meta?.res?.name || "", t.protocol === "video" || String(t.id).startsWith("v:"), isBt(t) || /^NAS · (磁力|种子)/.test(t.kind || ""), (t.meta?.res?.files || []).map((x) => x.name), t.kind);
}
function syncFilterBtn() {
  $("filter-btn")?.classList.toggle("on", Object.values(activeTaskFilters()).some(group => group.size));
}
function activeTaskFilters() {
  return state.view === "local-subtitle" ? localSubtitleFilters : filterState;
}
function taskFilterGroup(filters, key, all, items, count) {
  const cell = (value, label) => {
    const checked = value === null ? !filters[key].size : filters[key].has(value);
    const attrs = value === null ? `data-all="${key}"` : `data-k="${key}" data-v="${value}"`;
    return `<label><input type="checkbox" ${attrs}${checked ? " checked" : ""}><span class="filter-t">${escapeHtml(label)}</span><span class="filter-n">${count(key, value)}</span></label>`;
  };
  return `<div class="filter-grid">${cell(null, all)}${items.map(([value, label]) => cell(value, label)).join("")}</div>`;
}
function renderFilterPop() {
  const pop = $("filter-pop");
  const group = (key, all, items, count) => taskFilterGroup(activeTaskFilters(), key, all, items, count);
  const reset = '<div class="filter-foot"><button class="ghost" id="filter-reset">重置</button></div>';
  if (state.view === "local-subtitle") {
    const pool = localSubtitleTasks.filter(localSubtitleSearchHit);
    const count = (key, value) => pool.filter(job => localSubtitleFilterHit(job, key, value)).length;
    const modes = [["unset", "未选语言"], ...Object.keys(LOCAL_SUBTITLE_PAIRS).map(mode => [mode, localSubtitleModeLabel(mode)])];
    pop.innerHTML = `<h4>任务状态</h4>${group("statuses", "全部状态", Object.entries(LOCAL_SUBTITLE_STATES), count)}<h4>字幕语言</h4>${group("modes", "全部语言", modes, count)}${reset}`;
    return;
  }
  const sources = [["local", "本机"], ...($("nav-nas") ? [["nas", "NAS"]] : []), ["cloud", "云盘"], ...(thunderInfo.installed ? [["thunder", "迅雷"]] : [])];
  // 每一项后面标出当前页里有多少条：只勾这一项（另一组的勾选照旧）时能筛出几条
  const pool = state.view === "trash"
    ? state.trash.map((r) => () => filterHit(r.id, r.link || "", r.title || "", /^https?:/i.test(r.link || "") && !/\.[a-z0-9]{2,5}($|\?)/i.test(r.link), /^magnet:|\.torrent/i.test(r.link || ""), [], r.origin))
    : state.tasks.filter(taskVisibleAfterRemove).filter(matches).map((x) => () => filterTask(x));
  const count = (key, v) => {
    const keep = filterState[key];
    filterState[key] = v == null ? new Set() : new Set([v]);
    const n = pool.filter((hit) => hit()).length;
    filterState[key] = keep;
    return n;
  };
  pop.innerHTML = `<h4>文件来源</h4>${group("sources", "全部来源", sources, count)}<h4>文件类型</h4>${group("types", "全部类型", FILTER_TYPES, count)}${reset}`;
}
function applyFilter() {
  const subtitle = state.view === "local-subtitle";
  const filters = Object.entries(activeTaskFilters()).map(([key, values]) => [key, [...values]]);
  try { localStorage.setItem(subtitle ? LOCAL_SUBTITLE_FILTER_KEY : "sd.filter", JSON.stringify(Object.fromEntries(filters))); } catch (_) {}
  syncFilterBtn();
  renderFilterPop();
  if (subtitle) return renderLocalSubtitleTasks();
  $("task-list").__key = "";
  renderTasks();
}
$("filter-btn")?.addEventListener("click", (e) => {
  e.stopPropagation();
  const pop = $("filter-pop");
  if (!pop.hidden) { pop.hidden = true; return; }
  pop.hidden = false; // 先显示再渲染：量名称宽度要有布局
  renderFilterPop();
  const r = $("filter-btn").getBoundingClientRect();
  pop.style.left = `${Math.max(8, Math.min(r.right - pop.offsetWidth, innerWidth - pop.offsetWidth - 8))}px`;
  pop.style.top = `${r.bottom + 8}px`;
});
$("filter-pop")?.addEventListener("change", (e) => {
  const b = e.target;
  const filters = activeTaskFilters();
  if (filters[b.dataset.all]) filters[b.dataset.all].clear();
  else if (filters[b.dataset.k]) {
    if (b.checked) filters[b.dataset.k].add(b.dataset.v);
    else filters[b.dataset.k].delete(b.dataset.v);
  }
  applyFilter();
});
$("filter-pop")?.addEventListener("click", (e) => {
  e.stopPropagation();
  if (e.target.id === "filter-reset") {
    Object.values(activeTaskFilters()).forEach(group => group.clear());
    applyFilter();
  }
});
document.addEventListener("pointerdown", (e) => {
  if (!e.target.closest?.("#filter-pop, #filter-btn") && $("filter-pop")) $("filter-pop").hidden = true;
});
setTimeout(syncFilterBtn);

function matches(t) {
  const v = state.view;
  if (v === "all") return t.status !== "done";
  if (v === "done") return t.status === "done";
  if (v === "trash") return false;
  if (v === "movie" || v === "video" || v === "cloud" || v === "other") {
    // 电影 / 视频 分类页：进行中和已完成一起列（Mac 版也是上面进行中、下面已完成）
    return catOf(t) === v;
  }
  return true;
}

/// 搜索关键字高亮：整段连续匹配（不区分大小写），全部命中处标出
function highlightName(name, q) {
  const text = String(name || "");
  const needle = String(q || "").trim();
  if (!needle) return escapeHtml(text);
  const lower = text.toLowerCase();
  const nlow = needle.toLowerCase();
  let out = "";
  let start = 0;
  let idx;
  while ((idx = lower.indexOf(nlow, start)) !== -1) {
    if (idx > start) out += escapeHtml(text.slice(start, idx));
    out += `<mark class="hl">${escapeHtml(text.slice(idx, idx + needle.length))}</mark>`;
    start = idx + needle.length;
  }
  if (start < text.length) out += escapeHtml(text.slice(start));
  return out;
}

function baiduFileProgress(t) {
  const labels = t.meta?.req?.labels;
  const total = Number(labels?.baiduFilesTotal);
  if (!Number.isSafeInteger(total) || total < 1) return "";
  const done = Math.min(total, Number(labels?.baiduFilesDone) || 0);
  return `已下载 ${done}/${total} 项`;
}

function taskStatusHtml(value, spin) {
  const text = escapeHtml(value);
  if (!spin) return text;
  const spinner = '<span class="spin" aria-hidden="true"></span>';
  return text ? spinner + "<span>" + text + "</span>" : spinner;
}

function updateTaskStatus(el, value, spin) {
  if (!el) return;
  const mode = spin ? "spin" : "text";
  // 状态没变时保留圆环，避免每次轮询重新播放动画。
  if (el.dataset.mode !== mode) {
    el.dataset.mode = mode;
    el.innerHTML = taskStatusHtml(value, spin);
  } else if (spin) {
    let label = el.querySelector(".spin + span");
    if (value && !label) el.append(label = document.createElement("span"));
    if (label && value && label.textContent !== value) label.textContent = value;
    if (label && !value) label.remove();
  } else if (el.textContent !== value) {
    el.textContent = value;
  }
}

function taskKind(t) {
  return (t.kind || "") + (String(t.id).startsWith("xl:") ? " · 迅雷" : "");
}

function rowHtml(t) {
  const v = rowVals(t);
  const q = state.query.trim().toLowerCase();
  const err = t.shandianError || "";
  const paused = t.status === "pause";
  const isErr = t.status === "error";
  const kind = taskKind(t);
  const origin = t.originLabel || kind;
  const ownShare = isOwnBaiduShare(t);
  const browserHelp = xpcMetadataRefused(t);
  const actBtn = t.creating ? "" :
    t.status === "done"
      ? `<button class="circle sm" data-act="redl" title="重新下载"><svg class="ic"><use href="#i-dl-box"/></svg></button>
         <button class="circle sm" data-act="folder" title="在资源管理器里打开"><svg class="ic"><use href="#i-folder"/></svg></button>
         <button class="circle sm" data-act="del" title="删除"><svg class="ic"><use href="#i-trash"/></svg></button>`
      : `<button class="circle sm" data-act="${ownShare ? "openLink" : paused || isErr ? "resume" : "pause"}" title="${ownShare ? "打开原分享" : paused || isErr ? "继续" : "暂停"}">
           <svg class="ic"><use href="#${ownShare ? "i-link" : paused || isErr ? "i-resume" : "i-pause"}"/></svg></button>
         <button class="circle sm" data-act="folder" title="在资源管理器里打开"><svg class="ic"><use href="#i-folder"/></svg></button>
         <button class="circle sm" data-act="del" title="取消下载"><svg class="ic"><use href="#i-x"/></svg></button>`;

  // tabindex 让行能聚焦，↑↓/空格/回车/Delete 这套键盘操作才有着落（对齐 Mac）
  // 原路径找不到文件只说明位置失效，不能断定文件已删除。
  const missing = !!t.missing;
  // 文件没了，这些信息仍然有用：认得出是哪个版本，才好决定要不要重下
  const metaBody = `<span class="res"${v.resText ? "" : ' style="display:none"'}>${escapeHtml(v.resText)}</span>
        <span class="task-subtitles subtitle-controls">${renderSubtitleControls(t, false)}</span>
        <span class="sz">${escapeHtml(v.sizeText)}</span>
        ${v.timeText ? `<span class="tm">${escapeHtml(v.timeText)}</span>` : ""}`;

  return `<div class="task${paused ? " paused" : ""}${isErr ? " err" : ""}${missing ? " missing" : ""}${flashing === t.id ? " flash" : ""}" data-id="${escapeHtml(t.id)}" tabindex="0">
    ${taskThumbHtml(t, v.name, kind)}
    <div class="task-body">
      <div class="task-name" title="${escapeHtml(v.name)}">${highlightName(v.name, q)}</div>
      <div class="task-meta">
        ${origin ? `<span class="kind">${escapeHtml(origin)}</span>` : ""}
        ${metaBody}
        ${hasFileList(t) ? `<button class="files-chip" data-act="files" data-tip="${isBaiduFileTask(t) ? "查看文件下载进度" : "查看和选择里面的文件"}"><span>${escapeHtml(fileChipText(t))}</span><svg viewBox="0 0 12 12" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"><path d="M4.5 2.5 8 6l-3.5 3.5"/></svg></button>` : ""}
        ${t.collectionFiles ? `<span class="gone collection-missing" data-tip="在文件抽屉里查看缺失的子项"${t.collectionMissing ? "" : " hidden"}>${t.collectionMissing} 项缺失</span>` : missing ? `<span class="gone" data-tip="原路径未找到文件，可能已移动、重命名或删除。">文件不在原位置</span>` : ""}
      </div>
    </div>
    <div class="task-tail">
      <div class="task-acts"><span class="task-subtitle-acts">${renderCompletedSubtitleActions(t)}</span>${!t.creating && canPlay(t) ? `<button class="circle sm" data-act="play" title="${t.status === "done" ? "播放" : "边下边播"}"><svg class="ic"><use href="#i-play"/></svg></button>` : ""}${actBtn}</div>
      <div class="task-right${v.mainSpin && !v.mainVal ? " spinning" : ""}"${v.transferPending ? " data-transfer-pending" : ""}${v.subtitleFailed ? " data-subtitle-failed" : ""}>
        <div class="main-val" data-mode="${v.mainSpin ? "spin" : "text"}">${taskStatusHtml(v.mainVal, v.mainSpin)}</div>
        <div class="sub-val" data-mode="${v.subSpin ? "spin" : "text"}"${v.subTip ? ` data-tip="${escapeHtml(v.subTip)}"` : ""}>${taskStatusHtml(v.subVal, v.subSpin)}</div>
      </div>
    </div>
    ${isErr
      ? `<div class="err-line"><span class="err-text">${escapeHtml(browserHelp ? xpcErrorTitle() : errSummary(err))}</span><button class="err-more${browserHelp ? " browser-help" : ""}" data-act="errinfo">${browserHelp ? "查看解决办法" : "详情"}</button></div>`
      : `<div class="bar${v.indet ? " indet" : ""}"><i${v.indet ? "" : ` style="width:${v.pct}%"`}></i></div>`}
  </div>`;
}

/// 列表里只放一句话：friendly_error 把人话写在第一段，后面才是英文原文。
/// 没有人话的原始报错，去掉 yt-dlp 的「[站点] id:」前缀，长了由样式截断，全文在「详情」里
// This is a fallback for a confirmed failure of the built-in extractor. It
// never blocks a pasted link up front, retries a rejected request, or opens a page without a click.
function xpcMetadataRefused(task) {
  if (task?.status !== "error") return false;
  const message = String(task.shandianError || "");
  return (/\[xinpianchang\]/i.test(message) || !!xpcPageUrl(task)) &&
    /unable to download json metadata/i.test(message) && /(?:http error|status)\s*403\b/i.test(message);
}

function xpcPageUrl(task) {
  try {
    const url = new URL(task?.meta?.req?.url || "");
    if (/^https?:$/.test(url.protocol) && !url.username && !url.password && !url.port &&
        ["xinpianchang.com", "www.xinpianchang.com"].includes(url.hostname) && /^\/a[0-9]+\/?$/.test(url.pathname)) {
      return url.href;
    }
  } catch (_) {}
  return "";
}

function xpcErrorTitle() {
  return "站点拒绝了应用内解析（403），可从浏览器网页发起";
}

async function showBrowserExtensionSettings() {
  await switchView("settings");
  const guide = $("extension-install-guide");
  if (guide) guide.open = true;
  $("browser-extension-card")?.scrollIntoView({block:"nearest"});
  const first = ["btn-ext-chrome", "btn-ext-edge", "btn-ext-folder"].map($).find(button => button && !button.hidden);
  first?.focus({preventScroll:true});
}

let xpcHelpDialog = null;
function showXpcDownloadHelp(task) {
  if (xpcHelpDialog) return xpcHelpDialog;
  xpcHelpDialog = (async () => {
    const url = xpcPageUrl(task);
    const status = await invoke("extension_status").catch(() => null);
    const choose = await askChoice({
      title: "新片场拒绝了这次应用内解析（403）",
      desc: !status?.connected
        ? "1. 没有安装或启用扩展？点「安装或检查扩展」，在常用浏览器完成一次安装。\n2. 点「打开原网页」。确认视频在浏览器里可以正常播放，再点网页里的「闪电下载」。"
        : "1. 点「打开原网页」，确认视频在浏览器里能正常播放。\n2. 点网页里的「闪电下载」。如果看不到按钮，请检查扩展是否在当前浏览器启用。",
      buttons: [
        { label: "复制报错", value: "copy" },
        { label: "安装或检查扩展", value: "setup", primary: !status?.connected || !url },
        ...(url ? [{ label: "打开原网页", value: "open", primary: !!status?.connected }] : []),
      ],
    });
    if (choose === "setup") await showBrowserExtensionSettings();
    if (choose === "open" && url) await invoke("open_url", {url}).catch(error => toast(String(error)));
    if (choose === "copy") toast((await copyText(task.shandianError)) ? "已复制报错" : "复制失败");
  })().finally(() => { xpcHelpDialog = null; });
  return xpcHelpDialog;
}

let seenXpcParseFailures = null;
let lastXpcHelpToast = -Infinity;
function notifyXpcParseFailures(tasks) {
  const failures = tasks.filter(xpcMetadataRefused);
  const fresh = seenXpcParseFailures ? failures.filter(task => !seenXpcParseFailures.has(task.id)) : [];
  seenXpcParseFailures = new Set(failures.map(task => task.id));
  // Skip historical failures at startup. Each affected card keeps its own help
  // button, but multiple failures do not stack modal dialogs.
  if (!fresh.length || Date.now() - lastXpcHelpToast < 12_000) return;
  lastXpcHelpToast = Date.now();
  const close = toast(
    fresh.length > 1 ? `有 ${fresh.length} 条新片场任务解析失败，可从浏览器网页发起。` : "新片场解析被拒（403），可从浏览器网页发起。",
    { action: { label: "查看解决办法", run: () => {
      close();
      void showXpcDownloadHelp(fresh[0]).catch(error => toast(String(error)));
    }}}
  );
}

function errSummary(err) {
  const first = String(err || "").split("\n").map((s) => s.trim()).find(Boolean) || "下载失败";
  return first.replace(/^\[[^\]]+\]\s*[^\s:]*:\s*/, "");
}

/// 下载时间（created 是毫秒时间戳）：「M-D HH:mm」，两位补零，本地时区
function fmtTime(ms) {
  if (!ms) return "";
  const d = new Date(ms);
  const p = (n) => String(n).padStart(2, "0");
  return `${p(d.getMonth() + 1)}-${p(d.getDate())} ${p(d.getHours())}:${p(d.getMinutes())}`;
}

/// 每条任务显示过的最高进度：id -> { pct, done }
const barHigh = {};

/// 一行里会随进度变的数值。rowHtml 和就地更新共用，避免两处逻辑漂。
function subtitleState(t) {
  const note = String(t.subNote || t.shandianError || "");
  const known = t.subtitleState || "";
  if (t.status !== "done") return { label: "", tip: "", checked: false };
  if (/字幕/.test(t.stage || "")) return { label: "字幕获取中", tip: "正在检查并获取可用字幕", checked: true };
  if (known === "available") return { label: t.subs ? "" : "有字幕", tip: "已获取字幕", checked: true };
  if (!t.subs && note === "没有所选语言的字幕") return { label: "无所选语言", tip: note, checked: true };
  const none = !t.subs && (known === "none" || /^(?:这个视频)?没有(?:可用)?的?字幕[。！!]?$/u.test(note) || note === "无字幕");
  if (none) return { label: "无字幕", tip: "已检查，未找到可用字幕；可重查字幕", checked: true };
  if (known === "failed" || /字幕/.test(note)) return { label: t.subs ? "字幕未完整" : "字幕获取失败", tip: note.replace(/再点补字幕/g, "再点获取字幕") || "已检查但获取失败，请重试", checked: true };
  return { label: "", tip: t.subs ? "已获取字幕" : "", checked: !!t.subs };
}

function rowVals(t) {
  if (t.creating) return { pct:0, indet:true, name:t.name, subsText:"", mainVal:"", mainSpin:true, subSpin:false, subVal:"正在准备", subTip:"", sizeText:"", timeText:fmtTime(t.created), resText:"" };
  const total = t.meta?.res?.size || 0;
  const done = t.progress?.downloaded || 0;
  const run = t.status === "running";
  const collection = !!t.collectionFiles;
  const ratio = collection ? t.collectionProgress || 0 : total ? done / total : 0;
  // 进度只往前走：后端的总量已经是「所有轨之和」，但预计值仍可能小幅修正，
  // 不能让条子跟着来回抖。滚动条只留给「从开始到现在都不知道总量」这一种情况。
  const sizeUnknown = !total;
  const seen = barHigh[t.id];
  const checking = t.shandianVerification === "checking";
  const baiduCheck = checking && isBaiduFileTask(t) ? Number(t.meta?.req?.labels?.baiduCheckPercent || 0) : null;
  const checkFailed = t.shandianVerification === "failed";
  const lastBit = !!lastPiece[t.id]?.waiting;
  const stall = lastBit ? null : stallOf(t);
  // 已下字节腰斩说明任务从头来过了（重试、换后缀重跑），这时才清零。校验时内核报的是核对进度，不算
  // BT 刚恢复时内核会短暂报 0（还没连上种子信息），那不是从头来过，进度条不能清空
  if (seen && !checking && done < seen.done * 0.5 && !(isBt(t) && done === 0)) delete barHigh[t.id];
  const high = collection ? 0 : barHigh[t.id]?.pct || 0;
  const waitingTransfer = run && t.meta?.req?.labels?.baiduWaitingTransfer === "true";
  const indet = run && (waitingTransfer || (sizeUnknown && !high && !collection));
  const pct = baiduCheck !== null ? baiduCheck : t.status === "done" ? 100 : waitingTransfer ? 0 : Math.max(high, Math.min(99, ratio * 100));
  if (!collection && t.status !== "done" && pct > 0 && !checking) barHigh[t.id] = { pct, done };
  const spd = run ? t.progress?.speed || 0 : 0;
  const etaSpd = smoothSpeed[t.id]?.v || spd;
  const eta = total && etaSpd ? remaining((total - done) / etaSpd) : "";
  const name = t.name || t.meta?.res?.name || "解析中…";
  const err = t.shandianError || "";
  const paused = t.status === "pause";
  const isErr = t.status === "error";

  const subtitle = t.status === "done"
    ? pendingSubtitleExports.has(t.id)
      ? {label:localSubtitleStageWaiting(pendingSubtitleExports.get(t.id)) ? "等待导出" : "正在导出",detail:pendingSubtitleExports.get(t.id)}
      : subtitleTaskProgress(t)
    : null;
  const subtitleResult = t.status === "done" && !subtitle ? subtitleTaskResult(t) : null;
  let mainVal = STATUS[t.status] || t.status;
  let subVal = "";
  let subTip = "";
  if (run) {
    // 合并、处理字幕时没有速度可报，直接说在干什么（否则看着像卡死）
    mainVal = t.stage || (spd ? speed(spd) : "连接中");
    subVal = t.stage ? "" : eta || (pct ? `${Math.round(pct)}%` : "");
    if (checking) {
      mainVal = baiduCheck !== null ? t.stage : "正在校验";
      subVal = baiduCheck !== null ? String(baiduCheck) + "%" : pct ? `${Math.round(pct)}%` : "";
    } else if (checkFailed) {
      mainVal = "校验失败";
      subVal = "右键可重查字幕";
    } else if (lastBit) {
      // 只差一点、进度又不动时别写「连接中」，照实说（Mac 11-01 用户反馈：卡住不动）
      mainVal = "收尾中";
      subVal = "漏了最后一小块，正在补";
    } else if (stall) {
      mainVal = stall.main;
      subVal = stall.sub;
    }
  } else if (isErr) {
    // 原因在下面的报错行，这里不再说一遍
    mainVal = "出错";
  } else if (t.status === "done") {
    mainVal = subtitle?.label || subtitleResult?.label || "已完成";
    if (subtitle) subVal = subtitle.detail;
    else if (subtitleResult?.error) subTip = subVal = subtitleResult.error;
    else if (t.collectionPolishBusy) subVal = `正在处理 ${t.collectionPolishBusy} 集字幕`;
    else if (t.collectionPolishFailed) subVal = `${t.collectionPolishFailed} 集字幕处理失败`;
    else if (t.collectionPolished) subVal = `${t.collectionPolished} 集字幕已处理`;
    else if (t.stage && !t.stage.includes("字幕")) subVal = t.stage;
    else
    // 文件已存在被 yt-dlp 跳过时要显示出来，否则像「秒下完成」
    if (err.includes("已跳过")) subVal = "文件已存在，已跳过";
  } else if (paused) {
    mainVal = "已暂停";
    subVal = pct ? `${Math.round(pct)}%` : "";
  } else if (t.collectionSubtitlePending) {
    subVal = `处理字幕 ${t.collectionSubtitlePending} 项`;
  } else if (total || collection) {
    subVal = `${Math.round(pct)}%`;
  }
  // 「连接中」不摆文字了，换 .spin 转圈：激活中的行（running/wait/ready）还没速度就转，
  // 非激活行照旧走上面的文字。只在速度 0↔非 0 之间来回变，所以别塞进结构 key，
  // updateRow 就地换节点就行
  // 启动头 3 秒内核还在恢复任务、速度还没测出来，这时别转圈——那几秒的「连接中」
  // 只是启动过程，用户看到的就是「一打开就在转」（旧版本刷新慢，没那么显眼）
  const settled = performance.now() - BOOT_AT > 3000;
  const connecting = !spd && !t.stage && !checking && !checkFailed && !lastBit && !stall && t.status !== "wait" && ACTIVE.has(t.status) && settled;
  const pending = state.transferActions.get(t.id);
  const mainSpin = pending ? pending.loading : !!subtitle || connecting;
  if (pending) {
    mainVal = pending.label;
    subVal = pct ? `${Math.round(pct)}%` : "";
  } else if (connecting) mainVal = "";
  const subSpin = t.status === "done" && isBaiduFileTask(t) && subVal === "正在校验本地文件…";
  // timeText 只在重建行时用（updateRow 不碰它）：created 不会变，放这儿不会让结构 key 抖
  // resText 是分辨率小字（契约：t.resolution，可能没有），下载中可能从空补上，updateRow 会跟着刷
  // 已完成时 done == total，写成「123 MB / 123 MB」等于同一个数报两遍，
  // 右边状态区还报第三遍——只留一个数
  // 总量不可信时只报已下：写成「284 MB / 1.21 MB」纯属给用户添乱
  const sizeText = t.status === "done"
    ? bytes(total || done)
    : `${bytes(done || (isBt(t) && barHigh[t.id]?.done) || 0)}${total && !sizeUnknown ? " / " + bytes(total) : ""}`;
  return { pct, indet, name, subsText: t.subs && subtitleState(t).label ? `${t.subs} · ${subtitleState(t).label}` : t.subs || subtitleState(t).label, mainVal, mainSpin, subSpin, subVal, subTip, transferPending: !!pending, subtitleFailed: !!subtitleResult?.error, sizeText, timeText: fmtTime(t.created), resText: t.resolution || "" };
}

/// 缩略图缓存：id -> data URI。
const thumbs = {};
/// 第一次要封面的记录：id -> { at, wasDone, retried, pending }。
/// 任务对象每次 list_tasks 都是新造的，记号得放这儿才不会每秒被冲掉。
/// YouTube 这类要等文件下完才截得到帧，第一次空手而归不算完，后面再补一次。
const thumbTried = {};

/// 封面画成元素自己的背景，底部压暗也是同一层：整张图只被圆角裁一次。
/// 以前是 overflow:hidden 里放 <img> 再叠一层渐变，每层各裁一次，弧线上的半透明像素
/// 叠出一圈残留。这样写外观不变（渐变的范围和深浅都和原来一样）。
function coverHtml(src) {
  return `<div class="thumb has-img" style="background-image:linear-gradient(transparent 40%,rgba(0,0,0,.55)),url('${src}')"></div>`;
}

function thumbHtml(id, name, kind, fallbackIcon) {
  const src = typeOfName(name) === "audio" ? null : thumbs[id];
  if (src) {
    // 有封面就只放封面：名字压在图上要垫一层半透明底才看得清，
    // 那层底在深色封面上一片发灰，很难看。名字在右边正文里本来就有。
    return coverHtml(src);
  }
  // 视频网站任务的 kind 是站点名（YouTube／哔哩哔哩…），不在 THUMB_ICON 里，
  // 原来一律掉到「文件」图标——明明是视频却顶着个文档。用 id 的 v: 前缀兜住。
  const icon = fallbackIcon || iconOfFile(name, kind) || THUMB_ICON[kind] || (String(id).startsWith("v:") || VIDEO_SITE_KINDS.has(kind) ? "#i-play" : "#i-doc");
  return `<div class="thumb"><svg class="ic"><use href="${icon}"/></svg><span class="thumb-text">${escapeHtml(name)}</span></div>`;
}

function taskThumbHtml(task, name, kind = task.kind) {
  const id = task.collectionFiles ? collectionCoverId(task) || task.id : task.id;
  const baiduBatch = isBaiduFileTask(task) && hasFileList(task);
  if (baiduBatch && thumbs[id]) return coverHtml(thumbs[id]);
  const isCollection = baiduBatch || task.collectionFiles || isGroup(task.id) || String(task.meta?.req?.url || "").startsWith("shandian-multi:");
  return thumbHtml(id, name, kind, isCollection ? "#i-collection" : undefined);
}

function collectionCoverId(task) {
  const covers = task.collectionFiles.filter(file => thumbs[file.taskId]);
  return (covers.find(file => !thumbIsFrame[file.taskId]) || covers[0])?.taskId;
}

function episodeCoverHtml(id) {
  const src = thumbs[id];
  return `<span class="fd-episode-cover" data-episode-cover="${escapeHtml(id || "")}">${src ? `<img src="${escapeHtml(src)}" alt="" loading="lazy">` : '<svg class="ic" aria-hidden="true"><use href="#i-play"/></svg>'}</span>`;
}

function baiduDrawerCover(id, file) {
  return isBaiduFileTask({ id }) && file.status === "done" && !file.missing && typeOfName(file.name) === "video"
    ? `${id}:${encodeURIComponent(file.name)}` : "";
}

function visibleDrawerFiles(files) {
  const scroll = $("files-scroll");
  const height = $("files-list").firstElementChild?.offsetHeight || 40;
  const start = Math.floor(scroll.scrollTop / height);
  const end = Math.ceil((scroll.scrollTop + scroll.clientHeight) / height) + 1;
  return files.slice(start, end);
}

function collectionThumbTargets() {
  const targets = new Map();
  const raw = new Map(rawTasks.map(task => [task.id, task]));
  for (const task of state.tasks) {
    if (!task.collectionFiles) {
      targets.set(task.id, task);
      if (isBaiduFileTask(task) && task.id === filesPanelId && task.status === "done") {
        for (const file of visibleDrawerFiles(filesList)) {
          const id = baiduDrawerCover(task.id, file);
          if (id) targets.set(id, { id, name: file.name, status: "done" });
        }
      }
      continue;
    }
    const files = task.collectionFiles;
    const available = files.filter(file => raw.has(file.taskId) && !file.missing && file.fileState !== "offline");
    // Keep a group's first artwork request in the same queue as individual covers.
    const cover = available.find(file => thumbs[file.taskId] && !thumbIsFrame[file.taskId])
      || available.find(file => !thumbTried[file.taskId]) || available[0];
    if (cover) targets.set(cover.taskId, raw.get(cover.taskId));
    if (task.id !== filesPanelId) continue;
    for (const file of visibleDrawerFiles(files)) {
      if (raw.has(file.taskId) && !file.missing && file.fileState !== "offline") {
        targets.set(file.taskId, raw.get(file.taskId));
      }
    }
  }
  return targets.values();
}

/// 直链按文件类型显示图标；磁力、种子、视频站保留原来的
function iconOfFile(name, kind) {
  // 文件格式优先：Pixabay、爱给等素材来源同样显示音频图标。
  if (typeOfName(name) === "audio") return "#i-music";
  if (kind && kind !== "直链" && !String(kind).endsWith("· 直链") && !/网盘|云盘|蓝奏云|PikPak|GitHub|Gitee|Dropbox|Google Drive|OneDrive|MEGA/.test(kind)) return null;
  const ext = (String(name || "").match(/\.([a-z0-9]{1,8})$/i)?.[1] || "").toLowerCase();
  if (/^(zip|rar|7z|tar|gz|bz2|xz|tgz|iso|cab)$/.test(ext)) return "#i-zip";
  if (/^(exe|msi|dmg|pkg|apk|deb|rpm|appimage|msix)$/.test(ext)) return "#i-app";
  if (/^(mp3|flac|wav|aac|m4a|ogg|opus|ape|wma)$/.test(ext)) return "#i-music";
  if (/^(jpg|jpeg|png|gif|webp|bmp|svg|heic|tif|tiff|exr|hdr)$/.test(ext)) return "#i-image";
  if (/^(mp4|mkv|avi|mov|flv|wmv|webm|m4v|ts|rmvb|mpg|mpeg)$/.test(ext)) return "#i-play";
  return "#i-doc";
}

/// 已经按片名查过海报的任务
const posterTried = new Set();

/// 显示的是截帧替补的任务：还要继续要原封面
const thumbIsFrame = {};

function showThumb(t, r) {
  thumbs[t.id] = r.src;
  thumbIsFrame[t.id] = !r.cover;
  const row = document.querySelector(`.task[data-id="${cssEscape(t.id)}"] .thumb`);
  if (row) row.outerHTML = taskThumbHtml(t, t.name || "");
  const episode = $("files-list")?.querySelector(`[data-episode-cover="${cssEscape(t.id)}"]`);
  if (episode) episode.outerHTML = episodeCoverHtml(t.id);
  for (const group of state.tasks) {
    if (!group.collectionFiles || collectionCoverId(group) !== t.id) continue;
    const parent = document.querySelector(`.task[data-id="${cssEscape(group.id)}"] .thumb`);
    if (parent) parent.outerHTML = taskThumbHtml(group, group.name || "");
  }
}

/// 后台慢慢补图：回来了再重画那一行，不整表重排。
/// 第一次没拿到的，等任务下完再补拉一次；第一次要的时候就已经「已完成」
/// （文件可能还在合并）的，等 30 秒再补一次。各补一次就认了，不每秒重试。
async function fillThumbs() {
  if (!invoke) return;
  for (const t of collectionThumbTargets()) {
    if (t.creating) continue;
    if (isBaiduFileTask(t) ? t.status !== "done" || t.missing
      : typeOfName(t.name || t.meta?.opts?.name || t.meta?.res?.name) === "audio") continue;
    // 种子下完再要一次：开始时只能查豆瓣，自带的海报要下完才拿得到
    if (thumbs[t.id] && !thumbIsFrame[t.id] && t.status === "done" && posterTried.has(t.id)) {
      posterTried.delete(t.id);
      invoke("thumb_get", { id: t.id, allowFrame: false })
        .then((r) => { if (r) showThumb(t, r); })
        .catch(() => {});
      continue;
    }
    if (thumbs[t.id] && !thumbIsFrame[t.id]) continue; // 已经有原封面了
    let tr = thumbTried[t.id];
    const fromSite = /^(v:|nas:v-)/.test(String(t.id));
    if (tr) {
      if (tr.pending) continue; // 上一次还没回来
      // 暂停后继续：yt-dlp 会重新报封面地址，回到快速重试
      if (t.status === "running" && tr.lastStatus !== "running") tr.tries = 0;
      tr.lastStatus = t.status;
      if (fromSite && t.status !== "done") {
        // 视频站的封面图是另外去抓的（几百毫秒到几秒），下载中第一次空手很正常。
        // 头半分钟每轮都要（解析页面就这么久），之后放慢，下载没结束就一直有机会出图
        if (Date.now() - tr.at < ((tr.tries || 0) < 40 ? 700 : 5000)) continue;
      } else if (fromSite) {
        // 下完了还是原封面没到（代理没开、站点抽风）：每分钟再要一次，到了就把截帧换掉
        const n = tr.upgrades || 0;
        if (n >= 10 || (n > 0 && Date.now() - tr.at < 60000)) continue;
        tr.upgrades = n + 1;
      } else if (tr.retried) {
        continue; // 非视频站，或者已经补过一轮
      } else {
        // 下载中第一次空手的，看到「已完成」就补；当时就已完成的状态不会再变，等 30 秒补
        const ready = tr.wasDone ? Date.now() - tr.at > 30000 : t.status === "done";
        if (!ready) continue;
        tr.retried = true;
      }
    } else {
      const done = t.status === "done";
      const total = t.meta?.res?.size || 0;
      const pct = total ? (t.progress?.downloaded || 0) / total : 1;
      // 下载中的文件头常还没写到，截帧大概率是黑屏或失败；下到 8% 或已完成再要
      // 视频站的封面是站点给的图，不用等文件，开始下就能要
      if (!fromSite && !done && pct < 0.08) {
        // 磁力／种子的海报按片名查，解析出资源名就能要，同样不用等文件（只查一次）
        if (["磁力", "种子文件"].includes(t.kind) && t.meta?.res?.name && !posterTried.has(t.id)) {
          posterTried.add(t.id);
          invoke("thumb_get", { id: t.id, allowFrame: false })
            .then((r) => { if (r) showThumb(t, r); })
            .catch(() => {});
        }
        continue;
      }
      tr = thumbTried[t.id] = { at: Date.now(), wasDone: done, retried: false, tries: 0 };
    }
    tr.at = Date.now();
    tr.tries = (tr.tries || 0) + 1;
    tr.pending = true;
    invoke("thumb_get", { id: t.id, allowFrame: true })
      .then((r) => {
        tr.pending = false;
        if (r) showThumb(t, r); // 这次也没拿到：靠上面的补拉规则再试一次
      })
      .catch(() => { tr.pending = false; });
  }
}

function cssEscape(s) {
  return String(s).replace(/["\\]/g, "\\$&");
}

/// 工具栏筛选按钮左侧显示匹配项数；不占用搜索框
function setSearchCount(n) {
  const el = $("search-count");
  if (!el) return;
  el.hidden = n == null;
  el.textContent = n == null ? "" : `${n} 项匹配`;
}

function downloadEmptyMarkup(watchClipboard) {
  const linkHint = watchClipboard
    ? "复制链接自动检测"
    : "复制链接后按 Ctrl+N 新建下载";
  return `<section class="download-empty" aria-labelledby="download-empty-title">
  <svg class="download-empty-outline" aria-hidden="true" focusable="false"><rect x="0.6" y="0.6" rx="21.4"/></svg>
  <svg class="download-empty-glyph" aria-hidden="true" viewBox="0 0 424 680"><use href="#i-bolt"/></svg>
  <h2 id="download-empty-title">开始下载</h2>
  <p class="download-empty-hint">网页闪电按钮 · 扩展侦测 · ${linkHint} · 拖入种子</p>
  <ul class="download-empty-sources" aria-label="下载来源与入口">
    <li>直链</li>
    <li data-tip="下载不动时，右键任务优先选「交给迅雷」，也可用「交给云盘」离线下载。">磁力</li>
    <li data-tip="下载不动时，右键任务优先选「交给迅雷」，也可用「交给云盘」离线下载。">种子</li>
    <li data-tip="支持合集选集和可用字幕">哔哩哔哩</li>
    <li lang="en" data-tip="支持合集选集和可用字幕">YouTube</li>
    <li lang="en">Vimeo</li><li lang="en">Facebook</li><li lang="en">Instagram</li><li lang="en">X</li><li>抖音</li>
    <li>小红书</li><li data-tip="在微信视频号点分享按钮，再选择复制链接">微信视频号</li><li>快手</li><li>微博</li><li>新片场</li>
    <li lang="en">GitHub</li><li lang="en">Hugging Face</li>
    <li data-tip="支持百度网盘、夸克、阿里云盘、UC、123 云盘、迅雷、光鸭、天翼、移动。各网盘支持的操作及下载能力有差异，可查看网页内的「闪电下载」或扩展里的选文件入口，随时可能发生变化，不保证稳定性，部分网盘速度受会员影响。">网盘</li>
    <li data-tip="关联 PikPak 后可离线中转">PikPak 离线</li>
    <li>网页音视频</li><li lang="en">Pixabay</li><li>爱给</li>
    <li data-tip="通过扩展查找网页提供的 VTT、SRT 等字幕文件">字幕文件</li>
    <li>轻雀文档</li><li>飞书文档</li><li lang="en">ed2k</li>
  </ul>
</section>`;
}

function renderTasks() {
  if (rowDragging || state.view === "local-subtitle") return;
  const box = $("task-list");
  const q = state.query.trim().toLowerCase();

  // 下载历史：单独一套行（标题/类型/大小/移除时间/文件状态 + 重新下载/打开/删除记录）
  if (state.view === "trash") {
    renderTrash(box, q);
    return;
  }

  let list = state.tasks.filter(taskVisibleAfterRemove).filter(matches).filter(filterTask);
  // 过滤用的显示名要和 rowHtml / 高亮一致：t.name 可能为空，标题在 meta.res.name
  if (q) {
    list = list.filter((t) => {
      const n = (t.name || t.meta?.res?.name || "").toLowerCase();
      return n.includes(q);
    });
  }
  setSearchCount(q ? list.length : null);

  // 分类页里进行中在前、已完成在后，和 Mac 版资料库页一致
  // 进行中在前，按拖出来的顺序；已完成按顶部选的排序，默认新下完的在最上面
  const cmpDone = doneComparer();
  syncCloudSpots();
  const rank = queueRank();
  const rankOf = (t) => rank.get(t.id) ?? Infinity;
  list.sort((a, b) => {
    const da = a.status === "done", db = b.status === "done";
    if (da !== db) return Number(da) - Number(db);
    if (da) return cmpDone(a, b);
    const ra = rankOf(a), rb = rankOf(b);
    return ra === rb ? 0 : ra - rb;
  });

  $("sec-title").textContent = state.view === "done" ? "已完成" : "进行中";
  // 空状态时不显示「进行中」这个小标题，和 Mac 版一致
  $("sec-title").parentElement.hidden = list.length === 0;
  // 空状态要在速度卡下方的剩余高度里垂直居中，靠 .scroll-empty 把列表区拉满
  box.closest(".scroll")?.classList.toggle("scroll-empty", list.length === 0);
  // 大速度卡片只在正在下载页显示，其它页面在标题旁显示紧凑速度。
  const filtered = filterState.sources.size || filterState.types.size;
  const downloadEmpty = !list.length && state.view === "all" && !q && !filtered;
  $("hero").hidden = downloadEmpty || (state.view !== "all");
  syncSpeedVisibility(state.tasks.some(t=>ACTIVE.has(t.status)));

  if (!list.length) {
    if (downloadEmpty) {
      const watchClipboard = !!state.settings?.settings?.watchClipboard;
      const emptyKey = watchClipboard ? "download-empty-clipboard" : "download-empty-manual";
      if (box.__key !== emptyKey) box.innerHTML = downloadEmptyMarkup(watchClipboard);
      box.__key = emptyKey;
      syncVisibleSelection();
      return;
    }
    const text =
      state.view === "done" ? ["还没有下完的东西", "下完之后会归到这里"]
      : q ? ["没有匹配的任务", "换个关键词试试"]
      : state.view === "all" && filtered ? ["没有符合筛选条件的任务", "可在筛选菜单中调整条件"]
      : ["粘贴链接开始下载", "磁力、种子、ed2k、直链都行"];
    box.innerHTML = `<div class="empty">
      <span class="glyph"><svg viewBox="0 0 424 680"><use href="#i-bolt"/></svg></span>
      <b>${text[0]}</b><small>${text[1]}</small>
    </div>`;
    box.__key = "";
    syncVisibleSelection();
    return;
  }
  // 结构（id/状态/名字/按钮组合）没变就只更新数值，不重建 DOM。
  // 之前每秒 innerHTML 重画一遍，hover 显现的按钮和角标跟着反复重置，
  // 鼠标停在行上就一直闪（用户反馈）。
  // key 必须含搜索词：命中同一批任务时只换关键字，name 不变，不重排就改不掉高亮
  const key =
    q + "|" +
    list.map((t) => `${t.id}|${t.status}|${t.name || ""}|${canPlay(t) ? 1 : 0}|${t.missing ? 1 : 0}|${hasFileList(t) ? 1 : 0}`).join(";");
  if (box.__key === key && box.children.length === list.length) {
    list.forEach((t, i) => updateRow(box.children[i], t));
    return;
  }
  // 重建会把焦点和选中态一起冲掉，先记下焦点在哪行，画完接回去，不然键盘用着用着就失焦
  const focusId = document.activeElement?.closest?.("#task-list .task")?.dataset.id;
  box.innerHTML = list.map(rowHtml).join("");
  box.__key = key;
  syncVisibleSelection();
  if (focusId) box.querySelector(`.task[data-id="${cssEscape(focusId)}"]`)?.focus();
}

// ---------- 排序 ----------

const SORTS = [
  { key: "time", label: "时间", dir: -1 },
  { key: "name", label: "名称", dir: 1 },
  { key: "size", label: "大小", dir: -1 },
  { key: "kind", label: "类型", dir: 1 },
];
let sortPref = { key: "time", dir: -1 };
try {
  const saved = JSON.parse(localStorage.getItem("sd.sort") || "null");
  if (saved && SORTS.some((s) => s.key === saved.key) && Math.abs(saved.dir) === 1) sortPref = saved;
} catch (_) {}

function syncSortIcon() {
  const pref = state.view === "local-subtitle" ? localSubtitleSort : sortPref;
  $("sort-btn")?.classList.toggle("asc", pref.key !== "manual" && pref.dir > 0);
}
syncSortIcon();

function episodeSortKey(name) {
  if (!name) return null;
  const seasonEpisode = /(?:season|s)[ ._-]*(\d{1,4})[ ._-]*(?:episode|ep|e)[ ._-]*(\d{1,4})(?!\d)/i.exec(name)
    || /第\s*(\d{1,4})\s*季[ ._-]*第?\s*(\d{1,4})\s*[集话話]/.exec(name);
  if (seasonEpisode) return [+seasonEpisode[1], +seasonEpisode[2]];
  const numberedEpisode = /(?:^|[^a-z0-9])(?:e|ep|episode)[ ._-]*(\d{1,4})(?![a-z0-9])/i.exec(name)
    || /第\s*(\d{1,4})\s*[集话話]/.exec(name);
  return numberedEpisode ? [1, +numberedEpisode[1]] : null;
}

// Only replace recognized episode slots in each scope. Ordinary names keep
// their existing time/provider/queue order, even when mixed with episode names.
function sortEpisodeSlots(rows, nameOf, scopeOf = () => null) {
  const groups = new Map();
  rows.forEach((row, index) => {
    const key = episodeSortKey(nameOf(row));
    if (!key) return;
    const scope = scopeOf(row);
    if (!groups.has(scope)) groups.set(scope, []);
    groups.get(scope).push({ row, index, key });
  });
  const ordered = rows.slice();
  for (const slots of groups.values()) {
    if (slots.length < 2) continue;
    const sorted = slots.slice().sort((a, b) =>
      a.key[0] - b.key[0] || a.key[1] - b.key[1] || a.index - b.index);
    slots.forEach(({ index }, i) => ordered[index] = sorted[i].row);
  }
  return ordered;
}

const textOrder = new Intl.Collator("zh-CN", { numeric: true, sensitivity: "base" });
/// 每种排序怎么比。同值时按时间新的在前，顺序才稳定
function comparer(get, pref = sortPref) {
  const { key, dir } = pref;
  const f = get[key];
  return (a, b) => {
    const x = f(a), y = f(b);
    const c = typeof x === "string" ? textOrder.compare(x, y) : x - y;
    return c ? c * dir : get.time(b) - get.time(a);
  };
}
function doneComparer() {
  return comparer({
    time: (t) => t.finished || t.created || 0,
    name: (t) => t.name || t.meta?.res?.name || "",
    size: (t) => t.meta?.res?.size || t.progress?.downloaded || 0,
    kind: (t) => t.kind || "",
  });
}
function sortTrash(list) {
  return list.sort(comparer({
    time: (r) => Number(new Date(r.removedAt || 0)) || 0,
    name: (r) => r.title || "",
    size: (r) => r.size || 0,
    kind: (r) => r.origin || "",
  }));
}

// 按下时菜单已经被上面的 pointerdown 收掉了，先记住按之前是不是开着，点按钮才能开关切换
let sortMenuOpen = false;
document.addEventListener("pointerdown", (e) => {
  if (e.target.closest("#sort-btn")) sortMenuOpen = !$("ctx-menu").hidden && $("ctx-menu").dataset.owner === "sort";
}, true);
$("sort-btn")?.addEventListener("click", () => {
  const menu = $("ctx-menu");
  if (sortMenuOpen) {
    sortMenuOpen = false;
    return;
  }
  menu.dataset.owner = "sort";
  menu.innerHTML = "";
  const subtitle = state.view === "local-subtitle";
  const pref = subtitle ? localSubtitleSort : sortPref;
  for (const s of subtitle ? LOCAL_SUBTITLE_SORTS : SORTS) {
    const b = document.createElement("button");
    b.className = "ctx-item";
    b.textContent = s.label;
    if (s.key === pref.key) {
      const mark = document.createElement("span");
      mark.className = "sort-mark";
      mark.textContent = s.key === "manual" ? "✓" : pref.dir < 0 ? "↓" : "↑";
      b.append(mark);
    }
    b.addEventListener("click", () => {
      // 再点当前项就反过来
      const next = { key: s.key, dir: s.key === pref.key && s.key !== "manual" ? -pref.dir : s.dir };
      if (subtitle) localSubtitleSort = next;
      else sortPref = next;
      try { localStorage.setItem(subtitle ? LOCAL_SUBTITLE_SORT_KEY : "sd.sort", JSON.stringify(next)); } catch (_) {}
      syncSortIcon();
      closeCtx();
      if (subtitle) return renderLocalSubtitleTasks();
      $("task-list").__key = "";
      renderTasks();
    });
    menu.append(b);
  }
  menu.hidden = false;
  const r = $("sort-btn").getBoundingClientRect();
  menu.style.left = `${Math.round(Math.min(r.left, innerWidth - menu.offsetWidth - 10))}px`;
  menu.style.top = `${Math.round(r.bottom + 6)}px`;
});

// ---------- 拖动调整下载顺序 ----------
// Tauri 接管了系统拖放，HTML5 的 dragstart 在 WebView2 里收不到，所以用鼠标事件自己做。

let rowDragging = false;
const DRAG_MAX_CARDS = 10;

function createTaskDragStack(group, bounds, gap = 0) {
  const ghost = document.createElement("div");
  ghost.className = "drag-stack";
  ghost.inert = true;
  ghost.setAttribute("aria-hidden", "true");
  for (const source of group.slice(0, DRAG_MAX_CARDS)) {
    const card = source.cloneNode(true);
    for (const attr of ["data-id", "data-local-subtitle-row", "data-subtitle-job", "tabindex"]) card.removeAttribute(attr);
    card.classList.remove("sel");
    card.classList.add("drag-ghost");
    card.style.marginBottom = `${gap}px`;
    ghost.append(card);
  }
  if (group.length > DRAG_MAX_CARDS) {
    const count = document.createElement("span");
    count.className = "drag-count";
    count.textContent = group.length;
    ghost.append(count);
  }
  ghost.style.left = `${bounds.left}px`;
  ghost.style.width = `${bounds.width}px`;
  ghost.style.top = `${bounds.top}px`;
  document.body.append(ghost);
  return ghost;
}

// A release can synthesize a click. It must not change the selection after a drag.
function suppressDragClick() {
  const eat = event => { event.stopPropagation(); event.preventDefault(); };
  addEventListener("click", eat, {capture:true, once:true});
  setTimeout(() => removeEventListener("click", eat, {capture:true}), 50);
}
let queueOrder = [];
try { queueOrder = JSON.parse(localStorage.getItem("sd.queueOrder") || "[]"); } catch (_) {}
if (!Array.isArray(queueOrder)) queueOrder = [];
function queueRank() {
  return new Map(queueOrder.map((id, i) => [id, i]));
}

/// 任务换了下载方式（迅雷⇄本机）时，新任务留在原任务的位置。操作前调用，完成后调用返回的函数
function keepSpot(originId, url) {
  const before = state.tasks.filter((t) => t.status !== "done").sort((a, b) => (queueRank().get(a.id) ?? Infinity) - (queueRank().get(b.id) ?? Infinity)).map((t) => t.id);
  return async () => {
    await refreshTasks();
    const next = state.tasks.find((t) => t.id !== originId && t.status !== "done" && t.meta?.req?.url === url && !before.includes(t.id));
    if (next) commitQueueOrder(before.map((id) => (id === originId ? next.id : id)));
  };
}

/// 交给云盘的任务留在原来的位置：云端那一行接替原任务，拉回的任务再接替云端那一行
function keepCloudSpot(originId, url) {
  const spot = () => state.tasks.filter((t) => t.status !== "done").sort((a, b) => (queueRank().get(a.id) ?? Infinity) - (queueRank().get(b.id) ?? Infinity)).map((t) => t.id);
  const before = spot();
  return async (replacementId) => {
    await refreshTasks();
    const cloud = state.tasks.find((t) => t.id === replacementId || /^(?:nas:)?(?:pp:|cloud:)/.test(String(t.id)) && t.meta?.req?.url === url);
    if (cloud) commitQueueOrder(before.map((id) => (id === originId ? cloud.id : id)));
  };
}

let cloudSpotBusy = false;
async function syncCloudSpots() {
  const gone = queueOrder.filter((id) => id.startsWith("pp:") && !state.tasks.some((t) => t.id === id));
  if (!gone.length || cloudSpotBusy) return;
  cloudSpotBusy = true;
  try {
    const pulled = await invoke("pikpak_pulled");
    commitQueueOrder(queueOrder.flatMap((id) => (gone.includes(id) ? pulled[id.slice(3)] || [] : [id])));
  } catch {} finally {
    cloudSpotBusy = false;
  }
}

function commitQueueOrder(ids) {
  queueOrder = ids;
  try { localStorage.setItem("sd.queueOrder", JSON.stringify(ids)); } catch (_) {}
  $("task-list").__key = "";
  renderTasks();
  invoke?.("set_queue_order", { ids }).catch((e) => toast("调整顺序失败：" + e));
}

$("task-list").addEventListener("pointerdown", (e) => {
  if (e.button !== 0 || state.view !== "all" || state.query.trim()) return;
  if (e.ctrlKey || e.metaKey || e.shiftKey) return;
  if (e.target.closest("button, input, a, [data-act], [data-subtitle-action]")) return;
  const row = e.target.closest(".task");
  if (!row) return;
  const box = $("task-list");
  const scroller = box.closest(".scroll");
  const startY = e.clientY;
  const id = row.dataset.id;
  const rows = [...box.querySelectorAll(".task")];
  const from = rows.indexOf(row);
  if (rows.length < 2) return;
  // 按在选中的行上，选中的几条一起走，保持它们原来的先后
  const group = state.selIds.has(id) && state.selIds.size > 1 ? rows.filter((r) => state.selIds.has(r.dataset.id)) : [row];
  const rest = rows.filter((r) => !group.includes(r));
  if (!rest.length) return;
  let ghost = null;
  let target = from;
  let moved = false;
  let grabDy = 0;
  let firstCenter = 0;
  let step = 0;
  let height = 0;
  let scroll0 = 0;
  let lastY = startY;
  let scrollTimer = 0;
  let stackTop = 0; // 手指抓的那张卡片之上还有几张卡片的高度

  // 被抓的行之外，其他行滑开让出空位
  const layout = () => {
    const center = lastY - grabDy - stackTop + height / 2;
    const offset = scroller.scrollTop - scroll0;
    target = Math.max(0, Math.min(rest.length, Math.round((center - firstCenter + offset) / step)));
    // 其余的行按顺序排，在落点处空出 group.length 个位置
    rest.forEach((r, rank) => {
      const shift = ((rank < target ? rank : rank + group.length) - rows.indexOf(r)) * step;
      r.style.transform = shift ? `translateY(${shift}px)` : "";
    });
  };
  const lift = () => {
    moved = true;
    rowDragging = true;
    closeCtx();
    hideTip();
    document.body.style.userSelect = "none";
    const r = row.getBoundingClientRect();
    height = r.height;
    grabDy = startY - r.top;
    scroll0 = scroller.scrollTop;
    firstCenter = rows[0].getBoundingClientRect().top + height / 2;
    step = rows[1].getBoundingClientRect().top - rows[0].getBoundingClientRect().top;
    // 拖着的就是真实的卡片，最多叠 10 张，再多看数字
    const shown = group.slice(0, DRAG_MAX_CARDS);
    stackTop = Math.max(0, shown.indexOf(row)) * step;
    ghost = createTaskDragStack(group, {left:r.left,width:r.width,top:r.top-stackTop}, step - height);
    group.forEach((x) => x.classList.add("drag-source"));
    rows.forEach((x) => x.classList.add("drag-shift"));
    // 贴着列表上下边缘时自动滚动
    scrollTimer = setInterval(() => {
      const sr = scroller.getBoundingClientRect();
      if (lastY < sr.top + 40) scroller.scrollTop -= 8;
      else if (lastY > sr.bottom - 40) scroller.scrollTop += 8;
      else return;
      layout();
    }, 16);
  };
  const onMove = (ev) => {
    lastY = ev.clientY;
    if (!moved && Math.abs(lastY - startY) < 5) return;
    if (!moved) lift();
    ghost.style.top = `${lastY - grabDy - stackTop}px`;
    layout();
  };
  const finish = (commit) => {
    removeEventListener("pointermove", onMove);
    removeEventListener("pointerup", onUp);
    removeEventListener("pointercancel", onCancel);
    if (!moved) return;
    clearInterval(scrollTimer);
    // 松手后浏览器可能补一个 click，别让它把选择改掉。也可能不补，所以很快撤掉，不能吃下一次点击
    suppressDragClick();
    // 落进空位，动画结束再真正换顺序，不会闪
    const dest = commit ? target : rows.indexOf(group[0]);
    const offset = scroller.scrollTop - scroll0;
    ghost.classList.add("settling");
    ghost.style.top = `${firstCenter - height / 2 + dest * step - offset}px`;
    setTimeout(() => {
      ghost.remove();
      document.body.style.userSelect = "";
      rows.forEach((x) => {
        x.classList.remove("drag-shift", "drag-source");
        x.style.transform = "";
      });
      rowDragging = false;
      if (!commit) return;
      const ids = rest.map((r) => r.dataset.id);
      ids.splice(dest, 0, ...group.map((r) => r.dataset.id));
      if (ids.join() !== rows.map((r) => r.dataset.id).join()) commitQueueOrder(ids);
    }, 150);
  };
  const onUp = () => finish(true);
  const onCancel = () => finish(false);
  addEventListener("pointermove", onMove);
  addEventListener("pointerup", onUp);
  addEventListener("pointercancel", onCancel);
});

/// 下载历史列表（标题 / 类型·大小·时间·文件状态 + 三个圆钮）
function renderTrash(box, q) {
  $("hero").hidden = true;
  syncSpeedVisibility(state.tasks.some(t=>ACTIVE.has(t.status)));
  $("sec-title").parentElement.hidden = true;
  box.closest(".scroll")?.classList.add("scroll-empty");
  let list = sortTrash(state.trash.slice()).filter((r) => filterHit(r.id, r.link || "", r.title || "", /^https?:/i.test(r.link || "") && !/\.[a-z0-9]{2,5}($|\?)/i.test(r.link), /^magnet:|\.torrent/i.test(r.link || ""), []));
  if (q) {
    list = list.filter((r) =>
      [r.title, r.origin, r.link].some((s) => String(s || "").toLowerCase().includes(q))
    );
  }
  setSearchCount(q ? list.length : null);
  if (!list.length) {
    const title = trashLoad && !trashLoaded ? "正在读取下载历史…" : trashLoadError ? "暂时无法读取下载历史" : "下载历史是空的";
    const detail = trashLoadError || (trashLoad && !trashLoaded ? "" : "归档的任务会先放这里，可以重新下载");
    box.innerHTML = `<div class="empty">
      <span class="glyph"><svg viewBox="0 0 424 680"><use href="#i-bolt"/></svg></span>
      <b>${escapeHtml(title)}</b><small>${escapeHtml(detail)}</small>
    </div>`;
    box.__key = "";
    syncVisibleSelection();
    return;
  }
  const key = list.map((r) => `${r.id}|${r.fileState}|${r.size}|${r.groupCount || 0}`).join(";");
  if (box.__key === key && box.children.length === list.length) return;
  box.innerHTML = list.map(trashRowHtml).join("");
  box.__key = key;
  syncVisibleSelection();
  loadTrashThumbs();
}

function canOpenHistory(record) {
  return !!record?.path && (record.fileState === "here" || record.fileState === "unknown" && !record.filesTrashed);
}

async function openHistoryLocation(record, openFile = false) {
  if (!canOpenHistory(record)) return toast("找不到这条记录的原保存位置");
  const stop = toast(openFile ? "正在打开文件…" : "正在打开文件夹…");
  try {
    const path = String(record.id).startsWith("nas:")
      ? await invoke("nas_history_path", { id: record.id })
      : record.path;
    await invoke(openFile ? "open_path" : "trash_open_path", { path });
  } catch (error) {
    toast(String(error));
  } finally {
    stop();
  }
}

function trashRowHtml(r) {
  const t = new Date(r.removedAt || 0);
  const when = isNaN(t) ? "" : t.toLocaleString("zh-CN", { hour12: false, month: "numeric", day: "numeric", hour: "2-digit", minute: "2-digit" });
  // 当前检查结果优先于移除时记录；设备离线不能当作文件丢失。
  const fileGone = !["here", "offline"].includes(r.fileState) && (r.filesTrashed || r.fileState === "gone");
  const fileClass = fileGone ? "gone" : r.fileState === "here" ? "present" : r.fileState === "offline" ? "offline" : "unconfirmed";
  const fileNote =
    r.fileState === "here" ? "文件在原位置"
    : r.fileState === "offline" ? "存储设备未连接"
    : fileGone ? "文件不在原位置"
    : "文件位置未确认";
  const fileTip = fileGone ? "原路径未找到文件，可能已移动、重命名或删除。"
    : r.fileState === "offline" ? "连接文件所在的磁盘或网络存储后再检查。"
    : r.fileState === "here" ? ""
    : String(r.id).startsWith("nas:") ? "NAS 下载历史尚未核实文件当前位置，不代表文件已丢失。"
    : r.path ? "暂未确认文件是否仍在原路径，不代表文件已丢失。" : "这条历史未记录文件路径，无法确认文件位置。";
  const size = r.size > 0 ? bytes(r.size) : "";
  const count = r.groupCount || r.multi?.files?.length || 0;
  const name = r.title || "未命名";
  const kind = r.origin || "";
  const isCollection = r.multi || String(r.id).startsWith("hgrp:") || String(r.link || "").startsWith("shandian-multi:");
  const icon = isCollection ? "#i-collection" : iconOfFile(name, kind) || THUMB_ICON[kind] || "#i-play";
  // 缓存还在 thumbs/<taskId>.jpg：有就贴图，没有就黄底占位（和普通任务行同一套）
  const src = r.taskId ? trashThumbs[r.taskId] : null;
  const thumb = src && typeOfName(name) !== "audio"
    ? coverHtml(src)
    : `<div class="thumb"><svg class="ic"><use href="${icon}"/></svg><span class="thumb-text">${escapeHtml(name)}</span></div>`;
  return `<div class="task trash-row${fileGone ? " missing" : ""}" data-id="${escapeHtml(r.id)}" data-trash-id="${escapeHtml(r.id)}" tabindex="0">
    ${thumb}
    <div class="task-body">
      <div class="task-name" title="${escapeHtml(name)}">${escapeHtml(name)}</div>
      <div class="task-meta">
        ${kind ? `<span class="kind">${escapeHtml(kind)}</span>` : ""}
        ${r.resolution ? `<span class="res">${escapeHtml(r.resolution)}</span>` : ""}
        ${r.subs ? `<span class="subs">${escapeHtml(r.subs)}</span>` : ""}
        ${size ? `<span class="sz">${size}</span>` : ""}
        ${count ? `<span class="sz">共 ${count} 项</span>` : ""}
        ${when ? `<span class="tm">${escapeHtml(when)} 归档</span>` : ""}
      </div>
      <div class="task-file-note ${fileClass}"${fileTip ? ` data-tip="${escapeHtml(fileTip)}"` : ""}>${escapeHtml(fileNote)}</div>
    </div>
    <div class="task-tail">
      <div class="task-acts">
        ${r.link ? `<button class="circle sm" data-trash-act="redl" title="重新下载"><svg class="ic"><use href="#i-dl-box"/></svg></button>` : ""}
        ${canOpenHistory(r) ? `<button class="circle sm" data-trash-act="open" title="打开所在文件夹"><svg class="ic"><use href="#i-folder"/></svg></button>` : ""}
        <button class="circle sm" data-trash-act="del" title="删除历史记录"><svg class="ic"><use href="#i-trash"/></svg></button>
      </div>
    </div>
  </div>`;
}

/// 回收站封面缓存：taskId -> data URI。和主列表的 thumbs 分开，避免 id 冲突。
const trashThumbs = {};

async function loadTrashThumbs() {
  if (!invoke) return;
  for (const r of state.trash) {
    const tid = r.taskId;
    if (!tid || trashThumbs[tid]) continue;
    try {
      const src = await invoke("trash_thumb", { taskId: tid });
      if (src) {
        trashThumbs[tid] = src;
        // 就地换掉这一行的封面，不整表重排
        const row = document.querySelector(`.task[data-trash-id="${cssEscape(r.id)}"] .thumb`);
        if (row) {
          row.outerHTML = coverHtml(src);
        }
      }
    } catch (e) { /* 没缓存就保持黄底占位 */ }
  }
}

/// 就地刷新一行的动态数值（进度条宽度、字节数、分辨率小字、右侧状态文字），不动按钮和角标
function updateRow(row, t) {
  if (!row || !row.classList.contains("task")) return;
  const v = rowVals(t);
  const origin = row.querySelector(".task-meta .kind");
  const originText = t.originLabel || taskKind(t);
  if (origin && origin.textContent !== originText) origin.textContent = originText;
  const barBox = row.querySelector(".bar");
  const bar = row.querySelector(".bar > i");
  if (barBox) barBox.classList.toggle("indet", !!v.indet);
  if (bar) {
    // 不确定态让 CSS 动画控制宽度，别在上面写 style 打架
    if (v.indet) bar.removeAttribute("style");
    else bar.style.width = v.pct + "%";
  }
  const res = row.querySelector(".task-meta .res");
  if (res) {
    // 分辨率下载中可能从空变成 720P，就地填上不闪整行；没值就连空隙一起藏起来。
    // 老结构里没画 .res 的这里直接跳过
    res.textContent = v.resText;
    res.style.display = v.resText ? "" : "none";
  }
  const subtitles = row.querySelector(".task-subtitles");
  if (subtitles) {
    const markup = renderSubtitleControls(t, false);
    if (subtitles.innerHTML !== markup) {
      const focus = subtitles.contains(document.activeElement) ? document.activeElement.dataset.subtitleAction : null;
      subtitles.innerHTML = markup;
      if (focus) subtitles.querySelector(`[data-subtitle-action="${CSS.escape(focus)}"]`)?.focus({ preventScroll: true });
    }
  }
  const subtitleActions = row.querySelector(".task-subtitle-acts");
  if (subtitleActions) {
    const markup = renderCompletedSubtitleActions(t);
    if (subtitleActions._subtitleActions !== markup) {
      subtitleActions._subtitleActions = markup;
      if (subtitleActions.innerHTML !== markup) {
        const focus = subtitleActions.contains(document.activeElement) && document.activeElement.dataset.subtitleAction;
        subtitleActions.innerHTML = markup;
        if (focus) (subtitleActions.querySelector(`[data-subtitle-action="${CSS.escape(focus)}"]`) || row).focus({preventScroll:true});
      }
    }
  }
  const sz = row.querySelector(".task-meta .sz");
  if (sz) sz.textContent = v.sizeText;
  if (isBaiduFileTask(t)) {
    const chip = row.querySelector(".files-chip span");
    if (chip) chip.textContent = baiduFileProgress(t);
  }
  if (t.collectionFiles) {
    const count = row.querySelector(".files-chip span");
    const label = fileChipText(t);
    if (count && count.textContent !== label) count.textContent = label;
    const missing = row.querySelector(".collection-missing");
    if (missing) {
      missing.hidden = !t.collectionMissing;
      missing.textContent = t.collectionMissing + " 项缺失";
    }
  }
  const right = row.querySelector(".task-right");
  right?.classList.toggle("spinning", v.mainSpin && !v.mainVal);
  right?.toggleAttribute("data-transfer-pending", v.transferPending);
  right?.toggleAttribute("data-subtitle-failed", !!v.subtitleFailed);
  updateTaskStatus(row.querySelector(".main-val"), v.mainVal, v.mainSpin);
  const sub = row.querySelector(".sub-val");
  if (sub) {
    updateTaskStatus(sub, v.subVal, v.subSpin);
    if (v.subTip) sub.dataset.tip = v.subTip;
    else delete sub.dataset.tip;
  }
  const errEl = row.querySelector(".err-text");
  if (errEl) {
    const browserHelp = xpcMetadataRefused(t);
    const text = browserHelp ? xpcErrorTitle() : errSummary(t.shandianError);
    if (errEl.textContent !== text) errEl.textContent = text;
    const action = row.querySelector(".err-more");
    if (action) {
      const label = browserHelp ? "查看解决办法" : "详情";
      if (action.textContent !== label) action.textContent = label;
      action.classList.toggle("browser-help", browserHelp);
    }
  }
}

function syncSpeedVisibility(hasRunning) {
  const hidden=state.view === "local-subtitle" || !$("hero").hidden || !hasRunning;
  $("top-speed").hidden=hidden;
  $("top-speed-group").hidden=hidden;
}

function renderSpeed() {
  const visibleTasks = state.tasks.filter(taskVisibleAfterRemove);
  const running = visibleTasks.filter((t) => ACTIVE.has(t.status));
  const total = running.reduce((a, t) => a + (t.progress?.speed || 0), 0);
  const [num, unit] = speedParts(total);
  $("speed-num").textContent = num;
  $("speed-unit").textContent = unit;
  const compact = $("top-speed");
  if (compact) {
    syncSpeedVisibility(running.length > 0);
    if (!compact.hidden) {
      compact.textContent = `↓ ${num} ${unit}`;
      compact.dataset.tip = `所有活动任务的总下载速度：${num} ${unit}`;
    }
  }

  const failed = visibleTasks.filter((t) => t.status === "error").length;
  const stats = [];
  if (running.length) stats.push(`${running.length} 项进行中`);
  if (failed) stats.push(`${failed} 项失败`);
  const all = etaAll(running);
  const eta = all ? remaining(all.sec).replace("剩余 ", "") : "";
  if (eta) stats.push(eta === "遥遥无期" ? eta : all.partial ? `至少还要 ${eta}` : `预计 ${eta}后全部完成`);
  if (!stats.length) stats.push(state.creatingTasks.size ? "正在准备下载" : visibleTasks.length ? "没有下载任务" : "还没有任务");
  $("hero-stats").innerHTML = stats.map(escapeHtml).join("<span>·</span>");
}

function renderAll() {
  renderSidebar();
  if (state.view === "local-subtitle") return;
  renderTasks();
  renderSpeed();
  ensureSparkLoop();
}

// ---------- 设置 ----------

const DIR_LABEL = { movie: "磁力、种子的位置", video: "视频网站的位置", other: "其他文件的位置" };

/// 本机迅雷的状态：右键菜单和设置页都看它。没装时菜单不显示这一项，设置页写明
async function loadThunder() {
  thunderInfo = await invoke("thunder_status").catch(() => thunderInfo);
  const el = $("thunder-state");
  if (el) el.textContent = thunderInfo.installed ? "已检测到迅雷" : "未检测到迅雷";
}

const PORTABLE_GUIDE_KEY = "sd.portableGuideShown";
let portableToolsReady = false;
let portableGuideShown = false;

function showPortableGuide() {
  if (!portableToolsReady || portableGuideShown || document.hidden || !document.hasFocus()) return;
  portableGuideShown = true;
  // 只在便携主窗口真正获得焦点时记一次，不按版本号或解压路径重复提示。
  try {
    if (localStorage.getItem(PORTABLE_GUIDE_KEY) === "1") return;
    localStorage.setItem(PORTABLE_GUIDE_KEY, "1");
  } catch (_) {
    return; // 无法记住已提示时保留设置入口，避免每次启动打扰。
  }
  toast("正在使用便携版。需要桌面和开始菜单入口？", {
    action:{label:"创建快捷方式", run:() => openPortableTool("shortcuts")},
    dismissLabel:"暂不创建",
  });
}

async function openPortableTool(action) {
  if (!portableToolsReady || !invoke) return;
  try { await invoke("open_portable_tool", {action}); }
  catch (error) { toast(String(error)); }
}

async function initPortableTools() {
  if (!invoke || !$("portable-tools-card")) return;
  portableToolsReady = await invoke("portable_tools_available").catch(() => false);
  if (!portableToolsReady) return;
  $("portable-tools-card").hidden = false;
  $("btn-portable-shortcuts").onclick = () => openPortableTool("shortcuts");
  $("btn-portable-uninstall").onclick = () => openPortableTool("uninstall");
  window.addEventListener("focus", showPortableGuide);
  showPortableGuide();
}

function renderSettings() {
  if (!state.settings) return;
  applyButtonHoverHints(state.settings.settings.buttonHoverHints);
  for (const key of ["movie", "video", "other"]) {
    const d = state.settings[key];
    const el = $("dir-" + key);
    el.textContent = d.display;
    el.title = d.path;
    // 「恢复默认」只在改过之后才出现，跟 Mac 版一致
    document.querySelector(`[data-reset="${key}"]`).hidden = d.isDefault;
  }
  $("set-max").value = String(state.settings.settings.maxRunning);
  $("set-max-videos").value = String(state.settings.settings.maxVideos);
  $("set-seed-ratio").value = String(state.settings.settings.seedRatio);
  $("set-seed-time").value = String(state.settings.settings.seedTime);
  $("set-limit").value = String(state.settings.settings.downloadLimit);
  syncCustomSelects(); // 自绘下拉的按钮文字跟着值走
  if (!DIALOG) setTheme(state.settings.settings.theme || "system");
  setSwitch("sw-notify", state.settings.settings.notifyOnFinish);
  setSwitch("sw-sleep", state.settings.settings.preventSleep);
  setSwitch("sw-clip", state.settings.settings.watchClipboard);
  setSwitch("sw-ghmirror", state.settings.settings.githubMirror);
  $("set-relay").value = state.settings.settings.relay || "off";
  syncCustomSelects();
  loadThunder();
  setSwitch("sw-confirm", state.settings.settings.confirmNew);
  setSwitch("sw-polish", !!state.settings.settings.subtitlePolish);
  loadSubtitleAiSettings();
  $("set-polish-mode").value = state.settings.settings.polishMode === "translate" ? "translate" : "polish";
  void refreshSubtitleService();
  void refreshWhisperTools();
  renderCookies();
}

function renderWhisperStatus(message, progress = null) {
  const status = $("whisper-state");
  if (status.textContent !== message) status.textContent = message;
  const bar = $("whisper-progress");
  const label = $("whisper-percent");
  const percent = progress?.total > 0
    ? Math.min(100, Math.floor(progress.received * 100 / progress.total))
    : null;
  bar.hidden = !progress;
  bar.classList.toggle("indet", !!progress && percent === null);
  bar.firstElementChild.style.width = percent === null ? "" : percent + "%";
  if (percent === null) bar.removeAttribute("aria-valuenow");
  else bar.setAttribute("aria-valuenow", percent);
  label.hidden = percent === null;
  label.textContent = percent === null ? "" : " " + percent + "%";
}

async function refreshWhisperTools() {
  const button = $("whisper-install");
  if (!invoke || !button || button.dataset.installing) return;
  try {
    const ready = await invoke("whisper_ready");
    if (button.dataset.installing) return;
    renderWhisperStatus(ready ? "本地模型可用" : "无文本字幕时可用本机音轨转写");
    button.hidden = ready;
  } catch (error) {
    if (!button.dataset.installing) renderWhisperStatus(String(error));
  }
}

$("whisper-install")?.addEventListener("click", async () => {
  const button = $("whisper-install");
  button.disabled = true;
  button.dataset.installing = "1";
  renderWhisperStatus("正在准备安装…", {});
  try {
    await invoke("install_whisper");
    renderWhisperStatus("本地模型可用");
    button.hidden = true;
  } catch (error) {
    renderWhisperStatus(String(error));
    button.textContent = "重试安装";
  } finally {
    delete button.dataset.installing;
    button.disabled = false;
  }
});

let subtitleAiSettings = null;
let subtitleModelsRevision = 0;
let subtitleServiceStatus = null;
let subtitleStatusRequest = null;
let subtitleStatusRevision = 0;

function renderSubtitleServiceStatus() {
  const status = subtitleServiceStatus;
  const id = $("subtitle-ai-provider").value;
  if (id && (!status || status.id === id)) {
    const text = status?.message || "正在检测字幕服务…";
    setSubtitleAiConnection(status ? (status.available ? "ready" : "error") : "pending", text);
    const select = $("set-polish-model");
    if (status?.id === "ollama") {
      select.replaceChildren(...(status.models || []).map(model => new Option(model, model)));
      select.value = status.model || "";
    }
    $("polish-model-row").hidden = !isLocalSubtitleProvider(id);
    // A pending check is not a service failure. Keep the rows in place until it resolves.
    if (status) {
      $("polish-row").hidden = !status.available;
      $("polish-mode-row").hidden = !status.available;
    }
    syncCustomSelects();
  }
  if (!DIALOG) {
    if (filesPanelId) drawFilesRows();
    if (state.view !== "settings") renderTasks();
  }
}

function refreshSubtitleService(force = false) {
  if (!invoke) return Promise.resolve(null);
  if (subtitleStatusRequest && !force) return subtitleStatusRequest;
  const revision = ++subtitleStatusRevision;
  if (force) {
    subtitleServiceStatus = null;
    renderSubtitleServiceStatus();
  }
  subtitleStatusRequest = invoke("subtitle_ai_status", { force }).catch(() => ({
    available: false, id: $("subtitle-ai-provider").value, message: "暂时无法检测字幕服务",
  })).then(status => {
    if (revision !== subtitleStatusRevision) return null;
    subtitleServiceStatus = status;
    renderSubtitleServiceStatus();
    return status;
  }).finally(() => {
    if (revision === subtitleStatusRevision) subtitleStatusRequest = null;
  });
  return subtitleStatusRequest;
}

function subtitleConfigChanged() {
  ++subtitleStatusRevision;
  subtitleStatusRequest = null;
  subtitleServiceStatus = null;
  if (cf?.video && !$("confirm").hidden) {
    cf.hasSubtitleAi = false;
    cf.subtitleAiStatus = "pending";
    void checkCfPolish(cf);
  } else {
    renderSubtitleServiceStatus();
    if (!$("subtitle-ai-test").disabled) void refreshSubtitleService();
  }
}
window.__TAURI__?.event?.listen("subtitle-ai-changed", subtitleConfigChanged);

const MANUAL_SUBTITLE_MODEL = "__manual_model__";
const isLocalSubtitleProvider = id => id === "ollama" || id === "llamacpp";

function subtitleModelSelect() {
  return $($("subtitle-ai-provider").value === "llamacpp" ? "set-polish-model" : "subtitle-ai-model-choice");
}

function showLocalSubtitleConfig(open) {
  $("subtitle-ai-local-config").hidden = !open;
  $("subtitle-ai-local-config-toggle").setAttribute("aria-expanded", String(open));
}

function setSubtitleAiConnection(state = "", message = "") {
  const status = $("subtitle-ai-connection");
  const icon = $("subtitle-ai-connection-icon");
  status.dataset.state = state;
  icon.className = state === "pending" ? "spin" : "cloud-status-dot " + state;
  status.hidden = !state;
  $("subtitle-ai-note").hidden = !!state;
  $("subtitle-ai-connection-text").textContent = message.replace(/^连接成功，[ ]*(.+?)[ ]*已返回文本。?$/, "连接成功 · $1");
  if (message) {
    status.dataset.tip = message;
    status.setAttribute("aria-label", message);
  } else {
    delete status.dataset.tip;
    status.removeAttribute("aria-label");
  }
}

function setSubtitleAiNote(message) {
  const note = $("subtitle-ai-note");
  note.textContent = message;
  if (message) note.dataset.tip = message;
  else delete note.dataset.tip;
}

function renderSubtitleModelOptions(provider, model, available = null, keepManual = false) {
  const select = subtitleModelSelect();
  const ids = available === null ? provider.models : [
    ...provider.models.filter(id => available.includes(id)),
    ...available.filter(id => !provider.models.includes(id)),
  ];
  const hasDefault = !!provider.suggested && ids.includes(provider.suggested);
  const autoLocal = provider.id === "llamacpp";
  const choices = hasDefault
    ? [new Option("默认 · " + provider.suggested, model === provider.suggested ? model : "")]
    : autoLocal ? [new Option("自动选择", "")] : [];
  for (const id of new Set(ids)) {
    if (id !== provider.suggested && id !== MANUAL_SUBTITLE_MODEL) choices.push(new Option(id, id));
  }
  if (model && !ids.includes(model)) choices.push(new Option("当前配置 · " + model, model));
  choices.push(new Option("手动填写模型 ID", MANUAL_SUBTITLE_MODEL));
  select.replaceChildren(...choices);
  select.value = keepManual ? MANUAL_SUBTITLE_MODEL : model || (hasDefault || autoLocal ? "" : MANUAL_SUBTITLE_MODEL);
  $("subtitle-ai-model").value = select.value === MANUAL_SUBTITLE_MODEL ? model : "";
  $("subtitle-ai-model-manual-row").hidden = select.value !== MANUAL_SUBTITLE_MODEL;
  select.dataset.provider = provider.id;
  select._customSelect?.close();
  initCustomSelect(select, { keyboard: true });
}

function subtitleModelDraft() {
  const selected = subtitleModelSelect().value;
  return selected === MANUAL_SUBTITLE_MODEL ? $("subtitle-ai-model").value.trim() : selected;
}

function applySubtitleAccountModels(provider, models, model) {
  const missingDefault = !model && provider.suggested && !models.includes(provider.suggested);
  // Refresh the choices without changing the user's current input mode.
  const keepManual = subtitleModelSelect().value === MANUAL_SUBTITLE_MODEL;
  renderSubtitleModelOptions(provider, model, models, keepManual);
  setSubtitleAiNote(missingDefault
    ? "当前账号未返回默认模型，请选择一个可用模型。"
    : provider.id === "llamacpp" ? "已读取 llama.cpp 模型。" : "已加载当前账号的模型。");
}

async function refreshSubtitleModels() {
  const id = $("subtitle-ai-provider").value;
  const provider = subtitleAiSettings?.providers.find(item => item.id === id);
  if (!provider) return;
  if (id === "ollama") {
    const button = $("subtitle-ai-refresh-models");
    button.disabled = true;
    try { await refreshSubtitleService(true); }
    finally { button.disabled = false; }
    return;
  }
  setSubtitleAiConnection();
  const endpoint = $("subtitle-ai-endpoint").value;
  const key = $("subtitle-ai-key").value;
  if (id !== "custom" && id !== "llamacpp" && !key.trim() && !subtitleAiSettings.accounts[id]?.hasKey) {
    setSubtitleAiNote("填写 API Key 后可刷新账号模型。");
    return;
  }
  const revision = ++subtitleModelsRevision;
  const button = $("subtitle-ai-refresh-models");
  button.disabled = true;
  setSubtitleAiNote("正在获取模型列表…");
  const isCurrent = () => revision === subtitleModelsRevision && $("subtitle-ai-provider").value === id
    && $("subtitle-ai-endpoint").value === endpoint && $("subtitle-ai-key").value === key;
  try {
    const models = await invoke("subtitle_ai_models", {providerId:id, endpoint, key:key || null});
    if (!isCurrent()) return;
    if (!models.length) {
      setSubtitleAiNote(id === "llamacpp" ? "llama.cpp 未返回文本模型，请确认已加载模型后重试。" : "服务未返回模型，可从官方预设选择或手动填写。");
      return;
    }
    applySubtitleAccountModels(provider, models, subtitleModelDraft());
  } catch (error) {
    if (isCurrent()) setSubtitleAiNote(String(error) + (id === "llamacpp" ? "。确认 llama-server 已启动后重试。" : "。可从官方预设选择或手动填写。"));
  } finally {
    if (revision === subtitleModelsRevision) button.disabled = false;
  }
}

async function loadSubtitleAiSettings() {
  if (!subtitleAiSettings) {
    subtitleAiSettings = await invoke("subtitle_ai_settings").catch(() => null);
  }
  if (!subtitleAiSettings) return;
  const select = $("subtitle-ai-provider");
  if (select.options.length) return;
  for (const item of subtitleAiSettings.providers) select.add(new Option(item.name, item.id));
  select.value = subtitleAiSettings.selected;
  renderSubtitleAiSettings();
  initCustomSelect(select);
  syncCustomSelects();
  renderSubtitleServiceStatus();
  void refreshSubtitleService();
}

function renderSubtitleAiSettings(fetchModels = true) {
  if (fetchModels) setSubtitleAiConnection();
  ++subtitleModelsRevision;
  $("subtitle-ai-refresh-models").disabled = false;
  const id = $("subtitle-ai-provider").value;
  const provider = subtitleAiSettings?.providers.find(item => item.id === id);
  if (!provider) return;
  const account = subtitleAiSettings.accounts[id] || {};
  const local = isLocalSubtitleProvider(id);
  const llamacpp = id === "llamacpp";
  const localSelect = $("set-polish-model");
  const endpointRow = $("subtitle-ai-endpoint-row");
  const keyRow = $("subtitle-ai-key-row");
  const manualRow = $("subtitle-ai-model-manual-row");
  const refresh = $("subtitle-ai-refresh-models");
  const advanced = $("subtitle-ai-local-config-toggle");
  $("subtitle-ai-api").hidden = local;
  $("subtitle-ai-remote-footer").hidden = local;
  $("polish-model-row").hidden = !local;
  const actions = $(local ? "subtitle-ai-local-actions" : "subtitle-ai-remote-actions");
  actions.append($("subtitle-ai-test"), $("subtitle-ai-save"));
  $(local ? "subtitle-ai-local-note" : "subtitle-ai-remote-note").append($("subtitle-ai-note"), $("subtitle-ai-connection"));
  if (local) $("subtitle-ai-local-model-actions").prepend(refresh);
  else $("subtitle-ai-api-model-row").append(refresh);
  advanced.hidden = !llamacpp;
  if (llamacpp) {
    $("subtitle-ai-local-config").append(endpointRow, keyRow, manualRow);
  } else {
    $("subtitle-ai-api").prepend(endpointRow);
    $("subtitle-ai-api").append(manualRow, keyRow);
    showLocalSubtitleConfig(false);
  }
  endpointRow.hidden = id !== "custom" && !llamacpp;
  $("subtitle-ai-endpoint").placeholder = llamacpp ? provider.url : "https://example.com/v1";
  const savedEndpoint = account.endpoint || (llamacpp ? provider.url : "");
  const previousEndpoint = $("subtitle-ai-endpoint").value;
  $("subtitle-ai-endpoint").value = savedEndpoint;
  if (id === "ollama") {
    if (localSelect.dataset.provider !== id) localSelect.replaceChildren();
    localSelect.dataset.provider = id;
  } else if (!llamacpp || localSelect.dataset.provider !== id || previousEndpoint !== savedEndpoint) {
    if (llamacpp && localSelect.dataset.provider !== id) showLocalSubtitleConfig(false);
    renderSubtitleModelOptions(provider, account.model || "");
  }
  $("subtitle-ai-key").value = "";
  $("subtitle-ai-key").placeholder = account.hasKey ? "已保存" : llamacpp ? "服务设了密钥时填写" : "输入 API Key";
  $("subtitle-ai-forget").hidden = !account.hasKey;
  setSubtitleAiNote(llamacpp ? "请先启动 llama-server 并加载文本模型。"
    : local ? "" : "使用 API 时会发送字幕文字给所选服务，可能按用量计费。");
  if (fetchModels && id !== "ollama" && (account.hasKey || llamacpp)) void refreshSubtitleModels();
}

async function saveSubtitleAi(action) {
  const buttons = ["subtitle-ai-save", "subtitle-ai-test", "subtitle-ai-forget"].map($);
  if (buttons.some(button => button.disabled)) return;
  const provider = $("subtitle-ai-provider");
  const remoteTest = action === "test" && provider.value !== "ollama";
  const model = subtitleModelDraft();
  setSubtitleAiConnection();
  if (action !== "forget" && provider.value !== "ollama" && !model && subtitleModelSelect().value === MANUAL_SUBTITLE_MODEL) {
    if (remoteTest) setSubtitleAiConnection("error", "请选择模型或填写模型 ID。");
    else setSubtitleAiNote("请选择模型或填写模型 ID。");
    return;
  }
  ++subtitleModelsRevision;
  const controls = [...buttons, provider, ...["subtitle-ai-model-choice", "set-polish-model", "subtitle-ai-model", "subtitle-ai-endpoint", "subtitle-ai-key"].map($)];
  controls.forEach(control => control.disabled = true);
  $("subtitle-ai-refresh-models").disabled = true;
  syncCustomSelects();
  if (remoteTest) setSubtitleAiConnection("pending", "正在测试连接…");
  else setSubtitleAiNote(action === "test" ? "正在测试连接…" : "正在保存…");
  try {
    subtitleAiSettings = await invoke("save_subtitle_ai", {
      providerId: provider.value,
      endpoint: $("subtitle-ai-endpoint").value,
      model,
      key: $("subtitle-ai-key").value || null,
      forget: action === "forget",
    });
    renderSubtitleAiSettings(false);
    $("subtitle-ai-refresh-models").disabled = true;
    if (action !== "test") setSubtitleAiNote(action === "forget" ? "已清除密钥。" : "已保存。");
    await refreshSubtitleService(action === "test");
  } catch (error) {
    if (remoteTest) setSubtitleAiConnection("error", "连接失败。 " + String(error));
    else setSubtitleAiNote(String(error));
  } finally {
    controls.forEach(control => control.disabled = false);
    $("subtitle-ai-refresh-models").disabled = false;
    syncCustomSelects();
  }
}

for (const id of ["subtitle-ai-model", "subtitle-ai-endpoint", "subtitle-ai-key"]) {
  $(id).addEventListener("input", () => setSubtitleAiConnection());
}
$("subtitle-ai-model-choice").addEventListener("change", () => {
  setSubtitleAiConnection();
  const manual = $("subtitle-ai-model-choice").value === MANUAL_SUBTITLE_MODEL;
  $("subtitle-ai-model-manual-row").hidden = !manual;
  if (manual) $("subtitle-ai-model").focus();
  else void rememberSubtitleSelection(subtitleModelDraft());
});
$("subtitle-ai-model").addEventListener("change", () => {
  const model = subtitleModelDraft();
  if (model) void rememberSubtitleSelection(model);
});
$("subtitle-ai-refresh-models").addEventListener("click", refreshSubtitleModels);
$("subtitle-ai-local-config-toggle").addEventListener("click", () => {
  showLocalSubtitleConfig($("subtitle-ai-local-config").hidden);
});
async function rememberSubtitleSelection(model = null) {
  const provider = $("subtitle-ai-provider");
  const settings = subtitleAiSettings;
  if (!settings || provider.disabled) return;
  const id = provider.value;
  const modelChoice = subtitleModelSelect();
  provider.disabled = modelChoice.disabled = true;
  syncCustomSelects();
  try {
    subtitleAiSettings = await invoke("select_subtitle_ai", { providerId: id, model });
    if (model === null) renderSubtitleAiSettings();
    await refreshSubtitleService();
  } catch (error) {
    provider.value = settings.selected;
    renderSubtitleAiSettings(false);
    setSubtitleAiConnection("error", String(error));
  } finally {
    provider.disabled = modelChoice.disabled = false;
    syncCustomSelects();
  }
}
$("subtitle-ai-provider").addEventListener("change", () => {
  renderSubtitleAiSettings(false);
  setSubtitleAiConnection("pending", "正在检测字幕服务…");
  void rememberSubtitleSelection();
});
$("subtitle-ai-save").addEventListener("click", () => saveSubtitleAi("save"));
$("subtitle-ai-test").addEventListener("click", () => saveSubtitleAi("test"));
$("subtitle-ai-forget").addEventListener("click", () => saveSubtitleAi("forget"));

/// 已导入 Cookie 的站点。名单以数据目录里的 cookies-<站点>.txt 为准
async function renderCookies() {
  const el = $("ck-state");
  if (!el || !invoke) return;
  try {
    const list = await invoke("cookies_status");
    if (list && list.length) {
      el.textContent = "已导入：" + list.join("、");
      el.title = "这些站的任务会自动带上 Cookie";
    } else {
      el.textContent = "没导入（YouTube、抖音、西瓜、小红书等会报「需要 Cookie」）";
      el.title = "";
    }
  } catch (e) { /* 内核没起来时忽略 */ }
}

/// 开关画法：class + aria-checked 一起改，读屏和样式都不会落下
function setSwitch(id, on) {
  const el = $(id);
  if (!el) return;
  el.classList.toggle("on", !!on);
  el.setAttribute("aria-checked", on ? "true" : "false");
}

async function loadSettings() {
  if (!invoke) return;
  try {
    state.settings = await invoke("get_settings");
    renderSettings();
    if (state.view === "all" && $("download-empty-title")) renderTasks();
  } catch (e) {
    console.warn("取设置失败", e);
  }
}

async function saveSettings() {
  if (!invoke || !state.settings) return;
  try {
    const msg = await invoke("save_settings", { settings: state.settings.settings });
    toast(msg);
    await loadSettings();
  } catch (e) {
    toast("保存失败：" + e);
  }
}

async function pickDir(key) {
  if (!invoke) return;
  const cur = state.settings?.[key]?.path || "";
  const picked = await invoke("pick_folder", { title: DIR_LABEL[key], current: cur });
  if (!picked) return;
  state.settings.settings["dir" + key[0].toUpperCase() + key.slice(1)] = picked;
  await saveSettings();
}

async function resetDir(key) {
  state.settings.settings["dir" + key[0].toUpperCase() + key.slice(1)] = "";
  await saveSettings();
}


// ---------- 视频网站工具（yt-dlp / ffmpeg） ----------

const TOOL_NAME = { "yt-dlp": "yt-dlp", ffmpeg: "ffmpeg" };

function toolText(t) {
  if (!t.exists) return "未安装";
  const src = t.source === "system" ? "系统里已有" : "";
  const size = t.size ? bytes(t.size) : "";
  const parts = [t.version ? "v" + t.version : "已安装", src, size].filter(Boolean);
  return parts.join(" · ");
}

async function loadTools() {
  if (!invoke) return;
  try {
    const list = await invoke("tools_status");
    for (const t of list) {
      const el = $("tool-" + t.key);
      const btn = $("btn-" + t.key);
      if (!el) continue;
      el.textContent = toolText(t);
      el.title = t.path;
      if (btn) btn.textContent = t.exists ? "重新安装" : "安装";
    }
  } catch (e) {
    console.warn("取工具状态失败", e);
  }
}

async function installTool(key) {
  if (!invoke) return;
  const el = $("tool-" + key);
  const btn = $("btn-" + key);
  if (btn) btn.disabled = true;
  el.textContent = "准备下载…";
  try {
    // force：按钮写着「重新安装」就真的要重下一份。
    // 之前没传 force，后端看到本地已有自带副本就直接返回，点了什么都不发生
    const t = await invoke("install_tool", { key, force: true });
    el.textContent = toolText(t);
    toast(`${TOOL_NAME[key] || key} 已就绪`);
  } catch (e) {
    el.textContent = "安装失败：" + e;
    toast("安装失败：" + e);
  } finally {
    if (btn) btn.disabled = false;
  }
}

// 下载进度是后端事件推过来的（同一个事件里带 stage：download / extract / done / error）
// 视频号与其他来源共用主窗口里的重复提示，只在用户确认后打开下载确认框。
async function handleWeChatReady({url, opts}) {
  let handedOff = false;
  let attemptedDialog = false;
  try {
    const choice = await askDuplicate(url, opts.dir, { foreground: true });
    if (!choice) return;
    opts.wechatDuplicateChecked = true;
    opts.wechatForce = !!choice.force;
    if (opts.wechatSkipConfirm) {
      const id = await invoke("wechat_confirm", {ticket:opts.wechatTicket, name:opts.name || "", dir:opts.dir || "", remember:false, force:!!choice.force});
      switchView("all");
      await refreshTasks();
      revealTask(id);
    } else {
      attemptedDialog = true;
      handedOff = !!(await openDialog("confirm", {url, opts}));
    }
  } catch (e) { toast(String(e)); }
  finally {
    if (!handedOff) await invoke("wechat_cancel", {ticket:opts.wechatTicket}).catch(() => {});
    if (!attemptedDialog) void nextPending();
  }
}

if (!DIALOG && window.__TAURI__?.event?.listen) {
  window.__TAURI__.event.listen("cloud-refresh-status",({payload})=>{
    if (payload.terminal && cloudRefresh?.id === payload.id) cloudRefresh = null;
    toast(payload.message);
  });
  window.__TAURI__.event.listen("cloud-resume-started", () => { toast("已收到百度网盘地址，正在核对原文件"); refreshTasks(); });
  window.__TAURI__.event.listen("alipan-renewing", ({ payload: id }) => {
    if (state.transferActions.get(id)?.label === "正在准备续传") setTransferAction(id, "正在获取新地址");
  });
  window.__TAURI__.event.listen("cloud-refreshed",({payload})=>{if(cloudRefresh?.id===payload.id)cloudRefresh=null;toast("新地址已自动更新到原任务，继续下载");refreshTasks();});
  window.__TAURI__.event.listen("wechat-ready", ({payload}) => handleWeChatReady(payload));
  window.__TAURI__.event.listen("reveal-history",({payload})=>revealHistoryRecord(payload.id));
  window.__TAURI__.event.listen("tool-progress", (ev) => {
    const p = ev.payload || {};
    if (p.key === "whisper") {
      if ($("whisper-install")?.dataset.installing) renderWhisperStatus(p.message, p);
      return;
    }
    const el = $("tool-" + p.key);
    if (!el) return;
    if (p.stage === "start") {
      // 首装提示：这几个字在设置页里看不到（用户多半在下载页），单独弹一次
      toast(p.message || "正在准备下载组件");
      return;
    }
    if (p.stage === "done") el.textContent = "已就绪";
    else if (p.stage === "extract") el.textContent = "正在解压…";
    else if (p.stage === "error") el.textContent = "失败：" + (p.message || "");
    else if (p.total) el.textContent = `${p.message} ${bytes(p.received)} / ${bytes(p.total)}`;
    else el.textContent = p.message || "下载中…";
  });
}

// ---------- 视图 ----------

/// 「清空历史」只在下载历史页、且真有记录时出现
function syncTrashClear() {
  const b = $("clear-trash-btn");
  if (b) b.hidden = state.view !== "trash" || !state.trash.length;
}

/// 设置页搜索：匹配标题、提示文字和下拉选项。标题命中就显示整张卡片，否则只留命中的行。
/// 用单独的 class 隐藏，不碰 hidden：有些行本来就按状态隐藏，清空搜索后要原样恢复
let settingsSearching = false;
function filterSettings(q) {
  const key = String(q || "").trim().toLowerCase();
  const pane = $("pane-settings");
  const text = (el) => [el.textContent, ...[...el.querySelectorAll("[data-tip]"), el].map((x) => x.dataset?.tip || ""), ...[...el.querySelectorAll("input")].map((x) => x.placeholder || "")].join(" ").toLowerCase();
  const guide = $("extension-install-guide");
  if (guide) {
    if (key && text(guide.querySelector(".extension-steps")).includes(key)) {
      if (!("beforeSearch" in guide.dataset)) guide.dataset.beforeSearch = String(guide.open);
      guide.open = true;
    } else if ("beforeSearch" in guide.dataset) {
      guide.open = guide.dataset.beforeSearch === "true";
      delete guide.dataset.beforeSearch;
    }
  }
  let any = false;
  pane.querySelectorAll(".set-card").forEach((card) => {
    const head = card.querySelector("h2");
    const headHit = !!key && !!head && text(head).includes(key);
    const groups = key && !headHit
      ? [...card.querySelectorAll("[data-search-together]")].filter(group => text(group).includes(key))
      : [];
    let hit = false;
    card.querySelectorAll(".set-row").forEach((row) => {
      const show = !key || headHit || text(row).includes(key) || groups.some(group => group.contains(row));
      row.classList.toggle("search-miss", !show);
      if (show && !row.hidden) hit = true;
    });
    // 卡片里的说明文字只在没有搜索时显示
    card.querySelectorAll(":scope > .set-hint").forEach((h) => h.classList.toggle("search-miss", !!key && !headHit && !text(h).includes(key)));
    const textHit = [...card.querySelectorAll(":scope > .set-hint")].some((h) => !h.classList.contains("search-miss"));
    card.classList.toggle("search-miss", !!key && !headHit && !hit && !textHit);
    if (!card.classList.contains("search-miss")) any = true;
  });
  let empty = $("set-search-empty");
  if (!empty) {
    empty = document.createElement("div");
    empty.id = "set-search-empty";
    empty.className = "set-search-empty";
    pane.querySelector(".scroll").prepend(empty);
  }
  empty.hidden = any || !key;
  // 设置页按命中的设置行计数
  setSearchCount(key ? [...pane.querySelectorAll(".set-card:not(.search-miss) .set-row:not(.search-miss)")].filter((r) => !r.hidden && !r.closest("details:not([open])")).length : null);
  empty.textContent = key ? `没有找到「${q.trim()}」相关的设置` : "";
  if (key) pane.querySelector(".scroll").scrollTop = 0;
}

async function switchView(view) {
  const wasLocalSubtitle = state.view === "local-subtitle";
  if (state.view !== view) {
    if (filesPanelId) closeFilesPanel();
    if (ctxOpen()) closeCtx();
    $("filter-pop").hidden = true;
  }
  if(state.view==="settings" && view!=="settings")suspendCloudSettings();
  state.view = view;
  document.querySelectorAll(".nav-item[data-view]").forEach((x) => {
    x.classList.toggle("active", x.dataset.view === view);
  });
  const isSettings = view === "settings";
  const isLocalSubtitle = view === "local-subtitle";
  const search = $("search");
  if (isLocalSubtitle) {
    search.value = localSubtitleQuery;
  } else if (isSettings !== settingsSearching) {
    search.value = "";
    state.query = "";
    filterSettings("");
  } else if (wasLocalSubtitle) {
    search.value = state.query;
  }
  settingsSearching = isSettings;
  $("search-clear").hidden = !search.value;
  search.placeholder = isSettings ? "搜索设置" : isLocalSubtitle ? "搜索字幕任务" : "搜索";
  $("pane-downloads").hidden = isSettings || isLocalSubtitle;
  $("pane-settings").hidden = !isSettings;
  $("pane-local-subtitle").hidden = !isLocalSubtitle;
  $("top-actions").toggleAttribute("data-subtitle-tools", isLocalSubtitle);
  $("new-btn-label").textContent = isLocalSubtitle ? "选择音视频" : "新建下载";
  $("new-btn").dataset.tip = isLocalSubtitle ? "选择本地音视频，生成原声字幕或用 AI 翻译（Ctrl+N）" : "新建下载（Ctrl+N）";
  $("new-btn").disabled = isLocalSubtitle && localSubtitlePicking;
  if (isSettings) setTaskSelectionCount(0);
  $("view-title").textContent = TITLE[view] || "下载中";
  renderSpeed();
  // 「清理全部失效记录」只在已完成页有意义
  const purge = $("purge-btn");
  if (purge) purge.hidden = view !== "done";
  $("start-all").hidden = view !== "all"; // 只在正在下载页
  // 排序只放在看记录的页面；正在下载页的顺序靠拖动
  const sortBtn = $("sort-btn");
  if (sortBtn) sortBtn.hidden = view === "all" || view === "settings";
  syncFilterBtn();
  syncSortIcon();
  // 「清空历史」只在下载历史页出现，而且要真有记录才给按钮
  syncTrashClear();
  // 下载历史要先拉一遍记录再画
  if (view === "trash") loadTrash(false);
  // 设置页没有速度卡和粘贴框
  if (isSettings) {
    loadSettings();
    loadAbout();
    loadTools();
    loadRpcInfo(); // 引擎可能刚起来，密钥这时才有值
    refreshCloudSettings();
    refreshExt();
    refreshExtensionFolder();
  }
  else if (isLocalSubtitle) {
    refreshLocalSubtitleSources();
    renderLocalSubtitleTasks();
    void refreshSubtitleService();
  }
  else renderAll();
}

// ---------- 数据 ----------

const taskRemovals = new Map();
function taskVisibleAfterRemove(task) {
  if (taskRemovals.has(task.id)) return false;
  if (!isGroup(task.id) || task.collectionFiles) return true;
  const members = groupMembers(task.id);
  return !members.length || members.some(member => !taskRemovals.has(member.id));
}
function confirmRemovedTasks() {
  if (!taskRemovals.size) return;
  const visibleIds = new Set([...rawTasks, ...state.tasks].map(task => task.id));
  for (const [id, removed] of taskRemovals) {
    if (removed && !visibleIds.has(id)) taskRemovals.delete(id);
  }
}

let refreshingTasks = null;
async function refreshTasks() {
  if (!invoke || !state.engineRunning) return;
  if (refreshingTasks) return refreshingTasks;
  refreshingTasks = Promise.resolve().then(async () => {
    try {
      state.tasks = mergeCreatingTasks(mergeGroups(await invoke("list_tasks")));
      confirmRemovedTasks();
      saveTaskSnapshot();
      refreshFileCounts();
      if (filesPanelId && state.tasks.some(task => task.id === filesPanelId && task.collectionFiles)) drawFilesPanel();
      updateSmoothSpeed();
      watchLastPiece();
      watchStall();
      playDoneSound();
      notifyCollections();
      notifyXpcParseFailures(state.tasks);
      // 封面补拉跟着任务刷新走：不管当前看哪个页面（哪怕列表是空的），补拉规则都得每秒过一遍
      fillThumbs();
      checkCollisions();
      // 看着下载历史时跟着刷文件状态：用户可能刚在资源管理器里删了文件
      if (state.view === "trash" && Date.now() - trashLoadedAt > 3000) loadTrash(false);
      if (state.view !== "settings") renderAll();
    } catch (e) {
      console.warn("取任务失败", e);
    }
  });
  try { return await refreshingTasks; } finally { refreshingTasks = null; }
}

let trashLoadedAt = 0;
let trashLoad = null;
let trashRevision = 0;
let trashLoadError = "";

/// 启动时内核要过一会儿才能列出任务。先把上次的列表画出来（速度清零），内核好了再换成真的。
/// 存的是还没下完的任务（文件列表去掉，免得太大），最多 300 条，最多 10 秒存一次
const TASK_SNAP_KEY = "sd.taskSnapshot";
let snapSavedAt = 0;
function saveTaskSnapshot() {
  if (Date.now() - snapSavedAt < 10000) return;
  snapSavedAt = Date.now();
  try {
    const keep = state.tasks.filter((t) => !t.creating && t.status !== "done").slice(0, 300).map((t) => {
      const c = { ...t, meta: t.meta ? { ...t.meta, res: t.meta.res ? { ...t.meta.res, files: [] } : t.meta.res } : t.meta };
      if (c.progress) c.progress = { ...c.progress, speed: 0 };
      c.speed = 0;
      return c;
    });
    localStorage.setItem(TASK_SNAP_KEY, JSON.stringify(keep));
  } catch (_) {}
}
function showTaskSnapshot() {
  if (state.tasks.length) return;
  try {
    const list = JSON.parse(localStorage.getItem(TASK_SNAP_KEY) || "[]");
    if (!list.length) return;
    state.tasks = list;
    renderAll();
  } catch (_) {}
}

/// 长时间没进展的任务：id -> { bytes, at, tries }。自动暂停再继续一次，常常就恢复了，
/// 不用用户动手；重试间隔逐渐拉长（10、30、60 分钟），不会一直打扰内核。
/// 下完最后一点的情况归 lastPiece 管
const stallSeen = {};
const STALL_META_MS = 5 * 60000; // 磁力拿不到文件信息
const STALL_MS = 10 * 60000; // 已经开始下，但进度不动
function stallOf(t) {
  const s = stallSeen[t.id];
  // 迅雷的任务进度是从迅雷界面读的，读数一时没更新不代表卡住，不做这项判断
  if (!s || t.status !== "running" || t.stage || t.shandianVerification === "checking" || String(t.id).startsWith("xl:")) return null;
  const idle = Date.now() - s.at;
  const bt = isBt(t);
  const retried = s.tries ? `，已自动重试 ${s.tries} 次` : "";
  if (bt && !t.meta?.res?.size && idle > STALL_META_MS) return { main: "找不到资源", sub: "可能已经没人分享" };
  if (idle <= STALL_MS && !s.tries) return null;
  return bt ? { main: "没有进度", sub: `暂时没有可用来源${retried}` } : { main: "没有响应", sub: "10 分钟没进度，可以暂停后重试" };
}
function watchStall() {
  const now = Date.now();
  const alive = new Set();
  for (const t of state.tasks) {
    // 迅雷的任务不归这里自动暂停重试
    if (t.status !== "running" || String(t.id).startsWith("xl:")) continue;
    alive.add(t.id);
    const bytes = t.progress?.downloaded || 0;
    const s = stallSeen[t.id];
    // 只有真的多下了才算恢复。重试后内核可能短暂报 0，不能当成有进展
    if (!s || bytes > s.bytes) stallSeen[t.id] = { bytes, at: now, tries: 0 };
    else if (autoRetryable(t) && now - s.at > stallWait(s.tries)) autoRetry(t, s);
  }
  for (const id of Object.keys(stallSeen)) if (!alive.has(id) && !stallRetrying.has(id)) delete stallSeen[id];
}

const stallRetrying = new Set();
const stallWait = (tries) => [10, 30, 60][Math.min(tries, 2)] * 60000;
const autoRetryable = (t) => !/^(?:nas:)?(?:v:|v-|pp:|cloud:|xl:|grp:)/.test(String(t.id)) && !t.stage && t.shandianVerification !== "checking" && !lastPiece[t.id]?.waiting;
async function autoRetry(t, s) {
  if (stallRetrying.has(t.id)) return;
  stallRetrying.add(t.id);
  s.tries += 1;
  s.at = Date.now();
  try {
    await invoke("pause_task", { id: t.id });
    await new Promise((r) => setTimeout(r, 1500));
    await invoke("resume_task", { id: t.id });
  } catch {
    // 下一轮再试
  } finally {
    stallRetrying.delete(t.id);
  }
}

/// 卡在最后一点的 BT 任务：id -> { bytes, at, tries, retryAt, waiting }
/// 末块常和没选中的小文件共用一个分片，或者网上的源很少。30 秒不动就说明情况；
/// 干等超过 1 分钟让内核重新校验（Mac 实测几秒内就能接着下），最多 3 次、间隔 90 秒
const lastPiece = {};
function watchLastPiece() {
  const now = Date.now();
  const stuck = new Set();
  for (const t of state.tasks) {
    const total = t.meta?.res?.size || 0;
    const done = t.progress?.downloaded || 0;
    if (t.status !== "running" || !isBt(t) || t.shandianVerification === "checking" || !total || done >= total || done / total <= 0.995) continue;
    stuck.add(t.id);
    const p = lastPiece[t.id];
    if (!p || p.bytes !== done) {
      lastPiece[t.id] = { bytes: done, at: now, tries: 0, retryAt: 0, waiting: false };
      continue;
    }
    p.waiting = now - p.at > 30000;
    if (now - p.at > 60000 && !t.progress?.speed && p.tries < 3 && now - p.retryAt > 90000) {
      p.tries += 1;
      p.retryAt = now;
      invoke("verify_task", { id: t.id }).catch((e) => console.warn("重新校验失败", e));
    }
  }
  for (const id of Object.keys(lastPiece)) if (!stuck.has(id)) delete lastPiece[id];
}

function isBt(t) {
  return t.kind === "磁力" || t.kind === "种子文件";
}

/// 目录里已有同名文件、下载被跳过的任务（列表里查不到的那种，比如文件是以前下的）：
/// 问一次要不要再下一份，每条只问一次
const collisionAsked = new Set();
async function confirmBaiduCopy(task) {
  const yes = await askYes(
    "保存位置已有同名文件",
    `「${task.name || "这个文件"}」已有一份。要把这次下载的内容另存一份吗？`,
    "另存一份",
  );
  if (!yes) return;
  try {
    await invoke("save_baidu_copy", { id: task.id });
    refreshTasks();
  } catch (error) {
    toast("保存失败：" + error);
  }
}
async function checkCollisions() {
  for (const t of [...state.tasks, ...rawTasks.filter(task => task.collided && collectionForEpisode(task.id))]) {
    if (!t.collided || collisionAsked.has(t.id)) continue;
    collisionAsked.add(t.id);
    if (String(t.id).startsWith("bd:")) {
      await confirmBaiduCopy(t);
      continue;
    }
    const downloaded = String(t.shandianError || "").includes("已保留下载结果");
    const yes = await askYes(
      "目录里已有同名文件",
      downloaded
        ? `「${t.name || ""}」的成品已经下载。另存一份时，视频和字幕会使用同一个编号。`
        : `「${t.name || ""}」已经在保存目录里，这次没有重复下载。\n如果想要另一种清晰度或字幕，可以再下一份，文件名会自动加 (1)、(2)。`,
      downloaded ? "另存一份" : "再下一份",
    );
    try {
      await invoke(yes ? "video_copy_anyway" : "video_dismiss_collision", { id: t.id });
    } catch (e) {
      toast("操作失败：" + e);
    }
    refreshTasks();
  }
}

/// 刚下完的任务放一声「叮—咚」（Resources/done.wav，和 Mac 版同一个文件）
const doneAudio = new Audio("assets/done.wav");
const observedCollections = new Map();

function notifyCollections() {
  for (const task of state.tasks) {
    if (!task.collectionFiles) continue;
    const previous = observedCollections.get(task.id);
    const downloading = ["running", "wait"].includes(task.status);
    const polishing = !!task.collectionPolishBusy;
    if (task.status === "done" && previous?.downloading && state.settings?.settings.notifyOnFinish) {
      invoke("notify_collection", { id: task.id, title: task.name }).catch(() => {});
    }
    if (previous?.polishing && !polishing && task.status === "done" && task.collectionFiles.every(file => file.taskId)) {
      const heading = task.collectionPolishFailed ? `字幕处理结束，${task.collectionPolishFailed} 集失败` : "字幕处理完成";
      invoke("notify_collection", { id: task.id, title: task.name, heading }).catch(() => {});
    }
    observedCollections.set(task.id, { downloading: downloading || (!!previous?.downloading && task.status === "pause"), polishing });
  }
}
function playDoneSound() {
  // 跳过下载的（文件本来就在）不算刚下完，别响
  const now = state.tasks.filter((t) => t.status === "done" && !t.collided).map((t) => t.id);
  // 又跑起来的任务（换后缀再下一份）下完要再响一次
  for (const t of state.tasks) if (t.status === "running") state.seenDone.delete(t.id);
  const fresh = now.filter((id) => !state.seenDone.has(id));
  now.forEach((id) => state.seenDone.add(id));
  // 首次载入时把历史任务都记成「已见过」，不然一开 App 就响一串
  if (state.firstLoad) {
    state.firstLoad = false;
    return;
  }
  if (fresh.length) {
    doneAudio.currentTime = 0;
    doneAudio.play().catch(() => {});
  }
}

/// 「关于」里的内核信息：运行状态、端口、数据目录
async function loadAbout() {
  if (!invoke) return;
  try {
    const s = await invoke("engine_status");
    state.engine = s;
    $("about-engine").textContent = s.running ? `运行中 · 127.0.0.1:${s.port}` : "未启动";
    $("about-engine").title = s.exe;
  } catch (e) {
    console.warn("取内核信息失败", e);
  }
}

let refreshingEngine = null;
async function refreshEngine() {
  if (!invoke) return;
  if (refreshingEngine) return refreshingEngine;
  refreshingEngine = Promise.resolve().then(async () => {
    try {
      const s = await invoke("engine_status");
      const changed = s.running !== state.engineRunning;
      state.engineRunning = s.running;
      $("engine-dot").className = "dot" + (s.running ? " on" : state.busy ? " busy" : "");
      // 正常时这一行整体隐藏（CSS 里 .engine 默认 display:none），只有没起来才冒出来提醒
      document.body.classList.toggle("engine-down", !s.running && !state.busy);
      $("engine-text").textContent = s.running ? "内核运行中" : state.busy ? "正在启动…" : "内核没在运行，任务不会开始";
      $("engine-btn").textContent = s.running ? "停止" : "启动";
      if (changed && s.running) refreshTasks();
    } catch (e) {
      console.warn("取内核状态失败", e);
    }
  });
  try { return await refreshingEngine; } finally { refreshingEngine = null; }
}

async function toggleEngine() {
  if (!invoke || state.busy) return;
  if (state.engineRunning) {
    await invoke("engine_stop");
    state.engineRunning = false;
    state.tasks = [];
    state.seenDone.clear();
    renderAll();
    refreshEngine();
    return;
  }
  state.busy = true;
  $("engine-text").textContent = "启动中…";
  $("engine-dot").className = "dot busy";
  try {
    const ver = await invoke("engine_start");
    state.engineRunning = true;
    console.log("内核版本", ver);
  } catch (e) {
    toast("内核启动失败：" + e);
  } finally {
    state.busy = false;
    refreshEngine();
    refreshTasks();
  }
}

/// 新建弹窗一次贴多条时的排队：一条处理完（直投完／确认完／取消掉）再上下一条，
/// 不然几条挤着同时弹确认框。格式 { url, opts }
let pendingLinks = [];

/// 开着的独立窗口：label → 类型。还在这里就关了的，算用户取消
const openDialogs = new Map();
const browserHandoffDialogs = new Map();

function cancelBrowserHandoff(id) {
  if (id) invoke?.("cancel_browser_handoff", { id }).catch(() => {});
}

async function openDialog(kind, payload) {
  try {
    const label = await invoke("open_dialog", { kind, payload });
    openDialogs.set(label, kind);
    if (payload.opts?.browserHandoffId) browserHandoffDialogs.set(label, payload.opts.browserHandoffId);
    if (pushOpening && kind === "confirm" && !payload.opts?.collection && !payload.opts?.browserHandoffId) {
      pushDialog = label;
      pushOpening = false;
    }
    return label;
  } catch (e) {
    cancelBrowserHandoff(payload.opts?.browserHandoffId);
    toast(String(e));
    if (kind === "new") pendingLinks = [];
    else nextPending();
  }
}

/// 独立窗口：取回主窗口交代的内容并显示
let confirmFitFrame=0, confirmAutoHeight=0, confirmMonitor=null;
async function keepConfirmOnScreen(me,height) {
  const bounds=confirmMonitor?.workArea || confirmMonitor;
  if (!bounds || !me.outerPosition || !me.setPosition) return;
  const position=await me.outerPosition().catch(()=>null);
  if (!position) return;
  const scale=confirmMonitor.scaleFactor || 1;
  const y=Math.max(bounds.position.y+8*scale,Math.min(position.y,bounds.position.y+bounds.size.height-(height+8)*scale));
  if (Math.abs(y-position.y)>scale) await me.setPosition(new window.__TAURI__.dpi.PhysicalPosition(position.x,Math.round(y))).catch(()=>{});
}
function fitConfirmDialog() {
  if (!DIALOG || !dialogShown || $("confirm").hidden || confirmFitFrame) return;
  confirmFitFrame=requestAnimationFrame(async()=>{
    confirmFitFrame=0;
    // Once the user resizes the window, keep their size and use the body scrollbar.
    if (confirmAutoHeight && Math.abs(window.innerHeight-confirmAutoHeight)>2) return;
    const box=$("confirm").querySelector(".modal"), body=box.querySelector(".modal-body");
    const extra=box.offsetHeight-body.clientHeight;
    const available=confirmMonitor?.workArea ? confirmMonitor.workArea.size.height/confirmMonitor.scaleFactor : window.screen.availHeight;
    const height=Math.min(Math.max(240,available-80),Math.max(240,$("cf-fields").scrollHeight+extra));
    if (Math.abs(window.innerHeight-height)<2) return;
    confirmAutoHeight=height;
    const me=window.__TAURI__.window.getCurrentWindow();
    await me.setSize(new window.__TAURI__.dpi.LogicalSize(window.innerWidth,height)).catch(()=>{});
    await keepConfirmOnScreen(me,height);
  });
}
async function startDialogWindow() {
  document.body.classList.add("dialog-window");
  const job = await invoke("dialog_payload");
  if (!job) return closeDialogWindow();
  window.__sdSetTheme(job.theme || window.__sdTheme);
  const me = window.__TAURI__.window.getCurrentWindow();
  enableDialogDrag(me);
  if (job.kind === "substyle") {
    await showSubStyleDialog(me, job.payload);
    return;
  }
  if (job.kind === "new") {
    openNewSheet(job.payload?.text);
  } else {
    const loading = dialogProgress("新建下载", "正在读取下载选项…");
    await me.show();
    me.setFocus?.().catch(() => {});
    try {
      await loadSettings();
      if (window.__TAURI__.window.currentMonitor) confirmMonitor = await window.__TAURI__.window.currentMonitor().catch(() => null);
      await askConfirm(job.payload.url, job.payload.opts);
      if (!cf) {
        setProbeState(loading.querySelector("[role=status]"), "无法读取这条任务的下载选项", false);
        return;
      }
      $("confirm").hidden = false;
      me.setTitle($("cf-title").textContent);
      loading.remove();
    } catch (error) {
      setProbeState(loading.querySelector("[role=status]"), "读取下载选项失败：" + (error?.message || String(error)), false);
      return;
    }
  }
  // 窗口高度跟内容走，不留大片空白；太长才在框内滚动
  const box = (job.kind === "new" ? $("new-sheet") : $("confirm")).querySelector(".modal");
  const body = box.querySelector(".modal-body");
  const extra = box.offsetHeight - body.clientHeight;
  const h = Math.min(job.kind === "new" ? 520 : Math.max(240,window.screen.availHeight-80), Math.max(job.kind === "new" ? 280 : 240, (job.kind === "new" ? body.scrollHeight : $("cf-fields").scrollHeight) + extra));
  await me.setSize(new window.__TAURI__.dpi.LogicalSize(720, h)).catch(() => {});
  if(job.kind!=="new"){confirmAutoHeight=h;await keepConfirmOnScreen(me,h);}
  await me.show();
  dialogShown=true;me.setFocus?.();
  if(job.kind!=="new")requestAnimationFrame(()=>beginConfirmLookups());
}

/// 独立窗口（新建、确认、字幕样式）统一的拖动：按在任何不是控件的地方都能拖窗口，
/// 不用再给每个元素单独标 data-tauri-drag-region（那个只对元素本身生效，子元素、留白处都拖不动）。
/// 双击、点在滚动条上不算
function enableDialogDrag(me) {
  // #cf-url 是 span，不在控件列表里时 mousedown 会启动原生窗口拖动，把后面的 click 整个吞掉：
  // 「点击复制链接」的提示能看到、点了却什么都没发生，就是这么来的。
  const CONTROLS = "button, input, textarea, select, a, label, .select-wrap, .select-menu, .seg, .ss-range, .switch, [contenteditable], .acc-pop, .info, #cf-url";
  document.addEventListener("mousedown", (e) => {
    if (e.button !== 0 || e.detail > 1) return;
    const el = e.target;
    if (!(el instanceof Element) || el.closest(CONTROLS)) return;
    // 点在滚动条上：留给滚动
    if (el.scrollHeight > el.clientHeight && e.offsetX > el.clientWidth) return;
    // 开始拖之前先把开着的下拉、右键菜单收起来（拖动会吞掉后面的 click，靠 click 收的菜单就收不了）
    document.querySelectorAll(".ctx-menu:not([hidden]), .select-menu:not([hidden]), .acc-pop:not([hidden])").forEach((m) => { m.hidden = true; });
    me.startDragging?.().catch?.(() => {});
  });
}

async function submitDialog(result) {
  const me = window.__TAURI__.window.getCurrentWindow();
  await window.__TAURI__.event.emitTo("main", "dialog-submit", { label: me.label, result });
  await closeDialogWindow();
}

function closeDialogWindow() {
  return window.__TAURI__.window.getCurrentWindow().close();
}

if (!DIALOG && window.__TAURI__?.event?.listen) {
  window.__TAURI__.event.listen("reveal-task",({payload})=>{refreshTasks().then(()=>revealTask(payload.id));});
  window.__TAURI__.event.listen("dialog-submit", ({ payload: { label, result } }) => {
    openDialogs.delete(label);
    browserHandoffDialogs.delete(label);
    if ("feishuId" in result || "cloudShareId" in result) {
      switchView("all");
      const id = result.cloudShareId || result.feishuId;
      refreshTasks().then(() => { if (id) revealTask(id); });
      nextPending();
      return;
    }
    if (result.baiduId) {
      showBaiduTask(result.baiduId);
      return;
    }
    if (result.baiduHandled) {
      nextPending();
      return;
    }
    if (result.wechatId) {
      if (result.remember && state.settings) {
        state.settings.settings.confirmNew = false;
        setSwitch("sw-confirm", false);
      }
      switchView("all");
      refreshTasks();
      revealTask(result.wechatId);
      nextPending();
      return;
    }
    if (result.substyle) {
      const { ok, fail, err } = result.substyle;
      const local = result.substyle.local;
      if (result.substyle.localBatch) return void applyLocalSubtitleBatchStyle(result.substyle.localBatch);
      if (local) {
        const job = localSubtitleTasks.find(task => task.id === local.id && task.output === local.previous);
        if (job) {
          if (local.configureOnly) job.nextLook = local.look;
          else {
            job.output = local.output;
            job.look = local.look;
            job.nextLook = local.look;
          }
          saveLocalSubtitleTasks();
        }
      }
      if (local?.configureOnly) return toast("这条任务将使用所选字幕样式");
      toast(fail ? `已更新 ${ok} 个视频的字幕样式，${fail} 个没改成：${err}` : ok > 1 ? `已更新 ${ok} 个视频的字幕样式` : "字幕样式已更新");
      return;
    }
    if (result.links) {
      pendingLinks = [...new Set(result.links)].map((url) => ({ url, opts: {} }));
      nextPending();
    } else {
      finishConfirm({ ...result, selections: new Map(result.selections) });
    }
  });
  window.__TAURI__.event.listen("dialog-closed", ({ payload: label }) => {
    cancelBrowserHandoff(browserHandoffDialogs.get(label));
    browserHandoffDialogs.delete(label);
    const kind = openDialogs.get(label);
    for (const [key, request] of localSubtitleStyleRequests) {
      if (request.label === label) localSubtitleStyleRequests.delete(key);
    }
    if (!openDialogs.delete(label)) return;
    if (kind === "substyle") return;
    if (kind === "new") pendingLinks = [];
    else nextPending();
  });
}

/// 投排队里的下一条；队列空了就是无事可做
let extBuffer = [];
let extTimer;
/// 批量投来的文件名和鉴权头。合成一批后要靠它们下载，丢了网盘直链就 403
const extInfo = new Map();

/// 正在等确认的那个推送弹窗。助手「全部推送」是一条条发的，间隔可能很长，后来的都并进这个框
let pushDialog = null;
let pushOpening = false;

let cloudRefresh = null;
const cloudHomes = {"阿里云盘":"https://www.alipan.com/drive/file/all","夸克网盘":"https://pan.quark.cn/list","UC 网盘":"https://drive.uc.cn/","百度网盘":"https://pan.baidu.com/disk/main","123 云盘":"https://yun.123pan.cn/","天翼云盘":"https://cloud.189.cn/web/main/","移动云盘":"https://yun.139.com/w/","迅雷云盘":"https://pan.xunlei.com/","光鸭云盘":"https://www.guangyapan.com/"};
const cloudKind = t => String(t.kind || "").replace(/^NAS · /, "");
const canBaiduWebResume = t => String(t.id).startsWith("bd:") && t.meta?.req?.labels?.baiduWebResume === "true";
const canCloudRefresh = t => canBaiduWebResume(t) || !String(t.id).startsWith("bd:") && !/^(?:nas:)?cloud:/.test(String(t.id)) && !String(t.id).startsWith("nas:") && (/^(https?:|shandian-multi:)/.test(String(t.meta?.req?.url || ""))) && !!cloudHomes[cloudKind(t)];
const isLocalBaiduHttp = t => !String(t.id).includes(":") && cloudKind(t) === "百度网盘" && /^https?:/.test(t.meta?.req?.url || "");
const isLocalAliMulti = t => !String(t.id).includes(":") && cloudKind(t) === "阿里云盘" && String(t.meta?.req?.url || "").startsWith("shandian-multi:");
const isLocalQuarkBound = t => !String(t.id).includes(":") && cloudKind(t) === "夸克网盘" && !!t.meta?.req?.labels?.["shandian.quarkResume"];
const pendingBaiduRenewals = new Set();
let alipanResumeAssociation = null;
const needsCloudRefresh = t => (t.status === "pause" && isLocalBaiduHttp(t)) || (t.status === "error" && (isLocalAliMulti(t) || isLocalQuarkBound(t))) || t.status === "error" && canCloudRefresh(t)
  && /(?:\b(?:http(?:\s+status)?(?:\s+code)?|status|code)[=: ]+)(?:401|403|404|410)\b|(?:链接|下载地址|签名)(?:已)?(?:过期|失效)/i.test(t.shandianError || "");
const cloudResumeLinkProviders = new Set(["夸克网盘","UC 网盘","移动云盘","123 云盘"]);
const refreshName = name => String(name || "").replace(/\\/g,"/");
function setTransferAction(id, label, loading = true) {
  if (label) state.transferActions.set(id, { label, loading });
  else state.transferActions.delete(id);
  if (state.view !== "settings") renderTasks();
}

async function controlTaskWithFeedback(id, action) {
  if (state.transferActions.has(id)) return false;
  setTransferAction(id, action === "pause" ? "正在暂停" : "正在继续");
  try {
    await invoke(`${action}_task`, { id });
    await refreshTasks();
    return true;
  } finally {
    setTransferAction(id, null);
  }
}

async function beginCloudRefresh(t, fromContinue = false) {
  const home = cloudHomes[String(t.kind || "").replace(/^NAS · /,"")];
  if (!home || String(t.id).startsWith("nas:")) return toast("此来源暂不支持换链续传");
  let aliBrowserConfirmed = false;
  if (isLocalQuarkBound(t)) {
    if (state.transferActions.has(t.id)) return false;
    setTransferAction(t.id, "正在获取夸克新地址");
    try {
      await invoke("resume_quark_multi", {id:t.id, refresh:!fromContinue});
      await refreshTasks();
      return true;
    } finally {
      setTransferAction(t.id, null);
    }
  }
  if (isLocalAliMulti(t)) {
    if (state.transferActions.has(t.id)) return false;
    setTransferAction(t.id, "正在准备续传");
    try {
      const request = { id: t.id, refresh: !fromContinue };
      let result = await invoke("resume_alipan_multi", request);
      if (result?.state === "needsLogin") {
        setTransferAction(t.id, "等待关联", false);
        if (alipanResumeAssociation) {
          toast("请先完成正在进行的阿里云盘关联");
          return false;
        }
        alipanResumeAssociation = reconnectAlipanForResume(t.id, result).finally(() => { alipanResumeAssociation = null; });
        if (!await alipanResumeAssociation) return false;
        setTransferAction(t.id, "正在获取新地址");
        result = await invoke("resume_alipan_multi", request);
        if (result?.state === "needsLogin") throw new Error(result.message);
      }
      await refreshTasks();
      return true;
    } catch (error) {
      const reason = String(error);
      if (!reason.includes("打开原文件所在的网盘文件夹")) throw error;
      const open = await askChoice({title:"继续阿里云盘下载",desc:reason,buttons:[
        {label:"取消",value:false},{label:"打开网盘",value:true,primary:true}
      ]});
      if (!open) return;
      aliBrowserConfirmed = true;
    } finally {
      setTransferAction(t.id, null);
    }
  }
  const baiduResume = canBaiduWebResume(t);
  if (baiduResume && fromContinue && t.meta?.req?.labels?.baiduCachedResume === "true") {
    toast("正在从原进度继续下载…");
    try { await invoke("resume_task", {id:t.id}); return; }
    catch (error) { if (!String(error).includes("打开百度网盘续传")) throw error; }
  }
  const contextual=fromContinue && (baiduResume || needsCloudRefresh(t));
  const backgroundBaidu = isLocalBaiduHttp(t);
  const noRecordedProgress = !baiduResume && t.status === "error" && Number(t.progress?.downloaded) === 0;
  if (!aliBrowserConfirmed && (!contextual || noRecordedProgress)) {
    const desc = noRecordedProgress ? "内核记录的已下载字节为 0。获取新地址后可能从头下载。" : "打开网盘后，闪电会尝试接着原进度下载。需要时请在网页登录。";
    const v=await askChoice({title:"继续原下载",desc:backgroundBaidu && !noRecordedProgress ? "将从百度网盘获取新地址并继续原任务。" : desc,buttons:[{label:"取消",value:false},{label:backgroundBaidu?"获取新地址":"打开网盘",value:true,primary:true}]});
    if(!v)return;
  }
  toast("正在核对原任务文件与进度…");
  if (ACTIVE.has(t.status)) await invoke("pause_task",{id:t.id});
  const single=!String(t.meta?.req?.url || "").startsWith("shandian-multi:");
  if (baiduResume) {
    const token = await invoke("multi_refresh_prepare", {id:t.id});
    const url = new URL(home);
    url.searchParams.set("shandian-refresh", token);
    await invoke("open_url", {url:url.href});
    toast("正在获取原文件地址…");
    return;
  }
  if (backgroundBaidu) {
    if (pendingBaiduRenewals.has(t.id)) return;
    pendingBaiduRenewals.add(t.id);
    try {
      toast("正在后台获取百度网盘下载地址…");
      const reason = await invoke("baidu_http_renew", {id:t.id});
      if (!reason) { toast("已更新下载地址，原任务已继续"); await refreshTasks(); return; }
      const open = await askChoice({title:"需要在百度网盘选取文件",desc:reason,buttons:[
        {label:"取消",value:false},{label:"打开网盘",value:true,primary:true}
      ]});
      if (!open) return;
    } finally { pendingBaiduRenewals.delete(t.id); }
  }
  const info=single ? {files:[{name:t.meta?.res?.files?.[0]?.name}]} : await invoke("multi_task_info",{id:t.id});
  const stats=single ? [{index:0,selected:true,status:"error"}] : await invoke("task_file_list",{id:t.id});
  const all=new Set((info.files || []).filter(f=>f.name).map(f=>refreshName(f.name)));
  const wanted=new Set(stats.filter(f=>f.selected && f.status!=="done").map(f=>refreshName(info.files?.[f.index]?.name || f.name)).filter(Boolean));
  if (!wanted.size) return toast("没有需要更新地址的文件");
  const token=await invoke("multi_refresh_prepare",{id:t.id});
  cloudRefresh={id:t.id,kind:t.kind,all,wanted,files:new Map(),at:Date.now()};
  if(contextual && cloudResumeLinkProviders.has(cloudKind(t))){
    try {
      await invoke("cloud_resume_account_link",{token});
      toast("已打开网盘，登录后继续原下载");
      return;
    } catch { /* The same browser can still provide a fresh link. */ }
  }
  const url=new URL(home);url.searchParams.set("shandian-refresh",token);
  try { await invoke("open_url",{url:url.href}); }
  catch(e) { cloudRefresh=null;throw e; }
  toast("正在自动获取新地址；未找到时请进入网盘原文件夹");
}

async function reconnectAlipanForResume(id, result) {
  const method = await askChoice({
    title: "重新关联阿里云盘",
    desc: "使用浏览器账号时，闪电会验证当前登录的账号。匹配原任务后自动继续下载。",
    buttons: [
      { label: "取消", value: null },
      { label: "使用浏览器账号重新关联", value: "browser" },
      { label: "客户端扫码", value: "client", primary: true },
    ],
  });
  if (!method) return false;
  const dismiss = toast(method === "browser" ? "正在打开阿里云盘网页…" : "正在打开扫码窗口…");
  try {
    const login = await invoke("cloud_account_link", { provider: "ali", origin: "", method,
      changeAccount: !!result.changeAccount, ...(method === "browser" ? { resumeTaskId: id } : {}) });
    if (method === "browser" && login?.ticket && ["pending", "linking"].includes(login.state)) {
      return await waitForAlipanResumeBrowser(login.ticket);
    }
    if (login?.state === "ready") return true;
    if (login?.state === "cancelled") return false;
    throw new Error(login?.message || "阿里云盘关联未完成，已保留下载进度。");
  } finally {
    dismiss();
  }
}

async function waitForAlipanResumeBrowser(ticket) {
  const controller = new AbortController();
  let result;
  const receive = value => {
    if (["ready", "error", "cancelled"].includes(value?.state)) {
      result = value;
      controller.abort();
    }
  };
  const action = name => invoke("cloud_account_browser_action", { ticket, action: name });
  const unlisten = await window.__TAURI__.event.listen("cloud-account-linked", ({ payload }) => {
    if (payload?.ticket === ticket && payload.provider === "ali" && payload.target === "local") receive(payload);
  });
  const timeout = setTimeout(() => receive({ state: "error", message: "浏览器关联已超时，已保留下载进度。" }), 600_000);
  try {
    receive(await action("open"));
    if (!controller.signal.aborted) {
      await askChoice({ title: "等待浏览器关联", signal: controller.signal,
        desc: "正在确认浏览器登录的账号。需要时请在阿里云盘网页登录或切换到原账号，匹配后会自动继续下载。",
        buttons: [{ label: "取消", value: null }] });
    }
    if (result?.state === "error") throw new Error(result.message);
    return result?.state === "ready";
  } finally {
    clearTimeout(timeout);
    unlisten();
    if (result?.state !== "ready") await action("cancel").catch(() => {});
  }
}
async function acceptCloudRefresh(items) {
  const job=cloudRefresh;
  if(!job)return items;
  if(Date.now()-job.at>10*60000){cloudRefresh=null;toast("等待新地址已超时，请重新选择换链续传");return items;}
  const matching=items.filter(x=>job.all.has(refreshName(x.name)));
  if(!matching.length)return items;
  const remaining=items.filter(x=>!job.all.has(refreshName(x.name)));
  for(const x of matching)if(job.wanted.has(refreshName(x.name))) job.files.set(refreshName(x.name),{url:x.url,name:refreshName(x.name),headers:x.headers || []});
  if(job.files.size<job.wanted.size){toast(`已收到 ${job.files.size}/${job.wanted.size} 个新地址`);return remaining;}
  if(job.applying)return remaining;
  job.applying=true;
  try {
    await invoke("multi_refresh_links",{id:job.id,files:[...job.files.values()]});
    cloudRefresh=null;toast("已更新原任务地址，继续下载");await refreshTasks();
  }catch(e){job.files.clear();toast(`未能完成换链续传，原任务和进度保留：${e}`);}
  finally {job.applying=false;}
  return remaining;
}

async function flushExtBuffer() {
  // 上一批的框还在打开的路上（比如正在问重复），等它开好再并进去
  if (pushOpening) {
    extTimer = setTimeout(flushExtBuffer, 400);
    return;
  }
  const seen = new Set();
  let items = extBuffer.filter((x) => !seen.has(x.url) && seen.add(x.url));
  extBuffer = [];
  items = await acceptCloudRefresh(items);
  if (!items.length) return;
  for (const x of items) {
    extInfo.set(x.url, x);
    if (x.name) grabNames.set(x.url, x.name);
  }
  if (pushDialog && openDialogs.has(pushDialog)) {
    await window.__TAURI__.event.emitTo(pushDialog, "dialog-append", { items: items.map(({ url, name, size, sizeLabel }) => ({ url, name, size, sizeLabel })) });
    return;
  }
  pushOpening = true;
  // 超时兜底：用户取消了重复询问时不会有框打开
  setTimeout(() => { pushOpening = false; }, 8000);
  if (items.length === 1) return submitLink(items[0].url, { name: items[0].name, headers: items[0].headers, size: items[0].size, sizeLabel: items[0].sizeLabel });
  const infos = await Promise.all(items.map((x) => invoke("target_info", { link: x.url }).catch(() => null)));
  if (infos.some((info) => info?.collection || info?.baiduShare)) {
    pendingLinks.push(...items.map(({ url, name, headers, size, sizeLabel }) => ({ url, opts: { name, headers, size, sizeLabel } })));
    return nextPending();
  }
  await submitBatch(items.map((x) => x.url), [...new Set(infos.filter(Boolean).map((i) => i.kind))]);
}

async function nextPending() {
  if (!pendingLinks.length) return;
  const head = pendingLinks.shift();
  if (BAIDU_SHARE.test(head.url) || isFeishuDocument(head.url) || wechatShareUrl(head.url)) return submitLink(head.url, head.opts || {});
  const plain = (x) => !x.opts || !Object.keys(x.opts).length;
  // 带文件名、鉴权头的（扩展投来的）要单独走，合并了这些信息就丢了
  if (!plain(head) || !pendingLinks.some(plain)) return submitLink(head.url, head.opts || {});
  const rest = pendingLinks.filter((item) => plain(item) && !BAIDU_SHARE.test(item.url) && !isFeishuDocument(item.url) && !wechatShareUrl(item.url));
  if (!rest.length) return submitLink(head.url, head.opts || {});
  const infos = await Promise.all(
    [head, ...rest].map((x) => invoke("target_info", { link: x.url }).catch(() => null))
  );
  const key = (i) => i && `${i.dir}|${!!i.videoOptions}|${!!i.supportsSubs}`;
  if (!infos[0] || infos[0].collection) return submitLink(head.url, {}); // 合集各自勾选
  const same = rest.filter((_, n) => !infos[n + 1]?.collection && key(infos[n + 1]) === key(infos[0]));
  if (!same.length) return submitLink(head.url, {});
  pendingLinks = pendingLinks.filter((x) => !same.includes(x));
  const group = [infos[0], ...infos.slice(1).filter((i, n) => same.includes(rest[n]))];
  await submitBatch([head.url, ...same.map((x) => x.url)], [...new Set(group.map((i) => i.kind))]);
}

/// 一组保存位置和选项都相同的链接：重复的汇总问一次，确认框也只弹一个
async function submitBatch(urls, kinds, forceConfirm, metadata = {}) {
  if (urls.some((url) => BAIDU_SHARE.test(url) || isFeishuDocument(url))) {
    pendingLinks.unshift(...urls.map((url) => ({ url, opts: { confirm: true } })));
    return nextPending();
  }
  if (!state.engineRunning) {
    pendingLinks = [];
    toast("内核还没起来，稍等一下再试（或用侧栏的「启动」）");
    return;
  }
  if (!state.settings) await loadSettings();
  const dups = await Promise.all(urls.map((url) => invoke("find_duplicate", { url, dir: null }).catch(() => null)));
  let items = urls.map((url, n) => ({ url, dup: dups[n] }));
  const dupNames = items.filter((x) => x.dup).map((x) => x.dup.name);
  if (dupNames.length) {
    const shown = dupNames.slice(0, 3).map((n) => `「${n}」`).join("\n");
    const more = dupNames.length > 3 ? `\n等 ${dupNames.length} 个` : "";
    const all = dupNames.length === items.length;
    const c = await askChoice({
      title: all ? `这 ${items.length} 个链接都下载过` : `${items.length} 个链接里有 ${dupNames.length} 个下载过`,
      desc: `${shown}${more}\n再下一份时，文件名会自动加 (1)、(2)。`,
      buttons: [
        { label: "取消", value: null },
        ...(all ? [] : [{ label: "跳过这些", value: "skip" }]),
        { label: all ? "全部再下一份" : "也再下一份", value: "copy", primary: true },
      ],
    });
    if (!c) return nextPending();
    if (c === "skip") items = items.filter((x) => !x.dup);
  }
  // 文件丢了的旧条目，新的投成功后拿掉（和单条一样）
  // 确认框是独立窗口，看不到这边的 extInfo：名字要跟着带过去，不然只能显示链接里的乱码
  items = items.map((x) => ({ url: x.url, name: extInfo.get(x.url)?.name || grabNames.get(x.url) || "", size: extInfo.get(x.url)?.size, sizeLabel: extInfo.get(x.url)?.sizeLabel, replaceId: x.dup?.missing && x.dup.id ? x.dup.id : null }));
  if (items.length === 1 && !isFileTreeSource(metadata.sourceUrl)) return submitLink(items[0].url, { force: true, replaceId: items[0].replaceId, name: extInfo.get(items[0].url)?.name || "", headers: extInfo.get(items[0].url)?.headers || null, size: items[0].size, sizeLabel: items[0].sizeLabel });
  if (forceConfirm || state.settings?.settings.confirmNew) return askConfirm(items[0].url, { ...metadata, batch: items, kinds });
  await runBatch(items, "", null);
  nextPending();
}

/// 重复已经问过了（force）。同名文件也直接按 (1) 顺延，不再一条条弹提示
// ---------- 合并任务 ----------
// 网盘助手推一个文件夹是一个文件一条直链，内核里只能是多条。列表上合成一个任务：
// 进度、速度、大小相加，暂停、继续、删除对全部成员生效。记录存在本机界面（localStorage）
const GROUP_KEY = "sd.taskGroups";
let taskGroups = (() => {
  try { return JSON.parse(localStorage.getItem(GROUP_KEY) || "[]"); } catch { return []; }
})();
let rawTasks = [];
/// 迅雷转本机时撞了同名：链接 → 等用户选完要去掉的迅雷任务
const xlWaiting = new Map();
const isGroup = (id) => String(id).startsWith("grp:");
let lastCollectionMembers = "";
function syncCollectionMembers() {
  if (typeof DIALOG !== "undefined" && DIALOG) return;
  const ids = taskGroups.filter(group => group.collection).flatMap(group => group.ids);
  const fingerprint = JSON.stringify(ids);
  if (fingerprint === lastCollectionMembers) return;
  lastCollectionMembers = fingerprint;
  nativeInvoke("sync_collection_members", { ids }).catch(() => { lastCollectionMembers = ""; });
}
const saveGroups = () => {
  localStorage.setItem(GROUP_KEY, JSON.stringify(taskGroups));
  syncCollectionMembers();
};
async function openGroupFolder(members) {
  const available = members.filter(task => !task.missing && task.fileState !== "offline");
  const member = available.find(task => task.status === "done") || available[0];
  if (!member) return toast("找不到合集的保存位置");
  try {
    await invoke("open_task_folder", { id: member.id });
  } catch (error) {
    toast("打开文件夹失败：" + error);
  }
}

const groupMembers = (id) => {
  const g = taskGroups.find((x) => x.id === id);
  if (!g) return [];
  const ids = new Set(g.collection ? g.collection.items.map(item => item.id) : g.ids);
  return rawTasks.filter(task => ids.has(task.id));
};

/// 手动一条条点时没事，一口气建十几条就大量 EOF。所以像手动那样隔开建：链接先排在 g.queue，
/// 隔 GROUP_GAP 建一条，同时最多 GROUP_SLOTS 条。不要暂停刚建的任务，会打断它取文件信息
const GROUP_SLOTS = 3;
const GROUP_GAP = 2000;
const groupRetries = new Map();
const collectionSubmissions = new Map();

async function existingCollectionMember(group, entry) {
  const owned = new Set(taskGroups.flatMap(item => item.ids));
  const key = path => String(path).replace(/\\/g, "/").replace(/\/+$/, "");
  const sameFolder = path => group.dir.startsWith("/")
    ? key(path) === key(group.dir) : key(path).toLowerCase() === key(group.dir).toLowerCase();
  const candidates = rawTasks.filter(task => task.meta?.req?.url === entry.url && !task.missing && !owned.has(task.id));
  for (const task of candidates) {
    if (sameFolder(await invoke("task_folder_path", { id: task.id }).catch(() => ""))) return task.id;
  }
  return null;
}

const collectionForEpisode = id => id && taskGroups.find(group => group.collection?.items.some(item => item.id === id));
const restartingEpisodes = new WeakSet();

function collectionRedownloadDescription(ids) {
  const nas = ids.some(id => String(id).startsWith("nas:"));
  const local = ids.some(id => !String(id).startsWith("nas:"));
  return [
    "下载到原来的目录，合集沿用每集保存的下载设置。",
    local && "本机旧文件会移到系统回收站。",
    nas && "NAS 合集会保留已有文件，重名时自动编号。",
  ].filter(Boolean).join("");
}

async function openCollectionRedownload(group) {
  return askConfirm(group.collection.url, {
    confirm: true,
    collection: true,
    redownloadGroup: group.id,
    collectionItems: group.collection.items.map(({ url, name }) => ({ url, name })),
    folderName: group.name,
    dir: group.collection.parent,
    nasRedownload: group.dir.startsWith("/"),
  });
}

async function redownloadCollectionEpisode(group, oldId, record) {
  const item = group.collection.items.find(episode => episode.id === oldId);
  if (!item || restartingEpisodes.has(item)) throw new Error("这一集正在重新下载或已更新");
  if (!group.dir) throw new Error("找不到原来的合集目录");
  restartingEpisodes.add(item);
  try {
    const nas = String(oldId).startsWith("nas:");
    const video = item.video || (!record && !nas ? await invoke("video_task_options", { id: oldId }) : null);
    let id;
    if (record) {
      id = await nativeInvoke("trash_redownload", { id: record.id, dir: group.dir, video, rememberVideo: false });
    } else {
      // NAS file deletion returns before removing files. Keep the old file
      // and let the gateway choose an unused name instead of racing deletion.
      if (!nas) await invoke("recycle_task_file", { id: oldId });
      id = await nativeInvoke("add_task", {
        url: item.url, dir: group.dir, video, forceNew: nas, rememberVideo: false,
      });
    }
    if (!id || id === oldId) throw new Error("没有创建新的下载任务");

    if (group.collection.closed) {
      group.collection.items = group.collection.items.filter(episode => episode.id);
      group.collection.closed = false;
      group.paused = false;
    }
    item.id = id;
    item.video = video;
    delete item.error;
    group.ids.push(id);
    saveGroups();

    if (!record) {
      try { await invoke("forget_task", { id: oldId }); }
      catch { return "新任务已添加，暂时无法移除旧任务记录"; }
    }
    group.ids = group.ids.filter(value => value !== oldId);
    saveGroups();
  } finally {
    restartingEpisodes.delete(item);
  }
}

function scheduleCollection(group) {
  if (group.paused || group.collection.closed || collectionSubmissions.has(group.id)) return;
  const waiting = sortEpisodeSlots(group.collection.items.filter(item => !item.id && !item.error), item => item.name);
  if (!waiting.length) return;
  const submission = Promise.resolve().then(async () => {
    let cleanupFailures = 0;
    // Register every selected video with the existing video queue. Its local/NAS
    // concurrency limit controls downloads after the dialog or app has closed.
    for (const item of waiting) {
      if (group.paused || group.collection.closed) break;
      try {
        if (item.replaceId && !item.recycled) {
          const old = rawTasks.find(task => task.id === item.replaceId);
          if (!old?.missing) await invoke("recycle_task_file", { id: item.replaceId });
          item.recycled = true;
          saveGroups();
        }
        item.id = await nativeInvoke("add_task", {
          url: item.url, dir: group.dir, rememberDir: group.collection.parent,
          video: item.video ? { ...item.video, collectionMember: true, confirmCollision: !!item.confirmCollision } : null,
          forceNew: !!item.force, rememberVideo: false, collectionId: group.id,
        });
        if (!item.id) throw new Error("任务未创建");
        if (!group.ids.includes(item.id)) group.ids.push(item.id);
        saveGroups();
        if (group.paused && !group.archived) {
          try { await invoke("pause_task", { id: item.id }); }
          catch (error) { item.pauseError = error?.message || String(error); }
        }
        if (item.replaceId && item.replaceId !== item.id) {
          try {
            await invoke("forget_task", { id: item.replaceId });
            group.historyMembers = [...new Set([...(group.historyMembers || []), item.replaceId])];
          } catch {
            cleanupFailures += 1;
          }
          group.ids = group.ids.filter(id => id !== item.replaceId);
        }
        delete item.replaceId;
        delete item.recycled;
      } catch (error) {
        const message = error?.message || String(error);
        item.id = !item.force && /已经在下载列表|NAS 上已有这个任务/.test(message) ? await existingCollectionMember(group, item) : null;
        if (!item.id) item.error = message;
      }
      if (item.id && !group.ids.includes(item.id)) group.ids.push(item.id);
      saveGroups();
    }
    if (cleanupFailures) toast(`已创建新任务，${cleanupFailures} 集的旧任务暂时未归档`);
  }).finally(() => {
    collectionSubmissions.delete(group.id);
    refreshTasks();
  });
  collectionSubmissions.set(group.id, submission);
}

function collectionTask(group, members) {
  const ids = new Set(group.collection.items.map(item => item.id));
  members = members.filter(task => ids.has(task.id));
  const byId = new Map(members.map(task => [task.id, task]));
  const removedIds = new Set(historyRecs(group).map(record => historyMember(group, record)));
  const files = group.collection.items.map((item, index) => {
    const task = byId.get(item.id);
    return {
      index, taskId: task?.id, name: task?.name || item.name, url: item.url, selected: true,
      status: task?.status || (item.error ? "error" : item.id ? removedIds.has(item.id) ? "removed" : "unavailable" : "wait"),
      stage: task?.stage,
      mediaReady: task?.status === "done" || /^(处理字幕|下载字幕)$/.test(task?.stage || ""),
      error: task?.shandianError || item.error,
      fileState: task?.fileState,
      missing: !!task?.missing && task.fileState !== "offline",
      size: task?.meta?.res?.size || 0, downloaded: task?.progress?.downloaded || 0,
    };
  });
  const done = files.filter(file => file.status === "done").length;
  const failed = files.filter(file => file.status === "error").length;
  const collectionMissing = files.filter(file => file.missing || file.status === "removed").length;
  const withSubs = members.filter(canSubStyle);
  const subtitleLabels = [...new Set(withSubs.map(task => task.subs))];
  // Queued episodes have no size yet. Give each selected episode one share
  // so completed transfers never make an unfinished collection look full.
  const fraction = files.reduce((sum, file) => {
    if (file.status === "done") return sum + 1;
    return sum + (file.size > 0 ? Math.min(0.99, file.downloaded / file.size) : 0);
  }, 0) / (files.length || 1);
  const total = files.every(file => file.size > 0) ? files.reduce((sum, file) => sum + file.size, 0) : 0;
  const active = files.some(file => file.taskId && ACTIVE.has(file.status));
  const status = done === files.length ? "done" : group.paused && !active ? "pause"
    : files.some(file => file.status === "running") ? "running"
    : files.some(file => ACTIVE.has(file.status)) ? "wait" : failed ? "error" : "pause";
  return {
    id: group.id, name: group.name, created: group.at, status, protocol: "video",
    kind: members[0]?.kind || "视频合集",
    subs: subtitleLabels.length > 1 ? "多种字幕" : subtitleLabels[0],
    collectionSubtitleCount: withSubs.length,
    collectionSubtitleLabels: subtitleLabels,
    collectionFiles: files,
    collectionSubtitlePending: files.filter(file => file.status === "running" && file.mediaReady).length,
    collectionPolishBusy: members.filter(isPolishing).length,
    collectionPolishFailed: members.filter(task => /^(润色|翻译字幕|生成字幕)失败/.test(task.polish || "")).length,
    collectionPolished: members.filter(isSubtitleProcessed).length,
    collectionProgress: fraction,
    collectionMissing,
    missing: status === "done" && files.every(file => file.missing),
    progress: { downloaded: files.reduce((sum, file) => sum + file.downloaded, 0), speed: members.reduce((sum, file) => sum + (file.progress?.speed || 0), 0) },
    meta: { req: { url: group.collection.url }, res: { name: group.name, size: total, files } },
    shandianError: status === "error" ? `已完成 ${done}/${files.length} 项，${failed} 项失败，可点继续重试` : "",
  };
}

async function changeCollectionPlayback(group, pause) {
  group.paused = pause;
  for (const item of group.collection.items) {
    delete item.pauseError;
    if (!pause && !item.id) delete item.error;
  }
  saveGroups();
  const snapshot = new Map(rawTasks.map(task => [task.id, task]));
  const sent = new Set();
  const apply = item => {
    if (!item.id || sent.has(item.id)) return;
    sent.add(item.id);
    const status = snapshot.get(item.id)?.status;
    if (pause && (!status || ACTIVE.has(status))) return invoke("pause_task", { id: item.id });
    if (!pause && (!status || ["pause", "error"].includes(status))) return invoke("resume_task", { id: item.id });
  };
  const results = await Promise.allSettled(group.collection.items.map(apply));
  if (pause) {
    await collectionSubmissions.get(group.id);
    results.push(...await Promise.allSettled(group.collection.items.filter(item => item.pauseError).map(item => {
      sent.delete(item.id);
      return apply(item);
    })));
  }
  const failed = results.find(result => result.status === "rejected");
  if (failed) throw failed.reason;
}

async function collectionEmptyFolder(group, members) {
  if (!group.collection || !group.dir) return "";
  const normalize = path => String(path).replaceAll("\\", "/").replace(/\/+$/, "").toLowerCase();
  const wanted = normalize(group.dir);
  for (const id of members) {
    const remote = String(id).startsWith("nas:");
    const actual = remote
      ? await invoke("item_path", { id }).then(path => String(path).replace(/[\\/][^\\/]*$/, "")).catch(() => "")
      : await invoke("task_folder_path", { id }).catch(() => "");
    if (actual && (remote ? normalize(actual).endsWith(wanted) : normalize(actual) === wanted)) return actual;
  }
  return "";
}

async function removeCollection(group, alsoFiles) {
  group.paused = true;
  group.archived = true;
  saveGroups();
  await collectionSubmissions.get(group.id);
  const ids = group.collection
    ? group.collection.items.map(item => item.id).filter(Boolean)
    : groupMembers(group.id).map(task => task.id);
  const remaining = new Set(ids);
  group.historyMembers = [...new Set([...(group.historyMembers || []), ...ids])];
  const directory = alsoFiles ? await collectionEmptyFolder(group, remaining) : "";
  group.queue = [];
  let error;
  for (const id of remaining) {
    try {
      await invoke("delete_task", { id, alsoFiles });
      remaining.delete(id);
    } catch (failure) {
      error ||= failure;
    }
  }
  if (group.collection) {
    if (!remaining.size) group.collection.closed = true;
    else group.collection.items = group.collection.items.filter(item => remaining.has(item.id));
  }
  saveGroups();
  if (error) throw error;
  if (directory) {
    try {
      await invoke("remove_empty_collection_dir", { path: directory, waitForFiles: ids.some(id => String(id).startsWith("nas:")) });
    } catch (failure) {
      throw new Error("任务已删除，但无法清理空文件夹：" + failure);
    }
  }
}

function scheduleGroup(g, ms) {
  // 成员都被删了：用户不要这组了，排队的也不下
  if (g.ids.length && !ms.length) g.queue = [];
  if (g.paused) return;
  let free = GROUP_SLOTS - ms.filter((t) => ACTIVE.has(t.status)).length;
  for (const t of ms) {
    if (free <= 0) break;
    if (t.status === "pause") {
      free -= 1;
      invoke("resume_task", { id: t.id }).catch(() => {});
    } else if (t.status === "error") {
      const r = groupRetries.get(t.id) || { n: 0, at: Date.now() };
      groupRetries.set(t.id, r);
      if (r.n >= 3 || Date.now() - r.at < 15000 * (r.n + 1)) continue;
      r.n += 1;
      r.at = Date.now();
      free -= 1;
      invoke("resume_task", { id: t.id }).catch(() => {});
    }
  }
  if (free > 0 && g.queue?.length && !g.adding && Date.now() - (g.lastAdd || 0) > GROUP_GAP) {
    const x = g.queue.shift();
    g.adding = true;
    g.lastAdd = Date.now();
    const submission = invoke("add_task", { url: x.url, name: x.name || null, dir: g.dir || null, video: null, headers: x.headers || null, forceNew: true, selectFiles: null })
      .then((id) => {
        if (id) g.ids.push(id, `nas:${id}`);
      })
      .catch((e) => toast(`「${x.name || x.url.slice(0, 40)}」添加失败：${e}`))
      .finally(() => {
        g.adding = false;
        collectionSubmissions.delete(g.id);
        saveGroups();
      });
    collectionSubmissions.set(g.id, submission);
  }
}

/// 下载历史也合成一条：记录靠 taskId 认回所属的组
let rawTrash = [];
let trashLoaded = false;
const historyId = (g) => `h${g.id}`;
function historyMember(group, record) {
  if (!record.taskId) return null;
  const ids = [...group.ids, ...(group.historyMembers || [])];
  if (ids.includes(record.taskId)) return record.taskId;
  // Older Windows video history stored the native job ID without the UI's "v:" prefix.
  const legacy = "v:" + record.taskId;
  return ids.includes(legacy) ? legacy : null;
}
const historyRecs = group => rawTrash.filter(record => historyMember(group, record));
const historyOwner = record => taskGroups.find(group => historyMember(group, record));
const groupTitle = (group, count) => group.collection || count === 1 ? group.name : `${group.name} 等 ${count} 个文件`;
const historyGroup = (id) => taskGroups.find((g) => historyId(g) === id);
function mergeTrash(list) {
  rawTrash = list;
  trashLoaded = true;
  const inGroup = new Set();
  const out = [];
  for (const g of taskGroups) {
    const recs = historyRecs(g);
    if (!recs.length) continue;
    recs.forEach((r) => inGroup.add(r.id));
    const sample = recs.find(record => record.fileState === "here") || recs[0];
    out.push({
      ...sample,
      id: historyId(g),
      title: groupTitle(g, g.total || recs.length),
      groupCount: recs.length,
      size: recs.reduce((n, r) => n + (r.size || 0), 0),
      taskId: sample.taskId,
      removedAt: Math.max(...recs.map(record => record.removedAt || 0)),
    });
  }
  return [...out, ...list.filter((r) => !inGroup.has(r.id))];
}

function recoverNasCollections(list) {
  const videos = list.filter(task => String(task.id).startsWith("nas:v-"));
  if (!videos.length) return;
  const owned = new Set(taskGroups.flatMap(group => group.ids));
  const collections = taskGroups.filter(group => group.collection && !group.collection.closed && group.dir?.startsWith("/"));
  const matchesFolder = (task, group) => sameDownloadDirectory(task.meta?.opts?.path || "", group.dir);
  const linkOf = task => task.meta?.req?.url;
  const labelOf = task => task.meta?.req?.labels?.["shandian.collection"];
  let changed = false;
  for (const group of collections) {
    // NAS confirms this ownership even if the App closed before receiving the add response.
    for (const item of group.collection.items) {
      if (item.id) continue;
      const matches = videos.filter(task => !owned.has(task.id) && labelOf(task) === group.id
        && matchesFolder(task, group) && linkOf(task) === item.url);
      if (matches.length !== 1) continue;
      item.id = matches[0].id;
      delete item.error;
      group.ids.push(item.id);
      owned.add(item.id);
      changed = true;
    }

    // Old gateways did not store an owner. Restore only a second complete,
    // uniquely matched batch launched together in the same collection folder.
    const items = group.collection.items;
    const urls = new Set(items.map(item => item.url));
    if (items.length < 2 || urls.size !== items.length || items.some(item => !item.id)) continue;
    const matches = videos.filter(task => !labelOf(task) && !owned.has(task.id)
      && task.status === "done" && matchesFolder(task, group) && urls.has(linkOf(task)));
    if (matches.length !== items.length || new Set(matches.map(linkOf)).size !== urls.size) continue;
    const at = Math.min(...matches.map(task => task.created));
    const last = Math.max(...matches.map(task => task.created));
    if (!Number.isFinite(at) || at <= 0 || last - at > 10000) continue;
    const byUrl = new Map(matches.map(task => [linkOf(task), task]));
    const restored = items.map(item => ({ url: item.url, name: item.name, id: byUrl.get(item.url).id, video: item.video }));
    const ids = restored.map(item => item.id);
    ids.forEach(id => owned.add(id));
    taskGroups.push({
      id: `grp:nas-history-${ids[0].slice(4)}`, name: group.name, dir: group.dir, at, ids,
      collection: { url: group.collection.url, parent: group.collection.parent, items: restored },
    });
    changed = true;
  }
  if (changed) saveGroups();
}

function mergeGroups(list) {
  rawTasks = list;
  recoverNasCollections(list);
  syncCollectionMembers();
  const inGroup = new Set();
  const out = [];
  const before = taskGroups.length;
  taskGroups = taskGroups.filter((g) => g.archived || g.collection && !g.collection.closed || list.some((t) => g.ids.includes(t.id)) || g.queue?.length || !trashLoaded || historyRecs(g).length || Date.now() - g.at < 60000);
  if (taskGroups.length !== before) saveGroups();
  for (const g of taskGroups) {
    const ms = list.filter((t) => g.ids.includes(t.id));
    if (g.collection) {
      ms.forEach((t) => inGroup.add(t.id));
      if (!g.collection.closed) {
        scheduleCollection(g);
        out.push(collectionTask(g, ms));
      }
      continue;
    }
    scheduleGroup(g, ms);
    if (!ms.length) continue;
    ms.forEach((t) => inGroup.add(t.id));
    const has = (s) => ms.some((t) => t.status === s);
    const status = g.queue?.length && !g.paused && !has("running") ? "running" : ms.every((t) => t.status === "done") && !g.queue?.length ? "done" : has("running") ? "running" : has("wait") ? "wait" : has("error") ? "error" : "pause";
    const sum = (f) => ms.reduce((n, t) => n + (f(t) || 0), 0);
    const count = g.total || ms.length;
    const left = groupTitle(g, count);
    const failed = ms.filter((t) => t.status === "error");
    const finished = ms.filter((t) => t.status === "done").length;
    out.push({
      ...ms[0],
      id: g.id,
      name: left,
      status,
      kind: ms[0].kind,
      stage: undefined,
      missing: ms.every((t) => t.missing),
      progress: { ...ms[0].progress, downloaded: sum((t) => t.progress?.downloaded), speed: sum((t) => t.progress?.speed) },
      meta: { ...ms[0].meta, req: { url: "" }, res: { name: left, size: sum((t) => t.meta?.res?.size), files: [] } },
      // 不显示原始报错：里面是带令牌的完整链接，一百个文件也看不过来
      shandianError: status === "error" ? `已完成 ${finished}/${count}，${failed.length} 个文件失败，可点继续重试` : "",
    });
  }
  return [...out, ...list.filter((t) => !inGroup.has(t.id))];
}

function multiCommonHead(names) {
  const first = String(names[0] || "").split("/")[0];
  return names.length && names.every((n) => String(n).startsWith(first + "/")) ? first : "";
}

/// 文件夹名：取文件名的共同开头（如「第一季 E01」「第一季 E02」→「第一季」），太短就用第一个文件名
function multiFileStem(name) {
  const file = String(name || "").split(/[\\/]/).pop();
  return file.replace(/(?:\.tar\.(?:gz|bz2|xz|zst)|\.(?=[a-z0-9]{1,15}$)[0-9]*[a-z][a-z0-9]*)$/i, "");
}

function multiFolderName(names) {
  // 选的是网盘里的一个文件夹：名字都以它开头（Houdini tools/a.zip），直接用它
  const head = multiCommonHead(names);
  if (head) return head;
  const stems = names.map(multiFileStem);
  let p = stems[0] || "";
  for (const s of stems) while (p && !s.startsWith(p)) p = p.slice(0, -1);
  p = p.replace(/[\s._\-–—(（\[【第]+$/, "");
  return p.length >= 2 ? p : stems[0] || "多文件下载";
}

/// 文件抽屉：点任务行上的「n 项」打开。勾选马上生效（隔一小会儿一起提交）
let filesPanelId = null;
let filesTimer = null;
let filesList = [];
let filesSaving = null;
const drawerFileSelection = new Set();
const drawerFileKey = file => file.taskId || file.index;
let drawerAnchor = null;
function drawerSelectionEnabled(task = state.tasks.find(item => item.id === filesPanelId)) {
  return !!task && (task.status === "done" || !!task.collectionFiles || isBaiduFileTask(task));
}
function applyDrawerSelection(ids) {
  if (ids.size === drawerFileSelection.size && [...ids].every(id => drawerFileSelection.has(id))) return;
  drawerFileSelection.clear();
  ids.forEach(id => drawerFileSelection.add(id));
  drawFilesRows();
}
function drawerFileAt(element) {
  const index = Number(element.closest(".fd-row")?.querySelector("[data-i]")?.dataset.i);
  const file = filesList[index];
  return file?.index === index ? file : filesList.find(file => file.index === index);
}

function drawerFilesFor(file) {
  if (file && !drawerFileSelection.has(drawerFileKey(file))) return [file];
  return filesList.filter(item => drawerFileSelection.has(drawerFileKey(item)));
}

function drawerSubtitleTasks(files, members = groupMembers(filesPanelId)) {
  const ids = new Set(files.map(file => file.taskId));
  return members.filter(task => ids.has(task.id));
}
const DRAWER_AUDIO_MODES = new Map([
  ["single", ["单曲播放", "i-music"]],
  ["repeat-one", ["单曲循环", "i-audio-repeat-one"]],
  ["order", ["顺序播放", "i-audio-order"]],
  ["repeat-list", ["列表循环", "i-audio-repeat"]],
  ["shuffle", ["随机播放", "i-audio-shuffle"]],
]);
const drawerAudioPlayed = new Set();
let drawerAudioMode = "single";
try {
  const saved = localStorage.getItem("sd.drawerAudioMode");
  if (DRAWER_AUDIO_MODES.has(saved)) drawerAudioMode = saved;
} catch {}
const drawerAudio = createDrawerAudioPlayer($("files-audio"), syncDrawerAudioButtons, advanceDrawerAudio);
setDrawerAudioMode(drawerAudioMode);

function canPlayDrawerAudio(file) {
  return file?.selected && file.status === "done" && !file.missing && file.fileState !== "offline" &&
    typeOfName(file.name) === "audio";
}

function setDrawerAudioMode(mode) {
  drawerAudioMode = mode;
  drawerAudioPlayed.clear();
  const current = drawerAudio.current();
  if (mode === "shuffle" && current !== null) drawerAudioPlayed.add(current);
  drawerAudio.setLoop(mode === "repeat-one");
  const [name, icon] = DRAWER_AUDIO_MODES.get(mode);
  const button = $("files-audio-mode");
  const label = `播放模式：${name}`;
  button.setAttribute("aria-label", label);
  button.dataset.tip = label;
  button.querySelector("use").setAttribute("href", "#" + icon);
  try { localStorage.setItem("sd.drawerAudioMode", mode); } catch {}
}

function playDrawerAudio(index) {
  const file = filesList.find(item => item.index === index);
  const id = filesPanelId;
  if (!id || !canPlayDrawerAudio(file)) return;
  if (drawerAudioMode === "shuffle") drawerAudioPlayed.add(index);
  return drawerAudio.toggle(index, file.name, async () => {
    const source = await invoke("task_drawer_audio", { id, index });
    return { url: window.__TAURI__.core.convertFileSrc(source.path), size: source.size };
  });
}

function advanceDrawerAudio(index) {
  if (!filesPanelId || drawerAudioMode === "single" || drawerAudioMode === "repeat-one") return;
  const tracks = filesList.filter(canPlayDrawerAudio);
  const position = tracks.findIndex(file => file.index === index);
  if (position < 0) return;
  let next = tracks[position + 1];
  if (drawerAudioMode === "repeat-list" && !next) next = tracks[0];
  if (drawerAudioMode === "shuffle") {
    const others = tracks.filter(file => file.index !== index);
    let available = others.filter(file => !drawerAudioPlayed.has(file.index));
    if (!available.length) {
      drawerAudioPlayed.clear();
      drawerAudioPlayed.add(index);
      available = others.length ? others : tracks;
    }
    next = available[Math.floor(Math.random() * available.length)];
  }
  if (next) playDrawerAudio(next.index);
}

function syncDrawerAudioButtons() {
  const current = drawerAudio.current();
  const playing = drawerAudio.playing();
  for (const button of $("files-list").querySelectorAll("[data-file-audio]")) {
    const isCurrent = Number(button.dataset.fileAudio) === current;
    button.closest(".fd-row").setAttribute("aria-current", String(isCurrent));
    button.dataset.playing = String(isCurrent && playing);
    const label = isCurrent && playing ? "暂停音频" : "播放音频";
    button.setAttribute("aria-label", label);
    button.querySelector("use").setAttribute("href", isCurrent && playing ? "#i-pause" : "#i-media-play");
  }
}
function setDrawerSelection(on) {
  drawerFileSelection.clear();
  if (on) {
    for (const f of filesList) drawerFileSelection.add(drawerFileKey(f));
  }
  drawFilesRows();
}
function closeFilesPanel() {
  drawerAudio.close();
  drawerAudioPlayed.clear();
  if ($("ctx-menu")?.dataset.owner === "drawer-files" || $("ctx-menu")?.dataset.subtitleDrawer) closeCtx();
  if (String(filesPanelId).startsWith("xl:")) invoke("thunder_panel_close").catch(() => {});
  filesPanelId = null;
  clearTimeout(filesTimer);
  // 收回去的动画和左侧侧边栏一致，播完再隐藏
  const box = $("files-panel");
  box.classList.add("closed");
  setTimeout(() => { if (!filesPanelId) box.hidden = true; }, 260);
}
/// 任务行上的按钮写「已下载 2/5 项」。计数隔几秒查一次，只查没下完的多文件任务
const fileCounts = new Map();
function isBaiduFileTask(task) {
  return String(task?.id || "").startsWith("bd:");
}

function fileChipText(t) {
  if (isBaiduFileTask(t)) return baiduFileProgress(t);
  if (t.collectionFiles) {
    const downloaded = t.collectionFiles.filter(file => file.mediaReady).length;
    return `已下载 ${downloaded}/${t.collectionFiles.length} 项`;
  }
  if (t.xlItems) return `已下载 ${t.xlItems[0]}/${t.xlItems[1]} 项`;
  const n = t.meta?.res?.files?.length || t.meta?.req?.extra?.files?.length || 0;
  const c = fileCounts.get(t.id);
  const sel = t.meta?.opts?.selectFiles?.length || n;
  if (!c && t.status === "done") return `已下载 ${c?.total ?? sel}/${c?.total ?? sel} 项`;
  return c ? `已下载 ${c.done}/${c.total} 项` : `已下载 0/${sel} 项`;
}
let fileCountAt = 0;
async function refreshFileCounts() {
  if (Date.now() - fileCountAt < 3000) return;
  fileCountAt = Date.now();
  for (const t of state.tasks.filter((x) => hasFileList(x) && !x.collectionFiles && !isBaiduFileTask(x) && x.status !== "done" && !String(x.id).startsWith("xl:"))) {
    const list = await invoke("task_file_list", { id: t.id }).catch(() => null);
    if (!list) continue;
    const on = list.filter((f) => f.selected);
    fileCounts.set(t.id, { done: on.filter((f) => f.status === "done").length, total: on.length });
    const chip = document.querySelector(`.task[data-id="${CSS.escape(t.id)}"] .files-chip`);
    if (chip) chip.querySelector("span").textContent = fileChipText(t);
  }
}
function hasFileList(t) {
  if (t?.collectionFiles) return true;
  if (isBaiduFileTask(t)) return !!baiduFileProgress(t);
  // 迅雷任务：文件在迅雷的详情面板里，下完的迅雷任务行已经不在「下载中」，不给入口
  if (String(t?.id).startsWith("xl:")) return t.status !== "done" && t.xlItems?.[1] > 1;
  if (!t || /^(v:|xl:|pp:|nas:|grp:)/.test(String(t.id))) return false;
  return String(t.meta?.req?.url || "").startsWith("shandian-multi:") || (t.meta?.res?.files || []).length > 1;
}
function fileRetryTip(f) {
  const reason = f.error || f.lastError || "";
  const count = f.tries ? `已自动重试 ${f.tries} 次。` : "";
  if (/(?:code:\s*|status=)(401|403|404|410)\b/.test(reason)) return `${count}网盘拒绝了当前链接，请确认账号权限并回到网盘重新获取下载地址。`;
  if (f.status === "retrying") return `${count}正在等待重试，仅处理此文件。${reason}`;
  return `${count}${reason}`;
}

function drawFilesRows() {
  const box = $("files-list");
  const scroll = $("files-scroll");
  const top = scroll.scrollTop;
  const t = state.tasks.find((x) => x.id === filesPanelId);
  const collection = !!t?.collectionFiles;
  const locked = drawerSelectionEnabled(t);
  const indices = new Set(filesList.map(drawerFileKey));
  for (const index of drawerFileSelection) {
    if (!indices.has(index)) drawerFileSelection.delete(index);
  }
  if (!indices.has(drawerAnchor)) drawerAnchor = null;
  const members = collection ? new Map(groupMembers(filesPanelId).map(task => [task.id, task])) : null;
  const batch = $("files-fill-subtitles");
  const subtitleAction = members && collectionSubtitleAction([...members.values()]);
  const pickedFiles = collection && drawerFileSelection.size > 1 ? drawerFilesFor() : [];
  const pickedTasks = pickedFiles.length ? drawerSubtitleTasks(pickedFiles.filter(file => file.selected && file.status === "done"
    && !file.missing && file.fileState !== "offline"), [...members.values()]) : [];
  const subtitleBatch = pickedTasks.some(task => canBatchStyleDownloadedSubtitle(task) || canGenerateCompletedSubtitle(task, true)
    || task.subtitleExportLocal === true && canExportSubtitledVideo(task));
  batch.hidden = !subtitleBatch && !subtitleAction;
  batch.dataset.mode = subtitleBatch ? "batch" : "fetch";
  batch.setAttribute("aria-disabled", String(!subtitleBatch && !subtitleAction?.targets.length));
  if (subtitleBatch) {
    batch.textContent = "批量字幕";
    batch.setAttribute("aria-haspopup", "menu");
    batch.dataset.tip = "处理已选分集的字幕";
  } else {
    batch.textContent = subtitleAction?.label || "补齐字幕";
    batch.removeAttribute("aria-haspopup");
    delete batch.dataset.tip;
  }
  const focused = box.contains(document.activeElement) ? document.activeElement.dataset : null;
  const panel = $("files-panel");
  panel.classList.toggle("collection-files", collection);
  panel.classList.toggle("collection-subtitle-actions", !!members && [...members.values()]
    .some(task => task.subtitleGenerateLocal === true || task.subtitleExportLocal === true));
  panel.classList.toggle("baidu-video-files", filesList.some(file => baiduDrawerCover(filesPanelId, file)));
  const mediaFiles = !collection && filesList.some(file => canPlayDrawerAudio(file) ||
    (file.status === "done" && file.selected && typeOfName(file.name) === "video"));
  panel.classList.toggle("media-files", mediaFiles);
  const canOpenFiles = !String(filesPanelId).startsWith("xl:");
  const rows = filesList.map((f) => {
    const collectionStatus = t?.collectionFiles && ({
      wait: "等待中", ready: "等待中", pause: "已暂停", done: "100%",
      running: f.stage || (!f.size ? "下载中" : f.downloaded >= f.size ? "收尾中" : ""),
    })[f.status];
    const unavailable = f.missing ? "文件缺失" : collection && (f.fileState === "offline" ? "存储离线"
      : f.status === "removed" ? "已移除"
      : f.status === "unavailable" ? "暂不可用" : "");
    const pct = unavailable || collectionStatus || (f.status === "retrying" ? `重试 ${f.tries || 0}/${f.retryLimit || 3}` : f.status === "error" ? "失败" : !f.selected ? "—" : f.percent ? f.percent : f.size ? `${Math.min(100, Math.floor((f.downloaded / f.size) * 100))}%` : f.status === "done" ? "100%" : "—");
    const canOpen = canOpenFiles && f.selected && f.status === "done" && !unavailable && !f.missing;
    const open = canOpen ? ` data-open-file="${Number(f.index)}" tabindex="0"` : "";
    const tip = canOpen ? `${f.name} · 双击打开` : unavailable ? f.name + " · " + unavailable : f.name;
    const task = members?.get(f.taskId);
    const subtitleActions = collection && canOpen && task ? renderCompletedSubtitleActions(task, true) : "";
    const subtitleControls = collection && task?.status === "done" ? renderSubtitleControls(task, true, !!subtitleActions) : "";
    const subtitleStatus = subtitleControls ? `<span class="fd-file-note task-meta subtitle-controls">${subtitleControls}</span>` : "";
    const selected = drawerFileSelection.has(drawerFileKey(f));
    const checked = locked ? selected : f.selected;
    const type = typeOfName(f.name);
    const playAudio = canOpen && !collection && canPlayDrawerAudio(f);
    const playVideo = canOpen && (type === "video" || (collection && f.taskId));
    const playLabel = playAudio ? "播放音频" : "播放视频";
    const play = playAudio || playVideo
      ? `<button type="button" class="circle sm fd-play-control" data-file-${playAudio ? "audio" : "video"}="${f.index}" aria-label="${playLabel}"><svg class="ic"><use href="#i-media-play"/></svg></button>` : "";
    const actions = collection || mediaFiles ? `<span class="fd-file-actions">${subtitleActions}${play}</span>` : "";
    const coverId = collection ? f.taskId : baiduDrawerCover(filesPanelId, f);
    return `<div class="fd-row${f.selected ? "" : " off"}${selected ? " fd-selected" : ""}"${open}><${collection ? "div" : "label"} class="fd-file-entry" data-tip="${escapeHtml(tip)}"><input type="checkbox" aria-label="${escapeHtml(f.name)}" data-i="${f.index}"${checked ? " checked" : ""}>${coverId ? episodeCoverHtml(coverId) : ""}<span class="fd-file-info"><span class="n">${escapeHtml(f.name)}</span>${subtitleStatus}</span></${collection ? "div" : "label"}>${actions}<span class="p ${f.status}${f.missing ? " file-missing" : ""}"${f.missing ? ' data-tip="原路径未找到文件，可能已移动、重命名或删除。"' : (f.error || f.lastError || f.tries) ? ` data-tip="${escapeHtml(fileRetryTip(f))}"` : ""}>${escapeHtml(pct)}</span><span class="s">${f.size ? bytes(f.size) : "—"}</span></div>`;
  });
  const previous = box.__fileRows;
  if (previous?.length !== rows.length || box.children.length !== rows.length) {
    box.innerHTML = rows.join("");
  } else {
    rows.forEach((markup, index) => {
      if (previous[index] === markup) return;
      const row = box.children[index];
      row.insertAdjacentHTML("afterend", markup);
      row.remove();
    });
  }
  box.__fileRows = rows;
  syncDrawerAudioButtons();
  scroll.scrollTop = top;
  if (focused?.fileAudio !== undefined) box.querySelector(`[data-file-audio="${CSS.escape(focused.fileAudio)}"]`)?.focus({ preventScroll: true });
  else if (focused?.fileVideo !== undefined) box.querySelector(`[data-file-video="${CSS.escape(focused.fileVideo)}"]`)?.focus({ preventScroll: true });
  else if (focused?.i !== undefined) box.querySelector(`[data-i="${CSS.escape(focused.i)}"]`)?.focus({ preventScroll: true });
  else if (focused?.subtitleAction) {
    box.querySelector(`[data-subtitle-action="${CSS.escape(focused.subtitleAction)}"][data-task-id="${CSS.escape(focused.taskId)}"]`)?.focus({ preventScroll: true });
  }
  const on = filesList.filter((f) => f.selected);
  const all = $("files-all");
  const selectedCount = drawerFileSelection.size;
  const count = locked ? selectedCount : on.length;
  all.checked = !!filesList.length && count === filesList.length;
  all.indeterminate = count > 0 && count < filesList.length;
  $("files-all-label").hidden = !filesList.length;
  const totalSize = bytes(on.reduce((n, f) => n + (f.size || 0), 0));
  const progress = collection || isBaiduFileTask(t) ? fileChipText(t) : `已下载 ${on.filter(file => file.status === "done").length}/${on.length} 项，${totalSize}`;
  $("files-count").textContent = locked
    ? progress + (count ? ` · 已选 ${count}` : "")
    : `下载 ${on.length} / ${filesList.length} 项，${totalSize}` + (selectedCount ? ` · 已选 ${selectedCount}` : "");
}
function drawerListStatus(text, loading = false) {
  const status = $("files-list-status");
  status.hidden = !text;
  setProbeState(status, text, loading);
}

async function drawFilesPanel() {
  const id = filesPanelId;
  if (!id) return;
  const task = state.tasks.find(item => item.id === id);
  if (task?.collectionFiles) {
    filesList = sortEpisodeSlots(task.collectionFiles, file => file.name);
    drawerListStatus("");
    drawFilesRows();
    return;
  }
  const isXl = String(id).startsWith("xl:");
  try {
    const list = await invoke("task_file_list", { id });
    if (filesPanelId !== id) return;
    if (!list?.length) {
      drawerListStatus("这条任务没有可显示的文件记录");
      return;
    }
    if (!filesSaving) {
      filesList = list;
      const selected = list.filter(file => file.selected);
      fileCounts.set(id, { done: selected.filter(file => file.status === "done").length, total: selected.length });
      drawerListStatus("");
      drawFilesRows();
      if (isBaiduFileTask({ id })) fillThumbs();
    }
    if (task?.status === "done" && list.every(file => !file.selected || file.status === "done")) return;
    filesTimer = setTimeout(drawFilesPanel, isXl ? 3000 : 1000);
  } catch (error) {
    if (filesPanelId !== id) return;
    const message = "读取文件列表失败：" + (error?.message || String(error));
    drawerListStatus(message);
    const retry = document.createElement("button");
    retry.type = "button";
    retry.className = "ghost sm";
    retry.textContent = "重试";
    retry.onclick = () => {
      drawerListStatus("正在读取文件…", true);
      drawFilesPanel();
    };
    $("files-list-status").appendChild(retry);
  }
}

function saveFileSelection() {
  clearTimeout(filesSaving);
  const id = filesPanelId;
  const select = filesList.filter(file => file.selected).map(file => file.index);
  filesSaving = setTimeout(async () => {
    await invoke("task_select_files", { id, select }).catch((e) => toast(String(e)));
    filesSaving = null;
    refreshTasks();
  }, 400);
}
function openFilesPanel(id) {
  // 再点同一条的按钮：收起
  if (filesPanelId === id) return closeFilesPanel();
  const t = state.tasks.find((x) => x.id === id);
  clearTimeout(filesTimer);
  $("files-title").textContent = t?.name || "文件";
  $("files-fill-subtitles").hidden = true;
  if ($("ctx-menu")?.dataset.owner === "drawer-files" || $("ctx-menu")?.dataset.subtitleDrawer) closeCtx();
  drawerAudio.close();
  drawerAudioPlayed.clear();
  const list = $("files-list");
  list.replaceChildren();
  list.__fileRows = null;
  $("files-count").textContent = "";
  $("files-all-label").hidden = true;
  drawerListStatus("正在读取文件…", true);
  drawerFileSelection.clear();
  drawerAnchor = null;
  filesList = [];
  const box = $("files-panel");
  if (box.hidden) {
    box.classList.add("closed");
    box.hidden = false;
    void box.offsetWidth; // 先定在屏幕外，下一步才有滑入动画
  }
  box.classList.remove("closed");
  filesPanelId = id;
  drawFilesPanel();
  if (t?.collectionFiles) fillThumbs();
}
$("files-x").addEventListener("click", closeFilesPanel);
$("files-fill-subtitles").addEventListener("click", event => {
  if (!filesPanelId) return;
  const control = event.currentTarget;
  if (control.dataset.mode === "batch") {
    event.stopPropagation();
    const selected = drawerFilesFor();
    if (selected.length > 1) openDrawerFileMenu(selected, control.getBoundingClientRect());
    return;
  }
  const action = collectionSubtitleAction(groupMembers(filesPanelId));
  if (action?.targets.length) fetchSubtitlesBatch(action.targets, action.mode);
});
// 点抽屉外面任何地方都收起。点别的任务的按钮是切换，由按钮自己处理；弹窗和菜单里的操作不算
document.addEventListener("pointerdown", (e) => {
  if (!filesPanelId) return;
  if (e.target.closest?.("#files-panel, .files-chip, .modal-mask, .ctx-menu, .toast")) return;
  closeFilesPanel();
});
// 拖左边缘调宽度，记住
{
  const box = $("files-panel");
  const saved = Number(localStorage.getItem("sd.filesWidth"));
  if (saved) box.style.width = `${saved}px`;
  const grip = $("files-grip");
  grip.addEventListener("pointerdown", (e) => {
    e.preventDefault();
    grip.setPointerCapture(e.pointerId);
    box.classList.add("resizing");
    const move = (m) => {
      const w = Math.max(220, Math.min(innerWidth - 240, innerWidth - m.clientX));
      box.style.width = `${w}px`;
    };
    const up = () => {
      grip.removeEventListener("pointermove", move);
      box.classList.remove("resizing");
      localStorage.setItem("sd.filesWidth", String(box.offsetWidth));
    };
    grip.addEventListener("pointermove", move);
    grip.addEventListener("pointerup", up, { once: true });
    grip.addEventListener("pointercancel", up, { once: true });
  });
}
$("files-scroll").addEventListener("click", (event) => {
  if (!filesPanelId || event.target.closest(".fd-row, button, a, input, select, label")) return;
  drawerAnchor = null;
  setDrawerSelection(false);
});
const drawerFiles = $("files-list");
drawerFiles.addEventListener("click", (event) => {
  const audio = event.target.closest("[data-file-audio]");
  if (audio) return playDrawerAudio(Number(audio.dataset.fileAudio));
  const video = event.target.closest("[data-file-video]");
  if (video && filesPanelId) {
    drawerAudio.close();
    return openDownloadedDrawerFile(Number(video.dataset.fileVideo));
  }
  const file = drawerFileAt(event.target);
  if (file && !event.target.closest("button,a,[data-subtitle-action]")) {
    const add = event.ctrlKey || event.metaKey;
    if (!event.target.closest("input") || add || event.shiftKey) {
      event.preventDefault();
      const key = drawerFileKey(file);
      applyDrawerSelection(selectIds(drawerFileSelection, filesList.map(drawerFileKey), drawerAnchor, key,
        { add, range: event.shiftKey }));
      if (!event.shiftKey || drawerAnchor === null) drawerAnchor = key;
    }
    return;
  }
  if (event.target.closest("[data-open-file] label") && !event.target.closest("input")) event.preventDefault();
});
function openDrawerFile(event) {
  if (event.target.closest("input, button")) return;
  const row = event.target.closest("[data-open-file]");
  if (!filesPanelId || !row) return;
  event.preventDefault();
  openDownloadedDrawerFile(Number(row.dataset.openFile));
}
function openDownloadedDrawerFile(index) {
  const file = filesList.find(item => item.index === index);
  if (!file || file.status !== "done" || !file.selected || file.missing || file.fileState === "offline") return;
  const command = file?.taskId
    ? invoke("item_open", { id: file.taskId })
    : invoke("task_open_downloaded_file", { id: filesPanelId, index });
  command
    .catch((error) => toast(String(error)));
}
drawerFiles.addEventListener("dblclick", openDrawerFile);
drawerFiles.addEventListener("keydown", (event) => {
  if (event.key === "Enter" && !event.repeat) openDrawerFile(event);
});

drawerFiles.addEventListener("contextmenu", (event) => {
  const row = event.target.closest(".fd-row");
  if (!filesPanelId || !row) return;
  const file = drawerFileAt(row);
  if (!file) return;
  event.preventDefault();
  event.stopPropagation();
  openDrawerFileMenu(drawerFilesFor(file), {
    left: event.clientX, right: event.clientX, top: event.clientY, bottom: event.clientY,
  }, file);
});

function openDrawerFileMenu(files, anchor, clickedFile = null) {
  if (!files.length) return;
  const tasks = drawerSubtitleTasks(files);
  const styled = tasks.filter(canBatchStyleDownloadedSubtitle);
  const action = selectedSubtitleAction(tasks);
  const subtitleGroups = subtitleActionGroups(tasks);
  const restorable = tasks.filter(canRestoreSubtitle);
  const available = files.filter(file => file.status === "done" && file.selected && !file.missing && file.fileState !== "offline");
  const canReveal = files.length === 1 && available.includes(clickedFile);
  const links = files.map(file => file.url || tasks.find(task => task.id === file.taskId)?.meta?.req?.url).filter(Boolean);
  const drawerId = filesPanelId;

  closeCtx();
  const menu = ctxEl();
  const add = (title, icon, run, disabled = false) => {
    const button = document.createElement("button");
    button.type = "button";
    button.className = "ctx-item";
    button.disabled = disabled;
    setMenuLabel(button, title, icon);
    button.onclick = () => {
      closeCtx();
      run();
    };
    menu.append(button);
  };
  menu.replaceChildren();
  menu.dataset.owner = "drawer-files";
  if (styled.length) {
    const label = files.length > 1 ? `字幕样式…（${styled.length}）` : "字幕样式…";
    add(label, "i-doc", () => openSubStyle(styled.map(task => task.id)));
  }
  if (action) {
    const single = files.length === 1;
    const label = !action.targets.length ? "正在获取…"
      : single ? (styled.length ? "重新获取字幕" : "获取字幕") : action.label;
    add(label, "i-doc", () => {
      if (single) fetchTaskSubtitles(action.targets[0].id);
      else fetchSubtitlesBatch(action.targets, action.mode);
    }, !action.targets.length);
  }
  const single = files.length === 1 && tasks.length === 1 && available.length === 1 ? tasks[0] : null;
  const unified = canGenerateCompletedSubtitle(single, true) || canGenerateCompletedSubtitle(single);
  const selectedIds = new Set(available.map(file => file.taskId).filter(Boolean));
  const batch = files.length > 1 ? tasks.filter(task => selectedIds.has(task.id) && canGenerateCompletedSubtitle(task, true)) : [];
  const unifiedIds = new Set(unified ? [single.id] : batch.map(task => task.id));
  if (unified) add("生成字幕…", "i-subtitle-service", () => {
    const control = completedSubtitleAnchor(single.id, drawerId);
    if (control) openCompletedSubtitleMenu(control, single, drawerId);
  });
  if (batch.length) {
    const verb = batch.every(hasExistingDownloadedSubtitle) ? "批量重新生成字幕" : "批量生成字幕";
    add(verb + "…（" + batch.length + " 集）", "i-subtitle-service",
      () => openDrawerBatchSubtitleMenu(anchor, drawerId, batch.map(task => task.id)));
  }
  for (const [mode, targets] of subtitleGroups) {
    const remaining = Object.hasOwn(LOCAL_SUBTITLE_PAIRS, mode) ? targets.filter(task => !unifiedIds.has(task.id)) : targets;
    if (!remaining.length) continue;
    const count = files.length > 1 ? `（${remaining.length} 集）` : "";
    add(SUBTITLE_ACTIONS[mode].label + count, "i-doc", () => processSubtitleTasks(remaining, mode));
  }
  if (restorable.length) {
    const count = files.length > 1 ? `（${restorable.length}）` : "";
    add("恢复原字幕" + count, "i-history", () => processSubtitleTasks(restorable, "restore"));
  }
  if (files.length === 1 && single && canExportSubtitledVideo(single)) {
    add("导出带字幕视频…", "i-film", () => exportSubtitledVideo(single));
  } else if (files.length > 1) {
    const exportable = tasks.filter(task => selectedIds.has(task.id) && task.subtitleExportLocal === true && canExportSubtitledVideo(task));
    if (exportable.length) add(`批量导出带字幕视频…（${exportable.length} 集）`, "i-film", () => {
      const current = selectedDrawerSubtitleTasks(drawerId, exportable.map(task => task.id));
      return exportSelectedSubtitledVideos(current);
    });
  }
  if (canReveal) {
    const id = filesPanelId;
    add("在资源管理器中选中", "i-folder", async () => {
      try {
        if (clickedFile.taskId) {
          const path = await invoke("item_path", { id: clickedFile.taskId });
          await invoke("reveal_path", { path });
        } else {
          await invoke("task_open_downloaded_file", { id, index: clickedFile.index, reveal: true });
        }
      } catch (error) {
        toast(String(error));
      }
    });
  }
  const count = size => size > 1 ? "（" + size + " 项）" : "";
  const copyItems = async values => {
    const items = values.filter(Boolean);
    toast(items.length && await copyText(items.join("\n")) ? "已复制" + count(items.length) : "没有可复制的内容或复制失败");
  };
  add("复制名称" + count(files.length), "i-clipboard", () => copyItems(files.map(file => file.name)));
  if (links.length) add("复制链接" + count(links.length), "i-link", () => copyItems(links));
  if (available.length) add("复制完整路径" + count(available.length), "i-folder", async () => {
    const paths = [];
    for (const file of available) {
      try {
        paths.push(await (file.taskId
          ? invoke("item_path", { id: file.taskId })
          : invoke("task_downloaded_file_path", { id: drawerId, index: file.index })));
      } catch {}
    }
    await copyItems(paths);
  });
  showDrawerMenu(menu, anchor, false);
}
function showDrawerMenu(menu, anchor, alignRight) {
  menu.hidden = false;
  const rect = menu.getBoundingClientRect();
  const x = alignRight ? anchor.right - rect.width : anchor.left;
  menu.style.left = Math.max(0, Math.min(x, window.innerWidth - rect.width)) + "px";
  menu.style.top = (anchor.bottom + rect.height <= window.innerHeight ? anchor.bottom : Math.max(0, anchor.top - rect.height)) + "px";
  menu.querySelector("button:not(:disabled)")?.focus({ preventScroll: true });
}
$("files-audio-mode").addEventListener("click", (event) => {
  event.stopPropagation();
  const control = event.currentTarget;
  if (control.getAttribute("aria-expanded") === "true") return closeCtx();
  closeCtx();
  const menu = ctxEl();
  menu.replaceChildren();
  menu.dataset.owner = "drawer-files";
  menu.classList.add("audio-mode-menu");
  control.setAttribute("aria-expanded", "true");
  control.setAttribute("aria-controls", menu.id);
  for (const [mode, [label, icon]] of DRAWER_AUDIO_MODES) {
    const option = document.createElement("button");
    option.type = "button";
    option.className = "ctx-item";
    option.setAttribute("aria-pressed", String(mode === drawerAudioMode));
    setMenuLabel(option, label, icon);
    if (mode === drawerAudioMode) {
      const mark = document.createElement("span");
      mark.className = "sort-mark";
      mark.textContent = "✓";
      mark.setAttribute("aria-hidden", "true");
      option.append(mark);
    }
    option.onclick = () => {
      setDrawerAudioMode(mode);
      closeCtx();
      control.focus({ preventScroll: true });
    };
    menu.append(option);
  }
  showDrawerMenu(menu, control.getBoundingClientRect(), true);
  menu.querySelector('[aria-pressed="true"]')?.focus({ preventScroll: true });
});
drawerFiles.addEventListener("change", (e) => {
  const f = filesList.find((x) => x.index === Number(e.target.dataset.i));
  if (!f) return;
  const task = state.tasks.find(item => item.id === filesPanelId);
  if (task?.collectionFiles || task?.status === "done" || isBaiduFileTask(task)) {
    drawerAnchor = drawerFileKey(f);
    if (e.target.checked) drawerFileSelection.add(drawerFileKey(f));
    else drawerFileSelection.delete(drawerFileKey(f));
    drawFilesRows();
    return;
  }
  // 至少留一个
  if (!e.target.checked && filesList.filter((x) => x.selected).length === 1) {
    e.target.checked = true;
    return toast("至少要选一个文件");
  }
  f.selected = e.target.checked;
  drawFilesRows();
  saveFileSelection();
});
$("files-all").addEventListener("change", (e) => {
  const task = state.tasks.find(item => item.id === filesPanelId);
  if (task?.collectionFiles || task?.status === "done" || isBaiduFileTask(task)) return setDrawerSelection(e.target.checked);
  if (!e.target.checked) {
    // 全不选没有意义：只留第一个
    filesList.forEach((f, i) => { f.selected = i === 0; });
  } else filesList.forEach((f) => { f.selected = true; });
  drawFilesRows();
  saveFileSelection();
});
document.addEventListener("keydown", (e) => {
  if (e.key === "Escape" && filesPanelId && $("ctx-menu")?.dataset.owner !== "drawer-files") closeFilesPanel();
});

/// 多文件任务重新下载：走新建下载框，能改位置和文件夹名
function openMultiConfirm(info, extra) {
  const files = (info.files || []).map((f) => ({ url: f.url, name: f.name, headers: Object.entries(f.header || {}) }));
  if (!files.length) return toast("这条记录没有保存文件列表，请到网盘重新推送");
  for (const f of files) {
    extInfo.set(f.url, f);
    grabNames.set(f.url, f.name);
  }
  return askConfirm(files[0].url, { batch: files.map((f) => ({ url: f.url, name: f.name })), kinds: ["网盘"], dir: info.dir, folderName: info.folder, ...extra });
}
/// 新任务建好后，去掉被替换的旧任务或历史记录。撞了重名时等用户选完
let multiPendingSettle = null;
async function settleMulti(extra) {
  if (extra?.replaceMulti) await invoke("forget_task", { id: extra.replaceMulti }).catch(() => {});
  if (extra?.trashMulti) {
    await invoke("trash_delete", { id: extra.trashMulti }).catch(() => {});
    await loadTrash();
  }
}

function isHuggingFaceFilePage(value) {
  return /^https:\/\/huggingface\.co\/[^/]+\/[^/]+\/tree\//i.test(value || "");
}

function isCloudShareSource(value) {
  return /^https:\/\/(?:pan\.quark\.cn|drive\.uc\.cn|(?:www\.)?(?:alipan|aliyundrive)\.com)\/s\//i.test(value || "");
}

function isFileTreeSource(value) {
  return isHuggingFaceFilePage(value) || isCloudShareSource(value) || /^https:\/\/www\.(?:alipan|aliyundrive)\.com\/drive\/file\//i.test(value || "");
}

async function runBatch(items, dir, video, selections, folder, extra) {
  const keepTree = isFileTreeSource(extra?.sourceUrl) && (!isCloudShareSource(extra?.sourceUrl) || items.length > 1 || items.some(item => (item.name || "").includes("/")));
  // 推送来的一批是一条多文件任务。NAS 内核还没有这个能力，存到 NAS 时仍走下面的合并显示
  if ((items.length > 1 || keepTree) && items.every((x) => extInfo.has(x.url)) && !String(dir || "").startsWith("/")) {
    const files = items.filter((x) => selections?.get(x.url)?.length !== 0).map((x) => ({ url: x.url, name: extInfo.get(x.url)?.name || nameFromLink(x.url), headers: extInfo.get(x.url)?.headers || [] }));
    // 共同的最外层已经是任务文件夹，里面不再套一层
    const head = keepTree ? "" : multiCommonHead(files.map((f) => f.name));
    if (head) files.forEach((f) => { f.name = f.name.slice(head.length + 1); });
    const id = await invoke("add_multi", { name: folder || head || multiFolderName(files.map((f) => f.name)), dir: dir || null, files }).catch((e) => (toast(String(e)), null));
    if (id === null) return;
    if (id) await settleMulti(extra);
    else multiPendingSettle = extra || null;
    switchView("all");
    refreshTasks();
    if (id) toast(`已加入 ${files.length} 个文件`);
    return;
  }
  // 推送来的一批合成一个任务，由 scheduleGroup 隔开逐条建
  if (items.length > 1 && items.every((x) => extInfo.has(x.url))) {
    const queue = items.filter((x) => selections?.get(x.url)?.length !== 0).map((x) => ({ url: x.url, name: extInfo.get(x.url)?.name || "", headers: extInfo.get(x.url)?.headers || null }));
    taskGroups.push({ id: `grp:${Date.now().toString(36)}`, name: folder || multiFolderName(queue.map(item => item.name || nameFromLink(item.url))), ids: [], queue, total: queue.length, dir, at: Date.now() });
    saveGroups();
    switchView("all");
    refreshTasks();
    return toast(`已加入 ${queue.length} 个文件`);
  }
  const newIds = [];
  for (const x of items) {
    const newId = await doAdd(x.url, extInfo.get(x.url)?.name || "", dir, video, extInfo.get(x.url)?.headers || null, { force: true, replaceId: x.replaceId, select: selections?.get(x.url) || null });
    if (newId) newIds.push(newId);
  }
  toast(`已加入 ${items.length} 个下载`);
}

/// 投一条链接的公共流程：粘贴框回车和浏览器扩展（ext-add）都走这里。
/// opts.name 是扩展解析出的文件名，opts.headers 是网盘直链的鉴权头（[ [k,v], ... ]），
/// 要一路带进 add_task，不然网盘直链下了个 403 回来
function wechatShareUrl(raw) {
  try {
    const parsed = new URL(raw);
    if (!["http:", "https:"].includes(parsed.protocol) || parsed.username || parsed.password || parsed.port) return null;
    const id = parsed.hostname === "weixin.qq.com" ? parsed.pathname.match(/^\/sph\/([A-Za-z0-9_-]{1,128})\/?$/)?.[1]
      : parsed.hostname === "channels.weixin.qq.com" && parsed.pathname.replace(/\/$/, "") === "/finder-preview/pages/sph"
        ? parsed.searchParams.get("id") : null;
    return id && /^[A-Za-z0-9_-]{1,128}$/.test(id) ? "https://weixin.qq.com/sph/" + id : null;
  } catch { return null; }
}
// Default browser first, then other supported browsers; only prompt after all probes fail.
const wechatGuidePending = new Map();
async function wechatGuide(url, needsLogin = false) {
  url = wechatShareUrl(url);
  if (!url) return;
  if (wechatGuidePending.has(url)) return wechatGuidePending.get(url);
  const pending = Promise.resolve().then(async () => {
    const finishNotice = toast("正在解析视频号…");
    try {
      let result = needsLogin ? "needslogin" : await invoke("wechat_open_preview", { share: url });
      finishNotice();
      if (result === "needslogin") {
        const mode = await askChoice({
          title: "解析视频号需要登录腾讯元宝",
          desc: "通常只需在这台电脑登录一次，之后会自动复用。元宝账号退出或登录失效后才需要重新登录。\n\n" +
            "继续后会打开腾讯元宝官方登录页，请用微信扫码。扫码认证由腾讯处理，登录状态保存在本机。闪电会把当前视频号链接交给元宝解析，不会读取微信聊天记录或通讯录。\n\n" +
            "扫码成功后会自动继续。如果浏览器里已登录元宝，也可以用浏览器扩展继续。",
          dismissOnBackdrop: false,
          foreground: true,
          buttons: [{ label: "取消", value: null }, { label: "用浏览器扩展", value: "browser" }, { label: "打开元宝登录页", value: "login", primary: true }],
        });
        if (!mode) return;
        result = await invoke("wechat_open_preview", { share: url, mode });
      }
      if (result === "pending") return true;
      if (result === "ready" || result === "cancelled") return;
      const choice = await askChoice({
        foreground: true,
        title: result === "missing" ? "未找到已启用的视频号解析扩展" : "浏览器扩展暂未响应",
        desc: result === "missing"
          ? "已检查 Chrome 和 Edge，请在其中一个浏览器安装并启用闪电扩展；解析时还需要登录腾讯元宝。"
          : "请在扩展管理页重新加载闪电扩展后重试，并确认浏览器没有被系统阻止启动。",
        buttons: [{ label: "取消", value: null }, { label: "配置浏览器扩展", value: "setup", primary: true }],
      });
      if (choice === "setup") await showBrowserExtensionSettings();
    } catch (e) { finishNotice(); toast(String(e)); }
  });
  wechatGuidePending.set(url, pending);
  try { return await pending; } finally { wechatGuidePending.delete(url); }
}

// 网盘分享页是网页，直接下只会得到一个 HTML 文件
const PAN_SHARE = /^https?:\/\/(drive\.uc\.cn\/(s\/|share\/)|pan\.baidu\.com\/(s\/|share\/)|pan\.quark\.cn\/s\/|(www\.)?(aliyundrive|alipan)\.com\/s\/|((www|yun|share)\.|[a-z0-9-]+\.share\.)?(123(pan|684|865|952|912|957)\.com|123pan\.cn)\/(s|123pan)\/|cloud\.189\.cn\/(t\/|web\/share)|pan\.xunlei\.com\/(s|share)\/|(www\.)?guangyapan\.com\/(s|share)\/|(yun|caiyun)\.139\.com\/(link|shareweb)(\/|\?))/i;
const isFeishuDocument = url => /^https:\/\/(?:[a-z0-9-]+\.)*feishu\.cn\/(?:wiki|docx)\/[a-z0-9]+\/?(?:[?#].*)?$/i.test(url);
const BAIDU_SHARE = /^https?:\/\/(?:pan|yun)\.baidu\.com\/(?:s\/|share\/(?:init|link)\/?(?:\?|$))/i;

function baiduShareWithCode(link, code) {
  const url = new URL(link);
  if (code) url.searchParams.set("pwd", code);
  else url.searchParams.delete("pwd");
  return url.href;
}

function linksWithBaiduCode(text) {
  text = text.replace(/\[[^\r\n\]]*\]\((https?:\/\/(?:pan|yun)\.baidu\.com\/[^\s)]+)\)/ig, " $1 ");
  text = text.replace(/([:：])(?=https?:\/\/(?:pan|yun)\.baidu\.com\/)/ig, "$1 ");
  text = text.replace(/([:：])(?=https:\/\/(?:pan\.quark\.cn|(?:www\.)?(?:alipan|aliyundrive)\.com)\/s\/)/ig, "$1 ");
  const matches = [...text.matchAll(/(?:^|[\s（(「])((?:magnet:\?|ed2k:\/\/|https?:\/\/)\S+)/gi)];
  return matches.map((match, i) => {
    const link = match[1];
    if (/^https:\/\/(?:pan\.quark\.cn|(?:www\.)?(?:alipan|aliyundrive)\.com)\/s\//i.test(link)) {
      const start = match.index + match[0].length;
      const tail = text.slice(start, matches[i + 1]?.index);
      const code = tail.match(/^[\s，,。；;]*(?:提取码|提取密码|访问码|密码)\s*[:：=]?\s*([a-z0-9]{4,12})(?![a-z0-9])/i)?.[1];
      try {
        const url = new URL(link.replace(/[，,。；;、）)】\]」』]+$/, ""));
        if (code && !url.searchParams.has("pwd") && !url.searchParams.has("password")) url.searchParams.set("pwd", code);
        return url.href;
      } catch (_) { return link; }
    }
    if (!BAIDU_SHARE.test(link)) return link;
    const start = match.index + match[0].length;
    let tail = text.slice(start, matches[i + 1]?.index);
    const inline = link.match(/(?:提取码|提取密码|访问码|密码)(?:\s*[:：=]|$)/);
    if (inline) tail = link.slice(inline.index) + tail;
    const cleaned = (inline ? link.slice(0, inline.index) : link)
      .replace(/[，,。；;、）)】\]」』]+$/, "").replace(/\\&/g, "&");
    const code = tail.match(/^[\s，,。；;、）)】\]」』]*(?:提取码|提取密码|访问码|密码)\s*[:：=]?\s*[`“‘"']?([a-z0-9]{4})(?![a-z0-9])/i)?.[1];
    try {
      const parsed = new URL(cleaned);
      return code && !/^[a-z0-9]{4}$/i.test(parsed.searchParams.get("pwd") || "")
        ? baiduShareWithCode(cleaned, code) : cleaned;
    } catch { return cleaned; }
  });
}

async function panGuide(url, opts = {}) {
  if (/^https:\/\/(?:pan\.quark\.cn|(?:www\.)?(?:alipan|aliyundrive)\.com)\/s\//i.test(url)) {
    const source = new URL(url);
    const shareProvider = source.hostname === "pan.quark.cn" ? "quark" : "ali";
    source.search = "";
    source.hash = "";
    return askConfirm(url, { ...opts, shareProvider, sourceUrl: source.href });
  }
  const go = await askChoice({
    title: "这是网盘分享页，不能直接下载",
    desc: "在浏览器打开分享页，选择文件后点击「闪电下载」获取实际下载地址。若网盘要求先保存到自己的网盘，请按页面提示处理。",
    buttons: [{ label: "取消", value: null }, { label: "在浏览器打开", value: "go", primary: true }],
  });
  if (go) invoke("open_url", { url }).catch((e) => toast(String(e)));
}

async function submitLink(url, opts = {}) {
  url = String(url || "").trim();
  if (!url || !invoke) return;
  if (/^https?:\/\/(?:www\.)?github\.com\/(?:settings\/|two-factor\/)(?:[^/?#]+\/)*recovery[_-]download\/?(?:[?#]|$)/i.test(url)) {
    toast("请在 GitHub 的恢复码页面点击 Download，让浏览器保存恢复码。");
    return nextPending();
  }
  if (wechatShareUrl(url)) {
    if (!await wechatGuide(url)) return nextPending();
    return;
  }
  if (/^https?:\/\/channels\.weixin\.qq\.com\/finder-preview\/pages\/sph\/?(?:[?#]|$)/i.test(url)) {
    toast("请在视频号右上角点分享，再选择复制链接。");
    return nextPending();
  }
  if (isFeishuDocument(url)) return askConfirm(url, opts);
  if (BAIDU_SHARE.test(url) || /baidu\.com\//i.test(url)) {
    const share = linksWithBaiduCode(url).find((link) => BAIDU_SHARE.test(link));
    if (share) {
      const info = await invoke("target_info", { link: share }).catch(() => null);
      if (info?.baiduShare) {
        return askConfirm(share, {
          baiduShare: true, dir: opts.dir, name: opts.name, force: opts.force, cleanupRemote: opts.cleanupRemote,
          baiduCodeRequired: opts.baiduCodeRequired, baiduRedownloadId: opts.baiduRedownloadId,
          baiduSelection: opts.baiduSelection,
        }, info);
      }
      toast("百度网盘分享链接无效，请重新复制分享链接");
      return nextPending();
    }
  }
  if (PAN_SHARE.test(url)) return panGuide(url, opts);
  if (!state.engineRunning) {
    pendingLinks = []; // 内核没起，排队的几条也投不进去，别把队列留成暗雷
    toast("内核还没起来，稍等一下再试（或用侧栏的「启动」）");
    return;
  }
  // 设置还没取回来就先等一下：state.settings 为空时 confirmNew 是 undefined，
  // 会跳过确认框直接下（扩展点进来那一下最容易踩到）
  if (!state.settings) await loadSettings();
  const info = await invoke("target_info", { link: url, prepare: true, headers: opts.headers || null }).catch(() => null);
  if (opts.collection || info?.collection) return askConfirm(url, { ...opts, collection: true }, info);
  // Show the editable panel first; duplicate and metadata checks run visibly inside it.
  if(state.settings?.settings.confirmNew || opts.confirm){
    await askConfirm(url,{...opts,checkDuplicate:!opts.force},info);return;
  }
  // 下过的链接一贴进来就问，不等到确认框点完才说
  if (!opts.force) {
    const answer = await askDuplicate(url, "");
    if (!answer) {
      nextPending(); // 这条不下了，接下一条
      return;
    }
    if (answer.force) opts = { ...opts, ...answer };
  }
  await doAdd(url, opts.name || "", opts.dir || "", null, opts.headers || null, opts);
  nextPending(); // 直投完就算处理完，接下一条
}

/// 真正投任务。name / dir 为空就走 Rust 侧的默认策略（按类型分目录）；
/// video 是视频站选项（画质／字幕／仅音频），不传就用 Rust 侧记住的；
/// headers 是扩展带过来的请求头，直链鉴权用；
/// extra.force 表示用户已经明确要再下一份（重新下载按钮），不用再问；
/// extra.replaceId 是投成功后要拿掉的旧记录（文件已丢失的那条）
function sameDownloadDirectory(a, b) {
  const normalize = path => String(path || "").replaceAll("\\", "/").replace(/\/+$/, "");
  const first = normalize(a);
  const second = normalize(b);
  return first.startsWith("/") && !first.startsWith("//")
    ? first === second : first.toLowerCase() === second.toLowerCase();
}

function chooseRedownloadMode(name) {
  return askChoice({
    title: "原位置已有下载",
    desc: `「${name}」已在这个目录。可以保留原文件再下一份，或者将旧文件移到回收站后重新下载。`,
    buttons: [{ label: "取消", value: null }, { label: "再下一份", value: "copy" }, { label: "替换旧文件", value: "replace", primary: true }],
  });
}

async function doAdd(url, name, dir, video, headers, extra = {}) {
  if (BAIDU_SHARE.test(url)) {
    throw new Error("请在「新建下载」中确认百度网盘分享下载");
  }
  let force = !!extra.force;
  // 贴链接时查过一次了；确认框里可能换了保存目录，那个目录里也可能已有这个文件
  if (!force && !(extra.duplicateChecked && extra.duplicateUrl === url && extra.duplicateDir === dir)) {
    const answer = await askDuplicate(url, dir);
    if (!answer) {
      cancelBrowserHandoff(extra.browserHandoffId);
      return;
    }
    force = !!answer.force;
  }
  if (extra.nasRedownload && extra.originDir && extra.originId) {
    if (sameDownloadDirectory(extra.originDir, dir) && !extra.originalMissing) {
      const mode = await chooseRedownloadMode(extra.originName);
      if (!mode) return;
      if (mode === "replace") {
        extra.recycleId = extra.originId;
        extra.replaceId = extra.originId;
      } else {
        extra.allowRenaming = true;
      }
    } else if (extra.originalMissing) {
      extra.replaceId = extra.originId;
    }
  }
  let newId = null;
  try {
    if (extra.nasRedownload && extra.recycleId) await invoke("recycle_task_file", { id: extra.recycleId });
    else if (extra.recycleId) await invoke("recycle_task_file", { id: extra.recycleId }).catch((e) => toast(String(e)));
    // 从下载历史重下：后端在这一步才把旧文件送回收站，并拿掉那条记录
    if (extra.trashId) {
      newId = await invoke("trash_redownload", { id: extra.trashId, dir: dir || null, video: video || null });
      await loadTrash();
    } else {
      if (extra.btName) await invoke("name_hint", { url, name: extra.btName }).catch(() => {});
      const options = video && extra.nasRedownload ? { ...video, confirmCollision: !extra.allowRenaming } : video;
      newId = await invoke("add_task", { url, name: name || null, dir: dir || null, video: options || null, headers: headers || null, forceNew: force, selectFiles: extra.select || null, browserHandoffId: extra.browserHandoffId || null });
    }
    // 空 id：保存目录里有同名，后端没建任务，正在问用户
    if (!newId) {
      refreshTasks();
      return;
    }
    if (extra.btName && newId) invoke("name_precheck", { id: newId, name: extra.btName }).catch(() => {});
    if (extra.replaceId) await invoke("forget_task", { id: extra.replaceId }).catch(() => {});
    // 点了开始下载就切到「正在下载」看进度（用户要求，不管之前在哪个页）
    switchView("all");
    refreshTasks();
    focusNewTask(newId);
    return newId;
  } catch (e) {
    // 用 toast 不用 alert：WebView2 里 alert 有时直接弹不出来，用户看到的就是「点了没反应」
    const inList = String(e).includes("下载中") || String(e).includes("下载列表");
    if (!inList) toast("投任务失败：" + e);
    else {
      const dup = await invoke("find_duplicate", { url, dir: dir || null }).catch(() => null);
      toast(String(e), dup?.id ? { action: { label: "定位任务", run: () => revealTask(dup.id) } } : {});
    }
  }
}

function chooseDuplicate(dup, {
  allowCopy = true,
  foreground = false,
  copyHint = "如果想要另一种清晰度或字幕，可以再下一份，文件名会自动加 (1)、(2)。",
} = {}) {
  const where = dup.missing
    ? "以前下载过，记录里找不到文件"
    : dup.status === "done" ? "已经下载完成"
    : dup.status === "history" ? "以前下载过，文件还在"
    : dup.status === "file" ? `已经在 ${dup.folder || "保存目录"} 里`
    : "已经在下载列表里";
  return askChoice({
    title: "这个链接已经下载过",
    foreground,
    desc: dup.missing
      ? `「${dup.name}」${where}。`
      : `「${dup.name}」${where}。${allowCopy ? "\n" + copyHint : ""}`,
    buttons: [
      ...(dup.id ? [{ label: "查看", value: "show", primary: !allowCopy }] : []),
      ...(dup.historyId ? [{ label: "查看", value: "history" }] : []),
      // 文件在目录里、列表里没有这条任务：直接打开文件夹看
      ...(dup.folder ? [{ label: "打开文件夹", value: "folder" }] : []),
      ...(allowCopy ? [{ label: dup.missing ? "重新下载" : "再下一份", value: "copy", primary: true }] : []),
    ],
  });
}

async function viewDuplicateTask(id) {
  if (DIALOG) await window.__TAURI__.event.emitTo("main", "reveal-task", { id });
  else await revealTask(id);
}

/// 这个链接下过的话问用户怎么办：可能就是要换分辨率、补字幕，我们判断不了。
/// 没下过返回 {}；要再下返回 { force, replaceId }；不下了返回 null
async function askDuplicate(url, dir, options) {
  const dup = await invoke("find_duplicate", { url, dir: dir || null }).catch(() => null);
  if (!dup) return {};
  const c = await chooseDuplicate(dup, options);
  if (c === "show") await viewDuplicateTask(dup.id);
  if (c === "history") {
    if(DIALOG)await window.__TAURI__.event.emitTo("main","reveal-history",{id:dup.historyId});
    else await revealHistoryRecord(dup.historyId);
  }
  if (c === "folder") await invoke("open_dir", { path: dup.folder }).catch((e) => toast(String(e)));
  if (c !== "copy") return null;
  // 文件丢了的旧条目没用了，新的投成功后拿掉
  return { force: true, replaceId: dup.missing && dup.id ? dup.id : null };
}

async function revealHistoryRecord(id) {
    if (state.query) {
      state.query = "";
      $("search").value = "";
    }
    await switchView("trash");
    const row = document.querySelector(`.task[data-trash-id="${cssEscape(id)}"]`);
    row?.scrollIntoView({ block: "center" });
    if (row) selectRow(id);
}

/// 切到这条任务所在的页面，滚过去选中并闪两下。搜索词可能把它筛掉了，先清掉
let flashing = null;
let flashTimer;
/// 新任务要等列表刷新才出现（NAS 还要等一轮轮询），出现了就滚过去并高亮
async function focusNewTask(id) {
  if (typeof id !== "string" || !id) return;
  for (let i = 0; i < 12; i++) {
    await new Promise((r) => setTimeout(r, 500));
    if (state.view !== "all") return; // 用户已经去别的页面了
    await refreshTasks();
    if (state.tasks.some((t) => t.id === id)) return revealTask(id);
  }
}

async function revealTask(id) {
  const t = state.tasks.find((x) => x.id === id);
  if (state.query) {
    state.query = "";
    $("search").value = "";
  }
  await switchView(t?.status === "done" ? "done" : "all");
  // 列表每秒可能重建，记在变量里，rowHtml 重画时也带上
  flashing = id;
  clearTimeout(flashTimer);
  flashTimer = setTimeout(() => { flashing = null; }, 2000);
  renderTasks();
  selectRow(id);
  const row = document.querySelector(`#task-list .task[data-id="${cssEscape(id)}"]`);
  if (!row) return;
  row.classList.remove("flash");
  void row.offsetWidth;
  row.classList.add("flash");
  row.addEventListener("animationend", () => row.classList.remove("flash"), { once: true });
  row.scrollIntoView({ block: "center" });
}

// ---------- 扩展抓取的一批链接 ----------

let grabLinks = [];

const grabNames = new Map();
/// 抓到的链接直接进新建框，在那里勾选要下的文件，不用弹两层
async function openGrab(links, metadata = {}) {
  if (!links.length) return;
  links.forEach((l) => { if (l.name) grabNames.set(l.url, l.name); extInfo.set(l.url,{url:l.url,name:l.name||"",headers:l.headers||null, size: Number.isSafeInteger(l.sizeBytes) && l.sizeBytes >= 0 ? l.sizeBytes : undefined}); });
  const sourceUrl = typeof metadata.sourceUrl === "string" ? metadata.sourceUrl : "";
  const folderName = typeof metadata.folderName === "string" && metadata.folderName ? collectionFolderName(metadata.folderName) : "";
  if (links.length === 1 && !isFileTreeSource(sourceUrl)) {
    const { url, name, headers, size } = extInfo.get(links[0].url);
    return submitLink(url, { confirm: true, name, headers, size, sourceUrl });
  }
  const infos = await Promise.all(links.map((l) => invoke("target_info", { link: l.url }).catch(() => null)));
  if (infos.some((info) => info?.collection || info?.baiduShare)) {
    pendingLinks.push(...links.map((l) => ({ url: l.url, opts: { confirm: true, name: l.name, headers: l.headers } })));
    return nextPending();
  }
  submitBatch(links.map((l) => l.url), [...new Set(links.map((l) => l.kind))], true, { folderName, sourceUrl });
}

// ---------- 通用确认框 ----------
// WebView2 里 confirm()/alert() 经常弹不出来还直接返回 false，用户看到的就是「点了没反应」。
// 所有确认都走这个自绘的。同时只显示一个，后来的排队。

let choiceTail = Promise.resolve();
let closeChoice = null;

/// buttons: [{ label, value, primary }]。关掉（Esc、点遮罩）返回 null
/// checks: [{ label, checked, foot }] 显示成勾选框，关掉时把勾选结果写回 checked；foot 的放在按钮行左边（「不再询问」）
function askChoice({ title, desc, buttons, checks, scrollContent, dismissOnBackdrop = true, foreground = false, signal }) {
  const run = async () => {
    if (signal?.aborted) return null;
    const answer = new Promise((resolve) => {
      $("choice-title").textContent = title;
      $("choice").classList.toggle("choice-keep-on-backdrop", !dismissOnBackdrop);
      const body = $("choice-desc").parentElement;
      $("choice").classList.toggle("choice-scroll-body", !!scrollContent);
      if (scrollContent) body.tabIndex = 0;
      else body.removeAttribute("tabindex");
      $("choice-desc").replaceChildren(scrollContent || desc || "");
      body.scrollTop = 0;
      let box = $("choice-checks");
      if (!box) {
        box = document.createElement("div");
        box.id = "choice-checks";
        $("choice-desc").after(box);
      }
      box.innerHTML = "";
      const inputs = (checks || []).map((c) => {
        const label = document.createElement("label");
        label.className = "modal-note";
        const input = document.createElement("input");
        input.type = "checkbox";
        input.checked = !!c.checked;
        label.append(input, " " + c.label);
        box.appendChild(label);
        return input;
      });
      const done = resolve;
      resolve = (v) => {
        (checks || []).forEach((c, i) => { c.checked = inputs[i].checked; });
        done(v);
      };
      const foot = $("choice-foot");
      foot.innerHTML = "";
      const abort = () => closeChoice?.(null);
      closeChoice = (v) => {
        signal?.removeEventListener("abort", abort);
        closeChoice = null;
        $("choice").hidden = true;
        resolve(v);
      };
      signal?.addEventListener("abort", abort, { once: true });
      let main = null;
      for (const b of buttons) {
        const el = document.createElement("button");
        el.className = b.primary ? "primary" : "ghost";
        el.textContent = b.label;
        el.addEventListener("click", () => closeChoice?.(b.value));
        foot.appendChild(el);
        if (b.primary) main = el;
      }
      (checks || []).forEach((c, i) => { if (c.foot) foot.prepend(inputs[i].parentElement); });
      $("choice").hidden = false;
      main?.focus();
    });
    if (!foreground || !invoke) return answer;
    try {
      await invoke("wechat_prompt_on_top", { onTop: true }).catch(() => {});
      return await answer;
    } finally {
      await invoke("wechat_prompt_on_top", { onTop: false }).catch(() => {});
    }
  };
  const p = choiceTail.then(run);
  choiceTail = p.catch(() => {});
  return p;
}

/// 是/否。确定返回 true
async function askYes(title, desc, okLabel = "确定") {
  const v = await askChoice({
    title,
    desc,
    buttons: [
      { label: "取消", value: false },
      { label: okLabel, value: true, primary: true },
    ],
  });
  return v === true;
}

$("choice")?.addEventListener("click", (e) => {
  if (e.target.id === "choice" && !e.target.classList.contains("choice-keep-on-backdrop")) closeChoice?.(null);
  if (e.target.closest?.("#choice-x")) closeChoice?.(null);
});

// ---------- 新建下载确认框 ----------

let cf = { url: "", dir: "", video: null, name: "", headers: null, extra: {} };

/// 老配置里的正则归一成按钮上的语义标签（zh / en / zh+en / all）
function normSubLangs(s) {
  const t = String(s || "zh").trim();
  if (t === "all" || t === ".*") return "all";
  if (t === "zh+en" || (t.includes("zh") && t.includes("en"))) return "zh+en";
  if (t === "en" || (t.includes("en") && !t.includes("zh"))) return "en";
  if (t === "zh" || t.includes("zh")) return "zh";
  return "zh";
}

function syncCfSubtitleDisclosures() {
  const visible=!$("cf-subtitles").hidden;
  for (const [id,body,enabled,label] of [
    ["cf-subsettings-toggle","cf-subsettings-body",visible,"字幕设置"],
    ["cf-substyle-toggle","cf-substyle-body",visible && !$("cf-subcolor-row").hidden,"字幕样式选项"],
  ]) {
    const button=$(id), expanded=button.getAttribute("aria-expanded")!=="false";
    button.hidden=!enabled;
    $(body).hidden=!enabled || !expanded;
    button.setAttribute("aria-label",(expanded?"折叠":"展开")+label);
  }
  if($("cf-subsettings-body").hidden)$("cf-subpreset")._customSelect?.close();
}
for (const id of ["cf-subsettings-toggle","cf-substyle-toggle"]) $(id).addEventListener("click",()=>{
  const button=$(id);
  button.setAttribute("aria-expanded",String(button.getAttribute("aria-expanded")==="false"));
  renderCfVideo();
});

function renderCfSize(draft) {
  const { extra, video, probedSize } = draft;
  let label = "";
  if (!extra?.batch && !extra?.collection) {
    const currentVideoSize = probedSize && video
      && probedSize.maxHeight === (video.maxHeight || 0) && probedSize.audioOnly === !!video.audioOnly
      ? probedSize.size : undefined;
    const size = extra?.size ?? currentVideoSize;
    label = extra?.sizeLabel || (size != null ? bytes(size) : "");
  }
  $("cf-size").textContent = label;
  $("cf-size").hidden = !label;
}

/// 视频选项控件 ←→ cf.video 同步。仅音频勾上时画质和字幕没意义，一起灰掉（Mac 同款）
function renderCfVideo() {
  const row = $("cf-video-row");
  if (!row) return;
  const v = cf.video;
  renderCfSubtitleLanguageNote(cf);
  renderCfSize(cf);
  renderCfNameState();
  const collection = !!cf.extra?.collection;
  row.hidden = !v || collection;
  $("cf-opt-row").hidden = !v || (collection && !cf.extra.batch);
  if (!v) {
    // 字幕那几行要一起藏：不然上一次打开视频站留下的语言、格式会出现在磁力、种子的确认框里
    for (const id of ["cf-sub-row", "cf-subfmt-row", "cf-submode-row", "cf-subcolor-row", "cf-subsize-row", "cf-subfx-row", "cf-subpreset-wrap", "cf-subpreset-empty", "cf-sub-hint", "cf-polish-wrap"]) {
      const r = $(id);
      if (r) r.hidden = true;
    }
    $("cf-subpreset")._customSelect?.close();
    $("cf-subtitles").hidden=true;
    syncCfSubtitleDisclosures();
    fitConfirmDialog();
    return;
  }
  // 这个站没有字幕：不给选，画质和仅音频还在。只影响显示，用户记住的字幕偏好不动
  const noSubs = cf.subtitleAvailability !== "available";
  $("cf-subtitles").hidden=noSubs || !v.subtitles || !!v.audioOnly;
  $("cf-subs").closest("label").hidden = noSubs;
  // 记住的清晰度这个视频可能没有：下载时取不超过它的最高一档，这里标同一档
  const qBtns = [...$("cf-quality").querySelectorAll("button")];
  const fit = v.maxHeight ? Math.max(0, ...qBtns.map((b) => Number(b.dataset.h)).filter((h) => h && h <= v.maxHeight)) : 0;
  qBtns.forEach((b) => {
    b.classList.toggle("on", Number(b.dataset.h) === fit);
    b.disabled = !!v.audioOnly;
  });
  const subs = $("cf-subs");
  subs.checked = !!v.subtitles && !noSubs;
  subs.disabled = !!v.audioOnly;
  // 字幕语言那行：勾了字幕才出来，并把当前值标上
  const subRow = $("cf-sub-row");
  const subFmtRow = $("cf-subfmt-row");
  if (subRow) {
    subRow.hidden = noSubs || !v.subtitles || !!v.audioOnly;
    if (subFmtRow) subFmtRow.hidden = subRow.hidden;
    // 老配置可能是正则（zh.*,en.* 等），归一成按钮上的语义标签再标 on
    const langs = normSubLangs(v.subLangs);
    document.querySelectorAll("#cf-sublangs button").forEach((b) => {
      b.classList.toggle("on", b.dataset.langs === langs);
    });
    const fmt = v.subFormat || "vtt";
    document.querySelectorAll("#cf-subfmt button").forEach((b) => {
      b.classList.toggle("on", b.dataset.fmt === fmt);
    });
    // 着色只在「勾了下载字幕 + 格式选 ASS」时才有意义（srt/vtt 没颜色）。
    // 色点跟着上面的字幕语言变：中文只出「中文」，英文只出「英文」，
    // 中英出两个，「全部」只出一个（用中文那个颜色，两行统一）
    const colorRow = $("cf-subcolor-row");
    if (colorRow) {
      colorRow.hidden = noSubs || !v.subtitles || v.audioOnly || fmt !== "ass";
      const langNow = normSubLangs(v.subLangs);
      const zhBtn = document.querySelector('#cf-subcolor [data-lang="zh"]');
      const enBtn = document.querySelector('#cf-subcolor [data-lang="en"]');
      const allBtn = document.querySelector('#cf-subcolor [data-lang="all"]');
      if (zhBtn) zhBtn.hidden = langNow === "en" || langNow === "all";
      if (enBtn) enBtn.hidden = langNow === "zh" || langNow === "all";
      if (allBtn) allBtn.hidden = langNow !== "all";
      const zh = v.subColorZh || "#00FFAC";
      const en = v.subColorEn || "#516EFE";
      if ($("sub-dot-zh")) $("sub-dot-zh").style.background = zh;
      if ($("sub-dot-en")) $("sub-dot-en").style.background = en;
      // 「全部」两行同色，就只画一个色点——一绿一蓝各半那种对角点看着像「亮色圆点」，
      // 分不清是哪一行的颜色
      if ($("sub-dot-all")) $("sub-dot-all").style.background = zh;
      const off = document.querySelector('#cf-subcolor [data-color="off"]');
      if (off) off.classList.toggle("on", !v.subColorize);
      [zhBtn, enBtn, allBtn].forEach((b) => b && b.classList.toggle("on", !!v.subColorize));
    }
    const sizeRow = $("cf-subsize-row");
    if (sizeRow) sizeRow.hidden = subRow.hidden || fmt !== "ass";
    const sc = String(v.subScale ?? 1);
    document.querySelectorAll("#cf-subsize button").forEach((b) => {
      b.classList.toggle("on", b.dataset.scale === sc);
    });
    const fxRow = $("cf-subfx-row");
    if (fxRow) fxRow.hidden = subRow.hidden || fmt !== "ass";
    syncSubFx();
    syncSubMode(!subRow.hidden && fmt === "ass");
  }
  $("cf-audio").checked = !!v.audioOnly;
  $("cf-polish-wrap").hidden = !cf.hasSubtitleAi || noSubs || !v.subtitles || !!v.audioOnly;
  $("cf-polish").checked = !!cf.polish;
  const wantsChinese = ["zh", "zh+en"].includes(normSubLangs(v.subLangs));
  const needsTranslation = wantsChinese && cf.subtitleLanguages?.zh === false && cf.subtitleLanguages?.en === true;
  $("cf-polish-label").textContent = needsTranslation ? "AI 翻译" : "润色字幕";
  syncCfSubtitleDisclosures();
  fitConfirmDialog();
}

async function askConfirm(url, opts = {}, info) {
  if (info === undefined) info = await invoke("target_info", { link: url, prepare: !opts.shareProvider, headers: opts.headers || null }).catch(() => null);
  if (!info) {
    toast("这个链接不认识。支持磁力、种子文件、ed2k、直链");
    nextPending(); // 这条认不出来也算过了一条，别把排队的堵死
    return;
  }
  const collection = !!(opts.collection || info.collection);
  const baiduShare = !!info.baiduShare && !opts.batch;
  const feishu = !!info.feishuDocument && !opts.batch;
  opts = { ...opts, baiduShare, feishu };
  if (!DIALOG && invoke) {
    openDialog("confirm", { url, opts: { ...opts, collection, localDefaultDir: info.dir, dir: opts.dir || info.dir } }); // 目录这边算好带过去
    return;
  }
  const batch = opts.batch || null;
  $("cf-title").textContent = batch
    ? `新建下载（${batch.length} 个）`
    : opts.baiduRetryId ? (opts.baiduCodeRequired ? "填写提取码" : "继续下载")
    : opts.recycleId || opts.trashHere ? "重新下载（旧文件会移到回收站）" : "新建下载";
  $("cf-cancel").textContent = opts.browserHandoffId ? "用浏览器下载" : "取消";
  // 一个名字没法给多条用
  $("cf-name").closest(".set-row").hidden = !!batch || collection;
  $("cf-files").hidden = true;
  cf = {
    url,
    supportsSubs: !!info.supportsSubs,
    subtitleAvailability: info.supportsSubs ? "checking" : "unsupported",
    nameLoading: !collection && !opts.wechatTicket && !!info.videoOptions && !batch,
    hasSubtitleAi: false,
    subtitleAiStatus: "pending",
    subtitleLanguages: null,
    polish: !!state.settings?.settings.subtitlePolish,
    // 重新下载已经知道该放哪，就别让后端再按类型算一遍
    dir: opts.dir || info.dir,
    localDefaultDir: opts.localDefaultDir || info.dir,
    video: !opts.wechatTicket && info.videoOptions ? { ...info.videoOptions } : null,
    name: baiduShare && opts.baiduSelection?.length > 1 ? multiFileStem(opts.name) : opts.name || "",
    headers: opts.headers || null,
    extra: { ...opts, collection },
  };
  $("cf-kind").textContent = opts.shareProvider ? cloudShareName(opts.shareProvider) : opts.wechatTicket ? "微信视频号（已解析）" : batch ? opts.kinds.join("、") : info.kind;
  // 目录现在是可编辑输入框：用户能直接粘贴路径，也能从「最近」里挑
  $("cf-dir").value = cf.dir;
  $("cf-dir").readOnly = !!opts.baiduRetryId;
  $("cf-pick").disabled = !!opts.baiduRetryId;
  $("cf-url").textContent = opts.sourceUrl || (batch ? `${batch.length} 个：${url} 等` : url);
  $("cf-url").dataset.tip = opts.sourceUrl ? (isHuggingFaceFilePage(opts.sourceUrl) ? "点击复制模型文件页链接" : isCloudShareSource(opts.sourceUrl) ? "点击复制原分享链接" : "点击复制文档链接") : opts.wechatTicket ? "来源分享链接；视频播放地址已在后台解析，点击复制来源" : "点击复制链接";
  $("cf-url").closest(".set-row").querySelector(".set-label").textContent = opts.sourceUrl ? (isFileTreeSource(opts.sourceUrl) ? "来源链接" : "文档链接") : opts.wechatTicket ? "来源链接" : collection ? "合集链接" : "链接";
  // 扩展送来的名字先填上，用户可以改；粘贴进来的留空走链接里的名字
  $("cf-name").value = cf.name;
  delete $("cf-name").dataset.userEdited;
  setCfDefaultName(opts.folderName || cf.name || (cf.video ? "" : nameFromLink(url)),
    cf.video && !batch ? "正在获取名称…" : "留空就用链接里的名字");
  cfFolderRow(batch);
  if (feishu) $("cf-name").closest(".set-row").hidden = true;
  $("cf-baidu-code-row").hidden = !baiduShare && !opts.shareProvider;
  $("cf-baidu-destination-tip").hidden = !baiduShare;
  $("cf-baidu-cleanup-row").hidden = !baiduShare && !opts.shareProvider;
  $("cf-baidu-cleanup-desc").textContent = opts.shareProvider
    ? "下载完成且大小一致后，把本次转存的副本移到网盘回收站"
    : "本地文件校验通过后，删除本次转存目录";
  setSwitch("cf-baidu-cleanup", opts.shareProvider
    ? localStorage.getItem(`sd.${opts.shareProvider}Cleanup`) !== "0"
    : opts.cleanupRemote !== false);
  $("cf-baidu-cleanup").disabled = !!opts.baiduRetryId;
  $("cf-baidu-setup").hidden = true;
  $("cf-baidu-method-row").hidden = true;
  $("cf-baidu-status-row").hidden = true;
  $("cf-ok").hidden = false;
  $("cf-ok").textContent = opts.baiduRetryId ? "继续下载" : "开始下载";
  $("cf-baidu-qr").hidden = true;
  $("cf-baidu-qr").removeAttribute("src");
  if (baiduShare) {
    const path = "我的应用数据 / bdpan / Shandian";
    const scope = opts.baiduSelection?.length ? "所选项目" : "整个分享";
    $("cf-baidu-destination-tip").dataset.tip =
      `先转存到百度网盘的 ${path}，再将${scope}下载到所选位置。`
      + (opts.force ? "重新下载会保留原文件。" : "");
  }
  $("cf-baidu-code").value = baiduShare || opts.shareProvider ? (new URL(url).searchParams.get("pwd") || new URL(url).searchParams.get("passcode") || new URL(url).searchParams.get("code") || opts.baiduSavedCode || "") : "";
  $("cf-baidu-code").placeholder = opts.baiduCodeRequired ? "输入 4 位提取码" : "无需提取码可留空";
  $("cf-name").readOnly = !!opts.baiduRetryId;
  if (baiduShare) {
    $("cf-name").closest(".set-row").hidden = false;
    setCfDefaultName(cf.name || "", "留空就用分享文件名");
    $("cf-url").textContent = baiduShareWithCode(url, "");
    cfFiles = null;
    cfClosedFolders.clear();
    renderBaiduPreviewFallback(cf);

  }
  // 重新下载：默认用原来的文件夹名
  if (opts.folderName) $("cf-name").value = opts.folderName;
  $("cf-remember").checked = false;
  $("cf-remember").closest("label").hidden = collection || baiduShare || feishu || opts.shareProvider;
  $("cf-subs-state").hidden = true;
  $("cf-subsettings-toggle").setAttribute("aria-expanded", "false");
  renderCfVideo();
  $("confirm").hidden = false;
  const checking=!!opts.checkDuplicate && !opts.force && !batch && !opts.wechatDuplicateChecked;
  $("cf-ok").disabled=collection||feishu||checking||opts.shareProvider;
  $("cf-check-state").hidden=collection||!checking;
  $("cf-collection-state").hidden=true;
  if (opts.shareProvider) setProbeState($("cf-collection-state"), "正在读取网盘分享…", true);
  else if (feishu) setProbeState($("cf-collection-state"), "正在读取飞书原始音视频…", true);
  else if(collection)showCollectionLoading();
  else if(checking)setProbeState($("cf-check-state"),"正在检查已有下载记录…",true);
  if (opts.baiduCodeRequired) $("cf-baidu-code").focus();
  else if (baiduShare) $("cf-dir").focus();
  else if (!batch && !collection) $("cf-name").focus();
  if(!DIALOG || dialogShown)beginConfirmLookups();
}

// ---------- 新建框里选 BT 文件 ----------
const VIDEO_FILE = /\.(mp4|mkv|avi|mov|flv|wmv|webm|m4v|ts|m2ts|rmvb|mpg|mpeg|iso)$/i;
let cfFiles = null; // [{ url, name, on, state: loading|ok|fail, files: [{name,size,on}] }]
let cfFilesGen = 0;
const cfClosedFolders = new Set();
let cfFileRows = [];

/// 网盘推来的一批（每条都有文件名）是一条任务：名称框改成文件夹名，给默认值，可以改。
/// 粘贴的多条链接各是各的任务，没有这一项
function cfFolderRow(batch) {
  const row = $("cf-name").closest(".set-row");
  const isFolder = !!batch && batch.every((b) => b.name || grabNames.get(b.url));
  $("cf-name-label").textContent = isFolder ? "文件夹" : "名称";
  row.hidden = !!batch && !isFolder;
  if (!isFolder) return;
  const def = cf.extra.folderName || multiFolderName(batch.map((b) => b.name || grabNames.get(b.url)));
  const input = $("cf-name");
  // 用户改过就不动；还是自动值（或单条时的文件名）才跟着更新
  if (!input.dataset.userEdited && !cf?.extra?.folderName) input.value = def;
  setCfDefaultName(def);
}
$("cf-name")?.addEventListener("input", () => { $("cf-name").dataset.userEdited = "1"; renderCfNameState(); });

/// 确认框开着时又推来新链接：单条变批量，加进同一个框
if (DIALOG) {
  window.__TAURI__?.event?.listen("dialog-append", ({ payload: { items } }) => {
    if (cf.extra?.collection || cf.extra?.baiduShare || cf.extra?.feishu || cf.extra?.shareProvider) return;
    const old = cf.extra?.batch || [{ url: cf.url, name: $("cf-name").value.trim() || cf.name, size: cf.extra.size, sizeLabel: cf.extra.sizeLabel }];
    const previous = new Map((cfFiles || []).map((g) => [g.url, g]));
    const batch = [...old];
    for (const x of items) {
      if (!batch.some((b) => b.url === x.url)) batch.push(x);
      if (x.name) grabNames.set(x.url, x.name);
    }
    for (const b of batch) if (b.name) grabNames.set(b.url, b.name);
    cf.extra = { ...cf.extra, batch, kinds: cf.extra?.kinds || [$("cf-kind").textContent] };
    $("cf-title").textContent = `新建下载（${batch.length} 个）`;
    cfFolderRow(batch);
    renderCfSize(cf);
    $("cf-url").textContent = `${batch.length} 个：${cf.url} 等`;
    loadCfFiles(batch.map((x) => ({ url: x.url, name: x.name || grabNames.get(x.url), size: x.size, sizeLabel: x.sizeLabel })), previous);
  });
}

function btLink(u) { return /^magnet:|\.torrent(\?|$)/i.test(u); }
function nameFromLink(u) {
  try {
    if (/^magnet:/i.test(u)) return new URLSearchParams(u.slice(u.indexOf("?") + 1)).get("dn") || "";
    return decodeURIComponent(new URL(u).pathname.split("/").filter(Boolean).pop() || "");
  } catch { return ""; }
}

/// urls 里的磁力、种子去取文件列表。同时最多 3 个，元数据慢的不挡别的
function loadCfFiles(items, previous) {
  const confirm = cf;
  const gen = ++cfFilesGen;
  if (!previous) cfClosedFolders.clear();
  cfFiles = items.map((x) => {
    const old = previous?.get(x.url);
    const torrent = btLink(x.url);
    if (torrent && old?.state === "ok") return old;
    return { url: x.url, name: x.name || nameFromLink(x.url) || x.url, size: x.size, sizeLabel: x.sizeLabel,
      path: confirm.extra?.collection ? "" : x.name || "", icon: confirm.extra?.collection ? "#i-play" : null,
      on: old?.on ?? !(isCloudShareSource(confirm.extra?.sourceUrl) && /(?:扫码下载|关注公众号|推广二维码|广告图片)[^/]*\.(?:jpe?g|png|webp|gif)$/i.test(x.name || "")), state: torrent ? "loading" : "ok", files: [] };
  });
  const box = $("cf-files");
  box.hidden = !confirm.extra?.collection && !confirm.extra?.feishu && !isFileTreeSource(confirm.extra?.sourceUrl) && cfFiles.length < 2 && !btLink(cfFiles[0]?.url || "");
  $("confirm").querySelector(".modal").classList.toggle("wide", !box.hidden);
  renderCfFiles();
  if (box.hidden) return;
  const queue = cfFiles.filter((g) => g.state === "loading");
  const worker = async () => {
    while (queue.length) {
      const g = queue.shift();
      const apply = (r) => {
        if (gen !== cfFilesGen || cf !== confirm) return;
        const res = r?.res || {};
        const files = res.files || [];
        const hasVideo = files.some((f) => VIDEO_FILE.test(f.name || ""));
        g.files = files.map((f, i) => ({ i, name: [f.path, f.name].filter(Boolean).join("/"), size: f.size || 0, on: g.on && (!hasVideo || VIDEO_FILE.test(f.name || "")) }));
        if (g.files.length) g.on = true;
        if (res.name) g.name = res.name;
        g.state = "ok";
        if (cfFiles.length === 1 && !cf.extra?.batch && res.name) setCfDefaultName(res.name);
        renderCfFiles();
      };
      // 45 秒没结果先提示并让出名额给后面的，这条还在后台找，找到了再补上
      const job = invoke("bt_files", { url: g.url }).then(apply);
      const late = await Promise.race([job.then(() => false, () => false), new Promise((ok) => setTimeout(() => ok(true), 45000))]);
      if (gen !== cfFilesGen || cf !== confirm) return;
      if (g.state === "loading") g.state = "fail";
      if (late) job.catch(() => {});
      renderCfFiles();
    }
  };
  // 批量时多开几路：缓存命中很快，不让慢的那几条挡住后面
  for (let n = Math.min(6, queue.length); n > 0; n--) worker();
}

function cfFileTree(files = cfFiles) {
  const root = { children: [], folders: new Map() };
  function add(parent, path, entry, prefix) {
    const parts = path.split(/[\\/]+/).filter(Boolean);
    const name = parts.pop() || entry.name;
    if (entry.directory) parts.push(name);
    for (const part of parts) {
      prefix = [...prefix, part];
      let folder = parent.folders.get(part);
      if (!folder) {
        folder = { name: part, key: JSON.stringify(prefix), children: [], folders: new Map(), entries: [] };
        parent.folders.set(part, folder);
        parent.children.push(folder);
      }
      if (!entry.directory) folder.entries.push(entry);
      parent = folder;
    }
    if (entry.directory) {
      parent.pick = entry;
      return;
    }
    parent.children.push({ name, path: entry.name, entries: [entry], key: JSON.stringify([...prefix, entry.i ?? entry.url]), size: entry.size, sizeLabel: entry.sizeLabel, icon: entry.icon });
  }
  files.forEach((g, index) => {
    if (!btLink(g.url)) return add(root, g.path, g, ["batch"]);
    const torrent = { name: g.name, key: JSON.stringify([index]), state: g.state, children: [], folders: new Map(), entries: g.files.length ? g.files : [g] };
    root.children.push(torrent);
    for (const f of g.files) add(torrent, f.name, f, [index]);
  });
  return root.children;
}

function renderCfFiles() {
  renderCfNameState();
  fitConfirmDialog();
  const box = $("cf-files");
  const preview = cf.extra?.baiduShare;
  const files = preview ? cf.baiduFiles : cfFiles;
  if (!files || box.hidden) return;
  const baiduSelectable = canPickBaiduFiles(cf);
  const scrollTop = box.querySelector(".cf-files-list")?.scrollTop || 0;
  const all = files.flatMap((g) => g.files);
  const on = files.filter((g) => g.on).flatMap((g) => g.files.filter((f) => f.on));
  const model = isFileTreeSource(cf.extra?.sourceUrl);
  const selectedFiles = files.filter((file) => file.on);
  const size = (preview || model ? selectedFiles : on).reduce((n, f) => n + (f.size || 0), 0);
  const showTotal = model ? selectedFiles.length && selectedFiles.every((file) => file.size != null) : size;
  const vids = all.filter((f) => VIDEO_FILE.test(f.name));
  const others = all.filter((f) => !VIDEO_FILE.test(f.name));
  const wait = files.filter((g) => g.state === "loading").length;
  const checked = (list) => list.length && list.every((f) => f.on) ? "checked" : "";
  // 直链没有文件列表，一条链接就是一个文件
  const plainOn = files.filter((g) => g.on && !g.directory && !btLink(g.url)).length;
  const plainAll = files.filter((g) => !g.directory && !btLink(g.url)).length;
  const collection = cf.extra?.collection;
  const selectable = collection || cf.extra?.feishu || baiduSelectable || model;
  if (selectable && !preview) {
    const cloudUnavailable = cf.extra?.shareProvider && (!cf.shareTicket || cf.shareBusy || cf.shareLinking);
    $("cf-ok").disabled = plainOn === 0 || !!cloudUnavailable;
  }
  if (cf.extra?.feishu) $("cf-name").closest(".set-row").hidden = plainOn <= 1;
  const active = document.activeElement;
  const activeKey = box.contains(active) ? active.dataset.focus : null;
  const mixed = [];
  cfFileRows = [];
  function row(node, depth) {
    const index = cfFileRows.push(node) - 1;
    const expanded = !!node.children?.length && !cfClosedFolders.has(node.key);
    const selection = checked(node.entries);
    const toggle = !preview || (baiduSelectable && node.entries.length);
    if (toggle && !selection && node.entries.some((entry) => entry.on)) mixed.push(index);
    const waitText = node.state === "loading" ? '<span class="wait"><span class="wait-spin"></span>获取文件列表…</span>'
      : node.state === "fail" ? '<span class="wait">暂时没有节点提供文件列表，将下载全部文件</span>' : "";
    const key = escapeHtml(node.key);
    const name = escapeHtml(node.name);
    const icon = node.children ? "#i-folder" : node.icon || iconOfFile(node.name);
    const tag = toggle ? "label" : "div";
    const sizeLabel = node.sizeLabel || (node.size != null ? bytes(node.size) : "");
    return `<div class="cf-tree-row" style="--cf-depth:${Math.min(depth, 12)}">
      ${node.children?.length ? `<button type="button" class="cf-fold-toggle" data-folder="${index}" data-focus="folder${key}" aria-expanded="${expanded}" aria-label="${expanded ? "折叠" : "展开"} ${name}"></button>` : '<span class="cf-tree-spacer"></span>'}
      <${tag} class="${node.children ? "cf-group" : "cf-file"}">${toggle ? `<input type="checkbox" data-pick="${index}" data-focus="check${key}" ${selection}>` : ""}
        <svg class="ic" aria-hidden="true"><use href="${icon}"/></svg><span class="n" title="${escapeHtml(node.path || node.name)}">${name}</span>
        ${sizeLabel ? `<span class="s">${escapeHtml(sizeLabel)}</span>` : ""}${waitText}</${tag}></div>
      ${expanded ? node.children.map((child) => row(child, depth + 1)).join("") : ""}`;
  }
  box.innerHTML = `<div class="cf-files-head">
      ${selectable ? `<label><input type="checkbox" data-cat="all" data-focus="all" ${plainAll && plainOn === plainAll ? "checked" : ""}> 全选</label>` : ""}
      <span class="sum">已选 ${preview && !baiduSelectable ? plainAll : `${on.length + plainOn}/${all.length + plainAll}`} 个${collection ? "视频" : "文件"}${showTotal ? `，共 ${bytes(size)}` : ""}${wait ? `，还有 ${wait} 个在获取文件列表，不等也能下载` : ""}${collection && cf.extra.unavailable ? `，${cf.extra.unavailable} 个视频不可用` : ""}</span>
      ${!selectable && all.length ? `<label><input type="checkbox" data-cat="v" ${checked(vids)}> 视频</label>
      <label><input type="checkbox" data-cat="o" ${checked(others)}> 其他</label>` : ""}
    </div>
    <div class="cf-files-list">${cfFileTree(files).map((node) => row(node, 0)).join("")}</div>`;
  const list = box.querySelector(".cf-files-list");
  if (list) list.scrollTop = scrollTop;
  mixed.forEach((index) => { box.querySelector(`[data-pick="${index}"]`).indeterminate = true; });
  if (selectable) box.querySelector('[data-cat="all"]').indeterminate = plainOn > 0 && plainOn < plainAll;
  if (preview) renderBaiduDownloadButton(cf);
  if (activeKey) [...box.querySelectorAll("[data-focus]")].find((element) => element.dataset.focus === activeKey)?.focus({ preventScroll: true });
}

$("cf-files")?.addEventListener("click", (e) => {
  const button = e.target.closest("[data-folder]");
  if (!button) return;
  const key = cfFileRows[button.dataset.folder].key;
  if (!cfClosedFolders.delete(key)) cfClosedFolders.add(key);
  renderCfFiles();
});

function setCfCollectionSelection(on) {
  const baidu = canPickBaiduFiles(cf);
  for (const item of baidu ? cf.baiduFiles : cfFiles) if (!item.directory) item.on = on;
  if (baidu) rememberBaiduPicks(cf);
  renderCfFiles();
}

$("cf-files")?.addEventListener("change", (e) => {
  const b = e.target;
  if (b.dataset.cat === "all") return setCfCollectionSelection(b.checked);
  if (b.dataset.cat) {
    const isV = b.dataset.cat === "v";
    cfFiles.forEach((g) => g.files.forEach((f) => { if (VIDEO_FILE.test(f.name) === isV) f.on = b.checked; }));
  } else if (b.dataset.pick !== undefined) {
    for (const entry of cfFileRows[b.dataset.pick].entries) entry.on = b.checked;
    if (canPickBaiduFiles(cf)) rememberBaiduPicks(cf);
  }
  renderCfFiles();
});

function isSelectAllShortcut(e) {
  return !e.defaultPrevented && !e.isComposing && !e.shiftKey && !e.altKey &&
    (e.ctrlKey || e.metaKey) && e.key.toLowerCase() === "a" &&
    !e.target.closest?.("textarea, select, input:not([type=checkbox]):not([type=radio]), [contenteditable]:not([contenteditable=false])");
}

document.addEventListener("keydown", (e) => {
  if (!isSelectAllShortcut(e)) return;
  const baidu = canPickBaiduFiles(cf) && !cf.baiduAuth && !cf.baiduPreparing && !cf.baiduSubmitting;
  if ((!baidu && !(cf.extra?.collection || cf.extra?.feishu || isFileTreeSource(cf.extra?.sourceUrl))) || $("confirm").hidden || $("cf-files").hidden) return;
  if (!$("choice").hidden || !$("rm-confirm").hidden) return;
  const items = baidu ? cf.baiduFiles : cfFiles;
  if (!items?.length) return;
  e.preventDefault();
  if (items.some(item => !item.directory && !item.on)) setCfCollectionSelection(true);
});

/// 这个链接要下哪些文件。null = 全部；空数组 = 这条不下
function cfSelection(url) {
  const g = cfFiles?.find((x) => x.url === url);
  if (!g) return null;
  if (!g.on) return [];
  if (!g.files.length) return null;
  const on = g.files.filter((f) => f.on);
  return on.length === g.files.length ? null : on.map((f) => f.i);
}

function heightLabel(h) {
  return { 4320: "8K", 2160: "4K", 1440: "2K" }[h] || `${h}P`;
}

/// 清晰度按钮：0 是「最高」，其余最多放 5 档，再多一行放不下
function setQualityButtons(heights) {
  const box = $("cf-quality");
  box.innerHTML = "";
  for (const h of [0, ...heights.slice(0, 5)]) {
    const b = document.createElement("button");
    b.type = "button";
    b.dataset.h = h;
    b.textContent = h ? heightLabel(h) : "最高";
    box.append(b);
  }
}

/// 框先开，后台查这个视频的字幕和清晰度：有结果再换成实际的选项。
/// 查询中的能力不能当作查询结果：字幕控件只在确认有字幕后显示。
async function beginConfirmLookups() {
  const cur=cf;if(cur.lookupsStarted)return;cur.lookupsStarted=true;
  if (cur.extra?.shareProvider) return readCloudShare(cur);
  if (cur.extra?.baiduShare) return probeBaiduFileList(cur);
  if (cur.extra?.feishu) return probeCfFeishu(cur);
  if (cur.extra?.collection) return probeCfCollection(cur);
  const batch=cur.extra?.batch;
  loadCfFiles(batch ? batch.map(x=>({url:x.url,name:x.name||grabNames.get(x.url),size:x.size,sizeLabel:x.sizeLabel})) : [{url:cur.url,name:""}]);
  probeCfSubs();
  if(cur.extra?.checkDuplicate && !cur.extra.force && !batch && !cur.extra.wechatDuplicateChecked){
    const answer=await askDuplicate(cur.url,cur.dir);
    if(cf!==cur)return;
    if(!answer){closeConfirm();return;}
    cur.extra={...cur.extra,...answer,duplicateChecked:true,duplicateUrl:cur.url,duplicateDir:cur.dir};$("cf-check-state").hidden=true;$("cf-ok").disabled=false;
  }
}

function cloudShareName(provider) {
  return provider === "ali" ? "阿里云盘" : "夸克网盘";
}

function cloudShareDraftActive(draft) {
  return cf === draft && !$("confirm").hidden;
}

function showCloudShareIssue(draft, message, actionLabel, action) {
  if (!cloudShareDraftActive(draft)) return;
  const feedback = $("cf-collection-state");
  setProbeState(feedback, message, false);
  if (!actionLabel) return;
  const button = document.createElement("button");
  button.type = "button";
  button.className = "ghost";
  button.textContent = actionLabel;
  button.onclick = action;
  feedback.append(button);
  fitConfirmDialog();
}

function chooseCloudAssociation(anchor, run) {
  closeCtx();
  const menu = ctxEl();
  menu.replaceChildren();
  menu.dataset.owner = "cloud-association-method";
  for (const [method, label] of [["browser", "用浏览器关联"], ["client", "客户端内登录"]]) {
    const button = document.createElement("button");
    button.type = "button";
    button.className = "ctx-item";
    button.textContent = label;
    button.onclick = () => { closeCtx(); run(method); };
    menu.append(button);
  }
  showDrawerMenu(menu, anchor.getBoundingClientRect(), false);
}

function showCloudShareLoginChoices(draft, message, directCount = 0) {
  if (!cloudShareDraftActive(draft)) return;
  const feedback = $("cf-collection-state");
  setProbeState(feedback, message, false);
  const actions = document.createElement("span");
  actions.className = "cf-share-actions";
  actions.append(
    cloudButton("用浏览器关联", () => associateCloudShare(draft, false, "browser")),
    cloudButton("客户端内登录", () => associateCloudShare(draft, false, "client")),
  );
  if (directCount > 0) actions.append(cloudButton(`仅下载可直下的 ${directCount} 项`, () => {
    draft.resumeShareAfterLogin = false;
    return retryCloudShare(draft, true);
  }));
  feedback.append(actions);
  fitConfirmDialog();
}

async function finishCloudShareLogin(draft) {
  const restart = draft.resumeShareAfterLogin;
  const loaded = await readCloudShare(draft);
  if (!loaded || !cloudShareDraftActive(draft) || !restart) return;
  draft.resumeShareAfterLogin = false;
  $("cf-ok").click();
}

function showCloudShareRecovery(draft, message, { retry = false, directCount = 0, retryLabel = "重试下载" } = {}) {
  if (!cloudShareDraftActive(draft)) return;
  const feedback = $("cf-collection-state");
  setProbeState(feedback, message, false);
  const actions = document.createElement("span");
  actions.className = "cf-share-actions";
  const add = (label, fn) => {
    const button = document.createElement("button");
    button.type = "button";
    button.className = "ghost";
    button.textContent = label;
    button.onclick = fn;
    actions.append(button);
  };
  const provider = draft.extra.shareProvider;
  const home = provider === "ali" ? "https://www.alipan.com/drive/file/all" : "https://pan.quark.cn/";
  add("打开" + cloudShareName(provider), () => invoke("open_url", { url: home }).catch(error => toast(String(error))));
  add("切换账号", event => chooseCloudAssociation(event.currentTarget, method => associateCloudShare(draft, true, method)));
  if (retry) add(retryLabel, () => retryCloudShare(draft, false));
  if (directCount > 0) add(`仅下载可直下的 ${directCount} 项`, () => retryCloudShare(draft, true));
  feedback.append(actions);
  fitConfirmDialog();
}

function cloudShareQuotaMessage(draft, result) {
  const needed = Number.isSafeInteger(result.transferBytes) ? `转存需 ${bytes(result.transferBytes)}` : "所选文件有一部分需要转存";
  const available = Number.isSafeInteger(result.availableBytes) && result.availableBytes < (result.transferBytes ?? Infinity)
    ? `，当前账号可用 ${bytes(result.availableBytes)}` : "";
  return `${cloudShareName(draft.extra.shareProvider)}空间不足。${needed}${available}。可清理当前账号空间后重试，或切换账号。`;
}

async function retryCloudShare(draft, directOnly) {
  if (!draft.shareTicket && !await readCloudShare(draft)) return;
  if (!cloudShareDraftActive(draft)) return;
  draft.directOnly = directOnly;
  $("cf-ok").click();
  draft.directOnly = false;
}

function showCloudBrowserLink(draft, message) {
  if (!cloudShareDraftActive(draft) || !draft.browserAssociation) return;
  const feedback = $("cf-collection-state");
  setProbeState(feedback, message, false);
  const actions = document.createElement("span");
  actions.className = "cf-share-actions";
  actions.append(
    cloudButton("打开网盘网页", () => updateCloudBrowserLink(draft, "open")),
    cloudButton("检查关联", () => updateCloudBrowserLink(draft, "status")),
    cloudButton("取消关联", () => updateCloudBrowserLink(draft, "cancel")),
  );
  feedback.append(actions);
  fitConfirmDialog();
}

async function updateCloudBrowserLink(draft, action) {
  const request = draft.browserAssociation;
  if (!request || !cloudShareDraftActive(draft)) return;
  try {
    const result = await invoke("cloud_account_browser_action", { ticket: request.ticket, action });
    if (draft.browserAssociation !== request || !cloudShareDraftActive(draft)) return;
    if (result.state === "ready" || result.state === "cancelled") {
      draft.browserAssociation = null;
      draft.shareLinking = false;
      return result.state === "ready" ? finishCloudShareLogin(draft) : readCloudShare(draft);
    }
    if (result.state === "error") {
      draft.browserAssociation = null;
      draft.shareLinking = false;
      if (request.changeAccount) showCloudShareRecovery(draft, result.message || "关联未完成，仍可使用当前账号", { retry: true });
      else showCloudShareLoginChoices(draft, result.message || "关联未完成，请选择方式重试");
      if (draft.shareTicket) renderCfFiles();
      return;
    }
    showCloudBrowserLink(draft, result.state === "linking" ? "正在验证浏览器里的账号…" :
      "在已登录正确账号的官方网盘网页打开闪电扩展，点击「关联到本机」。");
  } catch (error) {
    if (draft.browserAssociation !== request || !cloudShareDraftActive(draft)) return;
    const message = error.message || String(error);
    if (message.includes("正在验证浏览器账号")) {
      showCloudBrowserLink(draft, message);
      return;
    }
    if (action === "open") {
      showCloudBrowserLink(draft, message);
      return;
    }
    draft.browserAssociation = null;
    draft.shareLinking = false;
    if (request.changeAccount) showCloudShareRecovery(draft, message, { retry: true });
    else showCloudShareLoginChoices(draft, message);
    if (draft.shareTicket) renderCfFiles();
  }
}

async function associateCloudShare(draft, changeAccount = false, method = "client") {
  if (!cloudShareDraftActive(draft) || draft.shareLinking || draft.shareBusy) return;
  const provider = draft.extra.shareProvider;
  const name = cloudShareName(provider);
  draft.shareLinking = true;
  $("cf-ok").disabled = true;
  const opening = method === "browser" ? "正在准备浏览器关联…" : changeAccount
    ? `请在登录窗口扫码或登录另一个${name}账号…` : `正在打开客户端内的${name}登录窗口…`;
  setProbeState($("cf-collection-state"), opening, true);
  try {
    const login = await invoke("cloud_account_link", { provider, origin: "", changeAccount, method });
    if (!cloudShareDraftActive(draft)) return;
    if (login?.state === "ready") {
      draft.shareLinking = false;
      return finishCloudShareLogin(draft);
    }
    if (method === "browser" && login?.ticket && ["pending", "linking"].includes(login.state)) {
      draft.browserAssociation = { ticket: login.ticket, changeAccount };
      showCloudBrowserLink(draft, "在已登录正确账号的官方网盘网页打开闪电扩展，点击「关联到本机」。");
      await updateCloudBrowserLink(draft, "status");
    } else if (changeAccount) {
      showCloudShareRecovery(draft, login?.message || "已取消切换，仍可使用当前账号", { retry: true });
    } else {
      showCloudShareLoginChoices(draft, login?.message || "关联未完成，请选择方式重试");
    }
  } catch (error) {
    if (changeAccount) showCloudShareRecovery(draft, error.message || String(error), { retry: true });
    else showCloudShareLoginChoices(draft, error.message || String(error));
  } finally {
    if (!draft.browserAssociation) draft.shareLinking = false;
    if (cloudShareDraftActive(draft) && draft.shareTicket) renderCfFiles();
  }
}

async function readCloudShare(draft) {
  if (!cloudShareDraftActive(draft) || draft.shareBusy || draft.shareLinking) return false;
  const code = $("cf-baidu-code").value.trim();
  const previous = new Map((cfFiles || []).map(file => [file.name, file.on]));
  const provider = draft.extra.shareProvider;
  const name = cloudShareName(provider);
  const revision = draft.shareRevision = (draft.shareRevision || 0) + 1;
  draft.shareTicket = null;
  $("cf-files").hidden = true;
  $("cf-ok").disabled = true;
  setProbeState($("cf-collection-state"), "正在读取网盘分享…", true);
  try {
    const result = await invoke("preview_cloud_share", { link: draft.url, passcode: code, browserSelection: draft.extra.browserSelection || null });
    if (!cloudShareDraftActive(draft) || draft.shareRevision !== revision) return;
    if (result.state === "needsLogin") {
      showCloudShareLoginChoices(draft, `${name}要求登录后才能读取这份分享的文件列表。`);
      return;
    }
    if (result.state === "needsCode") {
      showCloudShareIssue(draft, result.message);
      return;
    }
    draft.shareTicket = result.ticket;
    draft.shareTitle = result.title;
    setCfDefaultName(result.title);
    $("cf-name-label").textContent = "文件夹";
    const note = "取不到直链时，仅转存勾选的文件。";
    showCloudShareRecovery(draft, note);
    const rows = result.items.map(file => ({ ...file, url: `cloud-share-preview:${file.selection}` }));
    const selection = new Map(rows.filter(file => previous.has(file.name) || typeof file.selected === "boolean")
      .map(file => [file.url, { on: previous.has(file.name) ? previous.get(file.name) : file.selected }]));
    loadCfFiles(rows, selection);
    return true;
  } catch (error) {
    if (draft.shareRevision === revision) {
      showCloudShareIssue(draft, error.message || String(error), "重试", () => readCloudShare(draft));
    }
  }
}

window.__TAURI__?.event?.listen("cloud-account-linked", ({ payload }) => {
  const draft = cf;
  if (!draft?.extra?.shareProvider || !cloudShareDraftActive(draft) || payload.provider !== draft.extra.shareProvider || payload.target !== "local") return;
  if (draft.browserAssociation) {
    if (payload.ticket === draft.browserAssociation.ticket) void updateCloudBrowserLink(draft, "status");
  } else if (payload.state === "ready") {
    void readCloudShare(draft);
  }
});

function showCollectionLoading() {
  const feedback = $("cf-collection-state");
  if (feedback.hidden || !feedback.querySelector(".spin")) {
    setProbeState(feedback, "正在读取合集…", true);
  }
  return feedback;
}

function showFeishuIssue(draft, error) {
  if (draft !== cf || $("confirm").hidden) return;
  const feedback = $("cf-collection-state");
  const needsAuthorization = error?.needsAuthorization === true;
  setProbeState(feedback, error?.message || String(error), false);
  if (error?.permissionUrl) {
    const guide = document.createElement("div");
    guide.className = "feishu-permission-guide";
    const message = document.createElement("p");
    message.textContent = error.message;
    const instructions = document.createElement("p");
    instructions.textContent = "打开权限管理，选「用户身份权限」，勾选查看新版文档、下载云文档中的图片和附件、查看知识空间节点信息，确认开通。按飞书提示发布后返回重试。";
    guide.append(message, instructions);
    if (error.policyBlocked) {
      const note = document.createElement("p");
      note.textContent = "三项已开通并发布后仍出现 21001，请联系飞书核查当前账号或应用的数据安全策略。";
      guide.append(note);
    }
    const actions = document.createElement("div");
    actions.className = "feishu-permission-actions";
    const open = document.createElement("button");
    open.type = "button";
    open.className = "primary";
    open.textContent = "打开飞书权限管理";
    open.onclick = () => invoke("open_url", { url: error.permissionUrl }).catch(e => toast(String(e)));
    const retry = document.createElement("button");
    retry.type = "button";
    retry.className = "ghost";
    retry.textContent = "重新检查";
    retry.onclick = () => probeCfFeishu(draft);
    actions.append(open, retry);
    if (error.policyBlocked) {
      const documentButton = document.createElement("button");
      documentButton.type = "button";
      documentButton.className = "ghost";
      documentButton.textContent = "打开飞书文档";
      documentButton.onclick = () => invoke("open_url", { url: draft.url }).catch(e => toast(String(e)));
      actions.append(documentButton);
    }
    guide.append(actions);
    feedback.replaceChildren(guide);
    fitConfirmDialog();
    return;
  }
  const action = document.createElement("button");
  action.type = "button";
  action.className = needsAuthorization ? "primary" : "ghost";
  if (error?.policyBlocked) {
    action.textContent = "打开飞书文档";
    action.onclick = () => invoke("open_url", { url: draft.url }).catch(error => toast(String(error)));
  } else {
    action.textContent = needsAuthorization ? "授权飞书" : "重试";
    action.onclick = () => needsAuthorization ? authorizeCfFeishu(draft) : probeCfFeishu(draft);
  }
  feedback.append(action);
  fitConfirmDialog();
}

async function authorizeCfFeishu(draft) {
  if (draft !== cf || draft.feishuAuthorizing || $("confirm").hidden) return;
  draft.feishuAuthorizing = true;
  setProbeState($("cf-collection-state"), "正在准备飞书授权…", true);
  fitConfirmDialog();
  try {
    await invoke("authorize_feishu");
  } catch (error) {
    showFeishuIssue(draft, typeof error === "object" && error !== null
      ? error : { message: String(error), needsAuthorization: true });
    return;
  } finally {
    draft.feishuAuthorizing = false;
  }
  if (draft === cf && !$("confirm").hidden) await probeCfFeishu(draft);
}

window.__TAURI__?.event?.listen("feishu-authorization-progress", ({ payload }) => {
  if (cf?.feishuAuthorizing && !$("confirm").hidden) {
    setProbeState($("cf-collection-state"), payload, true);
    fitConfirmDialog();
  }
});

async function probeCfFeishu(cur) {
  const feedback = $("cf-collection-state");
  setProbeState(feedback, "正在读取飞书原始音视频…", true);
  fitConfirmDialog();
  try {
    const result = await invoke("probe_feishu_document", { link: cur.url });
    if (cur !== cf || $("confirm").hidden) return;
    cur.extra.feishuTicket = result.ticket;
    cur.extra.folderName = result.title;
    $("cf-name-label").textContent = "文件夹";
    $("cf-name").closest(".set-row").hidden = false;
    $("cf-name").value = result.title;
    setCfDefaultName(result.title);
    feedback.hidden = true;
    loadCfFiles(result.files.map((file, index) => ({ ...file, url: "feishu:" + index })));
  } catch (error) {
    showFeishuIssue(cur, error);
  }
}

async function probeCfCollection(cur) {
  const feedback = showCollectionLoading();
  fitConfirmDialog();
  try {
    const result = cur.extra.collectionItems
      ? { title: cur.extra.folderName, items: cur.extra.collectionItems }
      : await invoke("probe_collection", { url: cur.url });
    if (cur !== cf || $("confirm").hidden) return;
    if (!result.items.length) throw new Error("合集里没有可下载的视频");
    const folderName = collectionFolderName(result.title);
    cur.extra = { ...cur.extra, batch: result.items, folderName, unavailable: result.unavailable };
    $("cf-name-label").textContent = "合集文件夹";
    $("cf-name").closest(".set-row").hidden = false;
    $("cf-name").value = folderName;
    setCfDefaultName(folderName);
    $("cf-title").textContent = `${cur.extra.redownloadGroup ? "重新下载" : "新建下载"}（${result.items.length} 个视频）`;
    feedback.hidden = true;
    loadCfFiles(result.items);
    cur.subtitleAvailability = cur.supportsSubs ? "available" : "unsupported";
    renderCfVideo();
    checkCfPolish(cur);
  } catch (error) {
    if (cur !== cf || $("confirm").hidden) return;
    setProbeState(feedback, error?.message || String(error), false);
    const retry = document.createElement("button");
    retry.type = "button";
    retry.className = "ghost";
    retry.textContent = "重试";
    retry.addEventListener("click", () => probeCfCollection(cur), { once: true });
    feedback.append(retry);
    fitConfirmDialog();
  }
}

function collectionFolderName(title) {
  const name = String(title || "").replace(/[<>:"/\\|?*\u0000-\u001f]/g, " ").trim().slice(0, 120).replace(/[ .]+$/, "");
  if (!name) return "视频合集";
  return /^(CON|CONIN\$|CONOUT\$|PRN|AUX|NUL|COM[1-9¹²³]|LPT[1-9¹²³])(?:\.|$)/i.test(name) ? "_" + name : name;
}

function setProbeState(el, text, loading) {
  el.replaceChildren();
  if(loading){const spin=document.createElement("span");spin.className="spin";spin.setAttribute("aria-hidden","true");el.append(spin);}
  el.append(document.createTextNode(text));el.hidden=false;
}
function setCfDefaultName(name, fallback = "") {
  cf.defaultName = String(name || "").trim();
  $("cf-name").placeholder = cf.defaultName || fallback;
  renderCfNameState();
}
function renderCfNameState() {
  const name=$("cf-name"), loading=$("cf-name-state");
  const hint=$("cf-name-hint");
  hint.hidden=!(cf?.defaultName && !name.value);
  if (hint.hidden) name.removeAttribute("aria-describedby");
  else name.setAttribute("aria-describedby",hint.id);
  const pending=!!cf?.nameLoading || (!cf?.video && cfFiles?.length===1 && cfFiles[0].url===cf.url && cfFiles[0].state==="loading");
  const busy=pending && !String(name.value || "").trim();
  const wrap=name.closest?.(".clear-wrap");
  if(wrap){
    if(loading.parentElement!==wrap)wrap.appendChild(loading);
    wrap.classList.toggle("has-leading-status",busy);
  }
  loading.hidden=!busy;
  name.setAttribute("aria-busy",String(busy));
}
function renderCfSubtitleLanguageNote(draft) {
  const note = $("cf-sub-language-note");
  const retry = $("cf-sub-model-retry");
  const { video, subtitleLanguages, subtitleAvailability, subtitleAiStatus, subtitleAi } = draft;
  let message = "";
  let canRetry = false;
  if (subtitleLanguages && subtitleAvailability === "available" && video?.subtitles && !video.audioOnly) {
    const selected = normSubLangs(video.subLangs);
    const { zh, en } = subtitleLanguages;
    if ((selected === "zh" || selected === "zh+en") && !zh) {
      if (!en) {
        message = "没有中文字幕。可选「全部」保存已有原字幕，中文需另行翻译。";
      } else if (subtitleAiStatus === "available") {
        message = subtitleAi?.local === false
          ? draft.polish
            ? "缺少中文字幕，会将字幕文字发给所选服务翻译，可能按用量计费。"
            : "中文需要 AI 翻译。勾选「AI 翻译」后使用已配置的 API，可能按用量计费。"
          : subtitleAi?.id === "llamacpp" && !draft.polish
            ? "有英文字幕，缺少中文。勾选「AI 翻译」后由本机 llama.cpp 翻译。"
            : "有英文字幕，缺少中文。下载后会使用" + (subtitleAi?.name || "本机字幕模型") + "翻译。";
      } else if (subtitleAiStatus === "checking" || subtitleAiStatus === "pending") {
        message = "有英文字幕，中文需 AI 翻译，正在检测字幕服务…";
      } else {
        message = subtitleAiStatus === "failed"
          ? "中文需要 AI 翻译。暂时无法检测字幕服务，当前会保留英文。"
          : "中文需要 AI 翻译。没有可用的字幕服务，当前会保留英文。";
        message += subtitleAi?.local === false
          ? (" " + (subtitleAi.message || "") + " 可在「设置 → 视频工具与字幕」测试当前服务。")
          : subtitleAi?.id === "llamacpp" ? " 请确认 llama-server 已启动，并在设置中测试当前模型。" : " 可启动 Ollama 并安装模型，或到「设置 → 视频工具与字幕」检查字幕服务。";
        canRetry = true;
      }
    } else if ((selected === "en" || selected === "zh+en") && !en) {
      message = selected === "zh+en" && zh
        ? "有中文字幕，缺少英文。继续会下载已有的中文字幕。"
        : "没有英文字幕。可选「全部」下载已有字幕。";
    }
  }
  $("cf-sub-language-text").textContent = message;
  retry.hidden = !canRetry;
  note.hidden = !message;
}

async function checkCfPolish(cur, force = false) {
  if (!cur.video || cur.subtitleAiStatus === "checking") return;
  cur.subtitleAiStatus = "checking";
  const revision = cur.subtitleAiRevision = (cur.subtitleAiRevision || 0) + 1;
  renderCfVideo();
  const status = await refreshSubtitleService(force);
  if (cf !== cur || $("confirm").hidden || cur.subtitleAiRevision !== revision) return;
  cur.subtitleAi = status;
  cur.hasSubtitleAi = status?.available === true;
  cur.subtitleAiStatus = cur.hasSubtitleAi ? "available" : status ? "unavailable" : "failed";
  renderCfVideo();
}

async function probeCfSubs() {
  const cur=cf, note=$("cf-subs-state"), quality=$("cf-quality-state");
  cur.subtitleAvailability=cur.supportsSubs ? "checking" : "unsupported";
  cur.subtitleLanguages = null;
  note.hidden=true;quality.hidden=true;$("cf-quality").setAttribute("aria-busy","false");
  setQualityButtons([1080,720]);renderCfVideo();
  checkCfPolish(cur);
  if(!cur.video || cur.extra?.batch)return;
  setProbeState(quality,"正在查询画质…",true);$("cf-quality").setAttribute("aria-busy","true");
  if(cur.supportsSubs)setProbeState(note,"正在查询字幕…",true);
  let finished = false;
  if (cur.supportsSubs && /^(?:https?:\/\/)(?:(?:[a-z0-9-]+\.)*youtube\.com|youtu\.be)(?:\/|$)/i.test(cur.url)) {
    invoke("probe_youtube_subtitles", {url: cur.url}).then(result => {
      if (finished || cf !== cur || $("confirm").hidden || !result?.subs) return;
      cur.subtitleAvailability = "available";
      cur.subtitleLanguages = { zh: result.sub_zh, en: result.sub_en };
      note.hidden = true;
      renderCfVideo();
    }).catch(() => {});
  }
  const video = { maxHeight: cur.video.maxHeight || 0, audioOnly: !!cur.video.audioOnly };
  const r=await invoke("probe_video",{url:cur.url,video}).catch(()=>null);
  finished = true;
  if(cf!==cur)return;
  $("cf-quality").setAttribute("aria-busy","false");quality.hidden=true;note.hidden=true;
  cur.nameLoading=false;
  if (!cur.extra?.batch) setCfDefaultName(cur.extra?.folderName || r?.title || cur.name,"留空就用视频标题");
  if(!r){if(cur.subtitleAvailability!=="available"){cur.subtitleAvailability=cur.supportsSubs ? "failed" : "unsupported";if(cur.supportsSubs)setProbeState(note,"字幕查询失败，暂不提供字幕选项",false);}setProbeState(quality,"画质查询未完成，保留默认选项",false);renderCfVideo();return;}
  if (Number.isSafeInteger(r.size) && r.size > 0) cur.probedSize = { ...video, size: r.size };
  if(r.heights?.length)setQualityButtons(r.heights);
  if(cur.supportsSubs){
    cur.subtitleAvailability=r.subs===true ? "available" : r.subs===false ? "none" : "failed";
    if (r.subs === true && typeof r.sub_zh === "boolean" && typeof r.sub_en === "boolean") {
      cur.subtitleLanguages = { zh: r.sub_zh, en: r.sub_en };
    }
    if(cur.subtitleAvailability==="none")setProbeState(note,"这个视频没有字幕",false);
    if(cur.subtitleAvailability==="failed")setProbeState(note,"字幕查询失败，暂不提供字幕选项",false);
  }
  renderCfVideo();
}

$("cf-sub-model-retry").addEventListener("click", () => checkCfPolish(cf, true));

/// 关掉确认框。drain=false 用在 #cf-ok：确认那条路要等 doAdd 做完再接排队的下一条，
/// 在这儿接会抢跑；取消（按钮/遮罩/Esc）才顺手在这儿接
function closeConfirm(drain = true) {
  if (drain) cancelBrowserHandoff(cf?.extra?.browserHandoffId);
  if (cf?.browserAssociation) {
    const { ticket } = cf.browserAssociation;
    cf.browserAssociation = null;
    invoke?.("cloud_account_browser_action", { ticket, action: "cancel" }).catch(() => {});
  }
  $("cf-dir-menu").hidden = true;
  if (cf?.extra?.baiduShare) {
    cf.baiduCancelled = true;
    cf.baiduAuth = null;
    invoke?.("cancel_baidu_prepare").catch(() => {});
  }
  if (cf?.feishuAuthorizing) {
    cf.feishuAuthorizing = false;
    invoke?.("cancel_feishu_authorization").catch(() => {});
  }
  if (DIALOG) return closeDialogWindow();
  $("confirm").hidden = true;
  if (drain) nextPending();
}

// 点「保存到」输入框列出用过的目录。没历史就什么都不弹——
// 一个空下拉比没有下拉更碍事；「默认位置」和「选择文件夹」由旁边那个「更改…」和清空输入框承担
function positionDirMenu(menu) {
  const input = $("cf-dir").getBoundingClientRect();
  const margin = 8, gap = 6;
  const width = Math.max(0, Math.min(560, input.width, window.innerWidth - margin * 2));
  menu.style.minWidth = "0";
  menu.style.width = `${width}px`;
  menu.style.maxHeight = "";
  const desired = Math.min(280, menu.scrollHeight + menu.offsetHeight - menu.clientHeight);
  const below = window.innerHeight - input.bottom - gap - margin;
  const above = input.top - gap - margin;
  const up = below < desired && above > below;
  menu.style.maxHeight = `${Math.max(0, Math.floor(up ? above : below))}px`;
  const left = Math.max(margin, Math.min(input.left, window.innerWidth - menu.offsetWidth - margin));
  menu.style.left = `${Math.round(left)}px`;
  menu.style.top = `${up ? Math.floor(input.top - gap - menu.offsetHeight) : Math.ceil(input.bottom + gap)}px`;
}

function renderDirMenu() {
  const menu = $("cf-dir-menu");
  const recents = state.settings?.settings?.recentDirs || [];
  if (!recents.length) {
    menu.hidden = true;
    return;
  }
  const scrollTop = menu.hidden ? 0 : menu.scrollTop;
  menu.innerHTML = "";
  for (const d of recents) {
    // 一行 = 路径 + 悬停才出现的 ×：删掉这条记忆，不动目录本身
    const row = document.createElement("div");
    row.className = "cf-row";
    const b = document.createElement("button");
    b.className = "ctx-item";
    b.textContent = d;
    b.title = d;
    b.addEventListener("click", () => {
      $("cf-dir").value = d;
      cf.dir = d;
      menu.hidden = true;
    });
    const del = document.createElement("button");
    del.className = "cf-del";
    del.title = "不再记住这个目录";
    del.innerHTML = '<svg class="ic"><use href="#i-x"/></svg>';
    del.addEventListener("click", async (ev) => {
      ev.stopPropagation();
      state.settings.settings.recentDirs = recents.filter((x) => x !== d);
      // 菜单留着，可能还要接着删别的
      renderDirMenu();
      await invoke("save_settings", { settings: state.settings.settings }).catch((e) => toast("保存失败：" + e));
    });
    row.appendChild(b);
    row.appendChild(del);
    menu.appendChild(row);
  }
  menu.hidden = false;
  positionDirMenu(menu);
  menu.scrollTop = scrollTop;
}
$("cf-dir")?.addEventListener("click", () => {
  if ($("cf-dir").readOnly) return;
  const menu = $("cf-dir-menu");
  if (!menu) return;
  if (!menu.hidden) {
    menu.hidden = true;
    return;
  }
  renderDirMenu();
});
$("confirm")?.querySelector(".modal-body")?.addEventListener("scroll", () => {
  $("cf-dir-menu").hidden = true;
}, { passive: true });
window.addEventListener("resize", () => {
  const menu = $("cf-dir-menu");
  if (menu && !menu.hidden) positionDirMenu(menu);
});
// 按下就收（不等 click）：独立窗口里按在空白处会开始拖窗口，click 不会再来
document.addEventListener("pointerdown", (e) => {
  const menu = $("cf-dir-menu");
  if (!menu || menu.hidden) return;
  if (e.target.closest("#cf-dir-menu") || e.target.closest("#cf-dir")) return;
  menu.hidden = true;
});

$("cf-pick").addEventListener("click", async () => {
  if (!invoke) return;
  const picked = await invoke("pick_folder", { title: "保存到", current: cf.dir }).catch(() => null);
  if (!picked) return;
  cf.dir = picked;
  $("cf-dir").value = picked;
});

$("cf-cancel").addEventListener("click", () => closeConfirm());
// 点遮罩空白处也关掉，和系统弹窗的手感一致
$("confirm").addEventListener("click", (e) => {
  // 点外面不关：选了半天的文件不能一碰就没了，要关用取消或 Esc
  void e;
});

$("cf-name").addEventListener("keydown", (e) => {
  const input=e.currentTarget;
  if (e.key === "Tab" && !e.repeat && !e.isComposing && !e.shiftKey && !e.ctrlKey && !e.altKey && !e.metaKey && !input.value && cf.defaultName) {
    e.preventDefault();
    input.value=cf.defaultName;
    input.setSelectionRange(input.value.length,input.value.length);
    input.dispatchEvent(new Event("input",{bubbles:true}));
    return;
  }
  if (e.key === "Enter") $("cf-ok").click();
});

// 视频选项：画质分段、下载字幕、仅音频（勾了仅音频，画质和字幕灰掉）
$("cf-quality").addEventListener("click", (e) => {
  const b = e.target.closest("button[data-h]");
  if (!b || !cf.video || b.disabled) return;
  cf.video.maxHeight = Number(b.dataset.h);
  renderCfVideo();
});
$("cf-polish").addEventListener("change", () => {
  cf.polish = $("cf-polish").checked;
  renderCfVideo();
});
$("cf-subs").addEventListener("change", () => {
  if (cf.video) cf.video.subtitles = $("cf-subs").checked;
  renderCfVideo();
});
document.querySelectorAll("#cf-sublangs button").forEach((b) => {
  b.addEventListener("click", () => {
    if (!cf.video) return;
    cf.video.subLangs = b.dataset.langs;
    // 以前这里只改了按钮的 on 类，下面着色行那几个色点不跟着变——
    // 于是选了中文还挂着「中/英」两个点。统一走 renderCfVideo 重算
    renderCfVideo();
  });
});
document.querySelectorAll("#cf-subfmt button").forEach((b) => {
  b.addEventListener("click", () => {
    if (!cf.video) return;
    cf.video.subFormat = b.dataset.fmt;
    renderCfVideo();
  });
});
document.querySelectorAll("#cf-subsize button").forEach((b) => {
  b.addEventListener("click", () => {
    if (!cf.video) return;
    cf.video.subScale = Number(b.dataset.scale);
    document.querySelectorAll("#cf-subsize button").forEach((x) =>
      x.classList.toggle("on", x === b)
    );
  });
});
// ---------- 字幕样式：改已下载视频的字幕外观，带预览 ----------
// 和新建下载一样开独立窗口（不受主窗口大小限制，能拖大小）。多选时一次改多个视频的字幕。
// 改的是 ASS 字幕文件本身（字号、字体、颜色、描边、阴影、黑底、位置），改完重新嵌进视频；
// NAS 的字幕取到电脑上改完再写回。样式可以存成预设、设一个为默认（新下载按它生成），
// 也能导出成文件（含全部预设和当前设置）发给别人，别人导入这个文件
const SUB_LOOK_DEFAULT = { scale: 1, scaleEn: 0.86, colorize: false, colorZh: "#00FFAC", colorEn: "#516EFE", shadow: true, shadowSize: 0.8, shadowAlpha: 50, boxed: false, boxAlpha: 62, outline: 1.5, margin: 3, font: "Microsoft YaHei" };
const SUB_LOOK_KEY = "sd.subLookNas"; // NAS 任务读不到原来的样式，记住上次用的
const SUB_PRESETS_KEY = "sd.subPresets"; // [{ name, look }]
const SUB_DEFAULT_KEY = "sd.subPresetDefault"; // 默认预设的名字
const SUB_SIZES = [["小", 0.8], ["标准", 1], ["大", 1.25]];
const SUB_FILE_TAG = "shandian-subtitle-styles";

const SUBTITLE_ACTIONS = {
  original: { label: "生成原文字幕", pending: "正在准备原文字幕…", done: "已生成原文字幕", hint: "保留视频里的语言，不使用 AI 翻译" },
  chinese: { label: "生成中文字幕", pending: "正在准备中文字幕…", done: "已生成中文字幕", hint: "用 AI 生成仅中文的字幕" },
  english: { label: "生成英文字幕", pending: "正在准备英文字幕…", done: "已生成英文字幕", hint: "用 AI 生成仅英文的字幕" },
  generate: { label: "中文＋原文", pending: "正在准备双语字幕…", done: "已生成双语字幕", hint: "主字幕是中文译文，副字幕保留视频原文" },
  englishoriginal: { label: "英文＋原文", pending: "正在准备双语字幕…", done: "已生成双语字幕", hint: "主字幕是英文译文，副字幕保留视频原文" },
  chineseenglish: { label: "中文＋英文", pending: "正在准备双语字幕…", done: "已生成双语字幕", hint: "主字幕为中文，副字幕为英文" },
  originalchinese: { label: "原文＋中文", pending: "正在准备双语字幕…", done: "已生成双语字幕" },
  originalenglish: { label: "原文＋英文", pending: "正在准备双语字幕…", done: "已生成双语字幕" },
  englishchinese: { label: "英文＋中文", pending: "正在准备双语字幕…", done: "已生成双语字幕" },
  translate: { label: "翻译字幕", pending: "正在准备翻译字幕…", hint: "用已连接的 AI 字幕服务翻译已有外语字幕" },
  polish: { label: "润色字幕", pending: "正在准备润色字幕…", hint: "润色已有字幕并保留原字幕备份" },
  repolish: { label: "重新润色字幕", pending: "正在准备重新润色字幕…", hint: "重新处理已润色的字幕" },
  restore: { label: "恢复原字幕", pending: "正在恢复原字幕…" },
};
const pendingPolish = new Map();
const subtitleProgress = new Map();
const subtitleResults = new Map();
const GENERATION_MODES = ["original", "chinese", "english", "generate", "englishoriginal", "chineseenglish"];

function subtitleTaskResult(task) {
  const current = subtitleResults.get(task.id);
  if (current) return current;
  const label = task.polish || "";
  if (/^已生成(原文|中文|英文|双语)字幕$/.test(label)) return { label };
  const error = /^(生成字幕失败)[:：]\s*(.+)/.exec(label);
  return error ? { label: error[1], error: error[2] } : null;
}

function subtitleTaskProgress(task) {
  const mode = pendingPolish.get(task.id);
  const report = subtitleProgress.get(task.id);
  if (report) return { label: "生成字幕中", detail: report };
  const phase = /^(生成字幕中|翻译字幕中|润色字幕中)(?:[ ·…]+(.*))?$/.exec(task.polish || "");
  if (phase) return { label: phase[1], detail: phase[2] || "" };
  if (mode) {
    const labels = { translate: "翻译字幕中", polish: "润色字幕中", repolish: "润色字幕中", restore: "恢复字幕中" };
    return { label: Object.hasOwn(LOCAL_SUBTITLE_PAIRS, mode) ? "生成字幕中" : labels[mode], detail: mode === "restore" ? "" : "正在准备…" };
  }
  if (task.polish === "等待润色") return { label: "等待润色", detail: "" };
  if (isFetchingTaskSubtitles(task)) return { label: "获取字幕中", detail: "" };
  return null;
}

window.__TAURI__?.event?.listen("subtitle-processing-progress", ({ payload }) => {
  if (!pendingPolish.has(payload.id) || subtitleProgress.get(payload.id) === payload.message) return;
  subtitleProgress.set(payload.id, payload.message);
  const task = findSubtitleTask(payload.id);
  const row = $("task-list").querySelector(`.task[data-id="${CSS.escape(payload.id)}"]`);
  if (task && row) updateRow(row, task);
  if (filesPanelId) drawFilesRows();
});

function isPolishing(task) {
  return !!task && (pendingPolish.has(task.id) || /^(润色|翻译|生成)字幕中/.test(task.polish || ""));
}

function isSubtitleProcessed(task) {
  return !!task.polished || /^(字幕已(润色|整理|翻译)|已生成双语字幕)/.test(task.polish || "");
}

function canProcessSubtitle(task) {
  return canSubStyle(task) && !task.collectionFiles && !isPolishing(task) && !isFetchingTaskSubtitles(task);
}

function canPolishTask(task) {
  return canProcessSubtitle(task) && task.subs !== "双语字幕" && (String(task.id).startsWith("nas:")
    ? !!window.__nasOllama : subtitleServiceStatus?.available === true);
}

function isCompletedLocalSubtitleVideo(task) {
  const id = String(task?.id || "");
  return !!task && task.status === "done" && !task.collectionFiles && !task.missing && task.fileState !== "offline"
    && task.meta?.req?.labels?.audioOnly !== "true"
    && (task.subtitleGenerateLocal === true || id.startsWith("v:")
      || (!/^(nas:|bd:|pp:|xl:|cloud:|grp:)/.test(id) && typeOfName(task.name || task.meta?.res?.name) === "video"));
}

function canGenerateSubtitle(task, original = false) {
  return isCompletedLocalSubtitleVideo(task)
    && (original ? !task.subs && task.subtitleState !== "available" : !["中英字幕", "双语字幕"].includes(task.subs))
    && !isSubtitleProcessed(task) && !pendingSubtitleExports.has(task.id)
    && !isPolishing(task) && !isFetchingTaskSubtitles(task) && (original || subtitleServiceStatus?.available === true);
}

function canRestoreSubtitle(task) {
  return canProcessSubtitle(task) && !!task.polished;
}

function subtitleAiAction(task) {
  if (canGenerateSubtitle(task)) return "generate";
  if (!canPolishTask(task)) return "";
  if (isSubtitleProcessed(task)) return "repolish";
  return ["英文字幕", "外语字幕"].includes(task.subs) ? "translate" : "polish";
}

function subtitleActionGroups(tasks) {
  const groups = new Map();
  for (const task of tasks) {
    const current = subtitleAiAction(task);
    const modes = current === "generate" ? GENERATION_MODES.slice(1) : current ? [current] : [];
    if (canGenerateSubtitle(task, true)) modes.unshift("original");
    for (const mode of modes) {
      if (!groups.has(mode)) groups.set(mode, []);
      groups.get(mode).push(task);
    }
  }
  return groups;
}

const pendingSubtitleExports = new Map();

function updateCompletedSubtitleExport(id, message) {
  if (!pendingSubtitleExports.has(id) || pendingSubtitleExports.get(id) === message) return;
  pendingSubtitleExports.set(id, message || "");
  const task = findSubtitleTask(id);
  if (task) updateRow($("task-list").querySelector(`.task[data-id="${cssEscape(id)}"]`), task);
  if (filesPanelId && filesList.some(file => file.taskId === id)) drawFilesRows();
}
window.__TAURI__?.event?.listen("task-subtitle-export-progress", ({payload}) => {
  if (payload?.id) updateCompletedSubtitleExport(payload.id, payload.message);
});

function canGenerateCompletedSubtitle(task, original = false) {
  return task?.subtitleGenerateLocal === true && isCompletedLocalSubtitleVideo(task)
    && !isPolishing(task) && !isFetchingTaskSubtitles(task) && !pendingSubtitleExports.has(task.id)
    && (original || subtitleServiceStatus?.available === true);
}

function canExportSubtitledVideo(task) {
  const local = task?.subtitleExportLocal === true && !isPolishing(task) && !isFetchingTaskSubtitles(task);
  return (local || canProcessSubtitle(task)) && !task.stage && !pendingSubtitleExports.has(task.id);
}

function renderCompletedSubtitleActions(task, drawer = false) {
  if ((!drawer && state.view !== "done") || task?.collectionFiles || task?.status !== "done") return "";
  const action = (key, icon, label, menu = false) => `<button class="circle sm${drawer ? " fd-play-control" : ""}" type="button"
    data-task-id="${escapeHtml(task.id)}" data-subtitle-action="${key}" data-tip="${label}" aria-label="${label}"${menu ? ' aria-haspopup="menu"' : ""}><svg class="ic" aria-hidden="true"><use href="#${icon}"/></svg></button>`;
  const generate = canGenerateCompletedSubtitle(task, true) || canGenerateCompletedSubtitle(task);
  const exportVideo = task.subtitleExportLocal === true && canExportSubtitledVideo(task);
  return (generate ? action("choose-generate", "i-subtitle-service", "生成字幕…", true) : "")
    + (exportVideo ? action("export", "i-film", "导出带字幕视频") : "");
}

// Limit the number of native calls in flight; FFmpeg/Whisper share the native
// CPU/RAM gate, which can reduce actual concurrency as memory gets tight.
const subtitleExportAttempts = [];
let subtitleExportCapacity = 1;
let subtitleExportCapacityRequested = false;
let activeSubtitleExportAttempts = 0;

function pumpSubtitleExportAttempts() {
  while (activeSubtitleExportAttempts < subtitleExportCapacity && subtitleExportAttempts.length) {
    const { dispatch, signal, resolve, reject } = subtitleExportAttempts.shift();
    if (signal?.aborted) { resolve({kind:"cancel"}); continue; }
    activeSubtitleExportAttempts++;
    void Promise.resolve().then(() => signal?.aborted ? {kind:"cancel"} : dispatch())
      .then(resolve, reject).finally(() => {
        activeSubtitleExportAttempts--;
        pumpSubtitleExportAttempts();
      });
  }
}

function scheduleSubtitleExportAttempt(dispatch, signal) {
  if (!subtitleExportCapacityRequested) {
    subtitleExportCapacityRequested = true;
    void invoke("local_subtitle_capacity").then(capacity => {
      // Generation reserves one additional slot for jobs waiting for online AI.
      if (Number.isSafeInteger(capacity)) subtitleExportCapacity = Math.max(1, Math.min(8, capacity - 1));
      pumpSubtitleExportAttempts();
    }).catch(() => {});
  }
  return new Promise((resolve, reject) => {
    subtitleExportAttempts.push({dispatch, signal, resolve, reject});
    pumpSubtitleExportAttempts();
  });
}

async function runSubtitleExport(command, args, update, batch, valid) {
  let choice = null;
  for (;;) {
    const result = await scheduleSubtitleExportAttempt(() => {
      if (!valid()) return {kind:"skip"};
      update("正在准备导出…");
      return invoke(command, {...args, choice});
    }, batch?.signal);
    if (result?.kind !== "conflict") {
      if (result?.kind === "done" && result.path || ["skip","cancel"].includes(result?.kind)) return result;
      if (typeof result === "string" && result) return {kind:"done",path:result};
      if (result === null && !batch && command === "export_subtitled_video") return {kind:"queued"};
      throw Error("无法确认导出文件");
    }
    if (batch?.signal.aborted) return {kind:"cancel"};
    const {path, revision} = result;
    const filename = path.split(/[\\/]/).pop();
    const desc = revision
      ? "「" + filename + "」已存在。覆盖只替换这份导出文件，另存会加编号。原视频不变。"
      : "「" + filename + "」已存在且不能覆盖，可以另存一份。";
    update("等待选择导出方式…");
    const unit = batch?.unit || "集";
    const kind = await askChoice({
      title: batch ? "已有同名导出文件（" + batch.number + "/" + batch.total + " " + unit + "）" : "已有同名导出文件",
      desc: batch ? desc + "「取消剩余」会停止排队和等待选择的项目，已开始的压制会继续。" : desc,
      signal: batch?.signal,
      buttons: [
        batch ? {label:"取消剩余",value:"cancel-batch"} : {label:"取消",value:null},
        {label:batch ? "跳过本" + unit : "跳过",value:"skip"},
        ...(revision ? [{label:"覆盖",value:"overwrite"}] : []),
        {label:"另存一份",value:"copy",primary:true},
      ],
    });
    if (kind === "cancel-batch") { batch.cancel(); return {kind:"cancel"}; }
    if (!kind) return {kind:batch?.signal.aborted || !batch ? "cancel" : "skip"};
    if (kind === "skip") return {kind};
    choice = kind === "overwrite" ? {kind,path,revision} : {kind};
    update("等待导出…");
  }
}

function renderSubtitleExportState(task) {
  updateRow($("task-list").querySelector(`.task[data-id="${cssEscape(task.id)}"]`), task);
  if (filesPanelId && filesList.some(file => file.taskId === task.id)) drawFilesRows();
}

// Manual and automatic exports both reserve the task ID before waiting for a slot.
async function startSubtitleVideoExport(task, {local = false, batch = null, generated = null} = {}) {
  const active = local ? localSubtitleExports : pendingSubtitleExports;
  if (!task || active.has(task.id)) return {kind:"skip"};
  const {id} = task;
  const args = local ? localSubtitleExportArgs(task) : {
    id, ...(generated ? {generatedCaption:generated.path, sourceLanguage:generated.sourceLanguage || null} : {}),
  };
  const valid = local ? () => localSubtitleTasks.includes(task) && task.status === "done"
      && task.video === args.media && task.output === args.subtitle && !localSubtitleSourceIssue(task)
    : () => {
      const latest = findSubtitleTask(id);
      return (generated || batch) ? isCompletedLocalSubtitleVideo(latest)
        && (generated || latest.subtitleExportLocal === true) : !!latest;
    };
  const render = () => {
    if (local) {
      renderLocalSubtitleBadge();
      if (state.view === "local-subtitle") renderLocalSubtitleTasks();
    } else renderSubtitleExportState(findSubtitleTask(id) || task);
  };
  const update = message => {
    if (local) updateLocalSubtitleExport(id, message);
    else updateCompletedSubtitleExport(id, message);
  };
  active.set(id, "等待导出…");
  render();
  try {
    return await runSubtitleExport(local ? "export_local_subtitled_video" : "export_subtitled_video", args, update, batch, valid);
  } catch (error) {
    return {kind:"failed",error:error?.message || String(error)};
  } finally {
    active.delete(id);
    render();
  }
}

function showSubtitleVideoExportResult(result, automatic = false) {
  if (result.kind === "done") toast("带字幕视频已导出", {action:{
    label:"查看文件",run:() => invoke("reveal_path", {path:result.path}).catch(error => toast(String(error))),
  }});
  else if (result.kind === "queued") toast("已加入 NAS 导出队列");
  else if (result.kind === "failed") toast((automatic ? "字幕已生成，视频导出失败：" : "视频导出失败：") + result.error);
  else if (result.kind === "skip" && automatic) toast("字幕已生成，已跳过视频导出");
}

async function exportSubtitledVideo(task) {
  if (!canExportSubtitledVideo(task)) return;
  const running = startSubtitleVideoExport(task);
  const close = toast("已加入视频导出队列");
  const result = await running;
  close();
  showSubtitleVideoExportResult(result);
  refreshTasks();
}

window.__TAURI__?.event?.listen("task-subtitle-auto-export", async ({payload}) => {
  const task = payload?.id && findSubtitleTask(payload.id);
  if (!isCompletedLocalSubtitleVideo(task) || typeof payload.path !== "string" || !payload.path) return;
  showSubtitleVideoExportResult(await startSubtitleVideoExport(task, {generated:payload}), true);
  refreshTasks();
});

async function exportSelectedSubtitledVideos(tasks, {local = false, unit = "集"} = {}) {
  const ids = [...new Set(tasks.map(task => task?.id).filter(Boolean))];
  if (!ids.length) return;
  const cancel = new AbortController();
  let lastPath = "";
  const close = toast("已加入导出队列：" + ids.length + " " + unit);
  const results = await Promise.all(ids.map(async (id, index) => {
    const task = local ? localSubtitleTasks.find(job => job.id === id) : findSubtitleTask(id);
    if (local ? !canExportLocalSubtitle(task)
        : task?.subtitleExportLocal !== true || !isCompletedLocalSubtitleVideo(task) || !canExportSubtitledVideo(task)) {
      return {kind:"skip"};
    }
    const batch = {number:index + 1,total:ids.length,unit,signal:cancel.signal,cancel:() => cancel.abort()};
    const result = await startSubtitleVideoExport(task, {local,batch});
    if (result.kind === "done") lastPath = result.path;
    if (result.kind === "failed") result.error = (local ? localSubtitleDisplayName(task) : task.name || id) + "：" + result.error;
    return result;
  }));
  close();
  if (!local) refreshTasks();
  const exported = results.filter(result => result.kind === "done").length;
  const failures = results.filter(result => result.kind === "failed");
  const skipped = ids.length - exported - failures.length;
  const summary = (cancel.signal.aborted ? "已取消剩余导出" : "批量导出结束")
    + "：已导出 " + exported + " " + unit + "，跳过 " + skipped + " " + unit + "，失败 " + failures.length + " " + unit
    + (failures.length ? "。首个失败：" + failures[0].error.slice(0, 160) : "");
  toast(summary, lastPath ? {action:{
    label:exported > 1 ? "查看最后一个" : "查看文件",
    run:() => invoke("reveal_path", {path:lastPath}).catch(error => toast(String(error))),
  }} : {});
}

async function processSubtitleTasks(tasks, mode, generationOptions = null) {
  const restore = mode === "restore";
  const generating = Object.hasOwn(LOCAL_SUBTITLE_PAIRS, mode);
  const canGenerate = generationOptions ? canGenerateCompletedSubtitle : canGenerateSubtitle;
  const targets = tasks.filter(task => restore ? canRestoreSubtitle(task)
    : generating ? canGenerate(task, mode === "original") : subtitleAiAction(task) === mode);
  if (!targets.length) return;
  const cmd = restore ? "polish_restore" : "polish_task";
  targets.forEach(task => {
    subtitleResults.delete(task.id);
    pendingPolish.set(task.id, mode);
  });
  if (filesPanelId) drawFilesRows();
  else renderTasks();
  const action = SUBTITLE_ACTIONS[mode];
  const prepare = generationOptions?.prepare;
  toast(prepare ? `正在为 ${targets.length} 集准备字幕…` : targets.length === 1 ? action.pending : `${action.label}（${targets.length} 集）`);
  const errors = [];
  let submitted = 0, skipped = 0;
  try {
    for (const task of targets) {
      try {
        const request = prepare ? await prepare(task) : generationOptions;
        if (prepare && !request) { skipped++; continue; }
        const {mode:taskMode = mode, ...options} = request || {};
        await invoke(cmd, restore ? { id: task.id } : { id: task.id, action: taskMode, look: generating ? defaultSubLook() : null,
          ...(generating ? options : {}) });
        submitted++;
        if (generating && !String(task.id).startsWith("v:")) subtitleResults.set(task.id, { label: SUBTITLE_ACTIONS[taskMode].done });
      } catch (error) {
        const message = error?.message || String(error);
        if (generating) subtitleResults.set(task.id, { label: "生成字幕失败", error: message });
        errors.push(message);
      }
    }
  } finally {
    targets.forEach(task => {
      pendingPolish.delete(task.id);
      subtitleProgress.delete(task.id);
    });
    refreshTasks();
  }
  if (prepare) toast([
    `已提交 ${submitted} 集字幕任务`, skipped ? `跳过 ${skipped} 集` : "",
    errors.length ? `${errors.length} 集未提交：${errors[0]}` : "",
  ].filter(Boolean).join("，"));
  else if (errors.length) toast(targets.length === 1 ? errors[0] : `${errors.length} 集未完成：${errors[0]}`);
  else if (restore) toast("已恢复原字幕");
  else if (generating && targets.length === 1 && !String(targets[0].id).startsWith("v:")) toast(action.done);
}

function renderSubtitleControls(task, showActivity = true, hideGenerate = false) {
  if (!task) return "";
  const info = subtitleState(task);
  const finishedVideo = task.protocol === "video" && task.status === "done";
  const canOriginal = canGenerateSubtitle(task, true);
  if (!finishedVideo && !canOriginal && !canGenerateSubtitle(task) && !isPolishing(task) && !task.collectionFiles && !task.subs && !task.subsFetchable && !info.label) return "";
  const fetching = isFetchingTaskSubtitles(task);
  const working = isPolishing(task);
  const accessible = task.status === "done" && !task.missing && task.fileState !== "offline";
  const waiting = task.polish === "等待润色";
  const button = (label, action, hint) =>
    `<button type="button" class="subs clickable" data-subtitle-action="${action}" data-task-id="${escapeHtml(task.id)}" data-tip="${escapeHtml(hint)}">${escapeHtml(label)}</button>`;
  const members = task.collectionFiles && accessible ? groupMembers(task.id) : [];
  const missing = missingSubtitleTasks(members);
  const count = task.collectionSubtitleCount;
  const missingProcessed = !task.subs && isSubtitleProcessed(task);
  let label = task.subs || info.label || (missingProcessed ? "未找到字幕文件" : "未获取字幕");
  if (task.collectionFiles) {
    if (!accessible && !task.subs) return "";
    if (count && count < task.collectionFiles.length) label = `字幕 ${count}/${task.collectionFiles.length}`;
  }
  if (!task.subs && fetching) label = showActivity ? "获取字幕中" : "未获取字幕";
  const status = task.subs && canSubStyle(task) ? button(label, "style", subStyleHint(task))
    : `<span class="subs" data-tip="${escapeHtml(info.tip || label)}">${escapeHtml(label)}</span>`;
  let detail = "";
  if (pendingSubtitleExports.has(task.id)) detail = pendingSubtitleExports.get(task.id);
  else if (fetching) detail = showActivity && task.subs ? "正在获取…" : "";
  else if (working || waiting) {
    const activity = showActivity && subtitleTaskProgress(task);
    detail = activity ? activity.detail || activity.label : "";
  } else if (task.polish && (!missingProcessed || /失败/.test(task.polish))) {
    detail = !showActivity && subtitleTaskResult(task) ? "" : task.polish.split("：", 1)[0];
  }
  const detailTip = task.polish?.trim();
  const tooltip = detailTip && detailTip !== detail.trim() ? ` data-tip="${escapeHtml(detailTip)}"` : "";
  const progress = detail ? `<span class="subtitle-detail"${tooltip}>${escapeHtml(detail)}</span>` : "";
  let action = "";
  if (accessible && !fetching && !working) {
    if (task.collectionFiles) {
      if (missing.some(candidate => candidate.subs !== "英文字幕")) action = button("补字幕", "fill", "补齐合集里缺少的字幕");
      if (members.some(candidate => subtitleAiAction(candidate) === "translate")) {
        action += button("翻译字幕", "translate", "翻译合集内只有外语且尚未处理的字幕");
      }
    } else {
      const mode = subtitleAiAction(task);
      const canGet = canFetchTaskSubtitles(task) && (!task.subs || info.label === "字幕未完整");
      if (canGet && !task.subs && !info.checked) {
        action = button("获取字幕", "fetch", "从网站获取字幕");
      } else if (mode === "generate" || canOriginal) {
        if (!hideGenerate && (showActivity || state.view !== "done" || task.subtitleGenerateLocal !== true))
          action = button("生成字幕…", "choose-generate", "选择要生成的字幕语言");
      } else if (mode && mode !== "repolish") {
        const { label, hint } = SUBTITLE_ACTIONS[mode];
        action = button(label, mode, hint);
      } else if (canGet) {
        action = button(task.subs ? "补字幕" : "重查字幕", "fetch", "从网站获取字幕");
      }
    }
  }
  return status + action + progress;
}

function hasExistingDownloadedSubtitle(task) {
  return !!task?.subs || task?.subtitleExportLocal === true;
}

function canSubStyle(t) {
  if (t?.collectionFiles) return t.status === "done" && t.collectionSubtitleCount > 0;
  if (!t || t.status !== "done" || t.missing || t.fileState === "offline") return false;
  if (/^(v|nas):/.test(String(t.id))) return !!t.subs;
  return t.subtitleExportLocal === true && isCompletedLocalSubtitleVideo(t);
}

function subStyleHint(task) {
  if (!task.collectionFiles) return "调整字幕样式";
  const labels = task.collectionSubtitleLabels.join("、");
  return "调整合集里 " + task.collectionSubtitleCount + " 项的字幕样式（" + labels + "）";
}

function findSubtitleTask(id) {
  return state.tasks.find(task => task.id === id) || rawTasks.find(task => task.id === id);
}

function canFetchTaskSubtitles(task) {
  return !!task && task.status === "done" && !task.missing && task.fileState !== "offline" && (task.subsFetchable || canSubStyle(task));
}

const subtitleFetches = new Set();
function isFetchingTaskSubtitles(task) {
  return task?.status === "done" && (subtitleFetches.has(task.id) || /字幕/.test(task.stage || ""));
}

function missingSubtitleTasks(tasks) {
  return tasks.filter(task => canFetchTaskSubtitles(task) && (subtitleState(task).label === "字幕未完整" || (task.subsFetchable && !canSubStyle(task))));
}

function selectedSubtitleAction(tasks) {
  const fetchable = tasks.filter(canFetchTaskSubtitles);
  const busy = tasks.some(isFetchingTaskSubtitles);
  if (!fetchable.length && !busy) return null;
  return { targets: busy ? [] : fetchable, mode: "fetch", label: busy ? "正在获取…" : `获取字幕 ${fetchable.length}` };
}

function collectionSubtitleAction(tasks) {
  if (drawerFileSelection.size) return selectedSubtitleAction(drawerSubtitleTasks(drawerFilesFor(), tasks));
  const missing = missingSubtitleTasks(tasks);
  if (missing.length || tasks.some(task => isFetchingTaskSubtitles(task) && !canSubStyle(task))) {
    const targets = missing.filter(task => !isFetchingTaskSubtitles(task));
    return { targets, mode: "fill", label: targets.length ? `补齐字幕 ${targets.length}` : "正在补字幕…" };
  }
  const existing = tasks.filter(canSubStyle);
  if (!existing.length) return null;
  const busy = tasks.some(isFetchingTaskSubtitles);
  return { targets: busy ? [] : existing, mode: "refresh", label: busy ? "正在获取…" : "重新获取" };
}

async function fetchTaskSubtitles(id) {
  const task = findSubtitleTask(id);
  if (!canFetchTaskSubtitles(task) || isFetchingTaskSubtitles(task)) return;
  subtitleFetches.add(id);
  if (filesPanelId && filesList.some(file => file.taskId === id)) drawFilesRows();
  const close = toast("正在获取字幕…");
  try {
    const got = await invoke("subtitle_fetch", { id });
    close();
    toast(got === "queued" ? "NAS 正在获取字幕，好了会自动显示" : got ? "字幕已获取" : "没有找到可下载的所选语言字幕");
  } catch (error) {
    close();
    toast("获取字幕失败：" + (error?.message || String(error)));
  } finally {
    subtitleFetches.delete(id);
    refreshTasks();
  }
}
async function fetchSubtitlesBatch(tasks, mode = "fill") {
  const targets = tasks.filter(task => !isFetchingTaskSubtitles(task));
  if (!targets.length) return;
  targets.forEach(task => subtitleFetches.add(task.id));
  if (filesPanelId && filesList.some(file => subtitleFetches.has(file.taskId))) drawFilesRows();
  const verb = { fill: "补字幕", refresh: "重新获取字幕", fetch: "获取字幕" }[mode];
  const close = toast(`正在${verb}（${targets.length} 集）…`);
  let done = 0;
  let queued = 0;
  let unavailable = 0;
  let failures = 0;
  try {
    // Limit this batch to one subtitle fetch at a time on the client.
    for (const task of targets) {
      try {
        const result = await invoke("subtitle_fetch", { id: task.id });
        if (result === "queued") queued += 1;
        else if (result) done += 1;
        else unavailable += 1;
      } catch {
        failures += 1;
      }
    }
  } finally {
    targets.forEach(task => subtitleFetches.delete(task.id));
    close();
    refreshTasks();
  }
  toast([
    done && `已${verb} ${done} 集`,
    queued && `已交给 NAS ${verb} ${queued} 集`,
    unavailable && `${unavailable} 集没有所选语言的字幕`,
    failures && `${failures} 集获取失败，可稍后重试`,
  ].filter(Boolean).join("，"));
}
function subPresets() {
  try { return JSON.parse(localStorage.getItem(SUB_PRESETS_KEY) || "[]"); } catch (_) { return []; }
}
function saveSubPresets(list) {
  try { localStorage.setItem(SUB_PRESETS_KEY, JSON.stringify(list)); } catch (_) {}
}
function defaultSubLook() {
  const name = localStorage.getItem(SUB_DEFAULT_KEY);
  const p = name && subPresets().find((x) => x.name === name);
  return p ? { ...SUB_LOOK_DEFAULT, ...p.look } : null;
}
/// 新建下载：有默认预设时，按它填字幕的各项样式（框里的字号、阴影、黑底开关仍可再改）
function withSubDefault(v) {
  const d = defaultSubLook();
  if (!d) return v;
  return { ...v, subScale: d.scale, subScaleEn: d.scaleEn, subColorize: d.colorize, subColorZh: d.colorZh, subColorEn: d.colorEn, subShadow: d.shadow, subShadowSize: d.shadowSize, subShadowAlpha: d.shadowAlpha, subBox: d.boxed, subBoxAlpha: d.boxAlpha, subOutline: d.outline, subMargin: d.margin, subFont: d.font };
}

/// 主窗口：开字幕样式窗口。ids 是要改的任务（多选时多个）
function canBatchStyleDownloadedSubtitle(task) {
  return canSubStyle(task) && !isPolishing(task) && !isFetchingTaskSubtitles(task) && !pendingSubtitleExports.has(task.id);
}

function openSubStyle(ids) {
  const members = (Array.isArray(ids) ? ids : [ids]).flatMap(id => isGroup(id) ? groupMembers(id) : [findSubtitleTask(id)]);
  const tasks = [...new Map(members.filter(canBatchStyleDownloadedSubtitle).map(task => [task.id, task])).values()];
  if (!tasks.length) return toast("选中的任务里没有可以改样式的字幕");
  const list = tasks.map(task => task.id);
  const names = tasks.map((t) => t?.name || t?.meta?.res?.name || "");
  // 预览按视频画面比例画（如「1080 x 1920」的竖屏）；读不到就按 16:9
  const m = /(\d+)\s*[x×]\s*(\d+)/.exec(tasks[0]?.resolution || "");
  const ratio = m && +m[1] > 0 && +m[2] > 0 ? +m[1] / +m[2] : 0;
  // 预览画面用这个视频的封面；比例没记下时按封面图本身的比例
  openDialog("substyle", { ids: list, names, ratio, cover: thumbs[list[0]] || "" });
}

function dialogProgress(title, message, subtitle = false) {
  const loading = document.createElement("div");
  if (subtitle) loading.id = "sub-style";
  else loading.className = "modal-mask";
  loading.innerHTML = `<div class="modal${subtitle ? " sub-style-modal" : ""}" role="dialog" aria-labelledby="dialog-progress-title">
    <button type="button" class="modal-x" aria-label="关闭"><svg class="ic"><use href="#i-x"/></svg></button>
    <h3 id="dialog-progress-title">${escapeHtml(title)}</h3>
    <div class="probe-state" role="status"></div>
  </div>`;
  loading.querySelector("button").addEventListener("click", () => closeDialogWindow());
  setProbeState(loading.querySelector("[role=status]"), message, true);
  document.body.appendChild(loading);
  return loading;
}

async function showSubStyleDialog(me, { ids, names, ratio, cover, localSubtitle }) {
  document.body.classList.add("substyle-window");
  const loading = dialogProgress("字幕样式", "正在读取字幕样式…", true);
  const status = loading.querySelector("[role=status]");
  await me.show();
  me.setFocus?.().catch(() => {});
  try {
    await buildSubStyle(ids, names, ratio, cover, loading, localSubtitle);
  } catch (error) {
    const message = "打开字幕样式失败：" + (error?.message || String(error));
    if (loading.isConnected) setProbeState(status, message, false);
    else toast(message);
  }
}

async function buildSubStyle(ids, names, ratio = 0, cover = "", loading, localSubtitle) {
  const readCoverRatio = !ratio && !!cover;
  ratio ||= 16 / 9;
  const one = localSubtitle?.batchKey ? ids.length === 1 : !!localSubtitle || ids.length === 1;
  const isNas = (id) => String(id).startsWith("nas:");
  // 先读单个本机视频现有的设置，封面比例和字体清单独立加载。
  let look = localSubtitle?.look || (localSubtitle ? defaultSubLook() : null);
  if (!localSubtitle && one && String(ids[0]).startsWith("v:")) {
    let timer;
    try {
      look = await Promise.race([
        invoke("subtitle_look", { id: ids[0] }).catch(() => null),
        new Promise(resolve => { timer = setTimeout(() => resolve(null), 2000); }),
      ]);
    } finally {
      clearTimeout(timer);
    }
  }
  if (!look) {
    try { look = JSON.parse(localStorage.getItem(SUB_LOOK_KEY) || "null"); } catch (_) {}
  }
  look = { ...SUB_LOOK_DEFAULT, ...(look || {}) };
  const box = document.createElement("div");
  box.id = "sub-style";
  const range = (key, min, max, step) => `<input type="range" class="ss-range" data-k="${key}" min="${min}" max="${max}" step="${step}"><span class="ss-val" data-v="${key}"></span>`;
  const title = one ? "字幕样式" : `字幕样式（${ids.length} 个视频）`;
  const sample = (language, fallback) => ({zh:"风从山那边吹过来，带着雨的味道。",en:"The wind came over the hills, smelling of rain.",ja:"山の向こうから、雨の匂いを運ぶ風が吹いてきた。",ko:"산 너머에서 비 냄새를 머금은 바람이 불어왔다."})[language] || fallback;
  box.innerHTML = `<div class="modal sub-style-modal" role="dialog">
    <button class="modal-x" data-ss="close" aria-label="关闭"><svg class="ic"><use href="#i-x"/></svg></button>
    <h3>${title}</h3>
    <div class="ss-target"></div>
    <div class="ss-presets">
      <div class="select-wrap ss-preset-wrap"><select class="select" id="ss-preset"></select></div>
      <button type="button" class="ghost sm" data-ss="save" data-tip="将当前设置存为预设">存为预设</button>
      <button type="button" class="ghost sm" data-ss="default" data-tip="以后生成字幕时优先用此预设">设为默认</button>
      <button type="button" class="ghost sm" data-ss="delete" data-tip="删除预设">删除</button>
      <button type="button" class="ghost sm" data-ss="export" data-tip="导出预设文件">导出</button>
      <button type="button" class="ghost sm" data-ss="import" data-tip="导入预设文件">导入</button>
    </div>
    <div class="ss-ask" id="ss-ask" hidden><input class="field" id="ss-ask-input" placeholder="预设名字，比如「电影」「教程」"><button type="button" class="primary sm" data-ss="ask-ok">确定</button><button type="button" class="ghost sm" data-ss="ask-cancel">取消</button></div>
    <div class="ss-preview" id="ss-preview"><div class="ss-frame" id="ss-frame">
      <div class="ss-cue" id="ss-cue"><div class="ss-zh">${sample(localSubtitle?.languages ? localSubtitle.languages[0] : "zh", "主字幕示例")}</div><div class="ss-en"${localSubtitle && !localSubtitle.bilingual ? ' hidden' : ''}>${sample(localSubtitle?.languages ? localSubtitle.languages[1] : "en", "副字幕示例")}</div></div>
    </div></div>
    <div class="ss-body">
      <div class="set-row"><span class="set-label">字体</span><div class="select-wrap ss-font-wrap"><select class="select" id="ss-font"></select></div></div>
      <div class="set-row"><span class="set-label">字号</span><div class="seg" id="ss-size">${SUB_SIZES.map(([l, s]) => `<button type="button" data-size="${s}">${l}</button>`).join("")}</div>
        <label class="modal-note ss-split-label"><input type="checkbox" id="ss-split"> 分别调整</label></div>
      <div class="set-row ss-split-row"><span class="set-label">主字幕字号</span>${range("scale", 0.5, 2, 0.05)}</div>
      <div class="set-row ss-split-row"><span class="set-label">副字幕字号</span>${range("scaleEn", 0.4, 2, 0.05)}</div>
      <div class="set-row"><span class="set-label">着色</span><div class="seg" id="ss-color">
        <button type="button" data-c="off">不着色</button>
        <button type="button" data-c="zh" data-tip="主字幕（第一行）的颜色">主字幕<i class="sub-dot" id="ss-dot-zh"></i></button>
        <button type="button" data-c="en" data-tip="副字幕（第二行）的颜色">副字幕<i class="sub-dot" id="ss-dot-en"></i></button></div></div>
      <div class="set-row"><span class="set-label">背景</span><div class="seg" id="ss-fx">
        <button type="button" data-fx="none">无</button><button type="button" data-fx="shadow">阴影</button><button type="button" data-fx="box">黑底</button></div></div>
      <div class="set-row ss-fx-shadow"><span class="set-label">阴影大小</span>${range("shadowSize", 0.3, 4, 0.1)}</div>
      <div class="set-row ss-fx-shadow"><span class="set-label">阴影浓度</span>${range("shadowAlpha", 10, 100, 5)}</div>
      <div class="set-row ss-fx-box"><span class="set-label">黑底浓度</span>${range("boxAlpha", 10, 100, 5)}</div>
      <div class="set-row ss-fx-line"><span class="set-label">描边粗细</span>${range("outline", 0, 4, 0.1)}</div>
      <div class="set-row"><span class="set-label">离底部</span>${range("margin", 0, 20, 0.5)}</div>
    </div>
    <p class="ss-hint">预览为大致效果，以播放器为准；仅 ASS 字幕可改，字体需电脑已安装。</p>
    <div class="modal-foot"><button class="ghost" data-ss="close">取消</button><button class="primary" data-ss="ok">应用</button></div>
  </div>`;
  if (loading) loading.replaceWith(box);
  else document.body.appendChild(box);
  if (cover) {
    const f = $("ss-frame");
    f.style.backgroundImage = `url("${cover.replace(/"/g, "%22")}")`;
    f.classList.add("has-cover");
  }
  box.querySelector(".ss-target").textContent = one ? names?.[0] || "" : `${(names || []).slice(0, 3).join("、")}${ids.length > 3 ? " 等" : ""}`;
  const fontSelect = $("ss-font");
  fontSelect.add(new Option(look.font, look.font));
  let hoverFont = null;
  initCustomSelect(fontSelect, { fontItems: true, cache: true, onHover: (font) => { hoverFont = font; draw(); } });
  initCustomSelect($("ss-preset"));

  const cur = { ...look };
  // 中英文分开调默认关；字号按原字幕显示（不在三档里时三个按钮都不亮）
  let split = false;
  let ask = null;
  let fitted = false;
  const drawPresets = (pick) => {
    const list = subPresets();
    const def = localStorage.getItem(SUB_DEFAULT_KEY);
    $("ss-preset").innerHTML = `<option value="">${one && !isNas(ids[0]) ? "当前视频样式" : "上次用的样式"}</option>` + list.map((p) => `<option value="${escapeHtml(p.name)}">${escapeHtml(p.name)}${p.name === def ? "（默认）" : ""}</option>`).join("");
    $("ss-preset").value = pick || "";
    const has = !!$("ss-preset").value;
    box.querySelectorAll('[data-ss="default"], [data-ss="delete"]').forEach((b) => { b.disabled = !has; });
    syncCustomSelects();
  };
  const draw = () => {
    $("ss-font").value = cur.font;
    box.querySelectorAll(".ss-range").forEach((r) => {
      r.value = cur[r.dataset.k];
      r.style.setProperty("--fill", `${((r.value - r.min) / (r.max - r.min)) * 100}%`);
    });
    box.querySelectorAll(".ss-val").forEach((s) => {
      const k = s.dataset.v, v = Number(cur[k]);
      s.textContent = k === "scale" || k === "scaleEn" ? `${Math.round(v * 100)}%` : k.endsWith("Alpha") ? `${Math.round(v)}%` : k === "margin" ? `${v}%` : v.toFixed(1);
    });
    $("ss-split").checked = split;
    // 行一直都在，不适用的变灰（以前是藏起来，一切换下面的行就上下跳）
    const dim = (sel, off) => box.querySelectorAll(sel).forEach((r) => r.classList.toggle("ss-off", off));
    dim(".ss-split-row", !split);
    box.querySelectorAll("#ss-size button").forEach((b) => b.classList.toggle("on", Math.abs(Number(b.dataset.size) - cur.scale) < 0.01 && Math.abs(cur.scaleEn - cur.scale * 0.86) < 0.02));
    box.querySelector('#ss-color [data-c="off"]').classList.toggle("on", !cur.colorize);
    box.querySelectorAll('#ss-color [data-c="zh"], #ss-color [data-c="en"]').forEach((b) => b.classList.toggle("on", !!cur.colorize));
    $("ss-dot-zh").style.background = cur.colorZh;
    $("ss-dot-en").style.background = cur.colorEn;
    const fx = cur.boxed ? "box" : cur.shadow ? "shadow" : "none";
    box.querySelectorAll("#ss-fx button").forEach((b) => b.classList.toggle("on", b.dataset.fx === fx));
    dim(".ss-fx-shadow", fx !== "shadow");
    dim(".ss-fx-box", fx !== "box");
    syncCustomSelects();
    // 预览：按视频比例在预览区里等比放一个「画面」（和播放器一样整个画面放得下），
    // 字号 = 画面高度 × 4.2% × 倍率，和生成 ASS 时同一个算法（ASS 的字号就是按画面高度算的）
    const pv = $("ss-preview"), frame = $("ss-frame");
    const W = pv.clientWidth || 400, H = pv.clientHeight || 225;
    const fw = Math.min(W, H * ratio), fh = fw / ratio;
    frame.style.width = `${fw}px`;
    frame.style.height = `${fh}px`;
    // 独立窗口第一次画好时，把窗口宽度收到刚好放下预览画面（左右不留空条）。
    // 只收一次，之后用户自己拖窗口大小不再干预
    if (DIALOG && !fitted && pv.clientWidth && W - fw > 4) {
      fitted = true;
      const win = window.__TAURI__.window.getCurrentWindow();
      Promise.all([win.innerSize(), win.scaleFactor(), win.outerPosition()]).then(async ([s, k, p]) => {
        const w = Math.max(480, s.width / k - (W - fw));
        await win.setSize(new window.__TAURI__.dpi.LogicalSize(w, s.height / k));
        // 收窄后挪回原来的中线
        await win.setPosition(new window.__TAURI__.dpi.PhysicalPosition(Math.round(p.x + (s.width - w * k) / 2), p.y));
      }).catch(() => {});
    } else if (pv.clientWidth) fitted = true;
    const cue = $("ss-cue");
    const h = fh;
    const zh = cue.querySelector(".ss-zh"), en = cue.querySelector(".ss-en");
    const px = (s) => `${Math.max(4, h * 0.042 * s)}px`;
    zh.style.fontSize = px(cur.scale);
    en.style.fontSize = px(cur.scaleEn);
    cue.style.fontFamily = `"${hoverFont || cur.font}", "Microsoft YaHei", sans-serif`;
    cue.style.bottom = `${cur.margin}%`;
    zh.style.color = cur.colorize ? cur.colorZh : "#fff";
    en.style.color = cur.colorize ? cur.colorEn : "#fff";
    zh.style.fontWeight = cur.colorize ? "700" : "400";
    const o = Number(cur.outline) * 0.8;
    const outline = o > 0 ? `-${o}px -${o}px 0 #000, ${o}px -${o}px 0 #000, -${o}px ${o}px 0 #000, ${o}px ${o}px 0 #000` : "";
    const d = Math.max(0, cur.shadowSize) * 2;
    const shadow = cur.shadow && !cur.boxed ? `${d}px ${d}px ${Math.max(1, d / 2)}px rgba(0,0,0,${cur.shadowAlpha / 100})` : "";
    cue.classList.toggle("boxed", !!cur.boxed);
    cue.style.setProperty("--ss-box", `rgba(0,0,0,${cur.boxAlpha / 100})`);
    // 黑底时文字照样有描边（底框是单独一层）；阴影只在不用黑底时有
    [zh, en].forEach((el) => { el.style.textShadow = [outline, cur.boxed ? "" : shadow].filter(Boolean).join(", ") || "none"; });
  };
  const closeAsk = () => { ask = null; $("ss-ask").hidden = true; };
  const finishAsk = () => {
    const name = $("ss-ask-input").value.trim();
    if (ask === "save" && name) {
      const list = subPresets().filter((p) => p.name !== name);
      list.push({ name, look: { ...cur } });
      saveSubPresets(list);
      drawPresets(name);
      toast(`已存为预设：${name}`);
    }
    closeAsk();
  };
  /// 导入文件：合并里面的预设（同名的覆盖），并套用文件里的当前设置
  const importText = (text) => {
    let data;
    try { data = JSON.parse(text); } catch (_) { data = null; }
    if (!data || data.type !== SUB_FILE_TAG) return toast("无法识别的预设文件");
    const incoming = (data.presets || []).filter((p) => p && p.name && typeof p.look === "object");
    const list = subPresets().filter((p) => !incoming.some((x) => x.name === p.name));
    list.push(...incoming.map((p) => ({ name: String(p.name).slice(0, 40), look: { ...SUB_LOOK_DEFAULT, ...p.look } })));
    saveSubPresets(list);
    if (data.current) Object.assign(cur, SUB_LOOK_DEFAULT, data.current);
    drawPresets("");
    draw();
    toast(`已导入 ${incoming.length} 个预设`);
  };
  box.addEventListener("input", (e) => {
    if (e.target.classList.contains("ss-range")) cur[e.target.dataset.k] = Number(e.target.value);
    if (e.target.id === "ss-split") {
      split = e.target.checked;
      if (!split) cur.scaleEn = Math.round(cur.scale * 0.86 * 100) / 100;
    }
    if (e.target.id !== "ss-ask-input") draw();
  });
  box.addEventListener("change", (e) => {
    if (e.target.id === "ss-font") { cur.font = e.target.value; draw(); }
    if (e.target.id !== "ss-preset") return;
    const p = subPresets().find((x) => x.name === e.target.value);
    Object.assign(cur, p ? { ...SUB_LOOK_DEFAULT, ...p.look } : look);
    drawPresets(e.target.value);
    draw();
  });
  box.addEventListener("keydown", (e) => {
    if (e.target.id === "ss-ask-input" && e.key === "Enter") finishAsk();
    if (e.target.id === "ss-ask-input" && e.key === "Escape") { e.stopPropagation(); closeAsk(); }
  });
  box.addEventListener("click", async (e) => {
    const b = e.target.closest("button");
    if (!b || b.closest(".select-wrap")) return;
    const act = b.dataset.ss;
    const presetName = $("ss-preset").value;
    if (act === "close") return closeDialogWindow();
    if (act === "save") {
      ask = "save";
      $("ss-ask").hidden = false;
      $("ss-ask-input").value = presetName;
      return $("ss-ask-input").focus();
    }
    if (act === "ask-ok") return finishAsk();
    if (act === "ask-cancel") return closeAsk();
    if (act === "default" && presetName) {
      localStorage.setItem(SUB_DEFAULT_KEY, presetName);
      drawPresets(presetName);
      return toast(`已设为默认：${presetName}`);
    }
    if (act === "delete" && presetName) {
      saveSubPresets(subPresets().filter((p) => p.name !== presetName));
      if (localStorage.getItem(SUB_DEFAULT_KEY) === presetName) localStorage.removeItem(SUB_DEFAULT_KEY);
      drawPresets("");
      return toast(`已删除预设：${presetName}`);
    }
    if (act === "export") {
      const data = { type: SUB_FILE_TAG, version: 1, current: cur, presets: subPresets(), default: localStorage.getItem(SUB_DEFAULT_KEY) || "" };
      const ok = await invoke("export_sub_styles", { text: JSON.stringify(data, null, 2) }).catch((err) => { toast(String(err)); return false; });
      if (ok) toast("预设文件已导出");
      return;
    }
    if (act === "import") {
      const text = await invoke("import_sub_styles").catch((err) => { toast(String(err)); return null; });
      if (text) importText(text);
      return;
    }
    if (b.dataset.size) {
      split = false;
      cur.scale = Number(b.dataset.size);
      cur.scaleEn = Math.round(cur.scale * 0.86 * 100) / 100;
    }
    if (b.dataset.c === "off") cur.colorize = false;
    if (b.dataset.c === "zh" || b.dataset.c === "en") {
      const key = b.dataset.c === "zh" ? "colorZh" : "colorEn";
      const wasOn = cur.colorize;
      cur.colorize = true;
      draw();
      // 已经在着色时再点才改颜色，第一次点只是打开着色
      if (wasOn) openPicker(b, cur[key], (hex) => { cur[key] = hex; draw(); });
      return;
    }
    if (b.dataset.fx) {
      cur.boxed = b.dataset.fx === "box";
      cur.shadow = b.dataset.fx === "shadow";
    }
    if (act === "ok") {
      b.disabled = true;
      if (localSubtitle) {
        if (localSubtitle.batchKey) return submitDialog({substyle:{localBatch:{key:localSubtitle.batchKey,look:cur}}});
        if (localSubtitle.configureOnly) {
          return submitDialog({substyle:{ok:1,fail:0,local:{
            id:localSubtitle.id,previous:localSubtitle.output,look:cur,configureOnly:true,
          }}});
        }
        try {
          const output = await invoke("style_local_subtitle", { media:localSubtitle.video, path:localSubtitle.output, look:cur });
          return submitDialog({ substyle: {ok:1,fail:0,local:{id:localSubtitle.id,previous:localSubtitle.output,output,look:cur}} });
        } catch (error) {
          b.disabled = false;
          return toast(String(error));
        }
      }
      let ok = 0;
      const errs = [];
      for (const id of ids) {
        try {
          await invoke(isNas(id) ? "nas_subtitle_restyle" : "subtitle_restyle", { id, look: cur });
          ok++;
        } catch (err) {
          errs.push(String(err));
        }
      }
      try { localStorage.setItem(SUB_LOOK_KEY, JSON.stringify(cur)); } catch (_) {}
      b.disabled = false;
      if (!ok) return toast(errs[0] || "没改成");
      return submitDialog({ substyle: { ok, fail: errs.length, err: errs[0] || "" } });
    }
    draw();
  });
  new ResizeObserver(() => draw()).observe($("ss-preview"));
  drawPresets("");
  draw();
  if (readCoverRatio) {
    const image = new Image();
    image.onload = () => {
      if (!box.isConnected || !image.naturalHeight) return;
      ratio = image.naturalWidth / image.naturalHeight;
      draw();
    };
    image.src = cover;
  }
  invoke("system_fonts").then(fonts => {
    if (!box.isConnected || !Array.isArray(fonts) || !fonts.length) return;
    const choices = [...new Set([...(fonts.includes(cur.font) ? [] : [cur.font]), ...fonts])];
    fontSelect.replaceChildren(...choices.map(font => new Option(font, font)));
    draw();
    const warm = () => fontSelect.parentElement?.dispatchEvent(new CustomEvent("warm"));
    if (window.requestIdleCallback) window.requestIdleCallback(warm, { timeout: 1500 });
    else setTimeout(warm, 300);
  }).catch(() => {});
}

function subtitleLanguageName(language) {
  const code = String(language || "");
  if (!/^[a-z]{2,3}$/i.test(code)) return "";
  try { return new Intl.DisplayNames(["zh-CN"], {type:"language",fallback:"none"}).of(code) || code; }
  catch (_) { return code; }
}

const LOCAL_SUBTITLE_SHORT = {zh:"中",en:"英",ja:"日",ko:"韩",fr:"法",de:"德",ru:"俄",pt:"葡",es:"西",it:"意",ar:"阿",vi:"越",th:"泰"};
const LOCAL_SUBTITLE_PAIRS = {
  original: ["original"], chinese: ["zh"], english: ["en"],
  generate: ["zh","original"], originalchinese: ["original","zh"],
  englishoriginal: ["en","original"], originalenglish: ["original","en"],
  chineseenglish: ["zh","en"], englishchinese: ["en","zh"],
};
function localSubtitleTrackName(lang, source = "") {
  const code = lang === "original" ? source : lang;
  if (!subtitleLanguageName(code)) return "原声";
  return Object.hasOwn(LOCAL_SUBTITLE_SHORT, code) ? LOCAL_SUBTITLE_SHORT[code] + "文" : subtitleLanguageName(code);
}
function localSubtitleModeLabel(mode, language = "") {
  const pair = Object.hasOwn(LOCAL_SUBTITLE_PAIRS, mode) ? LOCAL_SUBTITLE_PAIRS[mode] : null;
  if (!pair) return "";
  const names = pair.map(code => localSubtitleTrackName(code, language));
  if (names.length === 1) return names[0] + "字幕";
  const codes = pair.map(code => code === "original" ? language : code);
  return codes.every(code => Object.hasOwn(LOCAL_SUBTITLE_SHORT, code))
    ? codes.map(code => LOCAL_SUBTITLE_SHORT[code]).join("") + "字幕" : names.join("＋") + "字幕";
}

function localSubtitleLanguageModes(language = "") {
  if (language === "zh") return ["original","english","originalenglish","englishoriginal"];
  if (!subtitleLanguageName(language)) return ["original","chinese","english","chineseenglish"];
  return ["chinese","original","generate","originalchinese"];
}

function subtitleAutoExportOption(input) {
  const label = document.createElement("label");
  label.className = "ctx-item subtitle-source-check";
  label.dataset.tipInMenu = "";
  label.dataset.tip = "字幕生成成功后导出带字幕视频，原视频不变";
  label.append(input, document.createTextNode("生成后导出视频"));
  return label;
}

function localSubtitleJobIsVideo(job) {
  return typeOfName(localSubtitleDisplayName(job)) === "video";
}

function openSubtitleLanguageMenu(control, canOriginal, canTranslate, run, localJob, proofread = false, forceTranscribe = false, autoExport = false) {
  closeCtx();
  const menu = ctxEl();
  menu.replaceChildren();
  menu.dataset.owner = "subtitle-language";
  menu.dataset.subtitleJob = localJob?.id || "";
  const sourceCheck = document.createElement("input");
  sourceCheck.type = "checkbox";
  sourceCheck.dataset.subtitleProofread = "";
  sourceCheck.disabled = !canTranslate;
  sourceCheck.checked = canTranslate && proofread;
  const audioCheck = document.createElement("input");
  audioCheck.type = "checkbox";
  audioCheck.dataset.subtitleForceTranscribe = "";
  audioCheck.checked = forceTranscribe;
  const exportCheck = document.createElement("input");
  exportCheck.type = "checkbox";
  exportCheck.dataset.subtitleAutoExport = "";
  exportCheck.checked = !!localJob?.canAutoExport && autoExport;
  const activate = mode => run(mode, sourceCheck.checked, audioCheck.checked, exportCheck.checked);
  const divide = () => {
    const divider = document.createElement("div");
    divider.className = "ctx-sep";
    divider.setAttribute("aria-hidden", "true");
    menu.append(divider);
  };
  if (localJob) {
    const language = subtitleLanguageName(localJob.language);
    const summary = document.createElement("div");
    summary.className = "ctx-item subtitle-menu-summary";
    summary.textContent = localJob.drawerBatch ? (language
      ? `${localJob.folderBatch} 集 · 原声：${language}` : `${localJob.folderBatch} 集 · 按原声逐集处理`)
      : localJob.folderBatch ? localJob.folderBatch + " 项" + (localJob.regenerate ? " · 重新生成会保留已有字幕" : " · 待生成") + (language ? " · 原声：" + language : "")
      : language ? `原声：${language}` : (localJob.detecting || localLanguageChecks.has(localJob.id)) ? "正在识别原声…" : "未识别到原声语言";
    menu.append(summary);
    divide();
  }
  const modes = localJob ? localSubtitleLanguageModes(localJob.language) : GENERATION_MODES;
  if (localJob?.folderBatch && !localJob.language) modes.push("generate", "originalchinese");
  for (const mode of modes) {
    if (mode === "original" && !canOriginal) continue;
    const dual = localJob ? !!LOCAL_SUBTITLE_PAIRS[mode]?.[1] : ["generate","englishoriginal","chineseenglish"].includes(mode);
    if (localJob ? dual && !menu.querySelector("[data-dual-subtitle]") : mode === "generate") divide();
    const option = document.createElement("button");
    option.type = "button";
    option.className = "ctx-item";
    if (dual) option.dataset.dualSubtitle = "";
    const enabled = mode === "original" || canTranslate;
    option.disabled = !enabled;
    if (enabled && !localJob) option.dataset.tip = SUBTITLE_ACTIONS[mode].hint;
    const label = localJob ? localSubtitleModeLabel(mode, localJob.language) : SUBTITLE_ACTIONS[mode].label;
    setMenuLabel(option, label + (enabled ? "" : "（需连接 AI）"), "i-subtitle-service");
    option.onclick = () => { closeCtx(); activate(mode); };
    menu.append(option);
  }
  if (localJob && !localJob.downloadTask && !localJob.folderBatch && (localJob.status !== "done" || !localJob.output)) {
    divide();
    const style = document.createElement("button");
    style.type = "button";
    style.className = "ctx-item";
    setMenuLabel(style, "字幕样式…", "i-gear");
    style.onclick = () => { closeCtx(); openLocalSubtitleStyle(localJob.task || localJob); };
    menu.append(style);
  }
  if (localJob) {
    if (localJob.regenerate) {
      const retry = document.createElement("button");
      retry.type = "button";
      retry.className = "ctx-item";
      setMenuLabel(retry, "沿用各自设置重新生成", "i-subtitle-service");
      retry.onclick = () => { closeCtx(); localJob.regenerate(exportCheck.checked); };
      menu.append(retry);
    }
    divide();
    const review = document.createElement("label");
    review.className = "ctx-item subtitle-source-check";
    review.dataset.tipInMenu = "";
    review.dataset.tip = canTranslate ? "用 AI 校对转写原文，再按所选组合生成字幕" : "先在设置中连接 AI 字幕服务";
    review.append(sourceCheck, document.createTextNode(canTranslate ? "AI 校对原文" : "AI 校对原文（需连接 AI）"));
    menu.append(review);
    const audio = document.createElement("label");
    audio.className = "ctx-item subtitle-source-check";
    audio.dataset.tipInMenu = "";
    audio.dataset.tip = "跳过已有字幕，用本机语音转写生成原文，再按所选组合翻译";
    audio.append(audioCheck, document.createTextNode("从音轨重新转写"));
    menu.append(audio);
    if (localJob.canAutoExport) menu.append(subtitleAutoExportOption(exportCheck));
    const customize = document.createElement("button");
    customize.type = "button";
    customize.className = "ctx-item";
    setMenuLabel(customize, "自定义组合…", "i-gear");
    customize.dataset.tipInMenu = "";
    customize.dataset.tip = "分别选择主字幕和副字幕的语言";
    customize.onclick = event => {
      event.stopPropagation();
      openLocalSubtitleCombo(control, localJob, canTranslate, activate, exportCheck);
      if (localJob.drawerId) ctxEl().dataset.subtitleDrawer = localJob.drawerId;
    };
    menu.append(customize);
  }
  showDrawerMenu(menu, control.getBoundingClientRect(), false);
}

function openLocalSubtitleCombo(control, job, canTranslate, run, exportCheck) {
  closeCtx();
  const menu = ctxEl();
  menu.replaceChildren();
  menu.dataset.owner = "subtitle-combination";
  const form = document.createElement("form");
  form.className = "subtitle-combo";
  const choices = ["original","zh","en"].filter(code => code !== job.language);
  let main = "original", secondary = "";
  const row = text => {
    const heading = document.createElement("span");
    heading.textContent = text;
    const buttons = document.createElement("div");
    buttons.className = "seg";
    buttons.setAttribute("role", "group");
    buttons.setAttribute("aria-label", text);
    form.append(heading, buttons);
    return buttons;
  };
  const mainRow = row("主字幕"), secondaryRow = row("副字幕");
  const submit = document.createElement("button");
  submit.type = "submit";
  submit.className = "primary sm";
  const selectedMode = () => Object.keys(LOCAL_SUBTITLE_PAIRS).find(mode => {
    const [first, second = ""] = LOCAL_SUBTITLE_PAIRS[mode];
    return first === main && second === secondary;
  });
  const refresh = () => {
    for (const [group, selection] of [[mainRow, main], [secondaryRow, secondary]]) {
      for (const button of group.children) {
        const code = button.dataset.lang, selected = code === selection;
        button.classList.toggle("on", selected);
        button.setAttribute("aria-pressed", String(selected));
        button.disabled = (!canTranslate && !!code && code !== "original") || (group === secondaryRow && code === main);
      }
    }
    submit.textContent = "生成" + localSubtitleModeLabel(selectedMode(), job.language);
  };
  const makeChoices = (group, codes, update) => {
    for (const code of codes) {
      const button = document.createElement("button");
      button.type = "button";
      button.dataset.lang = code;
      button.textContent = code ? localSubtitleTrackName(code, job.language) : "无";
      button.onclick = () => { update(code); refresh(); };
      group.append(button);
    }
  };
  makeChoices(mainRow, choices, code => { main = code; if (secondary === main) secondary = ""; });
  makeChoices(secondaryRow, ["", ...choices], code => { secondary = code; });
  if (job.canAutoExport) form.append(subtitleAutoExportOption(exportCheck));
  form.append(submit);
  form.onsubmit = event => {
    event.preventDefault();
    const mode = selectedMode();
    if (!mode || (!canTranslate && mode !== "original")) return;
    closeCtx();
    run(mode);
  };
  refresh();
  menu.append(form);
  showDrawerMenu(menu, control.getBoundingClientRect(), false);
}

function queueLocalSubtitleJobs(jobs, mode, proofread, batch = false, forceTranscribe = false, saveCopy = false, autoExport = false) {
  for (const job of jobs) {
    if (saveCopy && job.output) job.regeneration = {
      output:job.output, mode:job.mode, look:job.look, proofread:job.proofread, forceTranscribe:job.forceTranscribe,
      proofreadSkipped:localSubtitleProofreadCount(job) || undefined, proofreadDetails:job.proofreadDetails,
      reviewSkipped:localSubtitleReviewCount(job) || undefined, reviewKey:job.reviewKey,
    };
    job.mode = mode || job.mode || "original";
    job.batchMode = batch && mode ? mode : undefined;
    job.proofread = proofread ?? job.proofread;
    job.forceTranscribe = forceTranscribe ?? job.forceTranscribe;
    if (autoExport && localSubtitleJobIsVideo(job)) job.autoExport = true;
    else delete job.autoExport;
    delete job.fileRemovalError;
    job.status = "wait";
    job.detail = "";
  }
  saveLocalSubtitleTasks();
  void runLocalSubtitleQueue();
}

function normalizedBatchSubtitleMode(mode, language) {
  if (language !== "zh" && language !== "en") return mode;
  const tracks = [...new Set(LOCAL_SUBTITLE_PAIRS[mode].map(code => code === language ? "original" : code))];
  return Object.keys(LOCAL_SUBTITLE_PAIRS).find(key => LOCAL_SUBTITLE_PAIRS[key].join("-") === tracks.join("-")) || mode;
}

function openLocalSubtitleMenu(control, job, proofread = false, forceTranscribe = false, autoExport = false) {
  openSubtitleLanguageMenu(control, true, subtitleServiceStatus?.available === true,
    (mode, review, audio, exportVideo) => {
      if (!canQueueLocalSubtitle(job)) return;
      queueLocalSubtitleJobs([job], mode, review, false, audio, !!job.output, exportVideo);
    }, {...job, task:job, canAutoExport:localSubtitleJobIsVideo(job)}, proofread, forceTranscribe, autoExport);
}

const completedSubtitleLanguages = new Map();

function completedSubtitleAnchor(id, drawerId = "") {
  if (drawerId) {
    if (filesPanelId !== drawerId || !filesList.some(file => file.taskId === id && file.selected
        && file.status === "done" && !file.missing && file.fileState !== "offline")) return null;
    return $("files-list").querySelector(`[data-subtitle-action="choose-generate"][data-task-id="${cssEscape(id)}"]`);
  }
  if (state.view !== "done") return null;
  return $("task-list").querySelector(`.task[data-id="${cssEscape(id)}"] .task-subtitle-acts [data-subtitle-action="choose-generate"]`);
}

function completedSubtitleLanguageSignature(task) {
  return JSON.stringify([task.id, task.created, task.meta?.res?.size, task.meta?.res?.name, task.name]);
}

function readCompletedSubtitleLanguage(task) {
  const signature = completedSubtitleLanguageSignature(task);
  let record = completedSubtitleLanguages.get(task.id);
  if (record?.signature !== signature) {
    record = {signature, language: null, detecting: true};
    completedSubtitleLanguages.set(task.id, record);
    const sameRequest = record;
    record.result = invoke("detect_task_subtitle_language", {id:task.id}).then(language => {
      sameRequest.language = subtitleLanguageName(language) ? language : null;
    }).catch(() => {}).finally(() => {
      sameRequest.detecting = false;
      const menu = ctxEl();
      if (completedSubtitleLanguages.get(task.id) !== sameRequest || menu.hidden || menu.dataset.owner !== "subtitle-language"
          || menu.dataset.subtitleJob !== task.id) return;
      const current = findSubtitleTask(task.id);
      const ownerDrawer = menu.dataset.subtitleDrawer || "";
      const anchor = completedSubtitleAnchor(task.id, ownerDrawer);
      if (current && anchor)
        populateCompletedSubtitleMenu(anchor, current, sameRequest, !!menu.querySelector("[data-subtitle-proofread]")?.checked, ownerDrawer,
          !!menu.querySelector("[data-subtitle-force-transcribe]")?.checked,
          !!menu.querySelector("[data-subtitle-auto-export]")?.checked);
    });
  }
  return record;
}

function openCompletedSubtitleMenu(control, task, drawerId = "") {
  if (!canGenerateCompletedSubtitle(task, true) && !canGenerateCompletedSubtitle(task)) return;
  return populateCompletedSubtitleMenu(control, task, readCompletedSubtitleLanguage(task), false, drawerId);
}

function selectedDrawerSubtitleTasks(drawerId, ids) {
  if (!drawerId || filesPanelId !== drawerId) return [];
  const selected = new Set(ids);
  const files = filesList.filter(file => selected.has(file.taskId) && file.selected
    && file.status === "done" && !file.missing && file.fileState !== "offline");
  return drawerSubtitleTasks(files);
}

function openDrawerBatchSubtitleMenu(anchor, drawerId, ids) {
  return openCompletedBatchSubtitleMenu(anchor, () => selectedDrawerSubtitleTasks(drawerId, ids), drawerId);
}

function openCompletedBatchSubtitleMenu(anchor, readTasks, drawerId = "") {
  const tasks = readTasks().filter(task => canGenerateCompletedSubtitle(task, true));
  if (!tasks.length) return toast("所选分集没有可生成字幕的本地视频");
  const languages = new Set(tasks.map(task => {
    const record = completedSubtitleLanguages.get(task.id);
    return record?.signature === completedSubtitleLanguageSignature(task) ? record.language || "" : "";
  }));
  const language = languages.size === 1 ? [...languages][0] : "";
  const control = {getBoundingClientRect:() => anchor};
  openSubtitleLanguageMenu(control, true, subtitleServiceStatus?.available === true, async (mode, proofread, forceTranscribe, autoExport) => {
    const eligible = () => readTasks().filter(task => canGenerateCompletedSubtitle(task, mode === "original"));
    const initial = eligible();
    if (!initial.length) return toast("所选分集现在不可处理");
    const existing = initial.filter(hasExistingDownloadedSubtitle).length;
    if (existing && !(await askYes("批量生成字幕？", `${existing} 项已有字幕。遇到同名会另存，原字幕和原视频都保留。`, "生成字幕"))) return;
    await processSubtitleTasks(eligible(), mode, {prepare:async task => {
      // 按用户选中的任务 ID 逐集校验，关闭抽屉不撤销已经提交的批次。
      const current = findSubtitleTask(task.id);
      if (!current?.subtitleGenerateLocal || !isCompletedLocalSubtitleVideo(current) || isFetchingTaskSubtitles(current)) return null;
      const record = readCompletedSubtitleLanguage(current);
      await record.result;
      const latest = findSubtitleTask(task.id);
      if (!latest?.subtitleGenerateLocal || !isCompletedLocalSubtitleVideo(latest)
          || record.signature !== completedSubtitleLanguageSignature(latest)) return null;
      return {mode:normalizedBatchSubtitleMode(mode,record.language), proofread, sourceLanguage:record.language, forceTranscribe,
        ...(autoExport ? {autoExport:true} : {}),
        ...(hasExistingDownloadedSubtitle(latest) ? {saveCopy:true} : {})};
    }});
  }, {folderBatch:tasks.length, drawerBatch:!!drawerId, downloadTask:true, canAutoExport:true, drawerId, language});
  if (drawerId) ctxEl().dataset.subtitleDrawer = drawerId;
}

function populateCompletedSubtitleMenu(control, task, record, proofread = false, drawerId = "", forceTranscribe = false, autoExport = false) {
  const canOriginal = canGenerateCompletedSubtitle(task, true);
  const canTranslate = canGenerateCompletedSubtitle(task);
  if (!canOriginal && !canTranslate) return closeCtx();
  openSubtitleLanguageMenu(control, canOriginal, canTranslate, async (mode, review, audio, exportVideo) => {
    const current = findSubtitleTask(task.id);
    if (!canGenerateCompletedSubtitle(current, mode === "original")) return;
    if (hasExistingDownloadedSubtitle(current) && !(await askYes("重新生成字幕？", "遇到同名字幕会另存，原字幕和原视频都保留。", "重新生成"))) return;
    const latest = findSubtitleTask(task.id);
    if (latest && (!drawerId || filesPanelId === drawerId))
      return processSubtitleTasks([latest], mode, {proofread:review, sourceLanguage:record.language, forceTranscribe:audio,
        ...(exportVideo ? {autoExport:true} : {}),
        ...(hasExistingDownloadedSubtitle(latest) ? {saveCopy:true} : {})});
  }, {id:task.id, language:record.language, detecting:record.detecting, downloadTask:true, canAutoExport:true, drawerId},
    proofread, forceTranscribe, autoExport);
  if (drawerId) ctxEl().dataset.subtitleDrawer = drawerId;
}

function canQueueLocalSubtitle(job) {
  return !!job && ["ready","error","done"].includes(job.status) && canRemoveLocalSubtitle(job) && !localSubtitleSourceIssue(job);
}

function canStyleLocalSubtitle(job) {
  return canQueueLocalSubtitle(job) && job.status === "done" && !!job.output;
}

function canExportLocalSubtitle(job) {
  return canStyleLocalSubtitle(job) && typeOfName(localSubtitleDisplayName(job)) !== "audio";
}

function localSubtitleExportArgs(job) {
  return {id:job.id, media:job.video, subtitle:job.output, sourceLanguage:job.language || null};
}

function localSubtitleActionOptions(jobs, control, batch = jobs.length > 1) {
  if (batch && control) {
    const scopes = localSubtitleSiblingRows(jobs);
    jobs = [...scopes.get("").values()].flatMap(job => job.folder ? [...scopes.get(job.folder).values()] : [job]);
  }
  const pausable = jobs.filter(canPauseLocalSubtitle);
  const resumable = jobs.filter(canResumeLocalSubtitle);
  const ready = jobs.filter(job => canQueueLocalSubtitle(job) && !job.output);
  const redo = jobs.filter(job => canQueueLocalSubtitle(job) && job.output);
  const styled = jobs.filter(canStyleLocalSubtitle);
  const exported = jobs.filter(canExportLocalSubtitle);
  const entry = (label, icon, list, run, short) => list.length && [
    batch ? "批量" + label + "（" + list.length + " 项）" : (short || label), icon, run,
  ];
  return [
    entry("暂停生成", "i-pause", pausable, () => pauseLocalSubtitleJobs(pausable, batch)),
    entry("继续生成", "i-resume", resumable, () => resumeLocalSubtitleJobs(resumable, batch)),
    entry("调整字幕样式…", "i-gear", styled, () => openLocalSubtitleBatchStyle(styled), "字幕样式…"),
    entry("生成字幕…", "i-subtitle-service", ready, () => openLocalSubtitleSelectionGenerate(control, ready, false)),
    entry("重新生成字幕…", "i-subtitle-service", redo, () => openLocalSubtitleSelectionGenerate(control, redo, true)),
    entry("导出带字幕视频…", "i-film", exported, () => batch
      ? exportSelectedSubtitledVideos(exported, {local:true,unit:"项"}) : exportLocalSubtitleVideo(exported[0])),
  ].filter(Boolean);
}

function openLocalSubtitleActions(control, jobs) {
  // A refresh can replace a task-row control before its submenu is opened.
  const anchor = control.getBoundingClientRect();
  const options = localSubtitleActionOptions(jobs, {getBoundingClientRect:() => anchor}, true);
  if (!options.length) return toast("所选任务暂时没有可用的字幕操作");
  closeCtx();
  const menu = ctxEl();
  menu.replaceChildren();
  menu.dataset.owner = "local-subtitle-task";
  for (const args of options) appendTaskMenuItem(menu, ...args);
  showDrawerMenu(menu, anchor, false);
}

function openLocalSubtitleSelectionGenerate(control, selected, saveCopy) {
  const eligible = () => selected.filter(job => localSubtitleTasks.includes(job) && canQueueLocalSubtitle(job)
    && !!job.output === saveCopy);
  const tasks = eligible();
  if (!tasks.length) return toast("所选任务暂时不能生成字幕");
  const languages = new Set(tasks.map(job => job.language || ""));
  const canTranslate = subtitleServiceStatus?.available === true;
  const regenerate = !saveCopy ? false : autoExport => {
    const jobs = eligible().filter(job => canTranslate || !job.mode || job.mode === "original");
    if (!jobs.length) return toast("原字幕组合需要先连接 AI 服务");
    queueLocalSubtitleJobs(jobs, null, null, false, null, true, autoExport);
    if (jobs.length < tasks.length) toast("已跳过当前无法连接 AI 服务的字幕任务");
  };
  openSubtitleLanguageMenu(control, true, canTranslate, (mode, proofread, forceTranscribe, autoExport) => {
    const jobs = eligible();
    if (jobs.length) queueLocalSubtitleJobs(jobs, mode, proofread, true, forceTranscribe, saveCopy, autoExport);
  }, {folderBatch:tasks.length, language:languages.size === 1 ? tasks[0].language : "", regenerate,
    canAutoExport:tasks.some(localSubtitleJobIsVideo)});
}

const localSubtitleStyleRequests = new Map();

async function openLocalSubtitleBatchStyle(requested) {
  const jobs = requested.filter(job => localSubtitleTasks.includes(job) && canStyleLocalSubtitle(job));
  if (!jobs.length) return toast("所选任务没有可调整样式的字幕");
  const key = String(++localSubtitleStyleRequestId);
  const first = jobs[0];
  const request = {targets:jobs.map(job => ({job, media:job.video, path:job.output}))};
  localSubtitleStyleRequests.set(key, request);
  const label = await openDialog("substyle", {
    ids:jobs.map(job => job.id), names:jobs.map(localSubtitleDisplayName), cover:thumbs[first.id] || "",
    localSubtitle:{batchKey:key,look:first.look,
      bilingual:jobs.some(job => !!LOCAL_SUBTITLE_PAIRS[job.mode]?.[1]),
      languages:LOCAL_SUBTITLE_PAIRS[first.mode]?.map(lang => lang === "original" ? first.language : lang)},
  });
  if (!label) localSubtitleStyleRequests.delete(key);
  else request.label = label;
}
let localSubtitleStyleRequestId = 0;

async function applyLocalSubtitleBatchStyle({key, look}) {
  const request = localSubtitleStyleRequests.get(key);
  if (!request) return;
  localSubtitleStyleRequests.delete(key);
  const {targets} = request;
  const matches = ({job, media, path}) => localSubtitleTasks.includes(job) && job.video === media && job.output === path;
  const pending = targets.filter(target => matches(target) && canStyleLocalSubtitle(target.job));
  if (!pending.length) return toast("原任务已变更，没有更新字幕样式");
  pending.forEach(({job}) => localSubtitleStyling.add(job.id));
  if (state.view === "local-subtitle") renderLocalSubtitleTasks();
  let updated = 0, failed = 0;
  let skipped = targets.length - pending.length;
  let firstError = "";
  try {
    for (const target of pending) {
      if (!matches(target) || localSubtitleSourceIssue(target.job)) { skipped++; continue; }
      try {
        const output = await invoke("style_local_subtitle", {media:target.media, path:target.path, look});
        if (!output) throw Error("未返回字幕文件");
        if (!matches(target)) { skipped++; continue; }
        Object.assign(target.job, {output,look,nextLook:look});
        updated++;
      } catch (error) {
        failed++;
        if (!firstError) firstError = (error?.message || String(error)).slice(0, 160);
      }
    }
  } finally {
    pending.forEach(({job}) => localSubtitleStyling.delete(job.id));
    saveLocalSubtitleTasks();
  }
  toast([updated + " 项字幕样式已更新", skipped ? "跳过 " + skipped + " 项" : "",
    failed ? failed + " 项未更新：" + firstError : ""].filter(Boolean).join("，"));
}

function openLocalSubtitleStyle(job) {
  const name = job.video.split(/[\\/]/).pop();
  const configureOnly = job.status !== "done" || !job.output;
  void openDialog("substyle", {ids:[],names:[name],localSubtitle:{
    id:job.id,video:job.video,output:job.output,
    look:configureOnly ? job.nextLook : job.look,configureOnly,
    bilingual:configureOnly || !!LOCAL_SUBTITLE_PAIRS[job.mode]?.[1],
    languages: configureOnly ? null : LOCAL_SUBTITLE_PAIRS[job.mode]?.map(lang => lang === "original" ? job.language : lang),
  }});
}

const LOCAL_SUBTITLE_TASKS_KEY = "sd.localSubtitleTasks";
const LOCAL_SUBTITLE_FILTER_KEY = "sd.localSubtitleFilter";
const LOCAL_SUBTITLE_SORT_KEY = "sd.localSubtitleSort";
const LOCAL_SUBTITLE_ORDER_KEY = "sd.localSubtitleOrder";
const LOCAL_SUBTITLE_STATES = { ready: "待生成", wait: "排队中", running: "正在生成",
  paused: "已暂停", pausing: "正在暂停", stopping: "正在停止", done: "已完成", error: "出错" };
const LOCAL_SUBTITLE_DEFAULT_SORT = { key: "status", dir: 1 };
const LOCAL_SUBTITLE_STATUS_ORDER = { running: 0, pausing: 0, stopping: 0, wait: 1, paused: 2, ready: 3, error: 4, done: 5 };
const LOCAL_SUBTITLE_SORTS = [
  { key: "manual", label: "手动排序", dir: 1 },
  { key: "time", label: "添加时间", dir: -1 },
  { key: "name", label: "名称", dir: 1 },
  { key: "status", label: "状态", dir: 1 },
];
const localSubtitleTasks = [];
const localSubtitleFilters = { statuses: new Set(), modes: new Set() };
let localSubtitleSort = LOCAL_SUBTITLE_DEFAULT_SORT;
let localSubtitleOrder = new Map();
let localSubtitleQuery = "";
let localSubtitlePicking = false;
// One shared queue, with space for one clip to use the local lane while another uses online AI.
let localSubtitleInFlight = 2;
let localSubtitleCapacityRequested = false;
const activeLocalSubtitles = new Map();
let localLanguageQueue = Promise.resolve();
const localLanguagePending = new Map();
const localSubtitleExpandedGroups = new Set();
const localLanguageChecks = new Set();
const localSubtitleSourceInfo = new Map();
const localSubtitleSourceChecked = new Map();
const localSubtitleArtwork = new Map();
let localSubtitleSourceCheck = false;
const LOCAL_SUBTITLE_ROW_SELECTOR = "[data-local-subtitle-row]";
let localSubtitleSelection = new Set();
let localSubtitleAnchor = null;
let localSubtitlePointer = null;
let restoringLocalSubtitleFocus = false;
let localSubtitleRowDragging = false;
let localSubtitleBoxSelecting = false;
let localSubtitleRenderDeferred = false;
let removingLocalSubtitleGroup = false;
const localSubtitleCoverRequests = new Map();
let localSubtitleCoverPending = false;
const localSubtitleExports = new Map();
const localSubtitleStyling = new Set();
const localSubtitleDeleting = new Set();
try {
  const filters = JSON.parse(localStorage.getItem(LOCAL_SUBTITLE_FILTER_KEY) || "{}");
  localSubtitleFilters.statuses = new Set(filters.statuses || []);
  localSubtitleFilters.modes = new Set(filters.modes || []);
  const sort = JSON.parse(localStorage.getItem(LOCAL_SUBTITLE_SORT_KEY) || "null");
  if (sort && LOCAL_SUBTITLE_SORTS.some(option => option.key === sort.key) && Math.abs(sort.dir) === 1) localSubtitleSort = sort;
} catch (_) {}
try {
  const order = new Map(JSON.parse(localStorage.getItem(LOCAL_SUBTITLE_ORDER_KEY) || "[]"));
  localSubtitleOrder = new Map([...order].filter(([scope, keys]) => typeof scope === "string" &&
    Array.isArray(keys) && keys.every(key => typeof key === "string")));
} catch (_) {}
try {
  const saved = JSON.parse(localStorage.getItem(LOCAL_SUBTITLE_TASKS_KEY) || "[]");
  if (Array.isArray(saved)) for (const job of saved) {
    if (typeof job?.id !== "string" || typeof job.video !== "string") continue;
    if (["pausing","stopping"].includes(job.status)) {
      job.status = "paused";
      job.detail = "上次处理已停止，继续时会重新处理本集。";
    } else if (job.status === "running" || job.status === "wait") {
      if (job.regeneration) restoreLocalSubtitleGeneration(job, "上次重新生成未完成，原字幕已保留。");
      else {
        job.status = "error";
        job.detail = "上次生成未完成，可重新生成。";
      }
    }
    localSubtitleTasks.push(job);
  }
} catch (_) {}

function renderLocalSubtitleBadge() {
  const badge = $("c-local-subtitle");
  if (!badge) return;
  let running = 0, waiting = 0, exporting = 0, waitingExport = 0;
  for (const job of localSubtitleTasks) {
    if (localSubtitleExports.has(job.id)) {
      if (localSubtitleStageWaiting(localSubtitleExports.get(job.id))) waitingExport++;
      else exporting++;
    } else if (job.status === "wait") waiting++;
    else if (job.status === "running") {
      if (localSubtitleStageWaiting(job.detail)) waiting++;
      else running++;
    }
  }
  const total = running + waiting + exporting + waitingExport;
  badge.hidden = !total;
  badge.textContent = total ? String(total) : "";
  if (total) badge.dataset.tip = [running ? "生成中 " + running + " 项" : "",
    waiting ? "排队 " + waiting + " 项" : "",
    exporting ? "导出中 " + exporting + " 项" : "",
    waitingExport ? "待导出 " + waitingExport + " 项" : ""].filter(Boolean).join(" · ");
  else delete badge.dataset.tip;
}

function saveLocalSubtitleTasks() {
  renderLocalSubtitleBadge();
  try { localStorage.setItem(LOCAL_SUBTITLE_TASKS_KEY, JSON.stringify(localSubtitleTasks)); } catch (_) {}
  if (state.view === "local-subtitle") {
    if (!$("filter-pop").hidden) renderFilterPop();
    renderLocalSubtitleTasks();
  }
}

function localSubtitleSearchHit(job) {
  const query = localSubtitleQuery.trim().toLowerCase();
  return !query || [job.video, job.output].some(path => typeof path === "string" && path.toLowerCase().includes(query));
}

function localSubtitleProofreadCount(job) {
  return job.proofreadSkipped || Number(/(\d+) 条未完成原文校对/.exec(job.detail || "")?.[1]) || 0;
}

const localSubtitleReviewing = new Set();

function localSubtitleReviewCount(job) {
  return Number(job.reviewSkipped) || Number(/(\d+) 条未完成复审/.exec(job.detail || "")?.[1]) || 0;
}

function localSubtitleCompletedDetail(job) {
  return (job.detail || "").replace(/(?:，\s*)?\d+ 条未完成复审，已保留初译/, "").trim();
}

function discardLocalSubtitleReview(key, output) {
  if (key && output && invoke) void invoke("discard_local_subtitle_review",{key,output}).catch(()=>{});
}

async function showLocalSubtitleReview(job) {
  if (!localSubtitleReviewCount(job)) return;
  const reasons = {
    request:"未收到可用的模型回复", replyFormat:"回复格式或条目编号无法核对",
    duplicateNumber:"模型重复提交了同一条编号", wrongField:"缺少需要修正的译文，或回复字段不符",
    emptyTranslation:"模型返回了空译文", subtitleFormat:"译文含字幕控制符或时间轴标记",
    untranslated:"译文仍与外语原文相同，疑似漏译",
    untranslatedChinese:"中文译文仍与外语原文相同，疑似漏译",
    untranslatedEnglish:"英文译文仍与外语原文相同，疑似漏译",
    fileChanged:"字幕位置或文字与原记录不符，未覆盖文件",
  };
  const content=document.createElement("div");
  content.className="subtitle-proofread-details";
  const status=document.createElement("p");
  status.setAttribute("role","status");
  const body=document.createElement("div");
  content.append(status,body);
  let rows=[];
  let message="";
  let editing=null;
  const render=()=>{
    body.replaceChildren();
    const count=localSubtitleReviewCount(job);
    const summary=document.createElement("p");
    summary.textContent=count ? "字幕已生成，"+count+" 条仍沿用初译。" : "没有待处理的条目。";
    body.append(summary);
    if (!rows.length && count && !message) {
      const note=document.createElement("p");
      note.textContent=job.reviewKey ? "未找到本机明细。" : "这次任务没有保存逐条记录，无法定位或只重试这几句。";
      body.append(note);
    }
    const addRetry=(label,number,container)=>{
      const b=document.createElement("button");
      b.className="ghost";
      b.type="button";
      b.textContent=label;
      b.disabled=localSubtitleReviewing.has(job.id);
      b.addEventListener("click",()=>void retry(number));
      container.append(b);
    };
    const canRetry=!!job.reviewKey && !!job.output && job.status==="done" && canRemoveLocalSubtitle(job);
    if (rows.length && canRetry && !editing) addRetry(rows.length>24?"重试前 24 条":"重试未通过的句子",null,body);
    if (rows.length) {
      const list=document.createElement("ul");
      for (const cue of rows) {
        const entry=document.createElement("li");
        const time=document.createElement("strong");
        time.textContent=subtitleProofreadTime(cue.startMs) + " · 第 " + cue.number + " 条";
        entry.append(time);
        for (const value of [
          "原文："+cue.source,
          ...(cue.zh?["中文初译："+cue.zh]:[]),
          ...(cue.en?["英文初译："+cue.en]:[]),
          "未通过原因："+(reasons[cue.reason] || "这条未通过校验"),
        ]) {
          const line=document.createElement("div");
          line.textContent=value;
          entry.append(line);
        }
        if (editing?.number===cue.number) {
          const form=document.createElement("form");
          form.className="subtitle-review-edit";
          const busy=localSubtitleReviewing.has(job.id);
          const field=(name,key)=>{
            const label=document.createElement("label");
            label.textContent=name;
            const input=document.createElement("input");
            input.className="field";
            input.type="text";
            input.required=true;
            input.value=editing[key];
            input.disabled=busy;
            input.addEventListener("input",()=>{ editing[key]=input.value; });
            label.append(input);
            form.append(label);
          };
          if (editing.zh!==null) field("中文译文","zh");
          if (editing.en!==null) field("英文译文","en");
          const actions=document.createElement("div");
          actions.className="subtitle-review-actions";
          const save=document.createElement("button");
          save.type="submit";
          save.className="ghost";
          save.textContent=busy?"正在保存…":"保存校正";
          save.disabled=busy;
          const cancel=document.createElement("button");
          cancel.type="button";
          cancel.className="ghost";
          cancel.textContent="取消";
          cancel.disabled=busy;
          cancel.addEventListener("click",()=>{editing=null;message="";render();});
          actions.append(save,cancel);
          form.append(actions);
          form.addEventListener("submit",event=>{
            event.preventDefault();
            event.stopPropagation();
            void apply("edit_local_subtitle_review",{...editing},true);
          });
          entry.append(form);
        } else if (canRetry && !editing && cue.reason!=="fileChanged") {
          const actions=document.createElement("div");
          actions.className="subtitle-review-actions";
          addRetry("重试这句",cue.number,actions);
          const edit=document.createElement("button");
          edit.type="button";
          edit.className="ghost";
          edit.textContent="编辑这句";
          edit.addEventListener("click",()=>{
            editing={number:cue.number,zh:cue.zh || null,en:cue.en || null};
            message="";
            render();
            body.querySelector(".subtitle-review-edit input")?.focus({preventScroll:true});
          });
          actions.append(edit);
          entry.append(actions);
        }
        list.append(entry);
      }
      body.append(list);
    }
    status.textContent=localSubtitleReviewing.has(job.id) ? (editing?"正在保存校正…":"正在复审所选句子…") : message;
  };
  const retry=number=>apply("retry_local_subtitle_review",{number},false);
  const apply=async(command,fields,manual)=>{
    if (!job.reviewKey || !job.output || !canRemoveLocalSubtitle(job)) return;
    const key=job.reviewKey, output=job.output;
    localSubtitleReviewing.add(job.id);
    message="";
    render();
    try {
      const result=await invoke(command,{key,output,...fields});
      rows=Array.isArray(result.rows)?result.rows:[];
      job.reviewSkipped=rows.length;
      job.reviewKey=result.key || undefined;
      job.detail=localSubtitleCompletedDetail(job);
      if (manual) {
        editing=null;
        message="已保存校正。";
      } else message=result.passed ? "本次有 "+result.passed+" 条通过复审。" : "本次没有通过的条目，已保留初译。";
      saveLocalSubtitleTasks();
    } catch (error) { message=String(error?.message || error); }
    finally {
      localSubtitleReviewing.delete(job.id);
      render();
    }
  };
  if (job.reviewKey && job.output) {
    try { rows=await invoke("local_subtitle_review_details",{key:job.reviewKey,output:job.output}) || []; }
    catch (error) { message=String(error?.message || error); }
  }
  render();
  await askChoice({title:"译文复审详情",scrollContent:content,buttons:[{label:"关闭",value:true,primary:true}]});
  $("local-subtitle-tasks").querySelector('[data-subtitle-job="' + cssEscape(job.id) + '"] [data-local-subtitle="review-details"]')
    ?.focus({preventScroll:true});
}

function subtitleProofreadTime(time) {
  const seconds = Math.floor(time / 1000);
  return [Math.floor(seconds / 3600), Math.floor(seconds / 60) % 60, seconds % 60]
    .map(value => String(value).padStart(2, "0")).join(":") + "." + String(time % 1000).padStart(3, "0");
}

async function showLocalSubtitleProofread(job) {
  const count = localSubtitleProofreadCount(job);
  if (!count) return;
  const reasons = {
    noResponse: "未收到可用的模型回复",
    invalidReply: "模型回复格式或条目编号不符",
    unmatchedSource: "模型建议无法对应到唯一的原文片段",
    rejectedEdit: "模型建议超出原文校对范围",
  };
  const content = document.createElement("div");
  content.className = "subtitle-proofread-details";
  const note = document.createElement("p");
  note.textContent = "字幕已生成。" + count + " 条沿用了原文，未完成 AI 校对。这些条目不一定有错。";
  content.append(note);
  const reviewCount=localSubtitleReviewCount(job);
  if (reviewCount) {
    const other = document.createElement("button");
    other.className = "ghost";
    other.type = "button";
    other.textContent = "复审详情";
    other.addEventListener("click",()=>closeChoice?.("translation"));
    content.append(other);
  }
  const details = Array.isArray(job.proofreadDetails) ? job.proofreadDetails : [];
  if (details.length) {
    const list = document.createElement("ul");
    for (const row of details) {
      const item = document.createElement("li");
      const time = document.createElement("strong");
      const cue = row.first === row.last ? "第 " + row.first + " 条" : "第 " + row.first + "–" + row.last + " 条";
      time.textContent = subtitleProofreadTime(row.startMs) + " – " + subtitleProofreadTime(row.endMs);
      item.append(time, document.createElement("br"), cue + " · " + (Object.hasOwn(reasons, row.reason) ? reasons[row.reason] : "未完成校对"));
      list.append(item);
    }
    content.append(list);
  } else {
    const legacy = document.createElement("p");
    legacy.textContent = "旧版任务只记录了条数，无法还原具体时间点或跳过原因。";
    content.append(legacy);
  }
  const choice=await askChoice({ title: "原文校对详情", scrollContent: content, buttons: [{label:"关闭", value:true, primary:true}] });
  if (choice==="translation") return showLocalSubtitleReview(job);
  const row = $("local-subtitle-tasks").querySelector('[data-subtitle-job="' + cssEscape(job.id) + '"]');
  row?.querySelector('[data-local-subtitle="proofread-details"]')?.focus({preventScroll:true});
}

function localSubtitleStageWaiting(message) {
  return /^(?:等待|可用内存不足，等待)/.test(message || "");
}

function localSubtitleProgress(message) {
  const match = /(?:^|\s)(\d{1,3})%/.exec(message || "");
  if (match && +match[1] <= 100) return +match[1];
  const cues = /\s(\d+)\/(\d+)\s*条/.exec(message || "");
  return cues && +cues[2] > 0 && +cues[1] <= +cues[2] ? Math.floor(100 * +cues[1] / +cues[2]) : null;
}

function localSubtitleFilterHit(job, countGroup, countValue) {
  return Object.entries({ statuses: job.status, modes: job.mode || "unset" }).every(([group, value]) => {
    if (group === countGroup) return countValue === null || value === countValue;
    const selected = localSubtitleFilters[group];
    return !selected.size || selected.has(value);
  });
}

function localSubtitleSourceState(job) {
  const checked = localSubtitleSourceInfo.get(job.id);
  return checked?.path === job.video ? checked.state : "";
}

function localSubtitleSourceIssue(job) {
  const status = localSubtitleSourceState(job);
  return status === "missing" ? "源文件找不到，可能已改名或移动"
    : status === "unavailable" ? "暂时无法访问源文件，请检查磁盘或网络" : "";
}

function resetLocalSubtitleCover(id) {
  localSubtitleCoverRequests.delete(id);
  delete thumbs[id];
}

function refreshLocalSubtitleSources() {
  localSubtitleSourceChecked.clear();
  if (state.view === "local-subtitle") loadLocalSubtitleSizes();
}

window.addEventListener("focus", refreshLocalSubtitleSources);

function loadLocalSubtitleSizes() {
  if (localSubtitleSourceCheck || state.view !== "local-subtitle") return;
  const jobs = localSubtitleTasks.filter(job => localSubtitleSourceChecked.get(job.id) !== job.video)
    .slice(0, 32).map(job => ({job,path:job.video}));
  if (!jobs.length) return;
  localSubtitleSourceCheck = true;
  for (const {job,path} of jobs) localSubtitleSourceChecked.set(job.id, path);
  let changed = false;
  invoke("local_subtitle_sources", {paths:jobs.map(item => item.path)}).then(results => {
    jobs.forEach(({job,path}, index) => {
      const result = results?.[index];
      if (!result || !localSubtitleTasks.includes(job) || job.video !== path) return;
      const previous = localSubtitleSourceInfo.get(job.id);
      const status = result.state;
      const next = {path,state:status,stamp:result.stamp};
      if (!previous || previous.path !== next.path || previous.state !== status || previous.stamp !== next.stamp) {
        localSubtitleSourceInfo.set(job.id, next);
        if (previous || status !== "available") resetLocalSubtitleCover(job.id);
        changed = true;
      }
      if (status === "available" && Number.isSafeInteger(result.sizeBytes) && job.sizeBytes !== result.sizeBytes) {
        job.sizeBytes = result.sizeBytes;
        changed = true;
      }
      if (status === "missing" && job.status === "wait") {
        job.status = "ready";
        delete job.batchMode;
        job.detail = "";
        changed = true;
      }
    });
  }).catch(() => {
    // A command or permission failure does not mean the files disappeared.
  }).finally(() => {
    localSubtitleSourceCheck = false;
    if (changed) {
      saveLocalSubtitleTasks();
      runLocalSubtitleQueue();
    }
    loadLocalSubtitleSizes();
  });
}

function localSubtitleMembers(folder) {
  return localSubtitleTasks.filter(job => job.folder === folder);
}

const localSubtitleNameOrder = new Intl.Collator("zh-CN", {numeric:true, sensitivity:"base"});
const localSubtitleGroupKey = folder => "group:" + folder;
const localSubtitleJobKey = id => "job:" + id;

function visibleLocalSubtitleRows() {
  return [...$("local-subtitle-tasks").querySelectorAll(LOCAL_SUBTITLE_ROW_SELECTOR)];
}

function focusLocalSubtitleElement(element) {
  if (!element) return;
  restoringLocalSubtitleFocus = true;
  try { element.focus({preventScroll:true}); } finally { restoringLocalSubtitleFocus = false; }
}

function syncLocalSubtitleSelection() {
  const rows = visibleLocalSubtitleRows();
  const visible = new Set(rows.map(row => row.dataset.localSubtitleRow));
  localSubtitleSelection = new Set([...localSubtitleSelection].filter(key => visible.has(key)));
  if (!visible.has(localSubtitleAnchor)) localSubtitleAnchor = [...localSubtitleSelection].at(-1) ?? null;
  const count = localSubtitleSelection.size;
  if (state.view === "local-subtitle") setTaskSelectionCount(count);
  const picked = count > 1 ? localSubtitleJobsForKeys(localSubtitleSelection) : [];
  const pausable = picked.filter(canPauseLocalSubtitle).length;
  const resumable = picked.filter(canResumeLocalSubtitle).length;
  const actions = [
    ['[data-local-subtitle="remove"], [data-local-subtitle="group-remove"]', "移除所选", count],
    ['[data-local-subtitle="pause"]', "暂停所选", pausable],
    ['[data-local-subtitle="resume"]', "继续生成所选", resumable],
  ];
  for (const row of rows) {
    const on = localSubtitleSelection.has(row.dataset.localSubtitleRow);
    row.classList.toggle("sel", on);
    for (const [selector, verb, affected] of actions) {
      const button = row.querySelector(selector);
      if (!button) continue;
      const one = button.dataset.oneTip ??= button.dataset.tip;
      const label = on && count > 1 && affected ? verb + "（" + affected + " 项）" : one;
      button.dataset.tip = label;
      button.setAttribute("aria-label", label);
    }
  }
}

function selectLocalSubtitleRow(row, opts = {}) {
  const key = row?.dataset.localSubtitleRow ?? null;
  localSubtitleSelection = key
    ? selectIds(localSubtitleSelection, visibleLocalSubtitleRows().map(r => r.dataset.localSubtitleRow), localSubtitleAnchor, key, opts)
    : new Set();
  if (!key || !opts.range || !localSubtitleAnchor) localSubtitleAnchor = key;
  syncLocalSubtitleSelection();
  if (opts.focus) focusLocalSubtitleElement(row);
}

function selectAllVisibleLocalSubtitleRows() {
  const rows = visibleLocalSubtitleRows();
  if (!rows.length) return false;
  localSubtitleSelection = new Set(rows.map(row => row.dataset.localSubtitleRow));
  const focused = document.activeElement?.closest?.(LOCAL_SUBTITLE_ROW_SELECTOR)?.dataset.localSubtitleRow;
  localSubtitleAnchor = localSubtitleSelection.has(focused) ? focused : rows[0].dataset.localSubtitleRow;
  syncLocalSubtitleSelection();
  return true;
}

const localSubtitleDisplayName = job => job.video.split(/[\\/]/).pop();

function localSubtitleStatusRank(job) {
  const status = job.status === "running" && localSubtitleStageWaiting(job.detail) ? "wait" : job.status;
  return LOCAL_SUBTITLE_STATUS_ORDER[status] ?? 5;
}

function localSubtitleSiblingRows(jobs, pref = localSubtitleSort, manualOrder = localSubtitleOrder) {
  const sorted = jobs.slice().sort(comparer({ time: job => job.created || Number(job.id.split("-")[2]) || 0,
    name: localSubtitleDisplayName, status: localSubtitleStatusRank },
    pref.key === "manual" ? { key: "time", dir: -1 } : pref));
  const scopes = new Map([["", new Map()]]);
  for (const job of sorted) {
    const key = localSubtitleJobKey(job.id);
    if (!job.folder) {
      scopes.get("").set(key, job);
      continue;
    }
    if (!scopes.has(job.folder)) {
      scopes.set(job.folder, new Map());
      scopes.get("").set(localSubtitleGroupKey(job.folder), job);
    }
    scopes.get(job.folder).set(key, job);
  }
  for (const [scope, rows] of scopes) {
    // 顶层排序不改变合集内的剧集顺序；手动拖拽指定的顺序另行应用。
    if (!scope && pref.key !== "status") continue;
    const order = sortEpisodeSlots([...rows],
      ([, job]) => (scope || !job.folder) ? localSubtitleDisplayName(job) : "",
      ([, job]) => scope ? null : localSubtitleStatusRank(job));
    scopes.set(scope, new Map(order));
  }
  if (pref.key === "manual") for (const [scope, rows] of scopes) {
    const rank = new Map((manualOrder.get(scope) || []).map((key, i) => [key, i]));
    scopes.set(scope, new Map([...rows].sort(([a], [b]) => (rank.get(a) ?? -1) - (rank.get(b) ?? -1))));
  }
  return scopes;
}

function reorderLocalSubtitleSiblings(full, before, after) {
  if (before.every((key, i) => key === after[i])) return null;
  const visible = new Set(before);
  if (full.filter(key => visible.has(key)).length !== before.length) return null;
  let i = 0;
  return full.map(key => visible.has(key) ? after[i++] : key);
}

function commitLocalSubtitleOrder(scope, before, after) {
  if (before.every((key, i) => key === after[i])) return;
  const scopes = localSubtitleSiblingRows(localSubtitleTasks);
  const next = reorderLocalSubtitleSiblings([...(scopes.get(scope)?.keys() || [])], before, after);
  if (!next) return;
  // 只记这次拖拽所在的列表，避免冻结其它合集的自动集序。
  localSubtitleOrder.set(scope, next);
  localSubtitleSort = {key:"manual", dir:1};
  try {
    localStorage.setItem(LOCAL_SUBTITLE_ORDER_KEY, JSON.stringify([...localSubtitleOrder]));
    localStorage.setItem(LOCAL_SUBTITLE_SORT_KEY, JSON.stringify(localSubtitleSort));
  } catch (_) {}
  syncSortIcon();
}

// WebView2 uses pointer gestures because native file drops are owned by Tauri.
$("local-subtitle-tasks").addEventListener("pointerdown", event => {
  if (event.button !== 0 || event.pointerType === "touch" || event.isPrimary === false ||
      event.ctrlKey || event.metaKey || event.shiftKey || event.altKey || localSubtitleRowDragging ||
      event.target.closest("button, a, input, textarea, select, [contenteditable]")) return;
  const row = event.target.closest(LOCAL_SUBTITLE_ROW_SELECTOR);
  if (!row) return;
  const list = $("local-subtitle-tasks");
  const scroller = list.closest(".scroll");
  const childScope = row.closest(".subtitle-group-items");
  const folder = childScope?.parentElement.dataset.subtitleGroup || "";
  const byBlock = block => block.matches(LOCAL_SUBTITLE_ROW_SELECTOR) ? block : block.firstElementChild;
  const rows = [...(childScope || list).children].map(byBlock).filter(r => r?.matches(LOCAL_SUBTITLE_ROW_SELECTOR));
  const keyOf = r => r.dataset.localSubtitleRow;
  const blockOf = r => r.parentElement.matches("[data-subtitle-group]") ? r.parentElement : r;
  const moved = localSubtitleSelection.has(keyOf(row)) ? rows.filter(r => localSubtitleSelection.has(keyOf(r))) : [row];
  const rest = rows.filter(r => !moved.includes(r));
  if (!rest.length) return;

  const pointer = event.pointerId, startY = event.clientY;
  let lastX = event.clientX, lastY = startY, target = null;
  let ghost, marker, origin, timer, userSelect;
  const update = () => {
    ghost.style.top = `${origin + lastY - startY}px`;
    const pane = scroller.getBoundingClientRect();
    const zone = childScope?.getBoundingClientRect() || pane;
    const hit = childScope && document.elementFromPoint(lastX, lastY)?.closest(LOCAL_SUBTITLE_ROW_SELECTOR);
    const inScope = state.view === "local-subtitle" && row.isConnected &&
      (!hit || childScope.contains(hit)) && (lastX >= pane.left && lastX <= pane.right) && (lastY >= pane.top && lastY <= pane.bottom) &&
      (!childScope || (lastY >= zone.top - 16 && lastY <= zone.bottom + 16));
    target = null;
    marker.hidden = true;
    if (!inScope) return;
    const bounds = rest.map(r => blockOf(r).getBoundingClientRect());
    const to = bounds.findIndex(r => lastY < (r.top + r.bottom) / 2);
    target = to < 0 ? rest.length : to;
    const at = target < rest.length ? bounds[target] : bounds.at(-1);
    const line = (target < rest.length ? at.top : at.bottom) + (target < rest.length ? -3 : 3);
    if (line < pane.top || line > pane.bottom) return;
    marker.hidden = false;
    Object.assign(marker.style, {left:`${at.left}px`,top:`${line}px`,width:`${at.width}px`});
  };
  const move = ev => {
    if (ev.pointerId !== pointer) return;
    lastX = ev.clientX; lastY = ev.clientY;
    if (!ghost && Math.abs(lastY - startY) < 5) return;
    if (!ghost) {
      if (!row.isConnected || state.view !== "local-subtitle") { finish(false); return; }
      localSubtitleRowDragging = true;
      closeCtx();
      hideTip();
      userSelect = document.body.style.userSelect;
      document.body.style.userSelect = "none";
      const {left, top, width, height} = row.getBoundingClientRect();
      origin = top - Math.max(0, moved.slice(0, DRAG_MAX_CARDS).indexOf(row)) * (height + 4);
      ghost = createTaskDragStack(moved, {left,top:origin,width}, 4);
      marker = document.createElement("div");
      marker.className = "local-subtitle-drop-marker";
      document.body.append(marker);
      for (const source of moved) blockOf(source).classList.add("local-subtitle-drag-source");
      timer = setInterval(() => {
        const pane = scroller.getBoundingClientRect();
        if (lastY >= pane.top && lastY < pane.top + 34) scroller.scrollTop -= 8;
        else if (lastY <= pane.bottom && lastY > pane.bottom - 34) scroller.scrollTop += 8;
        else return;
        update();
      }, 16);
    }
    update();
  };
  const finish = commit => {
    removeEventListener("pointermove", move);
    removeEventListener("pointerup", up);
    removeEventListener("pointercancel", cancel);
    removeEventListener("blur", blur);
    removeEventListener("keydown", keydown);
    if (!ghost) return;
    clearInterval(timer);
    ghost.remove();
    marker.remove();
    for (const source of moved) blockOf(source).classList.remove("local-subtitle-drag-source");
    document.body.style.userSelect = userSelect;
    localSubtitleRowDragging = false;
    if (state.view !== "local-subtitle") return;
    if (commit && target !== null) {
      const ordered = rest.map(keyOf);
      ordered.splice(target, 0, ...moved.map(keyOf));
      commitLocalSubtitleOrder(folder, rows.map(keyOf), ordered);
    }
    renderLocalSubtitleTasks();
  };
  const up = ev => {
    if (ev.pointerId !== pointer) return;
    if (ghost) {
      lastX = ev.clientX; lastY = ev.clientY;
      update();
      suppressDragClick();
    }
    finish(true);
  };
  const cancel = ev => { if (ev.pointerId === pointer) finish(false); };
  const blur = () => finish(false);
  const keydown = ev => {
    if (ev.key !== "Escape") return;
    if (ghost) ev.preventDefault();
    finish(false);
  };
  addEventListener("pointermove", move);
  addEventListener("pointerup", up);
  addEventListener("pointercancel", cancel);
  addEventListener("blur", blur);
  addEventListener("keydown", keydown);
});

function localSubtitleCoverMembers(members) {
  return members.filter(job => typeOfName(job.video) === "video" && !localSubtitleSourceIssue(job))
    .sort((a,b) => localSubtitleNameOrder.compare(a.video,b.video));
}

function localSubtitleGroupThumb(folder, name, members) {
  const art = localSubtitleArtwork.get(folder)?.src;
  if (art) return coverHtml(art);
  const id = "local-subtitle-folder:" + folder;
  const collectionFiles = localSubtitleCoverMembers(members).map(job => ({taskId:job.id}));
  return taskThumbHtml({id,collectionFiles,kind:"合集"}, name);
}

function updateLocalSubtitleGroupThumb(list, folder) {
  if (!folder || state.view !== "local-subtitle") return;
  const thumb = list.querySelector(`[data-subtitle-group="${cssEscape(folder)}"] > article .thumb`);
  if (!thumb) return;
  const name = folder.split(/[\\/]/).filter(Boolean).pop() || folder;
  thumb.outerHTML = localSubtitleGroupThumb(folder, name, localSubtitleMembers(folder));
}

function loadLocalSubtitleCover() {
  if (localSubtitleCoverPending || state.view !== "local-subtitle") return;
  const list = $("local-subtitle-tasks");
  const visible = [...list.querySelectorAll("[data-subtitle-group]")].map(row => row.dataset.subtitleGroup);
  const folderArt = visible.find(folder => !localSubtitleArtwork.has(folder));
  if (folderArt) {
    const entry = {src:""};
    localSubtitleArtwork.set(folderArt, entry);
    localSubtitleCoverPending = true;
    invoke("local_subtitle_group_artwork", {folder:folderArt}).then(src => {
      if (!src || localSubtitleArtwork.get(folderArt) !== entry || !localSubtitleMembers(folderArt).length) return;
      entry.src = src;
      updateLocalSubtitleGroupThumb(list, folderArt);
    }).catch(() => {}).finally(() => {
      localSubtitleCoverPending = false;
      loadLocalSubtitleCover();
    });
    return;
  }
  const needGroupCover = new Set(visible.filter(folder => !localSubtitleArtwork.get(folder)?.src
    && !localSubtitleCoverMembers(localSubtitleMembers(folder)).some(job => thumbs[job.id])));
  const candidates = localSubtitleCoverMembers(localSubtitleTasks);
  const canRequest = item => localSubtitleCoverRequests.get(item.id) !== item.video;
  const job = candidates.find(item => canRequest(item) && needGroupCover.has(item.folder))
    || candidates.find(item => canRequest(item) && list.querySelector(`[data-subtitle-job="${cssEscape(item.id)}"]`));
  if (!job) return;
  const path = job.video;
  localSubtitleCoverRequests.set(job.id, path);
  localSubtitleCoverPending = true;
  invoke("local_subtitle_cover", {path}).then(src => {
    if (!src || !localSubtitleTasks.includes(job) || job.video !== path
        || localSubtitleCoverRequests.get(job.id) !== path || localSubtitleSourceIssue(job)) return;
    thumbs[job.id] = src;
    const thumb = list.querySelector(`[data-subtitle-job="${cssEscape(job.id)}"] .thumb`);
    if (thumb) thumb.outerHTML = coverHtml(src);
    updateLocalSubtitleGroupThumb(list, job.folder);
  }).catch(() => {}).finally(() => {
    localSubtitleCoverPending = false;
    loadLocalSubtitleCover();
  });
}

function localSubtitleGroupStats(members, exports) {
  const done = members.filter(job => job.status === "done").length;
  const failed = members.filter(job => job.status === "error").length;
  const unavailable = members.filter(job => localSubtitleSourceIssue(job)).length;
  const waiting = members.filter(job => job.status === "wait" || (job.status === "running" && localSubtitleStageWaiting(job.detail))).length;
  const paused = members.filter(job => job.status === "paused").length;
  const stopping = members.filter(job => ["pausing","stopping"].includes(job.status)).length;
  const running = members.filter(job => job.status === "running" && !localSubtitleStageWaiting(job.detail));
  const partial = running.reduce((total, job) => total + Math.min(99, localSubtitleProgress(job.detail) || 0) / 100, 0);
  const percent = 100 * (done + partial) / members.length;
  const exporting = exports ? members.map(job => exports.get(job.id)).filter(Boolean) : [];
  const encoding = exporting.filter(message => !localSubtitleStageWaiting(message)).length;
  const status = running.length ? "正在生成" : stopping ? "正在停止" : encoding ? "正在导出"
    : exporting.length ? "等待导出" : waiting ? "排队中" : paused ? "已暂停"
    : unavailable ? "有源文件不可用" : failed ? "有失败项" : done === members.length ? "已完成" : "待生成";
  const summary = (!exporting.length && running.length === 1 && running[0].detail)
    || `已完成 ${done}/${members.length}${running.length > 1 ? " · " + running.length + " 项处理中" : ""}${failed ? " · " + failed + " 项失败" : ""}`;
  const detail = summary + (paused ? " · " + paused + " 项已暂停" : "")
    + (unavailable ? " · " + unavailable + " 个源文件不可用" : "")
    + (exporting.length ? " · " + exporting.length + " 项待完成导出" : "");
  return { status, detail, percent, running: running.length + encoding, failed, unavailable };
}

function handleLocalSubtitleGroupAction(control, action) {
  const folder = control.closest("[data-subtitle-group]")?.dataset.subtitleGroup;
  if (!folder) return;
  if (action === "group-action") {
    const key = localSubtitleGroupKey(folder);
    const keys = localSubtitleSelection.has(key) ? localSubtitleSelection : new Set([key]);
    return openLocalSubtitleActions(control, localSubtitleJobsForKeys(keys));
  }
  if (action === "group-remove") { void removeLocalSubtitleGroup(folder); return; }
  if (action === "group-resume") return resumeLocalSubtitleJobs(localSubtitleMembers(folder), true);
  if (localSubtitleExpandedGroups.has(folder)) localSubtitleExpandedGroups.delete(folder);
  else localSubtitleExpandedGroups.add(folder);
  renderLocalSubtitleTasks();
  const toggled = $("local-subtitle-tasks").querySelector(`[data-subtitle-group="${cssEscape(folder)}"] [data-local-subtitle="group-expand"]`);
  focusLocalSubtitleElement(toggled);
}

function renderLocalSubtitleGroup(folder, visible, renderRow, button) {
  const members = localSubtitleTasks.filter(job => job.folder === folder);
  const name = folder.split(/[\\/]/).filter(Boolean).pop() || folder;
  const stats = localSubtitleGroupStats(members, localSubtitleExports);
  const expanded = localSubtitleExpandedGroups.has(folder);
  const expandLabel = expanded ? "收起合集" : "展开合集";
  const open = `<button class="circle sm subtitle-group-expand" type="button" data-local-subtitle="group-expand"
      aria-expanded="${expanded}" aria-label="${expandLabel}" data-tip="${expandLabel}"><svg class="ic" aria-hidden="true"><use href="#i-chev"/></svg></button>`;
  const actions = localSubtitleActionOptions(visible, null, true).length
    ? button("group-action", "合集批量操作…", "i-subtitle-service", true) : "";
  const resumable = members.filter(canResumeLocalSubtitle).length;
  const resume = resumable ? button("group-resume", "继续合集（" + resumable + " 项）", "i-resume") : "";
  const remove = members.some(canRemoveLocalSubtitleRecord)
    ? button("group-remove", "移除合集任务记录", "i-x") : "";
  const key = localSubtitleGroupKey(folder);
  return `<section class="subtitle-group" data-subtitle-group="${escapeHtml(folder)}">
    <article class="task${(stats.failed || stats.unavailable) && !stats.running ? " err" : ""}" tabindex="0" data-local-subtitle-row="${escapeHtml(key)}">
      ${localSubtitleGroupThumb(folder, name, members)}
      <div class="task-body"><div class="task-name" data-tip="${escapeHtml(folder)}">${escapeHtml(name)}</div>
        <div class="task-meta"><span class="kind">合集</span><span class="res">${members.length} 个视频</span>${visible.length < members.length ? `<span class="res">当前显示 ${visible.length} 个</span>` : ""}</div></div>
      <div class="task-tail"><div class="task-acts">${resume}${actions}${remove}${open}</div>
        <div class="task-right"><div class="main-val"${stats.running ? ' data-mode="spin"' : ""}>${taskStatusHtml(stats.status, !!stats.running)}</div>
          <div class="sub-val subtitle-group-detail" data-tip="${escapeHtml(stats.detail)}">${escapeHtml(stats.detail)}</div></div></div>
      <div class="bar"><i style="width:${stats.percent}%"></i></div>
    </article>
    ${expanded ? `<div class="subtitle-group-items">${visible.map(renderRow).join("")}</div>` : ""}
  </section>`;
}

function renderLocalSubtitleTasks() {
  if (localSubtitleRowDragging || localSubtitleBoxSelecting) {
    localSubtitleRenderDeferred = true;
    return;
  }
  localSubtitleRenderDeferred = false;
  loadLocalSubtitleSizes();
  const list = $("local-subtitle-tasks");
  const focused = document.activeElement?.closest?.("[data-local-subtitle-row]");
  const restoreKey = focused && list.contains(focused) ? focused.dataset.localSubtitleRow : "";
  const restoreAction = restoreKey && document.activeElement.dataset.localSubtitle;
  const matches = localSubtitleTasks.filter(job => localSubtitleSearchHit(job) && localSubtitleFilterHit(job));
  list.closest(".scroll").classList.toggle("scroll-empty", !matches.length);
  setSearchCount(localSubtitleQuery.trim() ? matches.length : null);
  $("new-btn").disabled = localSubtitlePicking;
  if (!localSubtitleTasks.length) {
    list.innerHTML = `<div class="empty subtitle-setup-empty"><span class="glyph subtitle-glyph" aria-hidden="true"><svg class="ic"><use href="#i-ai-subtitles"/></svg></span>
      <button type="button" class="link subtitle-model-link" id="open-subtitle-service-settings" data-local-subtitle="settings" data-tip-side="above" data-tip="AI 校对与翻译支持本机 Ollama、llama.cpp，也可连接 DeepSeek、通义千问、OpenAI、Claude 等服务。在设置中选择模型，按需填写 API Key。">配置模型<span class="subtitle-model-chevron" aria-hidden="true"></span></button>
      <button class="primary" type="button" data-local-subtitle="pick" data-tip="选择本地音视频，生成原声字幕或用 AI 翻译"${localSubtitlePicking ? " disabled" : ""}>
      <svg class="ic" aria-hidden="true"><use href="#i-plus"/></svg>选择音视频</button><span class="subtitle-drop-hint">也可拖入音视频，或拖入文件夹创建字幕合集</span></div>`;
    syncLocalSubtitleSelection();
    return;
  }
  if (!matches.length) {
    list.innerHTML = `<div class="empty"><b>${localSubtitleQuery.trim() ? "没有匹配的字幕任务" : "没有符合筛选条件的字幕任务"}</b></div>`;
    syncLocalSubtitleSelection();
    return;
  }
  const button = (action, label, icon, menu = false) => `<button class="circle sm" type="button" data-local-subtitle="${action}"
      aria-label="${label}" data-tip="${label}"${menu ? ' aria-haspopup="menu"' : ""}><svg class="ic" aria-hidden="true"><use href="#${icon}"/></svg></button>`;
  const renderRow = job => {
    const name = localSubtitleDisplayName(job);
    const exporting = localSubtitleExports.has(job.id);
    const recycling = localSubtitleDeleting.has(job.id);
    const styling = localSubtitleStyling.has(job.id);
    const running = job.status === "running" || exporting || recycling || styling;
    const complete = job.status === "done";
    const failed = job.status === "error";
    const mode = localSubtitleModeLabel(job.mode, job.language);
    const size = Number.isSafeInteger(job.sizeBytes) && job.sizeBytes >= 0 ? bytes(job.sizeBytes) : "";
    const modeChip = mode ? complete && job.output && !exporting
      ? `<span class="task-subtitles subtitle-controls"><button class="subs clickable" type="button" data-local-subtitle="style" data-tip="调整字幕样式" aria-label="${escapeHtml(mode)}：调整样式">${escapeHtml(mode)}</button></span>`
      : `<span class="res">${escapeHtml(mode)}</span>` : "";
    const time = fmtTime(job.created || Number(job.id.split("-")[2]));
    const kind = typeOfName(name) === "audio" ? "本地音频" : "本地视频";
    const language = subtitleLanguageName(job.language);
    const sourceIssue = localSubtitleSourceIssue(job);
    const detail = recycling ? "正在移入回收站…" : styling ? "正在应用字幕样式…" : exporting ? localSubtitleExports.get(job.id)
      : job.fileRemovalError ? (sourceIssue ? sourceIssue + " · " : "") + job.fileRemovalError : (sourceIssue || (complete ? localSubtitleCompletedDetail(job) : job.detail));
    const percent = localSubtitleProgress(detail);
    const stageWaiting = running && !recycling && localSubtitleStageWaiting(detail);
    const working = running && !stageWaiting;
    const status = recycling ? "正在回收" : styling ? "正在改样式" : stageWaiting ? "等待中" : exporting ? "正在导出" : sourceIssue && !running ? "源文件不可用" : LOCAL_SUBTITLE_STATES[job.status] || LOCAL_SUBTITLE_STATES.ready;
    const generate = canQueueLocalSubtitle(job) ? button("generate", complete && job.output ? "重新生成字幕…" : "生成字幕…", "i-subtitle-service", true) : "";
    const pause = canPauseLocalSubtitle(job) ? button("pause", "暂停生成", "i-pause") : "";
    const resume = canResumeLocalSubtitle(job) ? button("resume", "继续生成", "i-resume") : "";
    const relink = !running && sourceIssue ? button("relink", "重新定位源文件", "i-link") : "";
    const reveal = (complete && job.output) || job.previousOutput ? button("reveal", job.output ? "查看字幕文件" : "查看原字幕文件", "i-folder") : "";
    const exportVideo = complete && job.output && !exporting && !sourceIssue && kind === "本地视频"
      ? button("export", "导出带字幕视频", "i-film") : "";
    const remove = canRemoveLocalSubtitleRecord(job)
      ? button("remove", running ? "停止并移除任务记录" : "移除字幕任务记录", "i-x") : "";
    const showProofread = complete && !running && !sourceIssue && !/^(?:上次)?重新生成未完成/.test(detail || "") && localSubtitleProofreadCount(job);
    const showReview = complete && !running && !sourceIssue && localSubtitleReviewCount(job);
    const key = localSubtitleJobKey(job.id);
    return `<article class="task${failed || sourceIssue ? " err" : ""}" tabindex="0" data-local-subtitle-row="${escapeHtml(key)}" data-subtitle-job="${escapeHtml(job.id)}">
      ${thumbHtml(job.id, name, kind, "#i-play")}
      <div class="task-body">
        <div class="task-name" data-tip="${escapeHtml(job.video)}">${escapeHtml(name)}</div>
        <div class="task-meta"><span class="kind">${kind}</span>${size ? `<span class="sz" data-tip="文件大小">${size}</span>` : ""}${time ? `<span class="tm" data-tip="任务创建时间">${time}</span>` : ""}${language ? `<span class="res">原声：${escapeHtml(language)}</span>` : localLanguageChecks.has(job.id) ? '<span class="res">正在识别原声…</span>' : ""}${modeChip}</div>
      </div>
      <div class="task-tail"><div class="task-acts">${relink}${generate}${pause}${resume}${exportVideo}${reveal}${remove}</div>
        <div class="task-right"><div class="main-val"${working ? ' data-mode="spin"' : ""}>${taskStatusHtml(status, working)}</div>
          ${showProofread ? '<button class="sub-val subtitle-proofread-link" type="button" data-local-subtitle="proofread-details" data-tip="字幕已生成，查看沿用原文的字幕时间点和原因">校对详情</button>'
            : showReview ? '<button class="sub-val subtitle-proofread-link" type="button" data-local-subtitle="review-details">复审详情</button>'
            : `<div class="sub-val" data-tip="${escapeHtml(detail || "")}"${running ? ' role="status"' : ""}>${escapeHtml(detail || "")}</div>`}
        </div>
      </div>
      <div class="bar${working && percent === null ? " indet" : ""}"><i${working && percent === null ? "" : ` style="width:${working ? percent : complete && !stageWaiting ? 100 : 0}%"`}></i></div>
    </article>`;
  };
  const scopes = localSubtitleSiblingRows(matches);
  list.innerHTML = [...scopes.get("").values()].map(job => job.folder
    ? renderLocalSubtitleGroup(job.folder, [...scopes.get(job.folder).values()], renderRow, button) : renderRow(job)).join("");
  syncLocalSubtitleSelection();
  if (restoreKey) {
    const sameRow = list.querySelector(`[data-local-subtitle-row="${cssEscape(restoreKey)}"]`);
    if (sameRow) {
      focusLocalSubtitleElement(restoreAction ? sameRow.querySelector(`[data-local-subtitle="${cssEscape(restoreAction)}"]`) || sameRow : sameRow);
    }
  }
  loadLocalSubtitleCover();
}

async function pickLocalSubtitleVideo() {
  if (localSubtitlePicking) return;
  localSubtitlePicking = true;
  renderLocalSubtitleTasks();
  try {
    const video = await invoke("pick_subtitle_video");
    if (video) importLocalSubtitleFiles([video]);
  } catch (error) {
    toast(String(error));
  } finally {
    localSubtitlePicking = false;
    if (state.view === "local-subtitle") {
      $("new-btn").disabled = false;
      const pick = $("local-subtitle-tasks").querySelector('[data-local-subtitle="pick"]');
      if (pick) pick.disabled = false;
    }
  }
}

async function importLocalSubtitleFolders(paths) {
  const close = toast("正在识别文件夹里的视频…");
  try {
    const folders = await invoke("scan_local_subtitle_folders", { paths });
    close();
    const notes = [];
    for (const {folder, videos, warning} of folders) {
      const name = folder.split(/[\\/]/).filter(Boolean).pop() || folder;
      if (warning) notes.push(name + "：" + warning);
      if (!videos.length) {
        if (!warning) notes.push(name + "：没有可识别的视频");
        continue;
      }
      const fileName = video => localSubtitleDisplayName({video});
      const ordered = sortEpisodeSlots(videos.slice().sort((a, b) =>
        localSubtitleNameOrder.compare(fileName(a), fileName(b))), fileName);
      if (!importLocalSubtitleFiles(ordered, folder)) notes.push(name + "：这些视频已在任务列表");
    }
    if (notes.length) toast(notes.join("；"));
  } catch (error) {
    close();
    toast(String(error));
  }
}

function checkLocalSubtitleLanguage(job) {
  if (job.language || localLanguageChecks.has(job.id) || job.status === "running") return;
  const path = job.video;
  localLanguageChecks.add(job.id);
  const current = () => localSubtitleTasks.includes(job) && job.video === path && localLanguagePending.get(job.id) === queued;
  const queued = localLanguageQueue.then(async () => {
    try {
      if (!current() || job.status === "running") return;
      const language = await invoke("detect_local_subtitle_language", {path});
      if (current() && !job.language) job.language = language;
    } catch (_) {
      if (current() && !job.language) job.language = null;
    } finally {
      if (localLanguagePending.get(job.id) !== queued) return;
      localLanguageChecks.delete(job.id);
      localLanguagePending.delete(job.id);
      if (!localSubtitleTasks.includes(job)) return;
      const menu = ctxEl();
      const showing = menu.dataset.owner === "subtitle-language" && menu.dataset.subtitleJob === job.id && !menu.hidden;
      const proofread = showing && !!menu.querySelector("[data-subtitle-proofread]")?.checked;
      const forceTranscribe = showing && !!menu.querySelector("[data-subtitle-force-transcribe]")?.checked;
      const autoExport = showing && !!menu.querySelector("[data-subtitle-auto-export]")?.checked;
      saveLocalSubtitleTasks();
      if (showing && state.view === "local-subtitle") {
        const control = $("local-subtitle-tasks").querySelector(`[data-subtitle-job="${cssEscape(job.id)}"] [data-local-subtitle="generate"]`);
        if (control) openLocalSubtitleMenu(control, job, proofread, forceTranscribe, autoExport);
      }
      runLocalSubtitleQueue();
    }
  });
  localLanguageQueue = queued;
  localLanguagePending.set(job.id, queued);
}

function importLocalSubtitleFiles(paths, folder = "") {
  const normalize = value => value.replace(/\\/g, "/").toLowerCase();
  let first = null;
  for (const video of paths) {
    let job = localSubtitleTasks.find(item => normalize(item.video) === normalize(video));
    if (!job) {
      const created = Date.now();
      job = {id:`local-sub-${created}-${Math.random().toString(36).slice(2, 8)}`,video,status:"ready",created,folder};
      localSubtitleTasks.unshift(job);
    }
    if (folder && job.folder !== folder) continue;
    first ||= job;
    checkLocalSubtitleLanguage(job);
  }
  if (!first) return false;
  if (state.view === "local-subtitle") {
    if (!localSubtitleSearchHit(first)) {
      localSubtitleQuery = "";
      $("search").value = "";
      $("search-clear").hidden = true;
    }
    if (!localSubtitleFilterHit(first)) {
      if (!localSubtitleFilters.statuses.has(first.status)) localSubtitleFilters.statuses.clear();
      if (!localSubtitleFilters.modes.has(first.mode || "unset")) localSubtitleFilters.modes.clear();
    }
    syncFilterBtn();
  }
  saveLocalSubtitleTasks();
  const row = $("local-subtitle-tasks").querySelector(folder
    ? `[data-subtitle-group="${cssEscape(folder)}"] > article`
    : `[data-subtitle-job="${cssEscape(first.id)}"]`);
  row?.scrollIntoView({block:"nearest"});
  row?.querySelector(folder ? '[data-local-subtitle="group-generate"]' : '[data-local-subtitle="generate"]')?.focus({preventScroll:true});
  return true;
}

let localSubtitlePendingOrder = [];

function runLocalSubtitleQueue() {
  if (!localSubtitleCapacityRequested) {
    localSubtitleCapacityRequested = true;
    void invoke("local_subtitle_capacity").then(limit => {
      if (Number.isSafeInteger(limit) && limit >= 2) {
        localSubtitleInFlight = limit;
        runLocalSubtitleQueue();
      }
    }).catch(() => {});
  }
  if (activeLocalSubtitles.size >= localSubtitleInFlight) return;
  const eligible = localSubtitleTasks.filter(item => item.status === "wait" &&
    !localSubtitleSourceIssue(item) && !localSubtitleDeleting.has(item.id)).reverse();
  const eligibleSet = new Set(eligible);
  const pending = localSubtitlePendingOrder.filter(job => eligibleSet.has(job));
  const pendingSet = new Set(pending);
  // Keep the positions assigned on earlier passes; otherwise each completed job
  // would let more episodes from its collection jump ahead of unrelated jobs.
  let i = 0;
  const ordered = eligible.map(job => pendingSet.has(job) ? pending[i++] : job);
  // 只重排各合集占据的位置，让无关单任务保持自己的队列槽位。
  const scopes = localSubtitleSiblingRows(ordered);
  const groupQueues = new Map([...scopes].filter(([folder]) => folder)
    .map(([folder, siblings]) => [folder, siblings.values()]));
  localSubtitlePendingOrder = ordered.map(job => job.folder ? groupQueues.get(job.folder).next().value : job);
  while (activeLocalSubtitles.size < localSubtitleInFlight) {
    const waitingFolders = new Set();
    const index = localSubtitlePendingOrder.findIndex(job => {
      if (localLanguagePending.has(job.id)) {
        if (job.folder) waitingFolders.add(job.folder);
        return false;
      }
      return !waitingFolders.has(job.folder);
    });
    if (index < 0) return;
    const [job] = localSubtitlePendingOrder.splice(index, 1);
    job.status = "running";
    const run = {job, token:null, intent:null, prepared:null, stop:null, promise:null};
    activeLocalSubtitles.set(job.id, run);
    run.prepared = Promise.resolve(invoke("prepare_local_subtitle_run")).then(token => {
      if (!Number.isInteger(token) || token < 1) throw Error("无法初始化字幕任务");
      return run.token = token;
    });
    run.promise = runLocalSubtitleJob(run);
  }
}

function restoreLocalSubtitleGeneration(job, detail) {
  Object.assign(job, job.regeneration, {status:"done",detail});
  delete job.regeneration;
  delete job.batchMode;
  delete job.autoExport;
}

async function runLocalSubtitleJob(run) {
  const {job} = run;
  let autoExport = false;
  try {
    if (job.batchMode) job.mode = normalizedBatchSubtitleMode(job.batchMode, job.language);
    delete job.batchMode;
    const message = SUBTITLE_ACTIONS[job.mode] || SUBTITLE_ACTIONS.generate;
    job.detail = message.pending;
    delete job.proofreadSkipped;
    delete job.proofreadDetails;
    saveLocalSubtitleTasks();
    const look = job.nextLook || job.regeneration?.look || defaultSubLook() || {...SUB_LOOK_DEFAULT};
    const token = await run.prepared;
    if (run.intent) {
      await run.stop;
      job.status = "paused";
      job.detail = "已停止，继续时会重新处理本集。";
      return;
    }
    const result = await invoke("generate_local_subtitle", {
      id: job.id, runToken: token, path: job.video, action: job.mode, look, sourceLanguage: job.language || null, proofread: !!job.proofread,
      forceTranscribe: !!job.forceTranscribe,
      ...(job.regeneration ? {saveCopy:true} : {}),
    });
    const oldOutput=job.output, oldReview=job.reviewKey;
    job.output = result.path;
    if (oldReview && oldReview!==result.reviewKey) discardLocalSubtitleReview(oldReview,oldOutput);
    job.reviewSkipped=Number(result.reviewSkipped) || undefined;
    job.reviewKey=result.reviewKey || undefined;
    if (typeof result.sourceLanguage === "string" && result.sourceLanguage) job.language = result.sourceLanguage;
    job.look = look;
    job.status = "done";
    const notes = [];
    if (result.proofreadSkipped > 0) {
      job.proofreadSkipped = result.proofreadSkipped;
      job.proofreadDetails = result.proofreadDetails;
      notes.push("部分原文未经校对，已保留");
    }
    job.detail = [message.done, ...notes].join("，");
    autoExport = job.autoExport === true && !run.intent;
    delete job.autoExport;
    delete job.regeneration;
  } catch (error) {
    const message = error?.message || String(error);
    if (run.intent && await run.stop) {
      job.status = "paused";
      job.detail = "已停止，继续时会重新处理本集。";
    } else if (job.regeneration) restoreLocalSubtitleGeneration(job, "重新生成未完成，已保留原字幕：" + message);
    else { job.status = "error"; job.detail = message; delete job.autoExport; }
    if (state.view === "local-subtitle") {
      localSubtitleSourceChecked.delete(job.id);
      loadLocalSubtitleSizes();
    }
  } finally {
    if (activeLocalSubtitles.get(job.id) === run) activeLocalSubtitles.delete(job.id);
    // Reserve the export before refreshing the badge; this is a new stage of the same task.
    if (autoExport) void exportLocalSubtitleVideo(job, true);
    saveLocalSubtitleTasks();
    runLocalSubtitleQueue();
  }
}

window.__TAURI__?.event?.listen("local-subtitle-progress", ({payload}) => {
  const run = activeLocalSubtitles.get(payload?.id);
  if (!run || run.token !== payload.runToken || run.job.status !== "running" || typeof payload.message !== "string") return;
  const {job} = run;
  const changedWaiting = localSubtitleStageWaiting(job.detail) !== localSubtitleStageWaiting(payload.message);
  job.detail = payload.message;
  if (changedWaiting) renderLocalSubtitleBadge();
  if (changedWaiting && state.view === "local-subtitle" && localSubtitleSort.key === "status") {
    return renderLocalSubtitleTasks();
  }
  updateLocalSubtitleProgress(job.id, payload.message);
});

function updateLocalSubtitleProgress(id, message) {
  const list = $("local-subtitle-tasks");
  const folder = localSubtitleTasks.find(job => job.id === id)?.folder;
  if (folder) {
    const group = list.querySelector(`[data-subtitle-group="${cssEscape(folder)}"] > article`);
    if (group) {
      const stats = localSubtitleGroupStats(localSubtitleTasks.filter(job => job.folder === folder), localSubtitleExports);
      updateTaskStatus(group.querySelector(".main-val"), stats.status, !!stats.running);
      const detail = group.querySelector(".subtitle-group-detail");
      detail.textContent = stats.detail;
      detail.dataset.tip = stats.detail;
      group.querySelector(".bar i").style.width = `${stats.percent}%`;
    }
  }
  const row = list.querySelector(`[data-subtitle-job="${cssEscape(id)}"]`);
  const label = row?.querySelector(".sub-val");
  if (label) {
    label.textContent = message;
    label.dataset.tip = message;
  }
  const bar = row?.querySelector(".bar");
  if (bar) {
    const waiting = localSubtitleStageWaiting(message);
    const exporting = localSubtitleExports.has(id);
    updateTaskStatus(row.querySelector(".main-val"), waiting ? "等待中" : exporting ? "正在导出" : "正在生成", !waiting);
    const percent = waiting ? 0 : localSubtitleProgress(message);
    bar.classList.toggle("indet", percent === null);
    bar.firstElementChild.style.width = percent === null ? "" : `${percent}%`;
  }
}

function updateLocalSubtitleExport(id, message) {
  if (!localSubtitleExports.has(id) || typeof message !== "string") return;
  const changedWaiting = localSubtitleStageWaiting(localSubtitleExports.get(id)) !== localSubtitleStageWaiting(message);
  localSubtitleExports.set(id, message);
  if (changedWaiting) renderLocalSubtitleBadge();
  if (state.view === "local-subtitle") updateLocalSubtitleProgress(id, message);
}

window.__TAURI__?.event?.listen("local-subtitle-export-progress", ({payload}) => {
  if (payload) updateLocalSubtitleExport(payload.id, payload.message);
});

async function exportLocalSubtitleVideo(job, automatic = false) {
  if (!canExportLocalSubtitle(job)) return;
  const running = startSubtitleVideoExport(job, {local:true});
  const close = automatic ? () => {} : toast("已加入视频导出队列");
  const result = await running;
  close();
  showSubtitleVideoExportResult(result, automatic);
}

function canPauseLocalSubtitle(job) {
  return job.status === "wait" || (job.status === "running" && !!activeLocalSubtitles.get(job.id));
}

function canResumeLocalSubtitle(job) {
  return job.status === "paused" && !activeLocalSubtitles.has(job.id) && !localSubtitleSourceIssue(job);
}

function stopLocalSubtitleRun(run, remove = false) {
  if (run.intent) return run.stop;
  const {job} = run;
  run.intent = remove ? "remove" : "pause";
  job.status = remove ? "stopping" : "pausing";
  const remote = /AI|翻译|校对|复审/.test(job.detail || "");
  job.detail = remote ? "等待当前 AI 请求结束，不会继续发下一批…" : "正在停止当前处理…";
  run.stop = run.prepared.then(token => invoke("cancel_local_subtitle_run", {token})).catch(error => {
    if (activeLocalSubtitles.get(job.id) === run) {
      run.intent = null;
      job.status = "running";
      job.detail = "未能停止，任务仍在处理";
      saveLocalSubtitleTasks();
      toast(String(error));
    }
    return false;
  });
  return run.stop;
}

async function pauseLocalSubtitleJobs(jobs, batch = jobs.length > 1) {
  const active = [];
  let paused = 0;
  for (const job of new Set(jobs)) {
    if (!canPauseLocalSubtitle(job)) continue;
    if (job.status === "wait") {
      job.status = "paused";
      job.detail = "已暂停，尚未开始处理。";
      paused++;
    } else {
      active.push(activeLocalSubtitles.get(job.id));
    }
  }
  for (const run of active) void stopLocalSubtitleRun(run);
  saveLocalSubtitleTasks();
  runLocalSubtitleQueue();
  const total = paused + active.length;
  if (!batch || !total) return;
  if (active.length) {
    toast("正在暂停 " + total + " 项…");
    const stopped = await Promise.all(active.map(async run => {
      if (!await run.stop) return false;
      await run.promise;
      return run.job.status === "paused";
    }));
    paused += stopped.filter(Boolean).length;
  }
  const missed = total - paused;
  toast(paused ? "已暂停 " + paused + " 项" + (missed ? "，" + missed + " 项未暂停" : "")
    : missed + " 项未暂停");
}

function resumeLocalSubtitleJobs(jobs, announce = false) {
  let resumed = 0;
  for (const job of jobs) {
    if (!canResumeLocalSubtitle(job)) continue;
    job.status = "wait";
    job.detail = "";
    resumed++;
  }
  if (!resumed) return;
  saveLocalSubtitleTasks();
  runLocalSubtitleQueue();
  if (announce) toast("已继续 " + resumed + " 项");
}

function canRemoveLocalSubtitle(job) {
  return !["running","pausing","stopping"].includes(job.status) && !activeLocalSubtitles.has(job.id)
    && !localSubtitleExports.has(job.id) && !localSubtitleStyling.has(job.id)
    && !localSubtitleReviewing.has(job.id) && !localSubtitleDeleting.has(job.id);
}

function canRemoveLocalSubtitleRecord(job) {
  return canRemoveLocalSubtitle(job) || (job.status === "running" && activeLocalSubtitles.has(job.id));
}

function removeLocalSubtitleRecords(jobs) {
  const list = $("local-subtitle-tasks");
  const rows = visibleLocalSubtitleRows();
  const focused = document.activeElement?.closest?.(LOCAL_SUBTITLE_ROW_SELECTOR);
  const index = rows.findIndex(row => row === focused || (!focused && row.dataset.localSubtitleRow === localSubtitleAnchor));
  const folders = new Set();
  const requested = new Set(jobs);
  const removed = new Set(localSubtitleTasks.filter(job => requested.has(job) && canRemoveLocalSubtitle(job)));
  if (!removed.size) return;
  const removedOrderKeys = new Set();
  for (const job of removed) {
    if (job.folder) folders.add(job.folder);
    discardLocalSubtitleReview(job.reviewKey,job.output);
    resetLocalSubtitleCover(job.id);
    localSubtitleSourceInfo.delete(job.id);
    localSubtitleSourceChecked.delete(job.id);
    localLanguageChecks.delete(job.id);
    localLanguagePending.delete(job.id);
    const key = localSubtitleJobKey(job.id);
    localSubtitleSelection.delete(key);
    removedOrderKeys.add(key);
  }
  for (let i = localSubtitleTasks.length - 1; i >= 0; i--) if (removed.has(localSubtitleTasks[i])) localSubtitleTasks.splice(i, 1);
  for (const folder of folders) {
    if (localSubtitleMembers(folder).length) continue;
    localSubtitleArtwork.delete(folder);
    localSubtitleExpandedGroups.delete(folder);
    const key = localSubtitleGroupKey(folder);
    localSubtitleSelection.delete(key);
    removedOrderKeys.add(key);
    localSubtitleOrder.delete(folder);
  }
  if (localSubtitleOrder.size) {
    for (const [scope, keys] of localSubtitleOrder) localSubtitleOrder.set(scope, keys.filter(key => !removedOrderKeys.has(key)));
    try { localStorage.setItem(LOCAL_SUBTITLE_ORDER_KEY, JSON.stringify([...localSubtitleOrder])); } catch (_) {}
  } else {
    try { localStorage.removeItem(LOCAL_SUBTITLE_ORDER_KEY); } catch (_) {}
  }
  saveLocalSubtitleTasks();
  if (state.view === "local-subtitle" && index >= 0) {
    const remaining = visibleLocalSubtitleRows();
    const selected = remaining.find(row => row.dataset.localSubtitleRow === focused?.dataset.localSubtitleRow && row.classList.contains("sel"))
      || remaining.find(row => row.classList.contains("sel"));
    if (selected) {
      if (!list.contains(document.activeElement)) focusLocalSubtitleElement(selected);
    } else if (!list.contains(document.activeElement)) {
      selectLocalSubtitleRow(remaining[Math.min(index, remaining.length - 1)], {focus:true});
    }
  }
  runLocalSubtitleQueue();
}

function removeLocalSubtitleGroup(folder) {
  return removeLocalSubtitleSelection(new Set([localSubtitleGroupKey(folder)]), true);
}

function localSubtitleJobsForKeys(keys, entireGroup = false) {
  return localSubtitleTasks.filter(job => keys.has(localSubtitleJobKey(job.id)) ||
    (job.folder && keys.has(localSubtitleGroupKey(job.folder)) &&
     (entireGroup || (localSubtitleSearchHit(job) && localSubtitleFilterHit(job)))));
}

async function removeLocalSubtitleSelection(keys, entireGroup = false) {
  if (removingLocalSubtitleGroup) return;
  const groupSelected = [...keys].some(key => key.startsWith("group:"));
  const matches = job => localSubtitleSearchHit(job) && localSubtitleFilterHit(job);
  const selectedGroup = job => job.folder && keys.has(localSubtitleGroupKey(job.folder));
  const members = localSubtitleJobsForKeys(keys, entireGroup);
  if (!members.length) return;
  const removable = members.filter(canRemoveLocalSubtitleRecord);
  if (!removable.length) return toast("当前操作结束后可移除任务记录");
  if (!groupSelected && keys.size === 1 && removable.every(canRemoveLocalSubtitle))
    return removeLocalSubtitleRecords(removable);
  removingLocalSubtitleGroup = true;
  try {
    const runningNote = removable.some(job => activeLocalSubtitles.has(job.id)) ? "生成中的任务会先停止。" : "";
    const protectedNote = removable.length < members.length ? "正在导出或执行其他操作的任务会保留。" : "";
    const scopeNote = !entireGroup && localSubtitleTasks.some(job => selectedGroup(job) && !matches(job)) ? "搜索或筛选之外的任务会保留。" : "";
    const title = keys.size === 1 && groupSelected ? "移除合集任务记录？" : "移除所选字幕任务记录？";
    if (await askYes(title, `将移除 ${removable.length} 条字幕任务记录，不会删除源文件或已生成的字幕。${runningNote}${protectedNote}${scopeNote}`, "移除")) {
      const latest = removable.filter(canRemoveLocalSubtitleRecord);
      const active = latest.map(job => activeLocalSubtitles.get(job.id)).filter(Boolean);
      // 立即清掉同一批里的排队项，避免其中一条停止时又启动另一条。
      removeLocalSubtitleRecords(latest.filter(job => !activeLocalSubtitles.has(job.id)));
      for (const run of active) void stopLocalSubtitleRun(run, true);
      if (active.length) saveLocalSubtitleTasks();
      await Promise.all(active.map(async run => {
        if (await run.stop || activeLocalSubtitles.get(run.job.id) !== run) {
          await run.promise;
          if (canRemoveLocalSubtitle(run.job)) removeLocalSubtitleRecords([run.job]);
        }
      }));
    }
  } finally {
    removingLocalSubtitleGroup = false;
  }
}

async function relinkLocalSubtitleJob(job) {
  if (!canRemoveLocalSubtitle(job)) return;
  const prior = job.video;
  try {
    const path = await invoke("pick_subtitle_video");
    if (!path || !localSubtitleTasks.includes(job) || job.video !== prior || !canRemoveLocalSubtitle(job)) return;
    const normalize = value => value.replace(/\\/g, "/").toLowerCase();
    if (localSubtitleTasks.some(other => other !== job && normalize(other.video) === normalize(path))) {
      return toast("这个文件已经在字幕任务列表中");
    }
    const [source] = await invoke("local_subtitle_sources", {paths:[path]});
    if (source?.state !== "available") return toast("所选音视频暂时无法访问，请重新选择");
    if (!localSubtitleTasks.includes(job) || job.video !== prior || !canRemoveLocalSubtitle(job)) return;
    if (path !== prior) {
      if (job.output) {
        job.previousOutput = job.output;
        delete job.output;
      }
      job.video = path;
      job.status = "ready";
      job.detail = job.previousOutput ? "源文件已重新定位，可重新生成字幕" : "";
      delete job.language;
      delete job.batchMode;
    }
    job.sizeBytes = source.sizeBytes;
    delete job.fileRemovalError;
    localSubtitleSourceInfo.set(job.id, {path,state:source.state,stamp:source.stamp});
    localSubtitleSourceChecked.set(job.id, path);
    resetLocalSubtitleCover(job.id);
    localLanguageChecks.delete(job.id);
    localLanguagePending.delete(job.id);
    checkLocalSubtitleLanguage(job);
    saveLocalSubtitleTasks();
    toast("已重新定位源文件");
  } catch (error) {
    toast("无法重新定位：" + String(error));
  }
}

$("local-subtitle-tasks").addEventListener("pointerdown", event => {
  if (event.button === 0) localSubtitlePointer = event.pointerId;
});

for (const type of ["pointerup", "pointercancel", "blur"]) {
  window.addEventListener(type, event => {
    if (type === "blur" || event.pointerId === localSubtitlePointer) localSubtitlePointer = null;
  });
}

$("local-subtitle-tasks").addEventListener("focusin", event => {
  if (event.target.matches(".subtitle-model-link:focus-visible")) showTip(event.target);
  if (restoringLocalSubtitleFocus || localSubtitlePointer !== null) return;
  const row = event.target.closest(LOCAL_SUBTITLE_ROW_SELECTOR);
  if (row && !localSubtitleSelection.has(row.dataset.localSubtitleRow)) selectLocalSubtitleRow(row);
});

$("local-subtitle-tasks").addEventListener("focusout", event => {
  if (event.target.matches(".subtitle-model-link")) hideTip();
});
$("local-subtitle-tasks").addEventListener("keydown", event => {
  if (event.key === "Escape" && event.target.matches(".subtitle-model-link")) hideTip();
});

$("local-subtitle-tasks").addEventListener("click", event => {
  const row = event.target.closest(LOCAL_SUBTITLE_ROW_SELECTOR);
  const control = event.target.closest("[data-local-subtitle]");
  const keep = control && row && localSubtitleSelection.has(row.dataset.localSubtitleRow);
  if (row && !keep) selectLocalSubtitleRow(row, control ? {} : {add:event.ctrlKey || event.metaKey,range:event.shiftKey,focus:true});
  if (!control) return;
  const action = control.dataset.localSubtitle;
  if (action === "pick") return void pickLocalSubtitleVideo();
  if (action === "settings") return void openSubtitleServiceSettings();
  if ((action === "group-remove" || action === "remove") && keep && localSubtitleSelection.size > 1) {
    return void removeLocalSubtitleSelection(new Set(localSubtitleSelection));
  }
  if (["group-expand","group-action","group-remove","group-resume"].includes(action)) return handleLocalSubtitleGroupAction(control, action);
  const job = localSubtitleTasks.find(task => task.id === row?.dataset.subtitleJob);
  if (!job) return;
  const jobs = keep && localSubtitleSelection.size > 1 ? localSubtitleJobsForKeys(localSubtitleSelection) : [job];
  if (action === "pause") return pauseLocalSubtitleJobs(jobs, keep && localSubtitleSelection.size > 1);
  if (action === "resume") return resumeLocalSubtitleJobs(jobs, keep && localSubtitleSelection.size > 1);
  if (action === "remove") return void removeLocalSubtitleSelection(new Set([localSubtitleJobKey(job.id)]));
  if (!canRemoveLocalSubtitle(job)) return;
  if (keep && localSubtitleSelection.size > 1 && ["generate","style","export"].includes(action)) {
    return openLocalSubtitleActions(control, localSubtitleJobsForKeys(localSubtitleSelection));
  }
  if (action === "generate" && job.status !== "wait" && !localSubtitleSourceIssue(job)) {
    openLocalSubtitleMenu(control, job);
  } else if (action === "proofread-details" && job.status === "done") {
    void showLocalSubtitleProofread(job);
  } else if (action === "review-details" && job.status === "done") {
    void showLocalSubtitleReview(job);
  } else if (action === "style" && job.status === "done" && job.output) {
    openLocalSubtitleStyle(job);
  } else if (action === "export" && !localSubtitleSourceIssue(job)) {
    void exportLocalSubtitleVideo(job);
  } else if (action === "reveal" && (job.output || job.previousOutput)) {
    invoke("reveal_path", {path:job.output || job.previousOutput}).catch(error => toast(String(error)));
  } else if (action === "relink") {
    void relinkLocalSubtitleJob(job);
  }
});


async function openLocalSubtitleSource(job) {
  if (!job) return;
  if (localSubtitleSourceIssue(job)) {
    if (canRemoveLocalSubtitle(job)) await relinkLocalSubtitleJob(job);
    return;
  }
  try { await invoke("local_subtitle_open_source", {path:job.video}); }
  catch (error) {
    localSubtitleSourceChecked.delete(job.id);
    loadLocalSubtitleSizes();
    toast(String(error));
  }
}

async function openLocalSubtitleContainingFolder(path, directory = false) {
  try { await invoke("local_subtitle_open_folder", {path, directory}); }
  catch (error) { toast(String(error)); }
}

function localSubtitlePathKey(path) {
  return String(path || "").replace(/\\/g, "/").toLowerCase();
}

let confirmingLocalSubtitleRecycle = false;
async function recycleLocalSubtitleSelection(keys, entireGroup = false) {
  if (confirmingLocalSubtitleRecycle) return;
  const targets = localSubtitleJobsForKeys(keys, entireGroup);
  const requested = targets.filter(canRemoveLocalSubtitle);
  if (!requested.length) return toast("正在处理的任务不能同时删除文件");
  const picked = requested.map(job => ({job,path:job.video,output:job.output || "",
    // A detached result from an older path is not part of the newly linked task's files.
    subtitlePaths:job.output ? [job.output] : []}));
  const ids = new Set(requested.map(job => job.id));
  const outside = new Set(localSubtitleTasks.filter(job => !ids.has(job.id))
    .flatMap(job => [job.video, job.output].filter(Boolean).map(localSubtitlePathKey)));
  const shared = picked.find(item => [item.path,...item.subtitlePaths].some(path => outside.has(localSubtitlePathKey(path))));
  if (shared) return toast("所选文件仍被其他字幕任务使用。本次未删除任何文件");
  const paths = [...new Set(picked.flatMap(item => [item.path,...item.subtitlePaths]))];
  const preview = document.createElement("div");
  const note = document.createElement("p");
  note.textContent = `移除 ${picked.length} 条任务记录，并将下列源文件和已生成字幕移入系统回收站。若磁盘不支持回收站，不会永久删除。${picked.length < targets.length ? "正在处理的任务将保留。" : ""}`;
  preview.append(note);
  const items = document.createElement("ul");
  for (const path of paths) {
    const item = document.createElement("li");
    item.textContent = path;
    items.append(item);
  }
  preview.append(items);
  confirmingLocalSubtitleRecycle = true;
  try {
    const approved = await askChoice({
      title:"将源文件和字幕移入回收站？", scrollContent:preview,
      buttons:[{label:"取消",value:false,primary:true},{label:"移入回收站",value:true}],
    });
    if (!approved) return;
    const pending = picked.filter(({job,path,output}) => localSubtitleTasks.includes(job) && canRemoveLocalSubtitle(job)
      && job.video === path && (job.output || "") === output);
    if (!pending.length) return toast("任务状态已变化，本次未删除文件");
    for (const {job} of pending) {
      localSubtitleDeleting.add(job.id);
      if (job.status === "wait") {
        job.status = "ready";
        delete job.batchMode;
        job.detail = "";
      }
    }
    saveLocalSubtitleTasks();
    const removed = [], errors = [];
    let recycledFiles = 0;
    try {
      for (const {job,path,subtitlePaths} of pending) {
        try {
          const result = await invoke("local_subtitle_recycle", {mediaPath:path,subtitlePaths});
          const expected = [path,...subtitlePaths];
          const outcomes = expected.map(expectedPath => result?.items?.find(item => localSubtitlePathKey(item.path) === localSubtitlePathKey(expectedPath)));
          recycledFiles += outcomes.filter(item => item?.status === "recycled").length;
          const failed = outcomes.filter(item => !item || !["recycled","missing"].includes(item.status));
          if (failed.length) {
            if (job.output && outcomes.slice(1).some(item => item?.status === "recycled" && localSubtitlePathKey(item.path) === localSubtitlePathKey(job.output))) {
              delete job.output;
              if (job.status === "done") job.status = "ready";
            }
            throw Error(failed.find(item => item?.error)?.error || "未能确认全部文件进入回收站");
          }
          removed.push(job);
        } catch (error) {
          const reason = error?.message || String(error);
          job.fileRemovalError = reason;
          localSubtitleSourceChecked.delete(job.id);
          errors.push(reason);
        }
      }
    } finally {
      for (const {job} of pending) localSubtitleDeleting.delete(job.id);
      removeLocalSubtitleRecords(removed);
      if (errors.length) saveLocalSubtitleTasks();
      if (state.view === "local-subtitle") loadLocalSubtitleSizes();
      runLocalSubtitleQueue();
    }
    if (errors.length) toast(`已移除 ${removed.length} 条，${errors.length} 条保留：${errors[0]}`);
    else toast(`已移除 ${removed.length} 条任务${recycledFiles ? "，" + recycledFiles + " 个文件已移入回收站" : "（文件已不在原位置）"}`);
  } finally { confirmingLocalSubtitleRecycle = false; }
}

$("local-subtitle-tasks").addEventListener("contextmenu", event => {
  const row = event.target.closest(LOCAL_SUBTITLE_ROW_SELECTOR);
  if (!row) return;
  event.preventDefault();
  event.stopPropagation();
  const key = row.dataset.localSubtitleRow;
  if (!localSubtitleSelection.has(key)) selectLocalSubtitleRow(row, {focus:true});
  const keys = new Set(localSubtitleSelection);
  const only = keys.size === 1;
  const folder = key.startsWith("group:") ? key.slice("group:".length) : "";
  const job = folder ? null : localSubtitleTasks.find(item => item.id === row.dataset.subtitleJob);
  const entireGroup = !!folder && only;
  const jobs = localSubtitleJobsForKeys(keys, entireGroup);
  const paths = only ? [folder || job?.video].filter(Boolean) : [...new Set(jobs.map(task => task.video))];
  if (!paths.length) return;
  closeCtx();
  const menu = ctxEl();
  menu.replaceChildren();
  menu.dataset.owner = "local-subtitle-task";
  const add = (label,icon,run,options) => appendTaskMenuItem(menu,label,icon,run,options);
  if (only && folder) add("打开文件夹", MENU_ICONS.folder, () => void openLocalSubtitleContainingFolder(folder,true));
  else if (only && job) {
    if (localSubtitleSourceIssue(job) && canRemoveLocalSubtitle(job)) add("重新定位源文件…", MENU_ICONS.openLink, () => void relinkLocalSubtitleJob(job));
    if (!localSubtitleSourceIssue(job)) add("打开文件", MENU_ICONS.open, () => void openLocalSubtitleSource(job));
    add("打开所在文件夹", MENU_ICONS.folder, () => void openLocalSubtitleContainingFolder(job.video));
    if (job.status === "done" && localSubtitleProofreadCount(job))
      add("原文校对详情…", "i-doc", () => void showLocalSubtitleProofread(job));
    if (job.status === "done" && localSubtitleReviewCount(job))
      add("复审详情…", "i-doc", () => void showLocalSubtitleReview(job));
  }
  add(paths.length > 1 ? `复制路径（${paths.length} 项）` : "复制路径", MENU_ICONS.copyPath,
    () => void copyText(paths.join("\n")).then(ok => toast(ok ? "已复制路径" : "复制失败")).catch(()=>toast("复制失败")));
  const anchor = {getBoundingClientRect:() => ({left:event.clientX, right:event.clientX, top:event.clientY, bottom:event.clientY})};
  const actions = localSubtitleActionOptions(localSubtitleJobsForKeys(keys), anchor, !only || !!folder);
  if (actions.length) {
    appendTaskMenuSeparator(menu);
    for (const args of actions) appendTaskMenuItem(menu, ...args);
  }
  const removable = jobs.filter(canRemoveLocalSubtitle).length;
  if (jobs.some(canRemoveLocalSubtitleRecord)) {
    appendTaskMenuSeparator(menu);
    add("仅移除任务记录", MENU_ICONS.del, () => void removeLocalSubtitleSelection(keys,entireGroup));
    if (removable) add(taskDeleteFilesLabel(removable), MENU_ICONS.purge,
      () => void recycleLocalSubtitleSelection(keys,entireGroup), {danger:true});
  }
  showTaskPointerMenu(menu,event.clientX,event.clientY);
});

$("local-subtitle-tasks").addEventListener("dblclick", event => {
  if (event.target.closest("button, input, textarea, [contenteditable]")) return;
  const row = event.target.closest(LOCAL_SUBTITLE_ROW_SELECTOR);
  if (!row) return;
  const job = localSubtitleTasks.find(item => item.id === row.dataset.subtitleJob);
  if (job) void openLocalSubtitleSource(job);
  else row.querySelector('[data-local-subtitle="group-expand"]')?.click();
});

document.addEventListener("click", (event) => {
  const control = event.target.closest?.("[data-subtitle-action]");
  if (!control) return;
  event.stopPropagation();
  const task = findSubtitleTask(control.dataset.taskId);
  if (!task) return;
  const action = control.dataset.subtitleAction;
  if (["style","export","choose-generate"].includes(action)) {
    if (control.closest("#files-list")) {
      const file = drawerFileAt(control);
      const scope = file ? drawerFilesFor(file) : [];
      if (scope.length > 1) return openDrawerFileMenu(scope, control.getBoundingClientRect(), file);
    } else if (state.view === "done" && control.closest("#task-list")
        && state.selIds.has(task.id) && state.selIds.size > 1) {
      const rect = control.getBoundingClientRect();
      return openCtx(rect.left, rect.bottom, task.id);
    }
  }
  if (action === "style") {
    if (canSubStyle(task)) return openSubStyle(task.id);
    return;
  }
  if (action === "export") return exportSubtitledVideo(task);
  if (action === "choose-generate") {
    if (task.subtitleGenerateLocal === true) {
      if (state.view === "done" && control.closest("#task-list")) return openCompletedSubtitleMenu(control, task);
      if (control.closest("#files-list") && completedSubtitleAnchor(task.id, filesPanelId))
        return openCompletedSubtitleMenu(control, task, filesPanelId);
    }
    openSubtitleLanguageMenu(control, canGenerateSubtitle(task, true), canGenerateSubtitle(task),
      mode => processSubtitleTasks([task], mode));
    return;
  }
  if (action === "generate" || action === "translate" || action === "polish") {
    return processSubtitleTasks(task.collectionFiles ? groupMembers(task.id) : [task], action);
  }
  if (action === "fill") {
    return fetchSubtitlesBatch(missingSubtitleTasks(groupMembers(task.id)).filter(candidate => candidate.subs !== "英文字幕"), "fill");
  }
  return fetchTaskSubtitles(task.id);
}, true);

// ---------- 新建下载里的字幕样式：简易 / 预设 ----------
// 有默认预设（字幕样式窗口里「设为默认」）时，新建下载默认选「预设」并选中它；没有就是「简易」。
// 选预设时把预设的各项写进这次的视频选项；切回简易时恢复简易那几项原来的值
const SUB_FIELDS = ["subScale", "subScaleEn", "subColorize", "subColorZh", "subColorEn", "subShadow", "subShadowSize", "subShadowAlpha", "subBox", "subBoxAlpha", "subOutline", "subMargin", "subFont"];
function lookToVideo(d) {
  return { subScale: d.scale, subScaleEn: d.scaleEn, subColorize: d.colorize, subColorZh: d.colorZh, subColorEn: d.colorEn, subShadow: d.shadow, subShadowSize: d.shadowSize, subShadowAlpha: d.shadowAlpha, subBox: d.boxed, subBoxAlpha: d.boxAlpha, subOutline: d.outline, subMargin: d.margin, subFont: d.font };
}
function pickSubFields(v) {
  return Object.fromEntries(SUB_FIELDS.filter((k) => k in (v || {})).map((k) => [k, v[k]]));
}
function syncSubMode(ass) {
  const row = $("cf-submode-row");
  if (!row) return;
  row.hidden = !ass;
  $("cf-sub-hint").hidden = !ass;
  $("cf-subpreset-wrap").hidden = true;
  $("cf-subpreset-empty").hidden = true;
  if (!ass) $("cf-subpreset")._customSelect?.close();
  if (!ass || !cf.video) { syncCfSubtitleDisclosures(); return; }
  // 第一次显示这组时定下模式：有默认预设就用它
  if (cf.subMode == null) {
    const def = localStorage.getItem(SUB_DEFAULT_KEY);
    const has = def && subPresets().some((p) => p.name === def);
    cf.simpleSub = pickSubFields(cf.video);
    cf.subMode = has ? "preset" : "simple";
    cf.subPreset = has ? def : "";
    if (has) applySubPreset(def);
  }
  const preset = cf.subMode === "preset";
  const list = subPresets();
  row.hidden = !ass;
  $("cf-sub-hint").hidden = !ass;
  document.querySelectorAll("#cf-submode button").forEach((b) => b.classList.toggle("on", b.dataset.mode === cf.subMode));
  ["cf-subcolor-row", "cf-subsize-row", "cf-subfx-row"].forEach((id) => { if (ass) $(id).hidden = preset; });
  $("cf-subpreset-wrap").hidden = !ass || !preset || !list.length;
  $("cf-subpreset-empty").hidden = !ass || !preset || !!list.length;
  if (preset && list.length) {
    const def = localStorage.getItem(SUB_DEFAULT_KEY);
    $("cf-subpreset").innerHTML = list.map((p) => `<option value="${escapeHtml(p.name)}">${escapeHtml(p.name)}${p.name === def ? "（默认）" : ""}</option>`).join("");
    if (!list.some((p) => p.name === cf.subPreset)) {
      cf.subPreset = list[0].name;
      applySubPreset(cf.subPreset);
    }
    $("cf-subpreset").value = cf.subPreset;
    initCustomSelect($("cf-subpreset"));
    syncCustomSelects();
  }
  syncCfSubtitleDisclosures();
}
function applySubPreset(name) {
  const p = subPresets().find((x) => x.name === name);
  if (p && cf.video) Object.assign(cf.video, lookToVideo({ ...SUB_LOOK_DEFAULT, ...p.look }));
}
document.querySelectorAll("#cf-submode button").forEach((b) => {
  b.addEventListener("click", () => {
    if (!cf.video || cf.subMode === b.dataset.mode) return;
    if (b.dataset.mode === "preset") {
      cf.simpleSub = pickSubFields(cf.video);
      cf.subMode = "preset";
      if (cf.subPreset) applySubPreset(cf.subPreset);
    } else {
      cf.subMode = "simple";
      Object.assign(cf.video, cf.simpleSub || {});
      renderCfVideo();
    }
    syncSubMode(true);
  });
});
$("cf-subpreset")?.addEventListener("change", (e) => {
  cf.subPreset = e.target.value;
  applySubPreset(cf.subPreset);
});

// 字幕效果：阴影、黑底各自开关（默认有阴影、没黑底）
function syncSubFx() {
  const v = cf.video || {};
  document.querySelectorAll("#cf-subfx button").forEach((b) => {
    b.classList.toggle("on", b.dataset.fx === "shadow" ? v.subShadow !== false : !!v.subBox);
  });
}
document.querySelectorAll("#cf-subfx button").forEach((b) => {
  b.addEventListener("click", () => {
    if (!cf.video) return;
    if (b.dataset.fx === "shadow") cf.video.subShadow = cf.video.subShadow === false;
    else cf.video.subBox = !cf.video.subBox;
    syncSubFx();
  });
});
// 字幕着色：点「不着色」关掉；点「中文」「英文」「全部」开启着色，
// 并用同一个取色面板改颜色（「全部」两行一起改）
$("cf-subcolor")?.addEventListener("click", (e) => {
  if (!cf.video) return;
  const off = e.target.closest('[data-color="off"]');
  if (off) {
    cf.video.subColorize = false;
    closePicker();
    renderCfVideo();
    return;
  }
  const langBtn = e.target.closest("[data-lang]");
  if (!langBtn) return;
  const lang = langBtn.dataset.lang;
  // 第一次从「不着色」切过来只是把着色打开，不弹色板——
  // 每次点一下就从旁边冒出个取色面板太打断。已经在着色状态里再点才调色
  const wasOn = !!cf.video.subColorize;
  cf.video.subColorize = true;
  if (!wasOn) {
    closePicker();
    renderCfVideo();
    return;
  }
  const cur =
    lang === "en"
      ? cf.video.subColorEn || "#516EFE"
      : cf.video.subColorZh || "#00FFAC";
  const dot = lang === "en" ? $("sub-dot-en") : lang === "zh" ? $("sub-dot-zh") : $("sub-dot-all");
  openPicker(dot || langBtn, cur, (hex) => {
    if (lang === "all") {
      cf.video.subColorZh = hex;
      cf.video.subColorEn = hex;
    } else if (lang === "en") {
      cf.video.subColorEn = hex;
    } else {
      cf.video.subColorZh = hex;
    }
    renderCfVideo();
  });
  renderCfVideo();
});

$("cf-audio").addEventListener("change", () => {
  if (cf.video) cf.video.audioOnly = $("cf-audio").checked;
  renderCfVideo();
});

function showBaiduProgress(text, loading, qr) {
  $("cf-baidu-setup").hidden = false;
  $("cf-baidu-status-row").hidden = !text;
  setProbeState($("cf-baidu-state"), text, loading);
  const image = $("cf-baidu-qr");
  image.hidden = !qr;
  if (qr) image.src = qr;
  else image.removeAttribute("src");
  fitConfirmDialog();
}

function baiduDraftActive(draft) {
  return cf === draft && !draft.baiduCancelled && !$("confirm").hidden;
}

function canPickBaiduFiles(draft) {
  return !!draft?.extra?.baiduShare && !draft.extra.baiduRetryId &&
    !!draft.baiduFiles?.length && draft.baiduFiles.every((file) => file.directory || /^[1-9]\d*$/.test(file.id || ""));
}

function rememberBaiduPicks(draft) {
  const files = draft.baiduFiles.filter(file => !file.directory);
  const on = files.filter(file => file.on);
  if (on.length === files.length) {
    draft.baiduCheckedIds = draft.baiduPicks = null;
    return;
  }
  draft.baiduCheckedIds = new Set(on.map(file => file.id));
  const picks = [];
  function add(node) {
    const item = node.children ? node.pick : node.entries[0];
    if (item?.id && node.entries.length && node.entries.every(entry => entry.on)) {
      picks.push({ id: item.id, name: node.name });
    } else {
      node.children?.forEach(add);
    }
  }
  cfFileTree(draft.baiduFiles).forEach(add);
  draft.baiduPicks = picks;
}

function renderBaiduPreviewFallback(draft, text = "", loading = false) {
  const selected = draft.baiduPicks ?? draft.extra.baiduSelection ?? [];
  const box = $("cf-files");
  box.hidden = false;
  const title = selected.length || draft.baiduPicks ? `已选 ${selected.length} 项` : "下载整个分享";
  box.innerHTML = `<div class="cf-files-head"><span class="sum">${title}</span>${text ? `<span class="probe-state">${loading ? '<span class="spin" aria-hidden="true"></span>' : ""}${escapeHtml(text)}</span>` : ""}</div>`
    + (selected.length ? `<div class="cf-files-list">${selected.map(file =>
      `<div class="cf-file"><span class="n" title="${escapeHtml(file.name)}">${escapeHtml(file.name)}</span></div>`).join("")}</div>` : "");
  renderBaiduDownloadButton(draft);
}

async function probeBaiduFileList(draft) {
  if (!invoke || !baiduDraftActive(draft)) return;
  const code = $("cf-baidu-code").value.trim();
  const active = () => baiduDraftActive(draft) && code === $("cf-baidu-code").value.trim();
  if ((code || draft.extra.baiduCodeRequired) && !/^[a-z0-9]{4}$/i.test(code)) {
    renderBaiduPreviewFallback(draft, "填好提取码后可查看文件");
    return;
  }
  renderBaiduPreviewFallback(draft, "正在读取文件列表…", true);
  fitConfirmDialog();
  try {
    const files = await invoke("preview_baidu_share", {
      link: baiduShareWithCode(draft.url, code),
      selection: draft.extra.baiduSelection || null,
    });
    if (!active()) return;
    draft.baiduFiles = files.map((file, index) => ({
      ...file, url: `baidu-preview:${index}`, name: file.path, files: [],
      on: !file.directory && (!draft.baiduCheckedIds || draft.baiduCheckedIds.has(file.id)),
    }));
    const roots = files.filter(file => !/[\\/]/.test(file.path));
    if (roots.length === 1 && roots[0].directory) {
      $("cf-name-label").textContent = "文件夹";
      setCfDefaultName(draft.name || roots[0].path);
    }
    renderCfFiles();
  } catch (error) {
    if (active()) renderBaiduPreviewFallback(draft, String(error));
  } finally {
    if (active()) fitConfirmDialog();
  }
}

function renderBaiduDownloadButton(draft) {
  const button = $("cf-ok");
  const busy = !!draft.baiduAuth || !!draft.baiduPreparing || !!draft.baiduSubmitting;
  button.hidden = !!draft.baiduAuth;
  button.disabled = busy || draft.baiduPicks?.length === 0;
  $("cf-files").querySelectorAll("input[type=checkbox]").forEach(input => { input.disabled = busy; });
  button.textContent = draft.extra.baiduRetryId ? "继续下载" : "开始下载";
}

async function submitBaiduDraft(draft) {
  if (draft.baiduSubmitting || draft.baiduPicks?.length === 0) return;
  const code = $("cf-baidu-code").value.trim();
  if (code && !/^[a-z0-9]{4}$/i.test(code)) {
    $("cf-baidu-code").focus();
    throw new Error("提取码是 4 位字母或数字");
  }
  const request = {
    link: baiduShareWithCode(draft.url, code),
    dir: $("cf-dir").value.trim() || draft.dir,
    force: !!draft.extra.force,
    cleanupRemote: $("cf-baidu-cleanup").getAttribute("aria-checked") === "true",
    retryId: draft.extra.baiduRetryId || null,
    selection: draft.baiduPicks ?? draft.extra.baiduSelection ?? null,
    name: $("cf-name").dataset.userEdited ? $("cf-name").value.trim() : null,
    suggestedName: draft.name || null,
  };
  draft.baiduSubmitting = true;
  $("cf-baidu-method-row").hidden = true;
  renderBaiduDownloadButton(draft);
  try {
    showBaiduProgress("正在开始下载…", true);
    let result = await invoke("add_baidu_share", request);
    while (baiduDraftActive(draft) && result.status !== "started") {
      showBaiduProgress("", false);
      const completed = result.status === "alreadyDownloaded";
      const choice = await chooseDuplicate(
        { id: result.id, name: result.name, status: completed ? "done" : "running" },
        { allowCopy: completed, copyHint: "再下一份时，同名文件会自动加 (1)、(2)。" },
      );
      if (!baiduDraftActive(draft) || !choice) return;
      if (choice === "show") {
        await viewDuplicateTask(result.id);
        if (DIALOG) await submitDialog({ baiduHandled: true });
        else { closeConfirm(false); nextPending(); }
        return;
      }
      showBaiduProgress("正在开始下载…", true);
      result = await invoke("add_baidu_share", { ...request, force: true, allowDuplicate: true });
    }
    if (!baiduDraftActive(draft)) return;
    if (DIALOG) await submitDialog({ baiduId: result.id });
    else {
      closeConfirm(false);
      showBaiduTask(result.id);
    }
  } finally {
    draft.baiduSubmitting = false;
    if (draft.baiduAuth?.done) draft.baiduAuth = null;
    if (baiduDraftActive(draft)) renderBaiduDownloadButton(draft);
  }
}

async function beginBaiduDownload(draft) {
  if (draft.baiduPreparing || draft.baiduPicks?.length === 0) return;
  const code = $("cf-baidu-code").value.trim();
  if ((code || draft.extra.baiduCodeRequired) && !/^[a-z0-9]{4}$/i.test(code)) {
    $("cf-baidu-code").focus();
    toast("提取码是 4 位字母或数字");
    return;
  }
  draft.baiduPreparing = true;
  renderBaiduDownloadButton(draft);
  showBaiduProgress("正在检查百度网盘授权…", true);
  try {
    const authorized = await invoke("prepare_baidu_share");
    if (!baiduDraftActive(draft)) return;
    if (authorized) return await submitBaiduDraft(draft);
    draft.baiduAuth = { pending: null, switching: false, done: false };
    $("cf-baidu-method-row").hidden = false;
    for (const button of $("cf-baidu-methods").querySelectorAll("button")) {
      button.classList.remove("on");
      button.setAttribute("aria-pressed", "false");
    }
    renderBaiduDownloadButton(draft);
    await chooseBaiduAuthorization("web");
  } catch (error) {
    if (baiduDraftActive(draft)) showBaiduProgress(error.message || String(error), false);
  } finally {
    draft.baiduPreparing = false;
    if (baiduDraftActive(draft)) renderBaiduDownloadButton(draft);
  }
}

async function chooseBaiduAuthorization(method) {
  const draft = cf;
  const auth = draft?.baiduAuth;
  if (!auth || auth.switching || auth.done) return;
  if (auth.pending) {
    if (auth.method === method) return;
    auth.switching = true;
    try {
      await invoke("cancel_baidu_prepare");
      await auth.pending?.catch(() => {});
    } catch (error) {
      if (baiduDraftActive(draft)) toast(String(error));
      return;
    } finally {
      auth.switching = false;
    }
    if (!baiduDraftActive(draft) || auth.done) return;
  }
  auth.method = method;
  for (const button of $("cf-baidu-methods").querySelectorAll("button")) {
    const selected = button.value === method;
    button.classList.toggle("on", selected);
    button.setAttribute("aria-pressed", String(selected));
  }
  const waiting = method === "web" ? "正在打开百度授权网页…" : "正在获取授权二维码…";
  showBaiduProgress(waiting, true);
  const pending = invoke("authorize_baidu_share", { method });
  auth.pending = pending;
  renderBaiduDownloadButton(draft);
  try {
    await pending;
    if (!baiduDraftActive(draft)) return;
    auth.done = true;
    await submitBaiduDraft(draft);
  } catch (error) {
    if (!baiduDraftActive(draft) || auth.switching) return;
    showBaiduProgress(error.message || String(error), false);
    if (auth.done) {
      draft.baiduAuth = null;
      renderBaiduDownloadButton(draft);
    }
  } finally {
    if (auth.pending === pending) {
      auth.pending = null;
      if (baiduDraftActive(draft)) renderBaiduDownloadButton(draft);
    }
  }
}

$("cf-baidu-cleanup").addEventListener("click", event => {
  setSwitch("cf-baidu-cleanup", event.currentTarget.getAttribute("aria-checked") !== "true");
  if (cf?.extra?.shareProvider) localStorage.setItem(`sd.${cf.extra.shareProvider}Cleanup`, event.currentTarget.getAttribute("aria-checked") === "true" ? "1" : "0");
});
$("cf-baidu-code").addEventListener("keydown", event => {
  if (event.key === "Enter" && !event.isComposing) {
    event.preventDefault();
    $("cf-ok").click();
  }
});
$("cf-baidu-code").addEventListener("input", () => {
  const draft = cf;
  if (draft?.extra?.shareProvider) {
    clearTimeout(draft.shareTimer);
    draft.shareRevision = (draft.shareRevision || 0) + 1;
    draft.shareTicket = null;
    $("cf-files").hidden = true;
    $("cf-ok").disabled = true;
    draft.shareTimer = setTimeout(() => readCloudShare(draft), 300);
    return;
  }
  if (!draft.extra?.baiduShare) return;
  clearTimeout(draft.baiduListTimer);
  draft.baiduFiles = null;
  cfClosedFolders.clear();
  $("cf-name-label").textContent = "名称";
  renderBaiduPreviewFallback(draft);
  draft.baiduListTimer = setTimeout(() => probeBaiduFileList(draft), 300);
});
$("cf-baidu-methods").addEventListener("click", event => {
  const button = event.target.closest("button");
  if (button) chooseBaiduAuthorization(button.value);
});
window.__TAURI__?.event?.listen("baidu-prepare-progress", ({ payload }) => {
  if (cf?.extra?.baiduShare && baiduDraftActive(cf) && !cf.baiduAuth?.switching) {
    showBaiduProgress(payload.text, !payload.qr, payload.qr);
  }
});

$("cf-ok").addEventListener("click", async () => {
  const startButton = $("cf-ok");
  if (startButton.disabled) return;
  if (cf?.baiduAuth) return;
  const label = startButton.textContent;
  startButton.disabled = true;
  startButton.textContent = "正在准备…";
  try {
  if (cf.extra?.shareProvider) {
    const draft = cf;
    const selected = (cfFiles || []).flatMap((file, i) => file.on ? [i] : []);
    if (!draft.shareTicket || !selected.length || draft.shareBusy || draft.shareLinking) return;
    const directOnly = draft.directOnly === true;
    draft.shareBusy = true;
    const ticket = draft.shareTicket;
    draft.shareTicket = null;
    $("cf-files").querySelectorAll("input").forEach(input => { input.disabled = true; });
    $("cf-baidu-code").disabled = true;
    setProbeState($("cf-collection-state"), "正在准备所选文件的下载…", true);
    try {
      const result = await invoke("download_cloud_share", {
        ticket, selected, directOnly, dir: $("cf-dir").value.trim() || draft.dir,
        name: $("cf-name").value.trim() || draft.shareTitle,
        cleanup: $("cf-baidu-cleanup").getAttribute("aria-checked") === "true",
      });
      if (!cloudShareDraftActive(draft)) return;
      if (result.ticket) draft.shareTicket = result.ticket;
      if (result.state === "retryCopy") {
        const reason = result.message || "副本下载地址暂不可用";
        const note = reason.includes("已转存") ? reason : "已保留转存副本。" + reason;
        if (reason.includes("登录已失效")) {
          showCloudShareLoginChoices(draft, note);
        } else {
          showCloudShareRecovery(draft, note, { retry: !!draft.shareTicket, retryLabel: "重试获取地址" });
        }
      } else if (result.state === "transferLogin") {
        draft.resumeShareAfterLogin = true;
        showCloudShareLoginChoices(draft, `${result.transferCount} 项暂时取不到直链。登录后会再试直取，仍取不到才转存。`, result.directCount);
      } else if (result.state === "quota") {
        showCloudShareRecovery(draft, cloudShareQuotaMessage(draft, result), { retry: true, directCount: result.directCount });
      } else if (result.state === "quarkCopyLimited") {
        showCloudShareRecovery(draft, "部分文件未能直接下载，已转存的副本也未取得下载地址。", { directCount: result.directCount });
      } else if (result.state === "noDirect") {
        const message = draft.extra.shareProvider === "quark" ? "当前下载通道未返回所选文件的直链。"
          : "所选文件都需要转存。可清理网盘空间后重试，或切换账号。";
        showCloudShareRecovery(draft, message, { retry: true });
      } else if (result.id) {
        if (result.skipped) toast(`已跳过 ${result.skipped} 个需要转存的文件`);
        await submitDialog({ cloudShareId: result.id });
      }
    } catch (error) {
      const message = error.message || String(error);
      if (message.includes("登录已失效")) {
        showCloudShareLoginChoices(draft, message);
      } else if (message.includes("空间不足") || draft.extra.shareProvider === "ali" && message.includes("未能转存")) {
        showCloudShareRecovery(draft, message, { retry: true });
      } else if (message.includes("打开原分享")) {
        showCloudShareIssue(draft, message, "打开原分享", () => invoke("open_url", { url: draft.url }).catch(error => toast(String(error))));
      } else {
        showCloudShareIssue(draft, message, "重新读取", () => readCloudShare(draft));
      }
    } finally {
      draft.shareBusy = false;
      if (cloudShareDraftActive(draft)) {
        $("cf-baidu-code").disabled = false;
        $("cf-files").querySelectorAll("input").forEach(input => { input.disabled = false; });
        if (draft.shareTicket) renderCfFiles();
      }
    }
    return;
  }
  if (cf.extra?.baiduShare) {
    await beginBaiduDownload(cf);
    return;
  }
  if (cf.extra?.feishu) {
    const draft = cf;
    const selected = (cfFiles || []).flatMap((file, index) => file.on ? [index] : []);
    if (!selected.length || !draft.extra.feishuTicket) return;
    let id;
    try {
      id = await invoke("add_feishu_document", {
        ticket: draft.extra.feishuTicket,
        selected,
        name: $("cf-name").value.trim() || draft.extra.folderName,
        dir: $("cf-dir").value.trim() || draft.dir,
      });
    } catch (error) {
      showFeishuIssue(draft, error);
      return;
    }
    if (DIALOG) await submitDialog({ feishuId: id });
    else {
      closeConfirm(false);
      switchView("all");
      await refreshTasks();
      if (id) revealTask(id);
      nextPending();
    }
    return;
  }
  if (cf.extra?.wechatTicket) {
    const button = $("cf-ok");
    button.disabled = true;
    const remember = $("cf-remember").checked;
    try {
      const choice = cf.extra.wechatDuplicateChecked ? { force:cf.extra.wechatForce } : await askDuplicate(cf.url, $("cf-dir").value.trim());
      if (!choice) return;
      const id = await invoke("wechat_confirm", { ticket: cf.extra.wechatTicket, name: $("cf-name").value.trim(), dir: $("cf-dir").value.trim(), remember, force: !!choice.force });
      await submitDialog({ wechatId: id, remember });
    } catch (e) { toast(String(e)); }
    finally { button.disabled = false; }
    return;
  }
  const { url, video, headers } = cf;
  // 确认框已查到的真名带给 doAdd，投完立刻查重名（磁力的 dn 常常和真名不一样）
  const known = cfFiles.find((g) => g.url === url && g.state === "ok" && btLink(g.url))?.name;
  const extra = known ? { ...cf.extra, btName: known } : cf.extra;
  // 框里看得到才算用户选过；看不到（没字幕、没 Ollama）就跟设置走
  if (video) {
    video.polish = !$("cf-polish-wrap").hidden && cf.polish;
    video.subtitleAiProvider = video.polish && cf.subtitleAi?.available && cf.subtitleAi.id !== "ollama" ? cf.subtitleAi.id : null;
  }
  // 以输入框里最后的值为准（用户可能手改过）
  const dir = ($("cf-dir").value || "").trim();
  const name = $("cf-name").value.trim();
  if ((extra?.collection || isFileTreeSource(extra?.sourceUrl)) && !cfFiles?.some((entry) => entry.on)) return;
  const remember = $("cf-remember").checked;
  // 关框前记下每条要下哪些文件
  const selections = new Map((extra?.batch ? extra.batch.map((x) => x.url) : [url]).map((u) => [u, cfSelection(u)]));
  if (DIALOG) {
    await submitDialog({ url, name, dir: extra?.collection ? dir || cf.dir : dir, video, headers, extra, remember, selections: [...selections] });
    return;
  }
  await finishConfirm({ url, name, dir: extra?.collection ? dir || cf.dir : dir, video, headers, extra, remember, selections });

  } catch (error) { toast(String(error)); }
  finally {
    if (cf?.extra?.baiduShare) renderBaiduDownloadButton(cf);
    else if (cf?.extra?.shareProvider) {
      startButton.disabled = !cf.shareTicket || !cfFiles?.some(file => file.on);
      startButton.textContent = label;
    }
    else { startButton.disabled = false; startButton.textContent = label; }
  }
});

/// 确认框点了下载：独立窗口填完交回主窗口，从这里接着投
async function finishConfirm({ url, name, dir, video, headers, extra, remember, selections }) {
  closeConfirm(false); // 下一条等 doAdd 做完再接，见 closeConfirm 的注释
  if (remember && state.settings) {
    state.settings.settings.confirmNew = false;
    setSwitch("sw-confirm", false);
    await saveSettings();
    toast("以后不再询问。想恢复可到「设置 › 新建前确认」打开");
  }
  if (extra?.collection) await submitCollection(extra.batch.filter((x) => selections.has(x.url) && selections.get(x.url)?.length !== 0), dir, name || extra.folderName, url, video, extra);
  else if (extra?.batch) await runBatch(extra.batch.filter((x) => selections.get(x.url)?.length !== 0), dir, video, selections, name, extra);
  else if (selections.get(url)?.length === 0) toast("没有选中要下载的文件");
  else await doAdd(url, name, dir, video, headers, { ...extra, select: selections.get(url) });
  nextPending(); // 这条投完，接排队的下一条
}

async function showBaiduTask(id) {
  switchView("all");
  await refreshTasks();
  revealTask(id);
  nextPending();
}

async function submitCollection(items, parent, name, url, video, extra = {}) {
  if (!items.length) return;
  const separator = parent.startsWith("/") ? "/" : "\\";
  const folder = collectionFolderName(name);
  const dir = parent.replace(/[\\/]+$/, "") + separator + folder;
  const original = taskGroups.find(group => group.id === extra.redownloadGroup);
  const replacing = original && sameDownloadDirectory(original.dir, dir);
  const mode = replacing ? await chooseRedownloadMode(original.name) : "copy";
  if (!mode) return;
  const matchesCollection = item => !original && item.collection?.url === url && !item.collection.closed && item.dir === dir;
  const queued = new Set((taskGroups.find(matchesCollection)?.collection.items || []).map(item => item.url));
  if (video && items.some(item => !queued.has(item.url))) {
    await invoke("remember_video_options", { video });
  }
  let group = mode === "replace" ? original : taskGroups.find(matchesCollection);
  if (!group) {
    group = { id: `grp:${crypto.randomUUID()}`, name: folder, ids: [], dir, at: Date.now(), collection: { url, parent, items: [] } };
    taskGroups.push(group);
  }
  const known = new Map(group.collection.items.map(item => [item.url, item]));
  const added = [];
  group.paused = false;
  for (const item of items) {
    const existing = known.get(item.url);
    if (existing && mode !== "replace") continue;
    const episode = existing || { url: item.url, name: item.name };
    episode.video = video ? { ...video } : null;
    if (mode === "replace") {
      episode.replaceId = episode.id;
      episode.id = null;
      delete episode.error;
    }
    if (original) {
      episode.force = true;
      episode.confirmCollision = !replacing || mode === "replace";
    }
    if (!existing) group.collection.items.push(episode);
    known.set(item.url, episode);
    added.push(episode);
  }
  saveGroups();
  switchView("all");
  toast(added.length ? `已加入合集下载 · ${added.length} 个视频` : "这些视频已在合集任务中");
  await refreshTasks();
}

// 按住标题拖动面板。每次打开回到中间
function makeDraggable(maskId) {
  if (DIALOG) return; // 独立窗口拖的是窗口本身
  const mask = $(maskId), modal = mask?.querySelector(".modal"), handle = modal?.querySelector("h3");
  if (!handle) return;
  handle.style.cursor = "move";
  handle.style.userSelect = "none";
  let dx = 0, dy = 0;
  handle.addEventListener("pointerdown", (e) => {
    if (e.button !== 0) return;
    const x0 = e.clientX - dx, y0 = e.clientY - dy, box = modal.getBoundingClientRect();
    const left0 = box.left - dx, top0 = box.top - dy;
    handle.setPointerCapture(e.pointerId);
    const move = (ev) => {
      // 标题不能拖出窗口，否则就抓不回来了
      dx = Math.min(innerWidth - left0 - 80, Math.max(80 - left0 - box.width, ev.clientX - x0));
      dy = Math.min(innerHeight - top0 - 40, Math.max(-top0, ev.clientY - y0));
      modal.style.transform = `translate(${dx}px, ${dy}px)`;
    };
    const up = () => {
      handle.removeEventListener("pointermove", move);
      handle.removeEventListener("pointerup", up);
    };
    handle.addEventListener("pointermove", move);
    handle.addEventListener("pointerup", up);
  });
  new MutationObserver(() => {
    if (mask.hidden) {
      dx = dy = 0;
      modal.style.transform = "";
    }
  }).observe(mask, { attributes: true, attributeFilter: ["hidden"] });
}
makeDraggable("confirm");
makeDraggable("new-sheet");
// 右上角的关闭按钮
for (const [id, close] of [["confirm", () => closeConfirm()], ["new-sheet", () => closeNewSheet()]]) {
  const modal = $(id)?.querySelector(".modal");
  if (!modal) continue;
  const x = document.createElement("button");
  x.className = "modal-x";
  x.type = "button";
  x.setAttribute("aria-label", "关闭");
  x.innerHTML = '<svg class="ic"><use href="#i-x"/></svg>';
  x.addEventListener("click", close);
  modal.append(x);
}
// 点链接就复制（批量时把所有链接一行一个一起复制）
const copyCfUrl = async () => {
  const text = cf?.extra?.sourceUrl || (cf?.extra?.batch && !cf.extra.collection ? cf.extra.batch.map((x) => x.url).join("\n") : cf?.url);
  if (text) toast((await copyText(text)) ? "已复制链接" : "复制失败");
};
$("cf-url")?.addEventListener("click", copyCfUrl);
$("cf-url")?.addEventListener("keydown", (e) => {
  if (e.key === "Enter" || e.key === " ") { e.preventDefault(); copyCfUrl(); }
});

// ---------- 新建下载弹窗（#new-sheet） ----------

/// 点「新建下载」开居中弹窗贴链接（老做法是把焦点甩到底部粘贴框，从顶上跳到很底下，很怪）。
/// 开了就顺手看一眼剪贴板：里头有链接就填进去，省一步粘贴
function openNewSheet(prefilled) {
  const initialText = typeof prefilled === "string" ? prefilled : "";
  if (!DIALOG && invoke) {
    openDialog("new", { text: initialText });
    return;
  }
  const sheet = $("new-sheet");
  if (!sheet) return;
  sheet.hidden = false;
  const text = $("nd-text");
  if (text) {
    text.value = initialText;
    text.focus();
  }
  renderNdList();
  if (initialText) return;
  Promise.resolve(invoke?.("clipboard_read_text"))
    .then((s) => {
      if (!s || !/magnet:\?|ed2k:\/\/|https?:\/\//i.test(s)) return;
      const el = $("nd-text");
      if (!el) return;
      el.value = s;
      renderNdList();
    })
    .catch(() => {}); // 读不到剪贴板就算了，用户自己粘
}

/// 关弹窗。drain=false 是点「下载」那条路：刚排好的队列要留着逐条投；
/// 取消/点遮罩才把没投的一起清掉
function closeNewSheet(drain = true) {
  if (DIALOG) return closeDialogWindow();
  const sheet = $("new-sheet");
  if (!sheet) return;
  sheet.hidden = true;
  if (drain) pendingLinks = [];
}

/// 弹窗文本拆链接：按空白/换行切，认 magnet: / ed2k:// / http(s):// 开头的（不严格校验 URL）
function parseNdLinks() {
  const v = $("nd-text")?.value || "";
  return linksWithBaiduCode(v);
}

/// 后端不可用时的协议标签，正常预览与确认框共用 target_info 的来源识别。
function ndKind(url) {
  if (/^magnet:\?/i.test(url)) return "磁力";
  if (/^ed2k:\/\//i.test(url)) return "ed2k";
  if (/\.torrent$/i.test(url)) return "种子文件";
  return "直链";
}

/// 实时预览解析结果：最多 5 行，多的收成「等 N 个链接」；「下载」按钮跟着链接数走（0 条禁用）
let ndListGeneration = 0;
async function renderNdList() {
  const links = parseNdLinks();
  const box = $("nd-list");
  const generation = ++ndListGeneration;
  const shown = links.slice(0, 5);
  const draw = (labels) => {
    if (!box) return;
    let html = shown
      .map((u, i) => `<div class="nd-row"><span class="nd-kind">${escapeHtml(labels[i])}</span><span class="nd-name">${escapeHtml(u)}</span></div>`)
      .join("");
    if (links.length > 5) html += `<div class="nd-more">等 ${links.length - 5} 个链接</div>`;
    box.innerHTML = html;
  };
  draw(shown.map(() => "识别中…"));
  const ok = $("nd-ok");
  if (ok) ok.disabled = links.length === 0;
  if (!box || !shown.length) return;
  const infos = await Promise.all(shown.map((link) => invoke("target_info", { link }).catch(() => null)));
  if (generation !== ndListGeneration) return;
  draw(shown.map((link, i) => infos[i]?.kind || ndKind(link)));
}

$("nd-text")?.addEventListener("input", renderNdList);
$("nd-cancel")?.addEventListener("click", () => closeNewSheet());
// 点遮罩空白处关掉，和确认框一个手感
$("new-sheet")?.addEventListener("click", (e) => {
  void e; // 点外面不关，要关用取消或 Esc
});
$("nd-ok")?.addEventListener("click", () => {
  const links = parseNdLinks();
  if (!links.length) return;
  if (DIALOG) {
    submitDialog({ links });
    return;
  }
  closeNewSheet(false); // 队列留着，别被清掉
  // 排队后由 nextPending 合并：保存位置和选项相同的只弹一个框
  pendingLinks = [...new Set(links)].map((url) => ({ url, opts: {} }));
  nextPending();
});

async function pauseAll() {
  const running = state.tasks.filter((t) => t.status === "running" || t.status === "wait");
  if (!running.length) return toast("没有正在下载的任务");
  await bulkAction("pause", running);
}

async function startAll() {
  const stopped = state.tasks.filter((t) => t.status === "pause" || t.status === "error");
  if (!stopped.length) return toast("没有可以开始的任务");
  await bulkAction("resume", stopped);
}

/// 能不能边下边播：只对走内核的任务（磁力／种子／直链）出手，
/// 视频网站的任务是 yt-dlp 在写文件，没有内核那套分块，播不了。
const PLAY_EXT = /\.(mp4|mkv|avi|mov|flv|wmv|webm|m4v|ts|rmvb|mpg|mpeg)$/i;
function canPlay(t) {
  if (t?.collectionFiles) return false;
  if (!t || isGroup(t.id)) return false;
  // 视频网站下的：下完了就是本地视频，用系统播放器放；没下完不支持边下边播
  // NAS 上视频网站下的也一样：名字是标题、不带扩展名，不能按名字判断
  if (/^(v:|nas:v-)/.test(String(t.id))) return t.status === "done" && !t.missing;
  if (/^(?:nas:)?(?:xl:|cloud:)/.test(String(t.id)) && t.status !== "done") return false; // 文件在迅雷手里，内核播不了
  const name = t.name || t.meta?.res?.name || "";
  const files = t.meta?.res?.files || [];
  const isVideo = PLAY_EXT.test(name) || files.some((f) => PLAY_EXT.test(f.name || ""));
  // 下完了就是本地文件，用系统播放器放（音乐种子也一样）
  if (t.status === "done") return !t.missing && (isVideo || t.kind === "磁力" || t.kind === "种子文件");
  if (t.status !== "running" && t.status !== "pause") return false;
  // 边下边播只有 BT 支持。磁力刚投、还不知道里面有什么时先给按钮
  if (t.kind !== "磁力" && t.kind !== "种子文件") return false;
  return isVideo || !files.length;
}

async function playTask(id) {
  try {
    const t = state.tasks.find((x) => x.id === id);
    if (t?.status === "done") {
      const stop = toast("正在打开播放器…");
      try { await invoke("item_open", { id }); } finally { stop(); }
      return;
    }
    playerStatus("正在连接…");
    $("player").hidden = false;
    const url = await invoke("play_url", { id });
    openPlayer(url);
  } catch (e) {
    $("player").hidden = true;
    toast(String(e));
  }
}

function playerStatus(text) {
  const el = $("player-status");
  if (el) el.textContent = text;
}

// 标题栏说清楚现在是什么状态，黑屏时才知道是在缓冲还是坏了
{
  const v = $("player-video");
  v.addEventListener("waiting", () => playerStatus("正在缓冲…"));
  v.addEventListener("loadstart", () => { if (v.getAttribute("src")) playerStatus("正在缓冲…"); });
  v.addEventListener("playing", () => playerStatus("正在播放"));
  v.addEventListener("pause", () => { if (!v.ended && v.getAttribute("src")) playerStatus("已暂停"); });
  v.addEventListener("error", () => {
    if (!v.getAttribute("src")) return; // 关闭播放器时清地址也会触发
    closePlayer();
    toast("内置播放器放不了这个格式（常见于 MKV、HEVC）。下载完成后点「播放」用系统播放器打开");
  });
}

function openPlayer(url) {
  const box = $("player");
  const v = $("player-video");
  v.src = url;
  box.hidden = false;
  v.play().catch(() => {});   // 自动播放被拦就当用户会自己按播放
}

function closePlayer() {
  const box = $("player");
  const v = $("player-video");
  v.pause();
  v.removeAttribute("src");
  v.load();                    // 断开连接，别让内核一直挂着一个播放会话
  box.hidden = true;
}

function visibleTaskIds() {
  const preparing = new Set(state.tasks.filter(task => task.creating).map(task => task.id));
  return [...document.querySelectorAll("#task-list .task[data-id]:not([hidden])")]
    .map(row => row.dataset.id).filter(id => id && !preparing.has(id));
}

function syncVisibleSelection() {
  const available = new Set(visibleTaskIds());
  state.selIds = new Set([...state.selIds].filter(id => available.has(id)));
  const first = state.selIds.values().next().value ?? null;
  if (!available.has(state.selId)) state.selId = first;
  if (!available.has(state.selAnchor)) state.selAnchor = first;
  syncSelUi();
}

function selectAllVisibleTasks() {
  const ids = visibleTaskIds();
  if (!ids.length) return false;
  state.selIds = new Set(ids);
  const focused = document.activeElement?.closest?.("#task-list .task")?.dataset.id;
  const current = state.selIds.has(focused) ? focused : state.selId;
  state.selId = state.selAnchor = state.selIds.has(current) ? current : ids[0];
  syncSelUi();
  return true;
}

/// 选中一行。opts.add=Ctrl/⌘ 点选（切换），opts.range=Shift 范围选。
/// 点列表空白处调 selectRow(null) 取消全部选中。
function selectIds(current, ordered, anchor, id, { add, range }) {
  if (range) {
    const a = ordered.indexOf(anchor), b = ordered.indexOf(id);
    if (a >= 0 && b >= 0) {
      const span = ordered.slice(Math.min(a, b), Math.max(a, b) + 1);
      return new Set(add ? [...current, ...span] : span);
    }
  }
  if (add) {
    const next = new Set(current);
    if (next.has(id)) next.delete(id);
    else next.add(id);
    return next;
  }
  return new Set([id]);
}

function selectRow(id, opts = {}) {
  state.selIds = id ? selectIds(state.selIds, visibleTaskIds(), state.selAnchor, id, opts) : new Set();
  state.selId = id;
  if (!id || !opts.range || !state.selAnchor) state.selAnchor = id;
  syncSelUi();
}

/// 选中状态的显示：行高亮、标题旁的数量、按钮文字。列表重画后也要调一次
const MULTI_TITLES = { pause: "暂停所选", resume: "继续所选", redl: "重新下载所选", del: "移除所选", play: null, folder: null, retrySubs: null };
function setTaskSelectionCount(n) {
  const batch = $("subtitle-batch-btn");
  if (batch) batch.hidden = !["local-subtitle","done"].includes(state.view) || n < 2;
  const count = $("sel-count");
  if (count) {
    count.hidden = n < 2;
    count.textContent = `已选择 ${n} 项`;
  }
}

function syncSelUi() {
  const n = state.selIds.size;
  if (state.view !== "local-subtitle" && state.view !== "settings") setTaskSelectionCount(n);
  document.querySelectorAll("#task-list .task").forEach((r) => {
    const on = state.selIds.has(r.dataset.id);
    r.classList.toggle("sel", on);
    r.querySelectorAll("[data-act], [data-trash-act]").forEach((b) => {
      // 提示可能已被收编进 data-tip
      const cur = b.getAttribute("title") || b.dataset.tip || "";
      if (b.dataset.oneTitle === undefined) b.dataset.oneTitle = cur;
      const act = b.dataset.act || b.dataset.trashAct;
      const multi = on && n > 1 ? MULTI_TITLES[act] : null;
      const text = multi ? `${multi}（${n} 项）` : b.dataset.oneTitle;
      if (b.hasAttribute("title")) b.setAttribute("title", text);
      else b.dataset.tip = text;
    });
  });
}

/// 框选：从列表空白处按下拖动（已完成、下载历史页从行上开始也可以）。按住 Ctrl 是追加
function bindRubberBand(scroller, { selector, keyOf, selection, apply, allowed, onCommit, onActiveChange, layer = "" }) {
  if (!scroller) return;
  const ignored = "button, a, input, select, textarea, [contenteditable], .hero, [data-act], [data-trash-act], [data-subtitle-action], [data-local-subtitle]";
  let mouseBand = null, touchGesture = null;

  function beginBand(x0, y0, append) {
    const previous = new Set(selection());
    const base = append ? previous : new Set();
    const top0 = scroller.scrollTop;
    const previousUserSelect = document.body.style.userSelect;
    let rect = null, lastX = x0, lastY = y0;
    const paint = () => {
      const y0Now = y0 - (scroller.scrollTop - top0);
      const l = Math.min(x0, lastX), t = Math.min(y0Now, lastY), w = Math.abs(lastX - x0), h = Math.abs(lastY - y0Now);
      Object.assign(rect.style, { left: `${l}px`, top: `${t}px`, width: `${w}px`, height: `${h}px` });
      const picked = new Set(base);
      scroller.querySelectorAll(selector).forEach((r) => {
        const b = r.getBoundingClientRect();
        const key = keyOf(r);
        if (key != null && b.left < l + w && b.right > l && b.top < t + h && b.bottom > t) picked.add(key);
      });
      apply(picked);
    };
    const timer = setInterval(() => {
      if (!rect) return;
      const b = scroller.getBoundingClientRect();
      if (lastY < b.top + 30) scroller.scrollTop -= 12;
      else if (lastY > b.bottom - 30) scroller.scrollTop += 12;
      else return;
      paint();
    }, 30);
    const move = (x, y) => {
      lastX = x; lastY = y;
      if (!rect && Math.hypot(lastX - x0, lastY - y0) < 5) return;
      if (!rect) {
        rect = document.createElement("div");
        rect.className = "sel-rect " + layer;
        document.body.append(rect);
        document.body.style.userSelect = "none";
        onActiveChange?.(true);
      }
      paint();
    };
    const finish = (commit) => {
      clearInterval(timer);
      if (!rect) return;
      rect.remove();
      document.body.style.userSelect = previousUserSelect;
      if (!commit) {
        apply(previous);
      } else {
        onCommit([...selection()].at(-1) ?? null);
        // 松手后的 click 不能把刚框好的选择清掉
        suppressDragClick();
      }
      onActiveChange?.(false);
    };
    return { move, finish };
  }

  scroller.addEventListener("pointerdown", (e) => {
    if (e.pointerType === "touch" || e.button !== 0 || e.shiftKey || e.isPrimary === false || mouseBand || touchGesture) return;
    if (e.target.closest(ignored) || !allowed(e)) return;
    if (e.clientX > scroller.getBoundingClientRect().right - 12) return;
    const pointer = e.pointerId;
    mouseBand = beginBand(e.clientX, e.clientY, e.ctrlKey || e.metaKey);
    const move = (ev) => { if (ev.pointerId === pointer) mouseBand.move(ev.clientX, ev.clientY); };
    const finish = (commit) => {
      removeEventListener("pointermove", move);
      removeEventListener("pointerup", up);
      removeEventListener("pointercancel", cancel);
      removeEventListener("blur", blur);
      mouseBand.finish(commit);
      mouseBand = null;
    };
    const up = (ev) => { if (ev.pointerId === pointer) finish(true); };
    const cancel = (ev) => { if (ev.pointerId === pointer) finish(false); };
    const blur = () => finish(false);
    addEventListener("pointermove", move);
    addEventListener("pointerup", up);
    addEventListener("pointercancel", cancel);
    addEventListener("blur", blur);
  });

  const finishTouch = (commit) => {
    touchGesture?.band?.finish(commit);
    touchGesture = null;
  };
  scroller.addEventListener("touchstart", (e) => {
    if (e.touches.length !== 1) { finishTouch(false); return; }
    if (mouseBand || e.target.closest(ignored) || e.target.closest(selector) || !allowed(e)) return;
    const point = e.changedTouches[0];
    touchGesture = { id: point.identifier, x: point.clientX, y: point.clientY, start: performance.now(), band: null };
  }, { passive: true });
  scroller.addEventListener("touchmove", (e) => {
    const gesture = touchGesture;
    if (!gesture) return;
    const point = [...e.changedTouches].find((p) => p.identifier === gesture.id);
    if (!point) return;
    if (!gesture.band) {
      if (Math.hypot(point.clientX - gesture.x, point.clientY - gesture.y) < 5) return;
      if (performance.now() - gesture.start < 350 || !e.cancelable) { finishTouch(false); return; }
      gesture.band = beginBand(gesture.x, gesture.y, false);
    }
    if (!e.cancelable) { finishTouch(false); return; }
    e.preventDefault();
    gesture.band.move(point.clientX, point.clientY);
  }, { passive: false });
  for (const event of ["touchend", "touchcancel"]) {
    scroller.addEventListener(event, (e) => {
      if ([...e.changedTouches].some((p) => p.identifier === touchGesture?.id)) finishTouch(event === "touchend");
    });
  }
  addEventListener("blur", () => finishTouch(false));
}
bindRubberBand(document.querySelector("#pane-downloads .scroll"), {
  selector: "#task-list .task", keyOf: row => row.dataset.id,
  selection: () => state.selIds, apply: ids => { state.selIds = ids; syncSelUi(); },
  allowed: event => state.view !== "all" || !event.target.closest(".task"),
  onCommit: last => { state.selId = state.selAnchor = last; },
});
const localSubtitleScroller = $("local-subtitle-tasks").closest(".scroll");
bindRubberBand(localSubtitleScroller, {
  selector: LOCAL_SUBTITLE_ROW_SELECTOR, keyOf: row => row.dataset.localSubtitleRow,
  selection: () => localSubtitleSelection,
  apply: keys => { localSubtitleSelection = keys; syncLocalSubtitleSelection(); },
  allowed: event => state.view === "local-subtitle" && !localSubtitleRowDragging &&
    (!event.target.closest(LOCAL_SUBTITLE_ROW_SELECTOR) || event.ctrlKey || event.metaKey),
  onCommit: last => { localSubtitleAnchor = last; },
  onActiveChange: active => {
    localSubtitleBoxSelecting = active;
    if (!active && localSubtitleRenderDeferred && state.view === "local-subtitle") renderLocalSubtitleTasks();
  },
});
localSubtitleScroller.addEventListener("click", event => {
  if (!event.target.closest(LOCAL_SUBTITLE_ROW_SELECTOR + ", button, a, input")) selectLocalSubtitleRow(null);
});
bindRubberBand($("files-scroll"), {
  selector: ".fd-row", keyOf: row => {
    const file = drawerFileAt(row);
    return file ? drawerFileKey(file) : null;
  },
  selection: () => drawerFileSelection, apply: applyDrawerSelection,
  allowed: () => !!filesPanelId && filesList.length > 0,
  onCommit: last => { drawerAnchor = last; }, layer: "sel-rect-drawer",
});

/// 当前选中的任务对象列表（多选时按列表顺序）
function selectedTasks() {
  const order = state.tasks.filter((t) => !t.creating && state.selIds.has(t.id)).flatMap((t) => (isGroup(t.id) ? groupMembers(t.id) : [t]));
  if (order.length) return order;
  if (state.selId) {
    const t = state.tasks.find((x) => x.id === state.selId);
    if (t && !t.creating) return [t];
  }
  return [];
}

/// 行内/菜单上的 del：若这一条在多选集合里，对全部选中项生效；否则只处理这一条
function multiFor(id) {
  // 先看多选：合并任务和别的任务一起选中时，要作用于全部，不能只算这一组
  if (state.selIds.has(id) && state.selIds.size > 1) return selectedTasks();
  if (isGroup(id)) return groupMembers(id);
  if (state.selIds.has(id) && state.selIds.size > 1) return selectedTasks();
  const t = state.tasks.find((x) => x.id === id);
  return t ? [t] : [];
}

/// 双击 / 空格 / 回车的主操作（对齐 Mac 的 primaryAction）：
/// 下完的打开文件，失败的重试，下载中的暂停或继续。都走 taskAction 那套，不另起炉灶
function primaryAction(id) {
  const t = state.tasks.find((x) => x.id === id);
  if (!t) return;
  if (t.missing) return taskAction(id, "reveal"); // 文件已不在原位置，打开没意义，定位到文件夹
  if (t.status === "done") return taskAction(id, "open");
  if (t.status === "error") return taskAction(id, "resume"); // 重试就是再 resume 一次，和行内按钮同一套
  if (t.status === "pause") return taskAction(id, "resume");
  if (ACTIVE.has(t.status)) return taskAction(id, "pause");
  return taskAction(id, "open"); // 其它非激活状态（已关闭之类）跟 Mac 一样当打开
}

/// 多选时的暂停、继续、重新下载：只动适用的那几条（选中里混着不同状态很常见）。
async function bulkAction(act, targets) {
  if (act === "redl") {
    const group = targets.length && collectionForEpisode(targets[0].id);
    if (group && targets.every(task => collectionForEpisode(task.id) === group)) {
      return openCollectionRedownload(group);
    }
  }
  let list = [];
  if (act === "pause") list = targets.filter((t) => ACTIVE.has(t.status));
  else if (act === "resume") list = targets.filter((t) => t.status === "pause" || t.status === "error");
  else list = targets.filter((t) => t.status === "done" && !String(t.id).startsWith("bd:") && t.meta?.req?.url);
  if (!list.length) return toast("选中的任务都不适用这个操作");
  let ok = 0;
  let firstErr = "";
  let cleanupNote = "";
  let collectionId = "";
  const owners = new Map(act === "redl" ? list.map(task => [task.id, collectionForEpisode(task.id)]) : []);
  if (act === "redl") {
    const collection = [...owners.values()].some(Boolean);
    const desc = collection ? collectionRedownloadDescription(list.map(task => task.id)) : "旧文件会移到系统回收站，再下载新的一份到原来的目录。";
    const yes = await askYes(`重新下载 ${list.length} 个任务？`, desc, "重新下载");
    if (!yes) return;
    if (collection) toast("正在重新下载…");
  }
  for (const t of list) {
    try {
      if (t.collectionFiles && (act === "pause" || act === "resume")) {
        const group = taskGroups.find(group => group.id === t.id);
        await changeCollectionPlayback(group, act === "pause");
      }
      else if (act === "pause") { if (!await controlTaskWithFeedback(t.id, "pause")) continue; }
      else if (act === "resume") {
        if (isLocalAliMulti(t) || isLocalQuarkBound(t) || canBaiduWebResume(t) || needsCloudRefresh(t)) {
          if (await beginCloudRefresh(t, true)) ok += 1;
          continue;
        }
        if (!await controlTaskWithFeedback(t.id, "resume")) continue;
      }
      else {
        if (String(t.meta?.req?.url || "").startsWith("shandian-multi:")) {
          await invoke("multi_task_redownload", { id: t.id });
          ok += 1;
          continue;
        }
        const group = owners.get(t.id);
        if (group && t.fileState === "offline") throw new Error("原保存位置未连接");
        if (group) {
          cleanupNote = (await redownloadCollectionEpisode(group, t.id)) || cleanupNote;
          collectionId ||= group.id;
        } else {
          const dir = await invoke("task_folder_path", { id: t.id }).catch(() => "");
          const id = await doAdd(t.meta.req.url, "", dir, null, null, { force: true, replaceId: t.id, recycleId: t.missing ? null : t.id });
          if (!id) throw new Error("没有创建新的下载任务");
        }
      }
      ok += 1;
    } catch (e) {
      firstErr = firstErr || String(e);
    }
  }
  if (collectionId) {
    switchView("all");
    focusNewTask(collectionId);
  }
  const verb = { pause: "暂停", resume: "继续", redl: "重新下载" }[act];
  toast(firstErr ? `已${verb} ${ok} 项，${list.length - ok} 项失败：${firstErr}` : cleanupNote || `已${verb} ${ok} 项`);
  refreshTasks();
}

let thunderInfo = { installed: false, saveDir: "" };
function thunderDuplicateNotice(message) {
  toast(message, { action: {
    label: "打开迅雷查看",
    run: async () => {
      try { await nativeInvoke("thunder_open"); }
      catch (error) { toast(error?.message || String(error)); }
    },
  } });
}
const canThunder = (t) => !/^(v:|pp:|cloud:|xl:|nas:)/.test(String(t.id)) && t.status !== "done" && (t.kind === "种子文件" || /^(magnet:|ed2k:)/i.test(t.meta?.req?.url || ""));

function isOwnBaiduShare(task) {
  return task?.status === "error" && String(task.id).startsWith("bd:") && /自己的分享/.test(task.shandianError || "");
}

function baiduSelectionOf(task) {
  try { return JSON.parse(task.meta?.req?.labels?.baiduSelection || "null"); }
  catch (_) { return null; }
}

function openBaiduRetry(task, codeRequired = false) {
  const link = task.meta?.req?.url;
  if (!link) return toast("找不到原分享链接");
  return askConfirm(link, {
    baiduRetryId: task.id,
    baiduSelection: baiduSelectionOf(task),
    baiduCodeRequired: codeRequired,
    dir: task.meta?.opts?.path,
    cleanupRemote: task.meta?.req?.labels?.baiduCleanup === "true",
  });
}

function copyTaskRoots(id) {
  const ids = state.selIds.has(id) ? state.selIds : new Set([id]);
  return state.tasks.filter(task => !task.creating && ids.has(task.id));
}

function taskSourceLink(task) {
  const group = taskGroups.find(entry => entry.id === task.id);
  const input = group ? group.collection?.url : task.meta?.req?.url;
  if (!input || input.startsWith("shandian-multi:")) return "";
  if (!group?.collection) return input;
  try {
    const url = new URL(input);
    if (["youtube.com", "www.youtube.com", "m.youtube.com", "youtu.be"].includes(url.hostname) && url.searchParams.get("list")) {
      return "https://www.youtube.com/playlist?list=" + encodeURIComponent(url.searchParams.get("list"));
    }
    if (["bilibili.com", "www.bilibili.com", "m.bilibili.com"].includes(url.hostname) && url.pathname.startsWith("/video/")) {
      url.searchParams.delete("p");
      return url.href;
    }
  } catch {}
  return input;
}

async function copyTaskPath(task) {
  const group = taskGroups.find(entry => entry.id === task.id);
  if (!group) return invoke("item_path", { id: task.id }).catch(() => "");
  if (group.dir && !group.dir.startsWith("/")) return group.dir.replaceAll("/", "\\");
  const members = groupMembers(group.id);
  const member = members.find(item => item.status === "done" && !item.missing) || members[0];
  if (!member) return group.dir || "";
  return (member.id.startsWith("nas:")
    ? nativeInvoke("nas_item_path", { id: member.id, folder: true })
    : invoke("task_folder_path", { id: member.id })).catch(() => group.dir || "");
}

async function taskAction(id, act) {
  const selectedTask = state.tasks.find(task => task.id === id);
  if (selectedTask?.creating) return;
  if (selectedTask && String(id).startsWith("bd:")) {
    if (act === "resume" && selectedTask.collided) return confirmBaiduCopy(selectedTask);
    if (isOwnBaiduShare(selectedTask) && act === "resume") act = "openLink";
    const needsCode = /提取码/.test(selectedTask.shandianError || "");
    if (act === "baiduCode" || (act === "resume" && needsCode)) return openBaiduRetry(selectedTask, true);
    if (act === "resume" && /百度网盘授权/.test(selectedTask.shandianError || "")) return openBaiduRetry(selectedTask);
  }
  if (["pause", "resume", "del", "purge"].includes(act)) {
    const roots = state.selIds.has(id) && state.selIds.size > 1
      ? state.tasks.filter(task => state.selIds.has(task.id) && !task.creating)
      : state.tasks.filter(task => task.id === id);
    if (["del","purge"].includes(act) && roots.some(task => isGroup(task.id))) {
      return askRemove(roots, act === "purge");
    }
    if (roots.some(task => task.collectionFiles)) {
      const targets = roots.flatMap(task => !task.collectionFiles && isGroup(task.id) ? groupMembers(task.id) : [task]);
      return bulkAction(act, targets);
    }
  }
  if (isGroup(id)) {
    const ms = groupMembers(id);
    const g = taskGroups.find((x) => x.id === id);
    if (g?.collection && (act === "redl" || act === "redlopt")) return openCollectionRedownload(g);
    if (act === "pause" || act === "resume") {
      g.paused = act === "pause";
      saveGroups();
      if (act === "pause") return bulkAction("pause", ms);
      // 手动继续：失败的立刻重试，重新有 3 次机会
      ms.forEach((m) => groupRetries.set(m.id, { n: 0, at: 0 }));
      return refreshTasks();
    }
    if (["open", "reveal", "folder"].includes(act)) return openGroupFolder(ms);
    if (act === "errinfo") return toast(state.tasks.find((x) => x.id === id)?.shandianError || "");
  }
  const t = state.tasks.find((x) => x.id === id);
  if (!t) return toast("任务列表刚刷新，请重新选中这条任务");
  if (act === "thunder") {
    const targets = multiFor(id).filter(canThunder);
    let ok = 0;
    let firstErr = "";
    let duplicate = false;
    // 一条一条交：迅雷的确认窗口同一时间只有一个
    for (const x of targets) {
      try {
        // 先于迅雷查重名：同名的通常是这条任务自己下了一半的文件，迅雷用不上
        const same = await invoke("thunder_conflict", { id: x.id });
        let mode = null;
        if (same) {
          mode = await askChoice({
            title: same.own ? "这条任务已下载了一部分" : "保存位置已有同名内容",
            desc: same.own
              ? `迅雷会在「迅雷下载」文件夹从头下载「${same.name}」。确认迅雷开始后，再处理原任务和文件。`
              : `「${same.name}」已存在。迅雷会存到单独的「迅雷下载」文件夹。`,
            buttons: same.own
              ? [{ label: "两边都下", value: "both", primary: true }, { label: "移到回收站", value: "trash" }]
              : [{ label: "继续交给迅雷", value: "replace", primary: true }],
          });
          if (!mode) continue;
        }
        const spot = keepSpot(x.id, x.meta?.req?.url || "");
        if (mode) toast("正在等待迅雷接收…");
        await invoke("thunder_handoff", { id: x.id, mode });
        await spot();
        ok += 1;
      } catch (e) {
        duplicate ||= e?.code === "duplicate";
        firstErr = firstErr || e?.message || String(e);
      }
    }
    const message = firstErr && targets.length === 1 ? firstErr
      : firstErr ? `已交给迅雷 ${ok} 项，${targets.length - ok} 项失败：${firstErr}` : `已交给迅雷 ${ok} 项`;
    if (duplicate) thunderDuplicateNotice(message);
    else toast(message);
    return refreshTasks();
  }
  if (act === "pause" || act === "resume" || act === "redl") {
    const targets = multiFor(id);
    if (targets.length > 1) return bulkAction(act, targets);
  }
  try {
    if (act === "play") return playTask(id);
    if (act === "polish") {
      return processSubtitleTasks([t], subtitleAiAction(t));
    }
    if (act === "subStyle") return openSubStyle(id);
    if (act === "fetchSubs") return fetchTaskSubtitles(id);
    if (act === "polishUndo") {
      await invoke("polish_restore", { id });
      toast("已恢复原字幕");
      return refreshTasks();
    }
    if (act === "verify") {
      await invoke("verify_task", { id });
      return toast("正在重新检查已下载的文件");
    }
    if (act === "xlToLocal") {
      const url = t.meta?.req?.url || "";
      if (!url) return toast("这条任务没有原始链接");
      const spot = keepSpot(id, url);
      // 原来那条还在就直接恢复，已下的进度不丢
      if (await invoke("thunder_to_local", { id })) return spot();
      const info = await invoke("target_info", { link: url });
      const newId = await invoke("add_task", { url, name: null, dir: info?.dir || null, video: null, headers: null, forceNew: false, selectFiles: null });
      // 空 id：本机保存位置有同名，正在问用户，选完（没取消）再去掉迅雷这条
      if (!newId) {
        xlWaiting.set(url, { id, spot });
        return refreshTasks();
      }
      await invoke("forget_task", { id }).catch(() => {});
      return spot();
    }
    if (act === "pikpak") return await openCloudChooser(t);
    if (act === "refreshLinks") return await beginCloudRefresh(t);
    // 已失败的网盘任务直接更新链接，不再先重试旧地址。
    if (act === "resume" && (isLocalAliMulti(t) || isLocalQuarkBound(t) || canBaiduWebResume(t) || needsCloudRefresh(t))) return await beginCloudRefresh(t,true);
    if (act === "open") await invoke("item_open", { id });
    else if (act === "openLink") {
      const url = taskSourceLink(t);
      if (!url) return toast("这条任务没有原始链接");
      await invoke("open_url", { url });
    }
    else if (act === "reveal") await invoke("item_reveal", { id });
    else if (act === "redl" || act === "redlopt") {
      const url = t.meta?.req?.url || "";
      if (!url) return toast("这条任务没有原始链接");
      if (String(t.id).startsWith("bd:")) {
        return submitLink(url, {
          force: true,
          dir: t.meta?.opts?.path || "",
          baiduRedownloadId: t.id,
          baiduSelection: baiduSelectionOf(t),
          baiduCodeRequired: t.meta?.req?.labels?.baiduHasCode === "true",
        });
      }
      // 多文件任务用存着的文件列表重下；链接过期时任务上会提示失败
      if (url.startsWith("shandian-multi:")) {
        if (act === "redlopt" || state.settings?.settings.confirmNew) return openMultiConfirm(await invoke("multi_task_info", { id }), { replaceMulti: id });
        if (!(await askYes("重新下载这个任务？", "已有的文件会移到系统回收站，再下载到原来的位置。网盘链接有时效，过期会提示失败。"))) return;
        await invoke("multi_task_redownload", { id });
        switchView("all");
        return refreshTasks();
      }
      const dir = await invoke("task_folder_path", { id }).catch(() => "");
      // 没开新建确认框时不会有下一步询问，这里必须先问：文件要被送进回收站
      // redlopt 是右键的「选择选项」：这一次照样弹确认框，那里已经写明了
      if (act === "redl" && !t.missing && !state.settings?.settings.confirmNew) {
        const yes = await askYes("重新下载？", "旧文件会移到系统回收站，再下载新的一份到原来的目录。", "重新下载");
        if (!yes) return;
      }
      // 这里什么文件都不动。用户确认后才在 doAdd 里把旧文件送回收站，旧记录也是投成功才拿掉
      const options = { force: true, replaceId: id, dir, recycleId: t.missing ? null : id };
      if (act === "redlopt" || state.settings?.settings.confirmNew) return askConfirm(url, options);
      await submitLink(url, options);
      return;
    }
    else if (act === "errinfo") {
      if (xpcMetadataRefused(t)) return showXpcDownloadHelp(t);
      const full = t.shandianError || "下载失败";
      const c = await askChoice({
        title: "下载失败",
        desc: full,
        buttons: [
          { label: "复制", value: "copy" },
          { label: "关闭", value: null, primary: !needsCloudRefresh(t) },
          ...(needsCloudRefresh(t) ? [{ label: "重新获取下载地址", value: "refresh", primary: true }] : []),
        ],
      });
      if (c === "refresh") return beginCloudRefresh(t, !isLocalAliMulti(t));
      if (c === "copy") toast((await copyText(full)) ? "已复制" : "复制失败");
      return;
    }
    else if (act === "pause") await controlTaskWithFeedback(id, "pause");
    else if (act === "resume") {
      if (xpcMetadataRefused(t)) return showXpcDownloadHelp(t);
      collisionAsked.delete(id);
      try {
        await controlTaskWithFeedback(id, "resume");
      } catch (error) {
        if (id.startsWith("bd:") && /提取码/.test(String(error))) return openBaiduRetry(t, true);
        throw error;
      }
    }
    else if (act === "folder") {
      const stop = toast("正在打开文件夹…");
      try { await invoke("open_task_folder", { id }); } finally { stop(); }
    }
    else if (act === "del") {
      // 移除：多选时对所有选中项生效；先弹确认（可选同时删文件）
      const targets = multiFor(id);
      // 失效条目（文件早就不在原位置）没什么可确认的：删的只是这条记录，还进下载历史，
      // 想再下还能从历史里重新下载。选中的全是这种就直接办，不再弹窗
      if (targets.length && targets.every((x) => x.missing)) {
        return removeTaskCards(targets.map(task => task.id), false);
      }
      await askRemove(targets);
      return; // askRemove 里会 refresh
    } else if (act === "purge") {
      // 连文件一起删：走同一套确认（勾上删文件），文件进系统回收站
      await askRemove(multiFor(id), true);
      return;
    } else if (act === "files") {
      return openFilesPanel(id);
    } else if (act === "copyLink") {
      // 多文件任务的 shandian-multi: 不是真实链接，不能拿去用
      const links = [...new Set(copyTaskRoots(id).map(taskSourceLink).filter(Boolean))];
      toast(links.length && (await copyText(links.join("\n"))) ? (links.length > 1 ? `已复制 ${links.length} 个链接` : "已复制链接") : "复制失败");
      return;
    } else if (act === "copyName") {
      // 有实际文件就复制完整文件名（带后缀），没下完的只有显示名
      const names = (await Promise.all(copyTaskRoots(id).map(async (x) => {
        if (isGroup(x.id)) return taskGroups.find(group => group.id === x.id)?.name || x.name;
        const path = x.status === "done" ? String((await invoke("item_path", { id: x.id }).catch(() => "")) || "") : "";
        return path.split(/[\\/]/).pop() || x.name || x.meta?.res?.name || "";
      }))).filter(Boolean);
      toast((await copyText(names.join("\n"))) ? (names.length > 1 ? `已复制 ${names.length} 个名称` : "已复制名称") : "复制失败");
      return;
    } else if (act === "copyPath") {
      // 复制完整路径：剪贴板 API 不给用就退回隐藏 textarea 那套老办法
      const paths = (await Promise.all(copyTaskRoots(id).map(copyTaskPath))).filter(Boolean);
      if (!paths.length) return toast("这些任务还没有文件路径");
      toast((await copyText(paths.join("\n"))) ? (paths.length > 1 ? `已复制 ${paths.length} 个路径` : "已复制路径") : "复制失败");
    }
  } catch (e) {
    toast("操作失败：" + e);
  }
  refreshTasks();
}

/// 移除确认弹窗（Mac RemovalConfirm 同款）：标题 + 说明 + 可选「同时删除文件」。
/// targets 是任务数组，支持多选批量。
let rmPending = null;
function askRemove(targets, defaultTrash = false) {
  const list = Array.isArray(targets) ? targets : [targets];
  if (!list.length) return Promise.resolve();
  return new Promise((resolve) => {
    rmPending = { ids: list.map((t) => t.id), resolve };
    const n = list.length;
    const name = n === 1
      ? (list[0].name || list[0].meta?.res?.name || "这条任务")
      : `${n} 个任务`;
    const anyActive = list.some((t) => ["running", "wait", "ready"].includes(t.status));
    const anyFile = list.some((t) => !t.missing && (t.status === "done" || (t.progress?.downloaded || 0) > 0));
    if (defaultTrash) {
      $("rm-title").textContent = n === 1 ? `删除「${name}」和它的文件？` : `删除 ${n} 个任务和它们的文件？`;
      $("rm-desc").textContent = "任务记录移入下载历史，只有这条任务下载的文件会移到系统回收站，可以还原。";
    } else {
      $("rm-title").textContent = n === 1
        ? (anyActive ? `取消下载「${name}」？` : `删除「${name}」？`)
        : `删除 ${n} 个任务？`;
      $("rm-desc").textContent = anyActive
        ? "下载将停止。任务记录移入下载历史，可以重新下载。"
        : anyFile
          ? "任务记录移入下载历史，可以重新下载。文件保留在原位置。"
          : "文件不在原位置，只移除任务记录。";
    }
    $("rm-files-row").hidden = !anyFile && !defaultTrash;
    const cb = $("rm-files");
    $("rm-files-label").textContent = anyActive
      ? "同时把已下载的部分移到系统回收站"
      : "同时把文件移到系统回收站";
    // 右键「删除任务和文件」默认勾上；普通移除默认不勾
    cb.checked = defaultTrash;
    $("rm-confirm").hidden = false;
    $("rm-ok").textContent = "删除";
    $("rm-ok").focus();
  });
}

function closeRemove(ok) {
  const p = rmPending;
  rmPending = null;
  $("rm-confirm").hidden = true;
  if (!p) return;
  if (!ok) {
    p.resolve();
    return;
  }
  const alsoFiles = !$("rm-files-row").hidden && $("rm-files").checked;
  removeTaskCards(p.ids, alsoFiles).finally(p.resolve);
}

async function removeTaskCards(ids, alsoFiles) {
  const pending = [...new Set(ids)].filter(id => !taskRemovals.has(id));
  if (!pending.length) return;
  for (const id of pending) taskRemovals.set(id, false);
  selectRow(null);
  renderAll();

  let removed = 0;
  let failure = "";
  let restore = false;
  for (const id of pending) {
    try {
      const group = taskGroups.find(group => group.id === id);
      if (group) await removeCollection(group, alsoFiles);
      else await invoke("delete_task", { id, alsoFiles });
      taskRemovals.set(id, true);
      removed += 1;
    } catch (error) {
      failure = String(error);
      if (failure.startsWith("任务已删除")) {
        taskRemovals.set(id, true);
      } else {
        taskRemovals.delete(id);
        restore = true;
      }
    }
  }
  if (removed || pending.some(id => taskRemovals.get(id))) await loadTrash();
  if (restore) renderAll();
  if (removed && failure) toast(`已删除 ${removed} 项，${failure}`);
  else if (removed > 1) toast(alsoFiles ? `已删除 ${removed} 项，文件在系统回收站` : `已删除 ${removed} 项，记录在下载历史`);
  else if (removed) toast(alsoFiles ? "已删除，文件在系统回收站" : "已删除，记录在下载历史");
  else if (failure) toast(failure.startsWith("任务已删除") ? failure : "删除失败：" + failure);
  refreshTasks();
}

$("rm-ok")?.addEventListener("click", () => closeRemove(true));
$("rm-cancel")?.addEventListener("click", () => closeRemove(false));
$("rm-confirm")?.addEventListener("click", (e) => {
  if (e.target.id === "rm-confirm") closeRemove(false);
});

/// 删除下载记录前问一下：文件还在时可以勾「同时把文件移到系统回收站」。
/// 选了「不再询问」以后直接删、只删记录；设置里「删除记录前确认」可以重新打开。
/// 返回 null = 取消；否则 { alsoFiles }
const SKIP_HISTORY_DELETE = "sd.skipHistoryDeleteConfirm";
async function confirmHistoryDelete(recs) {
  if (localStorage.getItem(SKIP_HISTORY_DELETE) === "1") return { alsoFiles: false };
  const here = recs.filter((r) => r.fileState === "here").length;
  const files = { label: here === recs.length ? "同时把文件移到系统回收站" : `同时把文件移到系统回收站（${here} 项还在）`, checked: false };
  const never = { label: "不再询问（可在设置中打开）", checked: false, foot: true };
  const c = await askChoice({
    title: recs.length > 1 ? `删除 ${recs.length} 条下载记录？` : "删除这条下载记录？",
    desc: here ? "" : "只删除记录。",
    checks: here ? [files, never] : [never],
    buttons: [{ label: "删除", value: "yes", primary: true }],
  });
  if (!c) return null;
  if (never.checked) {
    localStorage.setItem(SKIP_HISTORY_DELETE, "1");
    setSwitch("sw-history-confirm", false);
  }
  return { alsoFiles: !!here && files.checked };
}

/// 下载历史行上的操作
async function redownloadHistory(recs) {
  const owners = new Map(recs.map(record => [record.id, historyOwner(record)]));
  const desc = [...owners.values()].some(group => group?.collection)
    ? collectionRedownloadDescription(recs.map(record => record.taskId || record.id))
    : "将这组任务重新下载到原来的保存位置。";
  if (!(await askYes(`重新下载 ${recs.length} 项？`, desc, "重新下载"))) return;
  toast("正在重新下载…");
  let ok = 0;
  let firstErr = "";
  let collectionId = "";
  for (const record of recs) {
    try {
      const group = owners.get(record.id);
      if (group && record.fileState === "offline") throw new Error("原保存位置未连接");
      if (group?.collection) {
        await redownloadCollectionEpisode(group, historyMember(group, record), record);
      } else {
        const id = await invoke("trash_redownload", { id: record.id, dir: group?.dir || null, video: null });
        if (!id) throw new Error("没有创建新的下载任务");
        if (group) {
          if (!group.ids.includes(id)) group.ids.push(id);
          group.paused = false;
          saveGroups();
        }
      }
      if (group) collectionId ||= group.id;
      ok += 1;
    } catch (error) {
      firstErr ||= error?.message || String(error);
    }
  }
  await loadTrash();
  if (ok) {
    switchView("all");
    if (collectionId) focusNewTask(collectionId);
  } else if (state.view === "trash") renderTasks();
  refreshTasks();
  syncTrashClear();
  toast(firstErr ? `已重新下载 ${ok} 项，${recs.length - ok} 项失败：${firstErr}` : `已重新下载 ${ok} 项`);
}

async function trashAction(id, act) {
  if (!id || !invoke) return;
  const hg = historyGroup(id);
  if (hg && !(state.selIds.has(id) && state.selIds.size > 1)) {
    const recs = historyRecs(hg);
    if (act === "redl") return redownloadHistory(recs);
    if (act === "open") {
      const record = recs.find(item => item.fileState === "here" && canOpenHistory(item)) || recs.find(canOpenHistory);
      return openHistoryLocation(record);
    }
    if (act === "del") {
      const ok = await confirmHistoryDelete(recs);
      if (!ok) return;
      for (const r of recs) await invoke("trash_delete", { id: r.id, alsoFiles: ok.alsoFiles }).catch((e) => toast(String(e)));
      toast("已删除历史记录");
      await loadTrash();
      if (state.view === "trash") renderTasks();
      syncTrashClear();
      return;
    }
  }
  // 多文件任务重新下载：链接可能过期，照样试，失败了任务上会提示
  const multiRec = state.trash.find((r) => r.id === id);
  if (act === "redl" && multiRec?.link?.startsWith("shandian-multi:") && !(state.selIds.has(id) && state.selIds.size > 1)) {
    if (multiRec.multi && state.settings?.settings.confirmNew) return openMultiConfirm(multiRec.multi, { trashMulti: id });
    if (!(await askYes("重新下载这个任务？", "已有的文件会移到系统回收站。网盘链接有时效，过期会提示失败。"))) return;
    await invoke("trash_redownload", { id, dir: null, video: null }).catch((e) => toast(String(e)));
    await loadTrash();
    switchView("all");
    return refreshTasks();
  }
  // 多选时对所有选中的记录生效
  if (state.selIds.has(id) && state.selIds.size > 1 && (act === "del" || act === "redl")) {
    // 选中里有合并的那条就展开成各个记录
    const recs = state.trash.filter((r) => state.selIds.has(r.id)).flatMap((r) => (historyGroup(r.id) ? historyRecs(historyGroup(r.id)) : [r]));
    if (act === "redl" && recs.some(historyOwner)) return redownloadHistory(recs);
    // 多选只问一次
    const delOk = act === "del" ? await confirmHistoryDelete(recs) : null;
    if (act === "del" && !delOk) return;
    if (act === "redl") {
      const yes = await askYes(`重新下载 ${recs.length} 项？`, "旧文件会移到系统回收站，画质和字幕用记住的选项。");
      if (!yes) return;
    }
    let ok = 0;
    for (const r of recs) {
      try {
        if (act === "del") await invoke("trash_delete", { id: r.id, alsoFiles: delOk.alsoFiles });
        else if (r.link?.startsWith("shandian-multi:")) await invoke("trash_redownload", { id: r.id, dir: null, video: null });
        else if (r.link) {
          const isBt = /^magnet:|\.torrent(\?|$)/i.test(r.link);
          await doAdd(r.link, "", !isBt && r.path ? r.path.replace(/[\\/][^\\/]*$/, "") : "", null, null, { force: true, trashId: r.id, trashHere: r.fileState === "here" });
        }
        ok += 1;
      } catch (e) {
        toast("操作失败：" + e);
      }
    }
    toast(act === "del" ? `已删除 ${ok} 条记录` : `已重新下载 ${ok} 项`);
    await loadTrash();
    if (state.view === "trash") renderTasks();
    syncTrashClear();
    return;
  }
  try {
    if (act === "redl") {
      const rec = state.trash.find((x) => x.id === id);
      if (!rec?.link) return toast("这条记录没有保存链接");
      if (historyOwner(rec)) return redownloadHistory([rec]);
      const here = rec.fileState === "here";
      // 开着新建确认时这里不问，确认框标题已经写明；关着才要先问一句
      if (here && !state.settings?.settings.confirmNew) {
        const yes = await askYes("重新下载？", "旧文件会移到系统回收站，再下载新的一份到原来的目录。", "重新下载");
        if (!yes) return;
      }
      const isBt = /^magnet:|\.torrent(\?|$)/i.test(rec.link);
      const dir = !isBt && rec.path ? rec.path.replace(/[\\/][^\\/]*$/, "") : "";
      const options = { force: true, trashId: id, trashHere: here, dir };
      if (String(id).startsWith("nas:") || state.settings?.settings.confirmNew) return askConfirm(rec.link, options);
      await submitLink(rec.link, options);
      return;
    } else if (act === "open") {
      return openHistoryLocation(state.trash.find(record => record.id === id));
    } else if (act === "del") {
      const rec = state.trash.find((x) => x.id === id);
      const ok = await confirmHistoryDelete(rec ? [rec] : []);
      if (!ok) return;
      await invoke("trash_delete", { id, alsoFiles: ok.alsoFiles });
      toast("已删除历史记录");
    }
  } catch (e) {
    toast("操作失败：" + e);
  }
  await loadTrash();
  if (state.view === "trash") renderTasks();
  syncTrashClear();
  renderSidebar();
}

function loadTrash(fresh = true) {
  if (!invoke) return Promise.resolve();
  if (trashLoad && !fresh) return trashLoad;
  const revision = ++trashRevision;
  trashLoadedAt = Date.now();
  const renderHistory = () => {
    syncTrashClear();
    if (state.view === "trash") renderAll();
  };
  trashLoad = Promise.resolve().then(async () => {
    // Show local records while checking media locations or waiting for the NAS.
    if (!trashLoaded) {
      try {
        const snapshot = await window.__TAURI__.core.invoke("trash_list", { checkFiles: false });
        if (revision !== trashRevision) return;
        state.trash = mergeTrash(snapshot);
        renderHistory();
      } catch (error) {
        if (revision !== trashRevision) return;
        trashLoadError = String(error);
      }
    }
    try {
      const records = await invoke("trash_list");
      if (revision !== trashRevision) return;
      state.trash = mergeTrash(records || []);
      trashLoadError = "";
    } catch (error) {
      if (revision === trashRevision) trashLoadError = String(error);
    }
  }).finally(() => {
    if (revision !== trashRevision) return;
    trashLoad = null;
    renderHistory();
  });
  return trashLoad;
}


// ---------- 自绘下拉框 ----------
// 原生 <select> 的弹出列表是系统矩形（方角、白底），和界面风格不搭；
// 这里把原生件藏起来，用「按钮 + 圆角菜单」接管，值仍然存在 select 上，
// 原来的 change 监听一行都不用改。

/// 外部改了 select.value 之后调它，按钮文字才不会停在旧值
function syncCustomSelects() {
  document.querySelectorAll("select.select").forEach(sel => sel._customSelect?.sync());
}
function closeCustomSelects(except) {
  let closed=false;
  document.querySelectorAll("select.select").forEach(sel => {
    const control=sel._customSelect;
    if (sel!==except && control && !control.menu.hidden) { control.close(); closed=true; }
  });
  return closed;
}

/// opts.onHover(value)：鼠标在某一项上时回调（离开菜单时回调 null），字体这类可以实时预览；
/// opts.fontItems：每一项用它自己的字体显示
function initCustomSelect(sel, opts = {}) {
  if (sel._customSelect) {
    Object.assign(sel._customSelect.opts, opts);
    sel._customSelect.sync();
    return;
  }
  opts = { ...opts };
  const wrap = sel.closest(".select-wrap");
  if (!wrap) return;
  const btn = document.createElement("button");
  btn.type = "button";
  btn.className = "select-btn";
  btn.innerHTML = `<span class="label"></span><svg class="ic"><use href="#i-chev"/></svg>`;
  wrap.insertBefore(btn, sel);
  const menu = document.createElement("div");
  menu.className = "select-menu";
  menu.hidden = true;
  wrap.appendChild(menu);
  const label = btn.querySelector(".label");

  const syncLabel = () => {
    const opt = sel.options[sel.selectedIndex];
    label.textContent = opt ? opt.textContent : "";
    btn.disabled = sel.disabled;
    if (sel.disabled) close();
  };
  sel._customSelect = { opts, sync: syncLabel, close, menu };

  // 选项没变就不重画（字体列表几百项、每项用自己的字体，重画一次要卡一下）
  let builtFor = "";
  function rebuildMenu() {
    const sig = [...sel.options].map((o) => o.value).join("|");
    if (opts.cache && sig === builtFor && menu.childElementCount) {
      [...menu.children].forEach((item, i) => item.classList.toggle("on", i === sel.selectedIndex));
      return;
    }
    builtFor = sig;
    menu.innerHTML = "";
    [...sel.options].forEach((o) => {
      const item = document.createElement("div");
      item.className = "select-item" + (o.selected ? " on" : "");
      item.textContent = o.textContent;
      if (opts.fontItems) item.style.fontFamily = `"${o.value}", sans-serif`;
      item.addEventListener("mouseenter", () => opts.onHover?.(o.value));
      item.setAttribute("role", "option");
      item.setAttribute("aria-disabled", String(o.disabled));
      item.addEventListener("click", () => {
        if (sel.disabled || o.disabled) return;
        if (sel.value !== o.value) {
          sel.value = o.value;
          syncLabel(); // 先把按钮文字换掉，别等保存
          // 冒泡：外层容器上的监听也收得到（原有直接挂在 select 上的监听不受影响）
          sel.dispatchEvent(new Event("change", { bubbles: true }));
        }
        close();
      });
      menu.appendChild(item);
    });
  }

  function open() {
    if (sel.disabled) return;
    closeCustomSelects(sel);
    rebuildMenu();
    menu.hidden = false;
    if (typeof btn.getBoundingClientRect === "function") {
      const bounds=btn.getBoundingClientRect(), clip=wrap.closest(".modal-body, .scroll, .cloud-body")?.getBoundingClientRect();
      const above=bounds.top-Math.max(4,clip?.top ?? 4)-4;
      const below=Math.min(window.innerHeight-4,clip?.bottom ?? window.innerHeight-4)-bounds.bottom-4;
      const up=below<Math.min(menu.scrollHeight,224) && above>below;
      menu.classList.toggle("above",up);
      menu.style.maxHeight=Math.max(32,Math.min(224,up?above:below))+"px";
    }
    menu.querySelector(".select-item.on")?.scrollIntoView({ block: "nearest" });
  }
  function close() {
    if (!menu.hidden) opts.onHover?.(null);
    menu.hidden = true;
  }
  menu.addEventListener("mouseleave", () => opts.onHover?.(null));
  // 预热：先在看不见的地方把菜单画一遍（字体也就载入了），真正点开时只是显示出来
  wrap.addEventListener("warm", () => {
    if (!menu.hidden) return;
    rebuildMenu();
    menu.style.visibility = "hidden";
    menu.hidden = false;
    void menu.scrollHeight;
    menu.hidden = true;
    menu.style.visibility = "";
  });

  btn.addEventListener("click", (e) => {
    e.stopPropagation();
    menu.hidden ? open() : close();
  });
  // 点外面收起；滚动设置页也收起，免得菜单悬在半空
  if (opts.documentDismiss !== false) document.addEventListener("pointerdown", (e) => {
    if (!wrap.contains(e.target)) close();
  });
  btn.addEventListener("keydown", (event) => {
    if (!opts.keyboard) return;
    if (sel.disabled) return;
    if (event.key === "Escape") { close(); event.preventDefault(); event.stopPropagation(); return; }
    if (!["ArrowDown","ArrowUp","Enter"," "].includes(event.key)) return;
    event.preventDefault();
    if (event.key === "Enter" || event.key === " ") { menu.hidden ? open() : close(); return; }
    const options=[...sel.options].filter(option => !option.disabled);
    if(!options.length)return;
    const index=options.findIndex(option => option.value===sel.value), delta=event.key==="ArrowDown"?1:-1;
    const option=options[Math.max(0,Math.min(options.length-1,index<0?0:index+delta))];
    sel.value=option.value; syncLabel(); sel.dispatchEvent(new Event("change",{bubbles:true}));
  });
  sel.closest(".scroll")?.addEventListener("scroll", close, { passive: true });

  syncLabel();
}

document.querySelectorAll("select.select").forEach(sel => initCustomSelect(sel));

// ---------- 任务右键菜单 ----------

/// 右键菜单的图标，都用界面现有的图标集。没配的留空位，文字依然对齐
const MENU_ICONS = {
  baiduCode: "i-link",
  refreshLinks:"i-link", open: "i-external", openLink: "i-link", reveal: "i-folder", folder: "i-folder", redl: "i-dl-box", redlopt: "i-dl-box",
  resume: "i-resume", pause: "i-pause", play: "i-media-play", verify: "i-check", pikpak: "i-cloud", toNas: "i-to-nas",
  toLocal: "i-to-local", xlToLocal: "i-to-local", thunder: "i-thunder", nasThunder: "i-thunder", polish: "i-doc", polishUndo: "i-history", subStyle: "i-doc", fetchSubs: "i-doc",
  files: "i-doc", copyName: "i-clipboard", copyLink: "i-link", copyPath: "i-folder", del: "i-trash", purge: "i-trash",
};
const HISTORY_MENU_ICONS = { 重新下载: "i-dl-box", 打开所在文件夹: "i-folder", 打开链接: "i-external", 复制链接: "i-link", 复制文件路径: "i-clipboard", 删除记录: "i-trash" };
function setMenuLabel(b, label, icon) {
  b.classList.add("has-ic");
  b.innerHTML = `<span class="ctx-ic">${icon ? `<svg class="ic"><use href="#${icon}"/></svg>` : ""}</span><span class="ctx-txt"></span>`;
  b.querySelector(".ctx-txt").textContent = label;
}

/// #ctx-menu 是 index.html 里的容器（CSS 已备好 .ctx-item / .ctx-sep），
/// 兜一层：万一 DOM 还没就位就自己补一个同名壳，菜单功能不至于哑掉
function ctxEl() {
  let menu = $("ctx-menu");
  if (!menu) {
    menu = document.createElement("div");
    menu.id = "ctx-menu";
    menu.className = "ctx-menu";
    document.body.appendChild(menu);
  }
  return menu;
}

function ctxOpen() {
  const menu = $("ctx-menu");
  return !!menu && !menu.hidden;
}

function closeCtx() {
  const menu = $("ctx-menu");
  if (!menu) return;
  if (tipEl?.dataset.tipOwner === "menu") hideTip();
  if (menu.dataset.owner === "drawer-files") $("files-audio-mode").setAttribute("aria-expanded", "false");
  menu.hidden = true;
  menu.classList.remove("audio-mode-menu");
  if(cloudContextMenu?.menu===menu)cloudContextMenu=null;
  delete menu.dataset.owner;
  delete menu.dataset.subtitleDrawer;
}

/// 设置页右键：只有一个「复制」，把选中的文字送进剪贴板。
/// 用 execCommand 而不是 navigator.clipboard：后者在 WebView 里要额外授权，
/// 这一段是用户主动点的，execCommand 够用也稳。
function openCopyCtx(x, y) {
  const menu = ctxEl();
  const sel = (window.getSelection()?.toString() || "").trim();
  menu.innerHTML = "";
  const b = document.createElement("button");
  b.className = "ctx-item";
  b.textContent = "复制";
  b.disabled = !sel;
  b.addEventListener("click", () => {
    closeCtx();
    try { document.execCommand("copy"); } catch (_) {}
  });
  menu.appendChild(b);
  menu.hidden = false;
  menu.style.left = x + "px";
  menu.style.top = y + "px";
  const r = menu.getBoundingClientRect();
  if (r.right > window.innerWidth) menu.style.left = Math.max(0, x - r.width) + "px";
  if (r.bottom > window.innerHeight) menu.style.top = Math.max(0, y - r.height) + "px";
}

function taskDeleteFilesLabel(count) {
  return count > 1 ? "删除任务和文件（" + count + " 项）" : "删除任务和文件";
}

function appendTaskMenuItem(menu, label, icon, run, {danger = false, warning = false} = {}) {
  const button = document.createElement("button");
  button.type = "button";
  button.className = "ctx-item" + (danger ? " danger" : "") + (warning ? " warning" : "");
  setMenuLabel(button, label, icon);
  button.addEventListener("click", () => { closeCtx(); run(); });
  menu.appendChild(button);
  return button;
}

function appendTaskMenuSeparator(menu) {
  const divider = document.createElement("div");
  divider.className = "ctx-sep";
  menu.appendChild(divider);
}

function showTaskPointerMenu(menu, x, y) {
  menu.hidden = false;
  menu.style.left = x + "px";
  menu.style.top = y + "px";
  const rect = menu.getBoundingClientRect();
  if (rect.right > window.innerWidth) menu.style.left = Math.max(0, x - rect.width) + "px";
  if (rect.bottom > window.innerHeight) menu.style.top = Math.max(0, y - rect.height) + "px";
}

/// 任务行右键：按状态出菜单项（对齐 Mac 的 ItemMenu），钉在鼠标位置。
function openCtx(x, y, id) {
  const menu = ctxEl();
  const t = state.tasks.find((q) => q.id === id);
  if (!t) return;
  menu.innerHTML = "";
  const item = (act, label, danger) => appendTaskMenuItem(menu, label, MENU_ICONS[act], () => taskAction(id, act), {
    danger, warning:act === "fetchSubs" || act === "retrySubs",
  });
  const sep = () => appendTaskMenuSeparator(menu);

  const picked0 = multiFor(t.id);
  if (isGroup(t.id)) {
    if (groupMembers(t.id).some(task => !task.missing && task.fileState !== "offline")) {
      item("folder", "打开文件夹");
    }
  } else {
    if (t.status === "done" && !t.missing) item("open", "打开文件");
    if (picked0.length > 1) item("reveal", "打开所在文件夹");
  }
  // 原始链接：http(s) 直接开浏览器，磁力交给装了关联的 BT 客户端
  const baiduJob = String(t.id).startsWith("bd:");
  if (taskSourceLink(t)) item("openLink", baiduJob ? "打开原分享" : "打开链接");
  if (baiduJob && !isOwnBaiduShare(t) && ["pause", "error"].includes(t.status)) {
    item("baiduCode", "填写提取码");
  }
  if (t.status!=="done" && canCloudRefresh(t)) item("refreshLinks", "重新获取地址并续传");
  // 多选时菜单作用于所有选中项：看里面有哪些状态，文字带上适用的数量
  const picked = multiFor(t.id);
  const many = picked.length > 1;
  const nDone = picked.filter((x) => x.status === "done" && !String(x.id).startsWith("xl:")
    && (!many || !String(x.id).startsWith("bd:")) && x.meta?.req?.url).length;
  const nStopped = picked.filter((x) => x.status === "pause" || x.status === "error").length;
  const nActive = picked.filter((x) => ACTIVE.has(x.status)).length;
  if (nDone) {
    if (!many && t.meta?.req?.labels?.baiduHashMismatch === "true") item("redl", "重新下载");
    else if (many) item("redl", `重新下载（${nDone} 项）`);
    // 关了新建确认就没地方换清晰度、保存位置了，这里给个单次入口
    if (!many && t.meta?.req?.labels?.baiduHashMismatch !== "true" && !t.collectionFiles && !state.settings?.settings.confirmNew) item("redlopt", "重新下载（选择选项）");
  }
  if (many) {
    if (nStopped) item("resume", `继续（${nStopped} 项）`);
    if (nActive) item("pause", `暂停（${nActive} 项）`);
  }
  // 换内核后进度对不上、或卡在最后一点时用。内核只有运行中的 BT 任务才能校验
  if (t.status === "running" && isBt(t) && !String(t.id).startsWith("xl:") && t.shandianVerification !== "checking") item("verify", "重新检查已下载文件");
  const thunderTargets = picked.filter(canThunder);
  if (thunderInfo.installed && thunderTargets.length) {
    const label = thunderTargets.every(isBt) ? "交给迅雷（推荐）" : "交给迅雷";
    item("thunder", many ? `${label} · ${thunderTargets.length} 项` : label);
  }
  if (canCloudOffline(t)) attachCloudSubmenu(menu,t);
  // 迅雷任务转回闪电本机。配了 NAS 时上面的互转已经给了这一项
  if (!many && String(t.id).startsWith("xl:") && t.status !== "done" && !window.__nasUsable?.()) item("xlToLocal", "转到本机");
  sep();
  if (!many && canRestoreSubtitle(t)) item("polishUndo", "恢复原字幕");
  if (!many && t.subsFetchable) item("fetchSubs", subtitleState(t).checked ? "重查字幕" : "获取字幕");
  const unified = state.view === "done" && !many && (canGenerateCompletedSubtitle(t, true) || canGenerateCompletedSubtitle(t));
  if (unified) appendTaskMenuItem(menu, "生成字幕…", "i-subtitle-service", () => {
    const control = completedSubtitleAnchor(t.id);
    if (control) openCompletedSubtitleMenu(control, t);
  });
  const batch = state.view === "done" && (many || t.collectionFiles)
    ? [...new Set(picked.filter(task => canGenerateCompletedSubtitle(task, true)).map(task => task.id))] : [];
  const batchIds = new Set(batch);
  if (batch.length) {
    const caption = picked.filter(task => batchIds.has(task.id)).every(hasExistingDownloadedSubtitle) ? "批量重新生成字幕…" : "批量生成字幕…";
    appendTaskMenuItem(menu, caption + "（" + batch.length + " 项）", "i-subtitle-service",
      () => openCompletedBatchSubtitleMenu({left:x,right:x,top:y,bottom:y},
        () => batch.map(findSubtitleTask).filter(Boolean)));
  }
  for (const [mode, candidates] of subtitleActionGroups(picked)) {
    const targets = Object.hasOwn(LOCAL_SUBTITLE_PAIRS, mode)
      ? candidates.filter(task => !unified && !batchIds.has(task.id)) : candidates;
    if (!targets.length) continue;
    const count = t.collectionFiles || many ? `（${targets.length} 项）` : "";
    const polish = item("polish", SUBTITLE_ACTIONS[mode].label + count);
    polish.replaceWith(polish.cloneNode(true));
    menu.lastElementChild.addEventListener("click", () => { closeCtx(); processSubtitleTasks(targets, mode); });
  }
  const restoreTargets = t.collectionFiles ? picked.filter(canRestoreSubtitle) : [];
  if (restoreTargets.length) {
    const restore = item("polishUndo", `恢复原字幕（${restoreTargets.length}）`);
    restore.replaceWith(restore.cloneNode(true));
    menu.lastElementChild.addEventListener("click", () => { closeCtx(); processSubtitleTasks(restoreTargets, "restore"); });
  }
  if (state.view === "done" && (many || t.collectionFiles)) {
    const batchExport = picked.filter(task => task.subtitleExportLocal === true && isCompletedLocalSubtitleVideo(task) && canExportSubtitledVideo(task));
    if (batchExport.length) appendTaskMenuItem(menu, "批量导出带字幕视频…（" + batchExport.length + " 项）", "i-film",
      () => exportSelectedSubtitledVideos(batchExport, {unit:"项"}));
  } else if (picked.length === 1 && canExportSubtitledVideo(picked[0])) {
    const button = item("subExport", "导出带字幕视频…");
    const direct = button.cloneNode(true);
    button.replaceWith(direct);
    direct.addEventListener("click", () => { closeCtx(); exportSubtitledVideo(picked[0]); });
  }
  const styleIds = picked.filter(canBatchStyleDownloadedSubtitle).map((x) => x.id);
  const collectionSelection = t.collectionFiles || picked.some(task => collectionForEpisode(task.id));
  if (styleIds.length) {
    const b = item("subStyle", collectionSelection ? `字幕样式…（${styleIds.length} 集有字幕）` : styleIds.length > 1 ? `字幕样式…（${styleIds.length} 项）` : "字幕样式…");
    b.replaceWith(b.cloneNode(true));
    menu.lastElementChild.addEventListener("click", () => { closeCtx(); openSubStyle(styleIds); });
  }
  if (collectionSelection) {
    const missing = missingSubtitleTasks(picked).filter(task => !isFetchingTaskSubtitles(task));
    if (missing.length) {
      const b = item("fetchSubs", `补字幕（${missing.length} 集缺字幕）`);
      b.replaceWith(b.cloneNode(true));
      menu.lastElementChild.addEventListener("click", () => { closeCtx(); fetchSubtitlesBatch(missing); });
    }
  }
  const roots = copyTaskRoots(id);
  const count = size => size > 1 ? "（" + size + " 项）" : "";
  const urls = new Set(roots.map(taskSourceLink).filter(Boolean));
  item("copyName", "复制名称" + count(roots.length));
  if (urls.size) item("copyLink", "复制链接" + count(urls.size));
  item("copyPath", "复制完整路径" + count(roots.length));
  // 文案按状态区分：下载中 = 取消下载；已完成 = 删除（进下载历史）
  const countText = many ? `（${picked.length} 项）` : "";
  if (many && nActive && nActive + nStopped < picked.length) item("del", `移除${countText}`);
  else if (many && t.status === "done") item("del", `删除${countText}`);
  else if (many) item("del", `取消下载${countText}`);
  item("purge", taskDeleteFilesLabel(picked.length), true); // 文件进系统回收站，danger 红

  showTaskPointerMenu(menu, x, y);
}

// ---------- 事件绑定 ----------

document.querySelectorAll("[data-view]").forEach((b) => {
  b.addEventListener("click", () => switchView(b.dataset.view));
});

document.querySelectorAll("[data-pick]").forEach((b) => {
  b.addEventListener("click", () => pickDir(b.dataset.pick));
});

document.querySelectorAll("[data-reset]").forEach((b) => {
  b.addEventListener("click", () => resetDir(b.dataset.reset));
});

document.querySelectorAll("[data-open]").forEach((b) => {
  b.addEventListener("click", async () => {
    const p = state.settings?.[b.dataset.open]?.path;
    if (!p) return;
    try { await invoke("open_dir", { path: p }); } catch (e) { toast("打不开：" + e); }
  });
});

document.querySelectorAll("[data-theme-set]").forEach((b) => {
  b.addEventListener("click", () => {
    const v = b.dataset.themeSet;
    setTheme(v); // 先变，别等磁盘写完才刷新
    if (!state.settings) return;
    state.settings.settings.theme = v;
    saveSettings();
  });
});

document.querySelectorAll("[data-install]").forEach((b) => {
  b.addEventListener("click", () => installTool(b.dataset.install));
});

$("set-max").addEventListener("change", async (e) => {
  state.settings.settings.maxRunning = Number(e.target.value);
  await saveSettings();
  startWaiting();
});

/// 内核只在有任务结束时才从等待队列里取，调大同时下载数不会触发，所以这里按空位补上。
/// 一条一条来：没有空位时再「继续」，内核会暂停正在下载的任务来腾位置
async function startWaiting() {
  const mine = state.tasks.filter((t) => !/^(v:|nas:)/.test(String(t.id)));
  let free = state.settings.settings.maxRunning - mine.filter((t) => t.status === "running").length;
  for (const t of mine.filter((x) => x.status === "wait")) {
    if (free-- <= 0) break;
    await invoke("resume_task", { id: t.id }).catch(() => {});
  }
  refreshTasks();
}

$("set-max-videos").addEventListener("change", (e) => {
  state.settings.settings.maxVideos = Number(e.target.value);
  saveSettings();
});
$("set-seed-ratio").addEventListener("change", (e) => {
  state.settings.settings.seedRatio = Number(e.target.value);
  saveSettings();
});
$("set-seed-time").addEventListener("change", (e) => {
  state.settings.settings.seedTime = Number(e.target.value);
  saveSettings();
});

$("set-limit").addEventListener("change", (e) => {
  state.settings.settings.downloadLimit = Number(e.target.value);
  saveSettings();
});

// 系统卡片：每点一下立刻存盘，不等用户去点「保存」
function bindSwitch(id, key, show = on => setSwitch(id, on)) {
  $(id)?.addEventListener("click", () => {
    if (!state.settings) return;
    const on = !state.settings.settings[key];
    state.settings.settings[key] = on;
    show(on);
    saveSettings();
  });
}

bindSwitch("sw-button-hover-hints", "buttonHoverHints", applyButtonHoverHints);
bindSwitch("sw-notify", "notifyOnFinish");
bindSwitch("sw-sleep", "preventSleep");
bindSwitch("sw-clip", "watchClipboard");
bindSwitch("sw-ghmirror", "githubMirror");
$("set-relay")?.addEventListener("change", (e) => {
  if (!state.settings) return;
  state.settings.settings.relay = e.target.value;
  saveSettings();
});
bindSwitch("sw-confirm", "confirmNew");
// 删除下载记录前确认：存在本机界面里，和删除时的「不再询问」是同一个开关
setSwitch("sw-history-confirm", localStorage.getItem(SKIP_HISTORY_DELETE) !== "1");
$("sw-history-confirm")?.addEventListener("click", () => {
  const on = localStorage.getItem(SKIP_HISTORY_DELETE) === "1";
  if (on) localStorage.removeItem(SKIP_HISTORY_DELETE);
  else localStorage.setItem(SKIP_HISTORY_DELETE, "1");
  setSwitch("sw-history-confirm", on);
});
bindSwitch("sw-polish", "subtitlePolish");
$("set-polish-mode")?.addEventListener("change", (e) => {
  if (!state.settings) return;
  state.settings.settings.polishMode = e.target.value;
  saveSettings();
});
$("set-polish-model")?.addEventListener("change", async (e) => {
  if ($("subtitle-ai-provider").value === "llamacpp") {
    const manual = e.target.value === MANUAL_SUBTITLE_MODEL;
    $("subtitle-ai-model-manual-row").hidden = !manual;
    if (manual) {
      showLocalSubtitleConfig(true);
      $("subtitle-ai-model").focus();
    } else {
      void rememberSubtitleSelection(subtitleModelDraft());
    }
    return;
  }
  if (!state.settings) return;
  state.settings.settings.polishModel = e.target.value;
  await saveSettings();
  void refreshSubtitleService();
});

// 开机启动不在 settings.json 里，状态以注册表为准，所以单独问后端
/// 设置页的「浏览器扩展」：扩展有没有连上来、扩展文件夹在哪。
/// 扩展每 10 分钟 ping 一次，所以这里 10 秒刷一次就够（进设置页时立刻刷一次）。
let extensionStatusRequest = null;

function renderExtensionPageAction(button, browser) {
  const opens = button.dataset.extensionPageAction === "open";
  const name = browser === "edge" ? "Edge" : "Chrome";
  const label = opens ? "打开扩展页" : "复制地址";
  if (button.textContent !== label) button.textContent = label;
  button.setAttribute("aria-label", opens ? "打开 " + name + " 扩展页" : "复制 " + name + " 扩展页地址");
}

function renderExtensionStatus(rows) {
  for (const browser of ["chrome", "edge"]) {
    const el = $("ext-state-" + browser);
    const action = $("btn-ext-" + browser);
    if (!el || !action) continue;
    const status = rows.find(row => row.browser === browser);
    const kind = status?.state;
    const version = status?.version ? " · " + status.version : "";
    const labels = {
      connected: "已连接" + version,
      enabled: "已启用，尚未连接",
      older: "需重新加载" + version,
      disabled: "扩展已停用",
      notDetected: "未检测到扩展",
      unavailable: "暂时无法检查",
      browserMissing: "未检测到浏览器",
    };
    const label = labels[kind] || "暂时无法检查";
    if (el.textContent !== label) el.textContent = label;
    el.title = kind === "older" && status.bundledVersion
      ? label + "。随包版本：" + status.bundledVersion + "。在扩展管理页重新加载；如加载的是另一份目录，请检查扩展文件夹路径。"
      : kind === "enabled" ? "扩展已启用，闪电还没收到连接信号。请保持此浏览器和闪电打开，稍后点「重新检查」。" : label;
    el.classList.toggle("ok", kind === "connected");
    el.classList.toggle("ext-attention", kind === "older" || kind === "disabled" || kind === "enabled");
    action.hidden = kind === "browserMissing";
    action.dataset.extensionPageAction = kind === "connected" || kind === "enabled" ? "open" : "copy";
    if (!action.disabled) renderExtensionPageAction(action, browser);
  }
}

function refreshExt() {
  if (!invoke) return;
  if (!extensionStatusRequest) {
    extensionStatusRequest = (async () => {
      try {
        const rows = await invoke("extension_browser_status");
        renderExtensionStatus(Array.isArray(rows) ? rows : []);
      } catch (_) {
        renderExtensionStatus([]);
      } finally {
        extensionStatusRequest = null;
      }
    })();
  }
  return extensionStatusRequest;
}

async function refreshExtensionFolder() {
  const el = $("ext-dir");
  if (!invoke || !el) return;
  try {
    const dir = await invoke("extension_dir");
    el.textContent = dir || "—";
    el.title = dir || "";
  } catch (_) {
    el.textContent = "暂时无法读取";
    el.title = "";
  }
}

async function loadAutostart() {
  if (!invoke) return;
  try { setSwitch("sw-autostart", await invoke("autostart_status")); } catch (e) { /* 读不到就当没开 */ }
}

$("sw-autostart")?.addEventListener("click", async () => {
  const el = $("sw-autostart");
  const on = !el.classList.contains("on");
  try {
    await invoke("set_autostart", { enabled: on });
    setSwitch("sw-autostart", on);
    toast(on ? "已设置为开机自动启动" : "已取消开机自动启动");
  } catch (e) {
    toast("设置失败：" + e);
  }
});

// 剪贴板里出现能下的链接：直接填进输入框，用户按回车就投
if (!DIALOG && window.__TAURI__?.event?.listen) {
  let conflictQueue = Promise.resolve();
  // 创建任务前查到同名：任务还没建，选完才建。关闭 = 不下
  // 右下角卡片点了重新登录
  window.__TAURI__.event.listen("collection-notice-open", ({ payload }) => {
    if (!state.tasks.some(task => task.id === payload.id)) return;
    if (payload.action === "open") {
      revealTask(payload.id);
      openFilesPanel(payload.id);
    } else {
      openGroupFolder(groupMembers(payload.id));
    }
  });
  window.__TAURI__.event.listen("cloud-account-relink", ({payload}) => openCloudAccounts(payload.target==="nas"?"nas:":"", null, payload.provider));
  // 多文件任务：整组只问一次
  window.__TAURI__.event.listen("multi-conflict", ({ payload: { token, name, dir, total, existing } }) => {
    conflictQueue = conflictQueue.then(async () => {
      const action = await askChoice({
        title: "保存位置已有部分文件",
        desc: `「${name}」的 ${total} 个文件里，有 ${existing} 个已在 ${dir} 里。`,
        buttons: [
          { label: "加存下载", value: "saveas" },
          { label: "重新下载", value: "recycle" },
          { label: existing === total ? "全部跳过" : "跳过已有文件", value: "skip", primary: true },
        ],
      });
      const settle = multiPendingSettle;
      multiPendingSettle = null;
      await invoke("multi_conflict", { token, action: action || "cancel" }).catch((e) => toast(String(e)));
      if (action === "recycle" || action === "saveas") await settleMulti(settle);
      refreshTasks();
    });
  });
  window.__TAURI__.event.listen("name-conflict-new", ({ payload: { token, name, dir, bt, complete, url } }) => {
    conflictQueue = conflictQueue.then(async () => {
      const action = await askChoice({
        title: complete ? "这个种子已经下载完成" : "保存位置已有同名内容",
        desc: `「${name}」已在 ${dir} 里。`,
        buttons: complete ? [
          { label: "加存下载", value: "saveas" },
          { label: "重新下载", value: "recycle" },
          { label: "打开文件夹", value: "folder", primary: true },
        ] : bt ? [
          { label: "加存下载", value: "saveas" },
          { label: "重新下载", value: "recycle" },
          { label: "继续下载", value: "verify", primary: true },
        ] : [
          { label: "重新下载", value: "recycle" },
          { label: "加存下载", value: "saveas", primary: true },
        ],
      });
      const xl = xlWaiting.get(url);
      xlWaiting.delete(url);
      const moved = xl && action && action !== "cancel" && action !== "folder";
      if (moved) await invoke("forget_task", { id: xl.id }).catch(() => {});
      await invoke("name_conflict_new", { token, action: action || "cancel" }).catch((e) => toast(String(e)));
      if (moved) await xl.spot();
      refreshTasks();
      loadTrash();
    });
  });
  // BT 任务元数据到了、发现目录里有同名内容：后端已暂停任务，一条条问
  window.__TAURI__.event.listen("name-conflict", ({ payload: { id, name, dir, bt } }) => {
    conflictQueue = conflictQueue.then(async () => {
      const action = await askChoice({
        title: "保存位置已有同名内容",
        desc: `「${name}」已在 ${dir} 里。`,
        // 右上角关闭 = 取消这条任务
        buttons: bt ? [
          { label: "加存下载", value: "saveas" },
          { label: "重新下载", value: "recycle" },
          { label: "继续下载", value: "verify", primary: true },
        ] : [
          { label: "重新下载", value: "recycle" },
          { label: "加存下载", value: "saveas", primary: true },
        ],
      });
      await invoke("name_conflict_resolve", { id, action: action || "cancel", name, bt }).catch((e) => toast(String(e)));
      refreshTasks();
    });
  });
  window.__TAURI__.event.listen("wechat-login-required", ({ payload }) => {
    if (wechatShareUrl(payload)) void wechatGuide(payload, true);
  });

  // 最大化时 Rust 会通知一声：圆角要切成方角，不然屏幕四角会漏出桌面
  window.__TAURI__.event.listen("win-max", (ev) => {
    document.body.classList.toggle("maxed", ev.payload === true);
  });

  // 托盘菜单里点了暂停／继续，或者完成通知弹出来之后，界面得跟着刷新，
  // 否则用户从托盘回来会看到进度卡住不动。
  window.__TAURI__.event.listen("tasks-changed", () => {
    refreshTasks();
  });

  // 剪贴板浮窗点了「下载」：和粘贴框同一条路（开着确认就弹选项，字幕画质都在里面选），
  // 别再直接 invoke add_task——那样永远看不到字幕/画质选项
  window.__TAURI__.event.listen("float-download", async (ev) => {
    const links = Array.isArray(ev.payload) ? ev.payload : [];
    if (!links.length) return;
    pendingLinks = links.map((url) => ({ url, opts: {} }));
    nextPending();
  });

  // 浏览器扩展投来的任务：跟粘贴链接同一条路（确认框或直接投），
  // headers 是网盘直链的鉴权头，name 是扩展解析出的文件名，都要带下去
  // 交给迅雷后迅雷那边没接住（比如在迅雷里取消了新建）：撤回，原任务回到这里接着下
  window.__TAURI__.event.listen("thunder-abandoned", ({ payload }) => {
    const back = payload?.back ? "，改回由闪电全能下载继续下载" : "";
    if (payload?.duplicate) thunderDuplicateNotice(`迅雷已有这条任务${back}`);
    else toast(payload?.cancelled ? `已取消交给迅雷${back}` : `迅雷没有接收「${payload?.name || "任务"}」${back}`);
    refreshTasks();
  });
  // 迅雷的新建窗口没能自动确认：窗口已放回屏幕最前，请用户自己点
  window.__TAURI__.event.listen("thunder-stuck", ({ payload }) => {
    toast(`迅雷的新建窗口在等你确认「${payload?.name || "任务"}」，请在迅雷里点「立即下载」或取消`);
  });
  window.__TAURI__.event.listen("pikpak-linked", () => {
    toast("本机 PikPak 已关联");
    loadPikpak();
  });
  window.__TAURI__.event.listen("mcp-add", ({ payload }) => {
    if (!payload?.url) return;
    submitLink(payload.url, { confirm: true, mcpTarget: payload.target }).catch(error => toast(String(error)));
  });

  window.__TAURI__.event.listen("subtitle-folder-drop", ({payload}) => {
    if (!Array.isArray(payload) || !payload.length) return;
    if (state.view === "local-subtitle") void importLocalSubtitleFolders(payload);
    else toast("把文件夹拖到「生成字幕」页面即可批量生成字幕");
  });

  window.__TAURI__.event.listen("subtitle-media-drop", ({payload}) => {
    if (!Array.isArray(payload)) return;
    if (state.view === "local-subtitle") return importLocalSubtitleFiles(payload);
    for (const path of payload) void submitLink(path);
  });

  window.__TAURI__.event.listen("ext-add", (ev) => {
    const p = ev.payload || {};
    const url = String(p.url || "").trim();
    if (!url) return;
    if (p.collection) return submitLink(url, { collection: true });
    if (BAIDU_SHARE.test(url)) return submitLink(url, {
      baiduCodeRequired: p.baiduCodeRequired === true,
      baiduSelection: p.baiduSelection,
      name: p.name || "",
    });
    if (isFeishuDocument(url)) return submitLink(url);
    // 网盘助手推文件夹是一个文件一次请求：攒一小会儿，合成一个确认框
    const size = Number.isSafeInteger(p.sizeBytes) && p.sizeBytes >= 0 ? p.sizeBytes : undefined;
    const sizeLabel = typeof p.sizeLabel === "string" && /^\d+(?:\.\d+)? [KMGT]?B$/.test(p.sizeLabel) ? p.sizeLabel : "";
    if (p.browserHandoffId) {
      pendingLinks.push({ url, opts: { name: p.name || "", headers: p.headers, size, sizeLabel, browserHandoffId: p.browserHandoffId } });
      if (!openDialogs.size) return nextPending();
      return;
    }
    extBuffer.push({ url, name: p.name || "", headers: Array.isArray(p.headers) ? p.headers : null, size, sizeLabel });
    clearTimeout(extTimer);
    if (p.group) extTimer = setTimeout(flushExtBuffer, 1500);
    else flushExtBuffer();
  });

  window.__TAURI__.event.listen("ext-grab", ({ payload }) => openGrab(payload?.links || [], payload || {}));
  window.__TAURI__.event.listen("ext-quark-share", ({ payload }) => {
    if (!payload?.url || !payload.selection) return;
    pendingLinks.push({url:payload.url, opts:{browserSelection:payload.selection}});
    if (!openDialogs.size && !pushOpening) void nextPending();
  });
  window.__TAURI__.event.listen("browser-handoff-retry", ({ payload }) => {
    toast(payload ? "原下载无法继续，请回网页再点下载，下一次会由浏览器保存。"
      : "原下载无法继续，请暂时关闭扩展的接管下载，再回网页重新下载。");
  });

  // 更新进度由后端推过来：下载带百分比，安装不带
  window.__TAURI__.event.listen("update-progress", ({ payload }) => {
    if (!payload) return;
    if (payload.phase === "checking") {
      downloadingUpdate = true;
      showUpdateState("正在确认最新版本…");
      return;
    }
    if (payload.phase === "selected") {
      availableUpdate = { version: payload.version, canInstall: true };
      downloadingUpdate = true;
      showUpdateState("正在准备 " + payload.version + "…");
      return;
    }
    if (payload.phase === "unavailable") {
      availableUpdate = null;
      downloadingUpdate = false;
      showUpdateState(payload.message);
      return;
    }
    if (!downloadingUpdate || (!["retry", "failed"].includes(payload.phase) && payload.version !== availableUpdate?.version)) return;
    if (payload.phase === "retry" || payload.phase === "failed") {
      downloadingUpdate = false;
      showUpdateState(payload.message || "安装已关闭，可重试");
      return;
    }
    downloadingUpdate = true;
    showUpdateState(payload.phase === "installing" ? "正在安装…" :
      payload.phase === "verifying" ? "正在校验…" : "下载 " + Math.round(payload.percent || 0) + "%");
  });
}

$("player-close").addEventListener("click", closePlayer);
// 点遮罩空白处也关，和确认框一致
$("player").addEventListener("click", (e) => { if (e.target.id === "player") closePlayer(); });

$("engine-btn").addEventListener("click", (e) => { e.stopPropagation(); toggleEngine(); });
// 侧栏那行提示（只有异常时可见）：点整行直接重启
document.querySelector(".engine")?.addEventListener("click", () => {
  if (!state.engineRunning && !state.busy) toggleEngine();
});
// 设置 → 关于 → 重启内核
$("btn-engine-restart")?.addEventListener("click", async () => {
  if (!invoke || state.busy) return;
  try {
    await invoke("engine_stop");
  } catch (e) {}
  state.engineRunning = false;
  await toggleEngine();
});
$("pause-all").addEventListener("click", pauseAll);
$("start-all").addEventListener("click", startAll);
// 新建下载：弹居中弹窗贴链接（老做法焦点从顶栏跳到底部输入框，很怪）
function openViewCreate() {
  if (state.view === "local-subtitle") return pickLocalSubtitleVideo();
  return openNewSheet();
}
$("new-btn").addEventListener("click", openViewCreate);
async function openSubtitleServiceSettings() {
  hideTip();
  await switchView("settings");
  const heading = $("subtitle-tools-heading");
  heading?.scrollIntoView({block:"start"});
  heading?.focus({preventScroll:true});
}
const subtitleBatchButton = document.createElement("button");
subtitleBatchButton.id = "subtitle-batch-btn";
subtitleBatchButton.type = "button";
subtitleBatchButton.className = "ghost sm";
subtitleBatchButton.hidden = true;
subtitleBatchButton.textContent = "批量操作";
subtitleBatchButton.dataset.tip = "处理所选任务";
subtitleBatchButton.setAttribute("aria-haspopup", "menu");
subtitleBatchButton.addEventListener("click", event => {
  event.stopPropagation();
  if (state.view === "local-subtitle") openLocalSubtitleActions(event.currentTarget, localSubtitleJobsForKeys(localSubtitleSelection));
  else if (state.view === "done" && state.selIds.size > 1) {
    const rect = event.currentTarget.getBoundingClientRect();
    const id = [...state.selIds].find(key => state.tasks.some(task => task.id === key));
    if (id) openCtx(rect.left, rect.bottom, id);
  }
});
$("sel-count")?.after(subtitleBatchButton);
// 关于信息在设置页底部：版本号、内核状态与端口、数据目录
document.querySelector("[data-open-engine]")?.addEventListener("click", async () => {
  if (!state.engine?.data_dir) return;
  try { await invoke("open_dir", { path: state.engine.data_dir }); } catch (e) { toast("打不开：" + e); }
});
document.addEventListener("keydown", (e) => {
  if ((e.ctrlKey || e.metaKey) && !e.shiftKey && !e.altKey && e.key.toLowerCase() === "b") {
    e.preventDefault();
    $("win-max")?.click(); // 最大化 / 恢复
  }
  if ((e.ctrlKey || e.metaKey) && !e.shiftKey && !e.altKey && e.key.toLowerCase() === "m") {
    e.preventDefault();
    $("win-min")?.click(); // 最小化
  }
  // Ctrl+Q 彻底退出（关窗口只是收进托盘）
  if ((e.ctrlKey || e.metaKey) && !e.shiftKey && !e.altKey && e.key.toLowerCase() === "q") {
    e.preventDefault();
    invoke("quit_app").catch(() => {});
  }
});
document.addEventListener("paste", (e) => {
  if (DIALOG || e.defaultPrevented || e.target.closest?.("input, textarea, [contenteditable], .modal-mask")) return;
  if (state.view === "settings" || document.querySelector(".modal-mask:not([hidden])")) return;
  const text = e.clipboardData?.getData("text/plain") || "";
  if (!linksWithBaiduCode(text).length) return;
  e.preventDefault();
  openNewSheet(text);
});

document.addEventListener("keydown", (e) => {
  if (e.key === "Escape") {
    if (closeCustomSelects()) { e.preventDefault(); e.stopImmediatePropagation(); return; }
    if (closeChoice) return closeChoice(null);
    if (ctxOpen()) return closeCtx();
    if (!$("player").hidden) return closePlayer();
    const sheet = $("new-sheet");
    if (sheet && !sheet.hidden) return closeNewSheet();
    if (!$("rm-confirm").hidden) return closeRemove(false);
    if (!$("confirm").hidden) closeConfirm();
    return;
  }
  if (state.view === "local-subtitle") {
    if (e.defaultPrevented || e.isComposing || DIALOG || ctxOpen() || localSubtitleRowDragging || localSubtitleBoxSelecting ||
        e.target.closest?.("input, textarea, select, [contenteditable]:not([contenteditable=false])") ||
        document.querySelector(".modal-mask:not([hidden]), .player-mask:not([hidden])")) return;
    if (isSelectAllShortcut(e)) {
      if (selectAllVisibleLocalSubtitleRows()) e.preventDefault();
    } else if (e.key === "Delete" && !e.repeat && !e.ctrlKey && !e.metaKey && !e.altKey && !e.shiftKey && localSubtitleSelection.size) {
      e.preventDefault();
      void removeLocalSubtitleSelection(new Set(localSubtitleSelection));
    } else if ((e.key === "ArrowDown" || e.key === "ArrowUp") && e.target.matches?.(LOCAL_SUBTITLE_ROW_SELECTOR)) {
      const rows = visibleLocalSubtitleRows();
      const i = rows.indexOf(e.target);
      const next = rows[i + (e.key === "ArrowDown" ? 1 : -1)];
      e.preventDefault();
      if (next) {
        selectLocalSubtitleRow(next, {range:e.shiftKey,add:e.ctrlKey || e.metaKey,focus:true});
        next.scrollIntoView({block:"nearest"});
      }
    }
    return;
  }
  if (isSelectAllShortcut(e) && !$("pane-downloads").hidden && !ctxOpen() &&
      !document.querySelector(".modal-mask:not([hidden]), .player-mask:not([hidden])")) {
    if (filesPanelId && filesList.length) {
      e.preventDefault();
      setDrawerSelection(true);
      drawerAnchor ??= drawerFileKey(filesList[0]);
    } else if (!e.target.closest?.("#files-panel") && selectAllVisibleTasks()) e.preventDefault();
    return;
  }
  // 方向键和单条任务的快捷键只在任务行有焦点时处理。
  const row = e.target.closest?.("#task-list .task");
  if (!row || e.target !== row) return;
  const rows = [...$("task-list").querySelectorAll(".task")];
  const i = rows.indexOf(row);
  if (e.key === "ArrowDown" || e.key === "ArrowUp") {
    e.preventDefault(); // 别跟着方向键滚页面
    const next = rows[e.key === "ArrowDown" ? Math.min(i + 1, rows.length - 1) : Math.max(i - 1, 0)];
    if (next) {
      selectRow(next.dataset.id);
      next.focus();
    }
  } else if (e.key === " " || e.key === "Enter") {
    e.preventDefault(); // 空格别把页面滚下去
    primaryAction(row.dataset.id);
  } else if (e.key === "Delete") {
    e.preventDefault();
    taskAction(row.dataset.id, "del"); // 走行内按钮那套移除流程
  }
});

$("search").addEventListener("input", (e) => {
  if (state.view === "settings") return filterSettings(e.target.value);
  if (state.view === "local-subtitle") {
    localSubtitleQuery = e.target.value;
    return renderLocalSubtitleTasks();
  }
  state.query = e.target.value;
  renderTasks();
});

// 搜索历史：样式和新建下载的保存目录下拉一致，悬停露出 × 删除单条。
// 下载列表和设置页各记各的，存在本机界面，最多 20 条
(() => {
  const inp = $("search");
  const box = inp.closest(".search");
  const menu = document.createElement("div");
  menu.id = "search-history";
  menu.className = "ctx-menu cf-dir-menu";
  menu.hidden = true;
  menu.style.position = "fixed";
  document.body.appendChild(menu);
  const key = () => state.view === "settings" ? "sd.searchHistory.settings"
    : state.view === "local-subtitle" ? "sd.searchHistory.localSubtitles" : "sd.searchHistory";
  const load = () => {
    try { return JSON.parse(localStorage.getItem(key()) || "[]"); } catch { return []; }
  };
  const save = (list) => localStorage.setItem(key(), JSON.stringify(list.slice(0, 20)));
  const remember = () => {
    const q = inp.value.trim();
    if (q) save([q, ...load().filter((x) => x !== q)]);
  };
  const close = () => { menu.hidden = true; };
  let typing = false;
  function draw() {
    // 点开时列全部（框里留着上次的词也一样）；正在输入时只列相关的
    const q = typing ? inp.value.trim().toLowerCase() : "";
    const list = load().filter((x) => x.toLowerCase().includes(q) && !(typing && x.toLowerCase() === q));
    if (!list.length) return close();
    menu.innerHTML = "";
    for (const text of list) {
      const row = document.createElement("div");
      row.className = "cf-row";
      const b = document.createElement("button");
      b.className = "ctx-item";
      b.textContent = text;
      b.title = text;
      // mousedown 里阻止默认：焦点留在输入框，不触发失焦
      b.addEventListener("mousedown", (ev) => ev.preventDefault());
      b.addEventListener("click", () => {
        inp.value = text;
        inp.dispatchEvent(new Event("input", { bubbles: true }));
        remember();
        close();
      });
      const del = document.createElement("button");
      del.className = "cf-del";
      del.title = "删除这条搜索历史";
      del.innerHTML = '<svg class="ic"><use href="#i-x"/></svg>';
      del.addEventListener("mousedown", (ev) => ev.preventDefault());
      del.addEventListener("click", (ev) => {
        ev.stopPropagation();
        save(load().filter((x) => x !== text));
        draw();
      });
      row.append(b, del);
      menu.appendChild(row);
    }
    const r = box.getBoundingClientRect();
    menu.style.left = `${r.left}px`;
    menu.style.top = `${r.bottom + 4}px`;
    // 和搜索框同宽
    menu.style.boxSizing = "border-box";
    menu.style.minWidth = "0";
    menu.style.maxWidth = "none";
    menu.style.width = `${r.width}px`;
    menu.style.right = "auto";
    menu.hidden = false;
  }
  inp.addEventListener("focus", () => { typing = false; draw(); });
  inp.addEventListener("click", () => { typing = false; draw(); });
  inp.addEventListener("input", () => { typing = true; draw(); });
  inp.addEventListener("blur", () => { remember(); close(); });
  inp.addEventListener("keydown", (e) => {
    if (e.key === "Enter") { remember(); close(); }
    else if (e.key === "Escape") close();
  });
  // 点顶栏空白（窗口拖动区）时输入框不会失焦，只靠 blur 收不起来：在别处按下就收
  document.addEventListener("pointerdown", (e) => {
    if (menu.hidden || menu.contains(e.target) || box.contains(e.target)) return;
    close();
    inp.blur();
  }, true);
})();

$("task-list").addEventListener("click", (e) => {
  // 点空白：取消选中（和 Finder/资源管理器一致）
  const row = e.target.closest(".task");
  if (!row) {
    selectRow(null);
    return;
  }
  // 多选：Ctrl/⌘ 切换、Shift 范围；普通点击只选这一条
  const add = e.ctrlKey || e.metaKey;
  const range = e.shiftKey;
  const btn = e.target.closest("[data-act]");
  // 点已选中多条里某一行的按钮：操作的是这一批，不能先把选择缩成一条
  // 下载历史的按钮是 data-trash-act，同样要保留选择
  const keep = (btn || e.target.closest("[data-trash-act]")) && !add && !range && state.selIds.size > 1 && state.selIds.has(row.dataset.id);
  if (!keep) selectRow(row.dataset.id, { add, range });
  if (btn) taskAction(row.dataset.id, btn.dataset.act);
  // 回收站行上的按钮
  const tAct = e.target.closest("[data-trash-act]");
  if (tAct) trashAction(row.dataset.trashId || row.dataset.id, tAct.dataset.trashAct);
});

// 列表下方/侧边空白也在 .scroll 上：点到没行的地方取消选中
document.querySelector("#pane-downloads .scroll")?.addEventListener("click", (e) => {
  if (!e.target.closest(".task")) selectRow(null);
});

// 双击行 = 主操作：下完打开、失败重试、下载中暂停/继续（对齐 Mac）
// 只有落在「可选中文字」的区域才让给浏览器（双击选词、三击选行）；
// 缩略图、进度条、行空白处一律当主操作——不要用「当前有无选区」来拦，
// 那样之前选过一次文字后，双击会一直不响应
$("task-list").addEventListener("dblclick", (e) => {
  if (e.target.closest("[data-act], [data-subtitle-action]")) return; // 双击按钮算连点按钮，别再触发行为主操作
  const row = e.target.closest(".task");
  if (!row) return;
  // 下载历史：文件还在原位置时双击 = 打开文件（和已完成一致）
  if (row.dataset.trashId) {
    const r = state.trash.find((x) => x.id === row.dataset.trashId);
    if (canOpenHistory(r)) openHistoryLocation(r, true);
    return;
  }
  primaryAction(row.dataset.id);
});

/// 下载历史的右键菜单：和任务行共用同一个容器，动作走 trashAction
function openTrashCtx(x, y, id) {
  const r = state.trash.find((q) => q.id === id);
  if (!r) return;
  const menu = ctxEl();
  menu.innerHTML = "";
  const item = (label, fn, danger) => {
    const b = document.createElement("button");
    b.className = "ctx-item" + (danger ? " danger" : "");
    setMenuLabel(b, label, HISTORY_MENU_ICONS[label]);
    b.addEventListener("click", () => {
      closeCtx();
      fn();
    });
    menu.appendChild(b);
  };
  const sep = () => {
    const d = document.createElement("div");
    d.className = "ctx-sep";
    menu.appendChild(d);
  };
  const copy = async (text) => {
    try {
      if (!(await copyText(text))) throw new Error("复制失败");
      toast("已复制");
    } catch (e) {
      toast("复制失败");
    }
  };

  if (r.link) item("重新下载", () => trashAction(id, "redl"));
  if (canOpenHistory(r)) item("打开所在文件夹", () => trashAction(id, "open"));
  if (r.link) item("打开链接", () => invoke("open_url", { url: r.link }).catch((e) => toast(String(e))));
  sep();
  if (r.link) item("复制链接", () => copy(r.link));
  if (r.path) item("复制文件路径", () => copy(r.path));
  sep();
  item("删除记录", () => trashAction(id, "del"), true);

  menu.hidden = false;
  menu.style.left = `${x}px`;
  menu.style.top = `${y}px`;
  const box = menu.getBoundingClientRect();
  if (box.right > window.innerWidth) menu.style.left = `${Math.max(0, x - box.width)}px`;
  if (box.bottom > window.innerHeight) menu.style.top = `${Math.max(0, y - box.height)}px`;
}

// 右键任务行：弹自己的菜单（WebView2 自带的共享/打印那个在下面全局禁掉了）
$("task-list").addEventListener("contextmenu", (e) => {
  const row = e.target.closest(".task");
  if (!row) return;
  e.preventDefault();
  // 下载历史的行没有 data-id，只有 data-trash-id，以前落到 openCtx 就什么都不弹
  if (row.dataset.trashId) {
    openTrashCtx(e.clientX, e.clientY, row.dataset.trashId);
    return;
  }
  // 右键点在已选中的那批里：保留多选，菜单作用于这一批
  if (!state.selIds.has(row.dataset.id)) selectRow(row.dataset.id);
  openCtx(e.clientX, e.clientY, row.dataset.id);
});

// 干掉 WebView2 默认右键菜单（共享/打印那些用不上）；输入框里放行，复制粘贴还要用
document.addEventListener("contextmenu", (e) => {
  if (e.target.closest("#accent-row, #acc-pop")) {
    e.preventDefault();
    closeCtx();
    return;
  }
  const tag = e.target.tagName;
  if (tag === "INPUT" || tag === "TEXTAREA" || e.target.isContentEditable) return;
  // 设置页只给「复制」这一项：WebView2 原生菜单里的剪切、粘贴、全选在这儿都用不上，
  // 整片弹出来反而挡事
  if (e.target.closest(".pane.settings")) {
    e.preventDefault();
    openCopyCtx(e.clientX, e.clientY);
    return;
  }
  e.preventDefault();
  // 右键点在任务行之外：把开着的菜单收掉（行里的右键在上面已经处理过，别误关）
  if (!e.target.closest("#task-list .task")) closeCtx();
});

// 菜单收摊：点别处、滚动都关（Esc 在 keydown 里处理）
// 用捕获阶段的 pointerdown：窗口拖动区域会吃掉 mousedown，按在顶栏上菜单就收不回去
document.addEventListener("pointerdown", (e) => {
  if (!e.target.closest("#ctx-menu")) closeCtx();
}, true);
window.addEventListener("scroll", closeCtx, { capture: true, passive: true });

// 其余输入框统一挂「清空」：包一层 relative 容器，按钮绝对定位在输入框内右侧
function attachClear(inp) {
  if (!inp || inp.closest(".clear-wrap")) return;
  const wrap = document.createElement("span");
  wrap.className = "clear-wrap";
  wrap.style.display = "flex";
  wrap.style.flex = "1";
  wrap.style.minWidth = "0";
  wrap.style.position = "relative";
  wrap.style.alignItems = "center";
  inp.parentNode.insertBefore(wrap, inp);
  wrap.appendChild(inp);
  inp.style.flex = "1";
  inp.style.minWidth = "0";
  const btn = document.createElement("button");
  btn.type = "button";
  btn.className = "input-clear";
  // 不要 title/data-tip：清空意图明显，提示反而是噪音（用户反馈指向还反）
  btn.innerHTML = '<svg class="ic"><use href="#i-x"/></svg>';
  btn.hidden = true;
  wrap.appendChild(btn);
  const sync = () => { btn.hidden = !inp.value; };
  inp.addEventListener("input", sync);
  sync();
  btn.addEventListener("click", () => {
    inp.value = "";
    sync();
    inp.dispatchEvent(new Event("input", { bubbles: true }));
    inp.focus();
  });
}

// 搜索框：HTML 里已放好 #search-clear，这里只挂事件
(() => {
  const inp = $("search");
  const btn = $("search-clear");
  if (!inp || !btn) return;
  const sync = () => { btn.hidden = !inp.value; };
  inp.addEventListener("input", sync);
  sync();
  btn.addEventListener("click", () => {
    inp.value = "";
    sync();
    inp.dispatchEvent(new Event("input", { bubbles: true }));
    inp.focus();
  });
})();

for (const id of ["cf-name"]) {
  attachClear($(id));
}

// ---------- 收起 / 展开侧边栏（Mac 工具栏左上那个开关） ----------
const SB_KEY = "sd.sidebarCollapsed";

/// collapsed 状态只改一个 class + 记进 localStorage，下次开窗还是上次的样子
function applySidebar(collapsed) {
  // class 打在 body 上：开关按钮现在固定在页面层，不在 #app 里面
  document.body.classList.toggle("sb-collapsed", collapsed);
  const btn = $("sb-toggle");
  // 提示走 data-tip（自绘 tip），别写 title——title 会再弹一层系统白框，变成两个提示
  if (btn) btn.dataset.tip = collapsed ? "展开侧边栏（Tab）" : "收起侧边栏（Tab）";
  try {
    localStorage.setItem(SB_KEY, collapsed ? "1" : "0");
  } catch (e) {}
}

$("sb-toggle")?.addEventListener("click", () => {
  applySidebar(!document.body.classList.contains("sb-collapsed"));
});

/// 快捷键 Tab：收起 / 展开侧边栏（另外顺手认一下 Ctrl+B，习惯这个的人也能用）。
/// 光标在输入框里、或者开着右键菜单/取色面板时让路，否则打字时按 Tab 会莫名其妙收栏
document.addEventListener("keydown", (e) => {
  if (e.isComposing) return;
  // Ctrl+N / Ctrl+Shift+N 都走新建下载（和浏览器一致）
  const ctrlN = (e.ctrlKey || e.metaKey) && !e.altKey && (e.key === "n" || e.key === "N");
  if (ctrlN) {
    // 输入框里 Ctrl+N 有时是「新窗口」语义，这里仍打开新建弹窗（本应用没有多窗口）
    e.preventDefault();
    openViewCreate();
    return;
  }
  const inField = e.target.closest && e.target.closest("input, textarea, select, [contenteditable='true']");
  const plainTab = e.key === "Tab" && !e.ctrlKey && !e.altKey && !e.metaKey && !e.shiftKey;
  const ctrlB = (e.ctrlKey || e.metaKey) && !e.altKey && (e.key === "b" || e.key === "B");
  if (!(plainTab && !inField) && !ctrlB) return;
  // 有浮层（右键菜单 / 取色面板）时不抢 Tab
  if (ctxOpen() || ($("acc-pop") && !$("acc-pop").hidden)) return;
  e.preventDefault();
  applySidebar(!document.body.classList.contains("sb-collapsed"));
});
try {
  applySidebar(localStorage.getItem(SB_KEY) === "1");
} catch (e) {}

// ---------- 自绘窗口按钮（窗口已去掉系统标题栏） ----------
// Tauri v2 里取当前窗口有几种写法，逐个试；拿不到就什么都别做（不报错刷屏）
const winCur = (() => {
  const T = window.__TAURI__;
  try {
    return (
      T?.window?.getCurrentWindow?.() ||
      T?.window?.getCurrent?.() ||
      T?.webviewWindow?.getCurrentWebviewWindow?.() ||
      null
    );
  } catch (e) {
    return null;
  }
})();

/// 窗口动作统一走这里：失败要看得见（权限没给的时候以前是静默失败）
async function winDo(label, fn) {
  if (!winCur) return toast("窗口接口不可用");
  try {
    await fn();
  } catch (e) {
    toast(`${label}失败：${e}`);
  }
}

$("win-min")?.addEventListener("click", () => winDo("最小化", () => winCur.minimize()));
$("win-max")?.addEventListener("click", () =>
  winDo("最大化", async () => {
    await winCur.toggleMaximize();
    refreshMaxIcon();
  })
);
$("win-close")?.addEventListener("click", () => winDo("关闭", () => winCur.close()));

// 拖动兜底：data-tauri-drag-region 在某些子元素上不生效时，手动开始拖动。
// 双击时（e.detail > 1）不再开始拖动，把第二次点击让给 dblclick——那样才能最大化/还原
[".topbar"].forEach((sel) => {
  const el = document.querySelector(sel);
  if (!el) return;
  // 拖动交给原生 data-tauri-drag-region（权限已给），这里只补双击。
  // 之前用手动 startDragging 兜底，会把双击的第二下吞掉，双击最大化就失灵
  // 双击顶栏/侧栏空白 = 最大化 / 还原（和系统标题栏一致）
  el.addEventListener("dblclick", (e) => {
    if (e.target.closest("button, input, textarea, a, .nav-item, .win-ctrls")) return;
    winDo("最大化", async () => {
      await winCur.toggleMaximize();
      refreshMaxIcon();
    });
  });
});

/// 最大化后按钮图标换成「还原」，不然看不出当前状态
async function refreshMaxIcon() {
  try {
    const max = await winCur?.isMaximized();
    const use = $("win-max")?.querySelector("use");
    if (use) use.setAttribute("href", max ? "#i-win-restore" : "#i-win-max");
  } catch (e) {}
}
refreshMaxIcon();
winCur?.onResized?.(() => refreshMaxIcon());

// ---------- 强调色 ----------
const ACCENT_KEY = "sd.accent";

function syncUpdateAccent() {
  const root = document.documentElement;
  const vars = Object.fromEntries(Object.entries({
    h: "--accent-h", s: "--accent-s", onDark: "--on-dark", hex: "--accent-color",
  }).map(([key, property]) => [key, root.style.getPropertyValue(property)]));
  window.__TAURI__?.event?.emitTo("done", "sd-update-accent", { name: root.dataset.accent, vars }).catch(() => {});
}

if (!DIALOG) window.__TAURI__?.event?.listen("sd-update-accent-request", syncUpdateAccent);

/// #rrggbb → 色相/饱和度（亮度由主题决定，不用存）
/// 根据强调色亮度决定使用白字还是近黑字。
function needsDarkText(h, s, l) {
  const c = (1 - Math.abs(2 * l - 1)) * (s / 100);
  const hp = h / 60;
  const x = c * (1 - Math.abs((hp % 2) - 1));
  let rgb = [0, 0, 0];
  if (hp < 1) rgb = [c, x, 0];
  else if (hp < 2) rgb = [x, c, 0];
  else if (hp < 3) rgb = [0, c, x];
  else if (hp < 4) rgb = [0, x, c];
  else if (hp < 5) rgb = [x, 0, c];
  else rgb = [c, 0, x];
  const m = l - c / 2;
  const lum = 0.2126 * (rgb[0] + m) + 0.7152 * (rgb[1] + m) + 0.0722 * (rgb[2] + m);
  return lum > 0.55;
}

/// 换色：预设只改 html 上的 data-accent；自定义则把 h/s 写成内联变量
function applyAccent(name, hex) {
  const root = document.documentElement;
  const dot = $("acc-custom-btn");
  const hsl = name === "custom" && hexToHsl(hex);
  if (hsl) {
    const { h, s } = hsl;
    const onDark = needsDarkText(h, s, hsl.l / 100) ? "#1a1400" : "#fff";
    root.style.setProperty("--accent-h", String(h));
    root.style.setProperty("--accent-s", `${s}%`);
    root.style.setProperty("--on-dark", onDark);
    root.dataset.accent = "custom";
    root.style.setProperty("--accent-color", hex);
    if (dot) {
      dot.style.background = hex;
      dot.classList.add("has-color");
    }
    try {
      localStorage.setItem("sd.accentVars", JSON.stringify({ h: String(h), s: `${s}%`, onDark, hex }));
      localStorage.setItem(ACCENT_KEY, "custom");
    } catch (e) {}
  } else {
    root.style.removeProperty("--accent-h");
    root.style.removeProperty("--accent-s");
    root.style.removeProperty("--on-dark");
    name = name && name !== "custom" ? name : "amber";
    root.dataset.accent = name;
    root.style.removeProperty("--accent-color");
    if (dot) {
      dot.style.removeProperty("background");
      dot.classList.remove("has-color");
    }
    try {
      localStorage.setItem(ACCENT_KEY, name);
      localStorage.removeItem("sd.accentVars");
    } catch (e) {}
  }
  document.querySelectorAll("#accent-row .acc").forEach((b) => {
    const on = name === "custom" ? b.classList.contains("acc-custom") : b.dataset.accent === name;
    b.classList.toggle("on", on);
  });
  if (!DIALOG) syncUpdateAccent();
}

// ---------- 自定义取色面板（左边 饱和度/亮度 方块，右边 竖直色相条） ----------
const PRESET_HS = {
  amber: [37, 82], blue: [212, 92], cobalt: [229.85, 82.04],
  indigo: [232, 62], graphite: [220, 8],
};
let accH = 37;   // 色相 0-360
let accS = 82;   // 饱和度 0-100
let accV = 92;   // 亮度 0-100
let accDragging = null; // "sv" | "hue" | null
/// 取色面板这次在给谁用：null = 设置页的强调色；函数 = 别处（字幕颜色）
let accTarget = null;
let accAnchor = null;
/// 用户手敲的色值：手敲的 #RRGGBB 要原样用，不能再经 HSB 转一圈
/// （整数取整会漂一两级，比如 #00FFAC 变 #00FFAA）。一动圆点就清掉
let accLockHex = "";

/// HSB → #RRGGBB（色区是「饱和度 × 亮度」，用 HSB 才对得上手指按下的位置）
function hsbToHex(h, sat, v) {
  const s = sat / 100;
  const val = v / 100;
  const c = val * s;
  const hp = h / 60;
  const x = c * (1 - Math.abs((hp % 2) - 1));
  let r = 0;
  let g = 0;
  let b = 0;
  if (hp < 1) [r, g, b] = [c, x, 0];
  else if (hp < 2) [r, g, b] = [x, c, 0];
  else if (hp < 3) [r, g, b] = [0, c, x];
  else if (hp < 4) [r, g, b] = [0, x, c];
  else if (hp < 5) [r, g, b] = [x, 0, c];
  else [r, g, b] = [c, 0, x];
  const m = val - c;
  const to = (n) => Math.round((n + m) * 255).toString(16).padStart(2, "0").toUpperCase();
  return `#${to(r)}${to(g)}${to(b)}`;
}

/// #RRGGBB → {h,s,v}
function hexToHsb(hex) {
  const m = /^#?([0-9a-f]{6})$/i.exec(String(hex || "").trim());
  if (!m) return null;
  const n = parseInt(m[1], 16);
  const r = ((n >> 16) & 255) / 255;
  const g = ((n >> 8) & 255) / 255;
  const b = (n & 255) / 255;
  const max = Math.max(r, g, b);
  const min = Math.min(r, g, b);
  const d = max - min;
  let h = 0;
  if (d !== 0) {
    if (max === r) h = ((g - b) / d + (g < b ? 6 : 0)) / 6;
    else if (max === g) h = ((b - r) / d + 2) / 6;
    else h = ((r - g) / d + 4) / 6;
  }
  return {
    h: Math.round(h * 360) % 360,
    s: Math.round((max === 0 ? 0 : d / max) * 100),
    v: Math.round(max * 100),
  };
}

/// #RRGGBB → {h,s,l}
function hexToHsl(hex) {
  const m = /^#?([0-9a-f]{6})$/i.exec(String(hex || "").trim());
  if (!m) return null;
  const n = parseInt(m[1], 16);
  const r = ((n >> 16) & 255) / 255;
  const g = ((n >> 8) & 255) / 255;
  const b = (n & 255) / 255;
  const max = Math.max(r, g, b);
  const min = Math.min(r, g, b);
  const l = (max + min) / 2;
  let h = 0;
  let sat = 0;
  if (max !== min) {
    const d = max - min;
    sat = l > 0.5 ? d / (2 - max - min) : d / (max + min);
    if (max === r) h = ((g - b) / d + (g < b ? 6 : 0)) / 6;
    else if (max === g) h = ((b - r) / d + 2) / 6;
    else h = ((r - g) / d + 4) / 6;
  }
  return { h: Math.round(h * 360), s: Math.round(sat * 100), l: Math.round(l * 100) };
}

/// {h,s,l} → #RRGGBB
function hslToHex(h, sat, l) {
  const S = sat / 100;
  const L = l / 100;
  const c = (1 - Math.abs(2 * L - 1)) * S;
  const hp = h / 60;
  const x = c * (1 - Math.abs((hp % 2) - 1));
  let r = 0;
  let g = 0;
  let b = 0;
  if (hp < 1) [r, g, b] = [c, x, 0];
  else if (hp < 2) [r, g, b] = [x, c, 0];
  else if (hp < 3) [r, g, b] = [0, c, x];
  else if (hp < 4) [r, g, b] = [0, x, c];
  else if (hp < 5) [r, g, b] = [x, 0, c];
  else [r, g, b] = [c, 0, x];
  const m = L - c / 2;
  const to = (v) => Math.round((v + m) * 255).toString(16).padStart(2, "0").toUpperCase();
  return `#${to(r)}${to(g)}${to(b)}`;
}

function pickerHex() {
  return accLockHex || hsbToHex(accH, accS, accV);
}

/// 圆点、色相条游标、色块、十六进制值都跟着当前 H/S/V 走
function paintPicker() {
  const sv = $("acc-sv");
  const thumb = $("acc-thumb");
  if (sv) sv.style.backgroundColor = `hsl(${accH} 100% 50%)`;
  if (thumb) {
    thumb.style.left = `${accS}%`;
    thumb.style.top = `${100 - accV}%`;
  }
  if ($("acc-hue-mark")) $("acc-hue-mark").style.top = `${(accH / 360) * 100}%`;
  const hex = pickerHex();
  if ($("acc-chip")) $("acc-chip").style.background = hex;
  // 正在输入的时候别回写，否则光标会被顶走、字也敲不进去
  const box = $("acc-hex");
  if (box && document.activeElement !== box) box.value = hex.toUpperCase();
  return hex;
}

/// 选好之后把颜色交出去：字幕色写回调用方，强调色写回主题变量
function commitPicker() {
  const hex = paintPicker();
  if (accTarget) {
    accTarget(hex);
    return;
  }
  applyAccent("custom", hex);
}

/// 色区里按下/拖动：横轴饱和度、纵轴亮度
function pickFromSv(e) {
  const sv = $("acc-sv");
  if (!sv) return;
  const rect = sv.getBoundingClientRect();
  const x = Math.min(Math.max(e.clientX - rect.left, 0), rect.width);
  const y = Math.min(Math.max(e.clientY - rect.top, 0), rect.height);
  accS = Math.round((x / rect.width) * 100);
  accV = Math.round((1 - y / rect.height) * 100);
  accLockHex = "";
  commitPicker();
}

/// 色相条：纵轴 0-360°
function pickFromHue(e) {
  const bar = $("acc-hue");
  if (!bar) return;
  const rect = bar.getBoundingClientRect();
  const y = Math.min(Math.max(e.clientY - rect.top, 0), rect.height);
  accH = Math.round((y / rect.height) * 360) % 360;
  accLockHex = "";
  commitPicker();
}

/// 打开取色面板。anchor 是贴在谁旁边；hex 给了就从它反推初始位置；
/// cb 是改动时的回调（不给就改强调色，那是设置页的用法）
function openPicker(anchor, hex, cb) {
  const root = document.documentElement;
  accTarget = cb || null;
  accAnchor = anchor || null;
  const initial = hex || (!cb && (savedCustomAccent() || getComputedStyle(root).getPropertyValue("--accent-color").trim()));
  const parsed = hexToHsb(initial);
  accLockHex = parsed ? initial : "";
  if (parsed) {
    accH = parsed.h;
    accS = parsed.s;
    accV = parsed.v;
  } else {
    const cur = root.dataset.accent;
    if (cur === "custom") {
      accH = Number(root.style.getPropertyValue("--accent-h")) || accH;
      accS = parseInt(root.style.getPropertyValue("--accent-s"), 10) || accS;
      accV = 92;
    } else if (PRESET_HS[cur]) {
      [accH, accS] = PRESET_HS[cur];
      accV = 92;
    }
  }
  paintPicker();
  const pop = $("acc-pop");
  pop.hidden = false;
  if (anchor) {
    const r = anchor.getBoundingClientRect();
    const w = pop.offsetWidth;
    const h = pop.offsetHeight;
    let left = Math.min(r.left, window.innerWidth - w - 10);
    // 默认向下展开，不往上翻：翻上去会盖住上面的输入项，也不符合下拉的直觉。
    // 底下实在放不下时整体往上顶一点，保证整块面板还在窗口里
    let top = r.bottom + 8;
    const maxTop = window.innerHeight - h - 8;
    if (top > maxTop) top = Math.max(8, maxTop);
    pop.style.left = `${Math.round(Math.max(8, left))}px`;
    pop.style.top = `${Math.round(top)}px`;
  }
}

function closePicker() {
  $("acc-pop").hidden = true;
  accTarget = null;
  accAnchor = null;
}

$("acc-custom-btn")?.addEventListener("click", (e) => {
  e.stopPropagation();
  if ($("acc-pop").hidden) {
    const theme = getComputedStyle(document.documentElement);
    const exact = theme.getPropertyValue("--accent-color").trim();
    const hex = hexToHsl(exact) ? exact : hslToHex(
      Number(theme.getPropertyValue("--accent-h")),
      parseFloat(theme.getPropertyValue("--accent-s")),
      52,
    );
    applyAccent("custom", hex);
    openPicker($("acc-custom-btn"), hex, null);
  } else closePicker();
});

// 色区和色相条：按下开始拖，抬起结束；拖动全程即时生效
const bindDrag = (el, kind, fn) => {
  el?.addEventListener("pointerdown", (e) => {
    e.preventDefault();
    accDragging = kind;
    el.setPointerCapture(e.pointerId);
    fn(e);
  });
  el?.addEventListener("pointermove", (e) => {
    if (accDragging === kind) fn(e);
  });
  const stop = () => {
    if (accDragging === kind) accDragging = null;
  };
  el?.addEventListener("pointerup", stop);
  el?.addEventListener("lostpointercapture", stop);
};
bindDrag($("acc-sv"), "sv", pickFromSv);
bindDrag($("acc-hue"), "hue", pickFromHue);

/// 把输入框里的 #RRGGBB 吃进来：合法就同步圆点和颜色，不合法恢复原值
function applyHexInput() {
  const box = $("acc-hex");
  if (!box) return false;
  let v = String(box.value || "").trim().toUpperCase();
  if (v && !v.startsWith("#")) v = "#" + v;
  const hsb = /^#[0-9A-F]{6}$/.test(v) ? hexToHsb(v) : null;
  if (!hsb) {
    box.value = pickerHex().toUpperCase(); // 打错了就退回当前色，不弹窗打断
    return false;
  }
  if (v === pickerHex().toUpperCase()) return true;
  accH = hsb.h;
  accS = hsb.s;
  accV = hsb.v;
  accLockHex = v;
  commitPicker();
  return true;
}

// WebView2 的宿主窗口使用 Windows 屏幕取色，浏览器预览沿用 EyeDropper。
if ((invoke || window.EyeDropper) && $("acc-drop")) {
  const drop = $("acc-drop");
  drop.hidden = false;
  drop.addEventListener("click", async (e) => {
    e.stopPropagation();
    if (drop.disabled) return;
    const anchor = accAnchor;
    const target = accTarget;
    drop.disabled = true;
    let dismissHint;
    try {
      if (invoke) dismissHint = toast("点击目标颜色取色，按 Esc 取消");
      const hex = invoke ? await invoke("pick_screen_color") : (await new EyeDropper().open()).sRGBHex;
      if (!hex || $("acc-pop").hidden || accAnchor !== anchor || accTarget !== target) return;
      $("acc-hex").value = hex.toUpperCase();
      applyHexInput();
    } catch (error) {
      if (error?.name !== "AbortError") toast("取色失败，请重试");
    } finally {
      dismissHint?.();
      drop.disabled = false;
    }
  });
}

// 色块：点一下复制当前色值
$("acc-chip")?.addEventListener("click", async (e) => {
  e.stopPropagation();
  const hex = pickerHex().toUpperCase();
  toast((await copyText(hex)) ? `已复制 ${hex}` : "复制失败");
});

// 点进去先把旧值全选上，直接敲就是替换，不用先删一遍
$("acc-hex")?.addEventListener("focus", () => $("acc-hex").select());

// 色值：点进去就能直接敲，#RRGGBB；回车或失焦时生效
$("acc-hex")?.addEventListener("input", () => {
  // 敲满 7 位就直接生效，不用等回车
  if (/^#?[0-9A-Fa-f]{6}$/.test($("acc-hex").value.trim())) applyHexInput();
});
$("acc-hex")?.addEventListener("keydown", (e) => {
  e.stopPropagation(); // Esc 别把面板关了
  if (e.key === "Enter") {
    applyHexInput();
    $("acc-hex").blur();
  } else if (e.key === "Escape") {
    $("acc-hex").value = pickerHex().toUpperCase();
    $("acc-hex").blur();
  }
});
$("acc-hex")?.addEventListener("blur", () => {
  applyHexInput(); // 打了一半就走开：合法就生效，不合法退回当前色
});

// 点面板内部不收起；点外面收起；Esc 也收起
$("acc-pop")?.addEventListener("pointerdown", (e) => e.stopPropagation());
document.addEventListener("pointerdown", (e) => {
  if ($("acc-pop") && !$("acc-pop").hidden && !e.target.closest?.("#acc-custom-btn")) closePicker();
});
document.addEventListener("keydown", (e) => {
  if (e.key === "Escape" && $("acc-pop") && !$("acc-pop").hidden) {
    closePicker();
    e.stopPropagation();
  }
});
// 色点这一行不需要右键菜单
$("accent-row")?.addEventListener("contextmenu", (e) => e.preventDefault());

// 预设点：只认有 data-accent 的
$("accent-row")?.addEventListener("click", (e) => {
  const b = e.target.closest(".acc");
  if (!b || b.classList.contains("acc-custom")) return;
  const started = performance.now();
  if (!$("acc-pop").hidden) closePicker();
  applyAccent(b.dataset.accent);
  invoke?.("log_ui_event", { kind: "accent", detail: b.dataset.accent, elapsedMs: performance.now() - started }).catch(() => {});
});

function savedCustomAccent() {
  try {
    const vars = JSON.parse(localStorage.getItem("sd.accentVars"));
    if (hexToHsl(vars?.hex)) return vars.hex;
    if (vars && Number.isFinite(Number(vars.h)) && Number.isFinite(parseFloat(vars.s))) {
      return hslToHex(Number(vars.h), parseFloat(vars.s), 52);
    }
  } catch {}
  return "";
}

try {
  const saved = localStorage.getItem(ACCENT_KEY) || "amber";
  const custom = saved === "custom" ? savedCustomAccent() : "";
  applyAccent(saved, custom);
} catch {}

// ---------- 清空下载历史（只在「下载历史」页出现） ----------
$("clear-trash-btn")?.addEventListener("click", async () => {
  if (!invoke) return;
  if (!(await askYes("清空全部下载历史？", "只清这份记录，已经下载到硬盘上的文件不受影响。", "清空"))) return;
  try {
    await invoke("trash_clear");
    ++trashRevision;
    trashLoad = null;
    trashLoadError = "";
    state.trash = mergeTrash([]);
    toast("下载历史已清空");
    syncTrashClear();
    renderTasks();
    renderSidebar();
  } catch (e) {
    toast("清空失败：" + e);
  }
});

// ---------- 清理全部失效记录（只在「已完成」页出现） ----------
$("purge-btn")?.addEventListener("click", async () => {
  if (!invoke) return;
  if (!(await askYes("清理所有失效记录？", "文件早就不在原位置了，这里只删列表里的任务记录。", "清理"))) return;
  try {
    const n = await invoke("purge_missing");
    toast(n ? `已清理 ${n} 条失效记录` : "没有失效记录");
    refreshTasks();
  } catch (e) {
    toast("清理失败：" + e);
  }
});

// ---------- 统一云盘交接与账号 ----------
// Shared cloud chooser. The executor is selected by the original task, never by
// whichever account happened to be logged in on this computer.
const cloudSourceRequests = new Map(), cloudSourceEpochs = new Map(), cloudSourceSnapshots = new Map();
const cloudProfiles = new Map(), cloudProfileRequests = new Map(), cloudLogoutRequests = new Set();
const CLOUD_OFFLINE_PROVIDERS = [{id:"pikpak",name:"PikPak"},{id:"guangya",name:"光鸭云盘"},{id:"xunlei",name:"迅雷云盘"},{id:"pan115",name:"115 网盘"},{id:"pan123",name:"123 云盘"}];
const CLOUD_HIDDEN_PROVIDERS = new Set(["pan115", "pan123"]);
let cloudSettingsOrigin="", cloudSettingsEpoch=0, cloudSettingsLoading=false, cloudTasksPanel=null;

function cloudTaskLink(task) {
  const link = String(task.meta?.req?.url || "");
  if (/^(magnet:|ed2k:|https?:)/i.test(link)) return link;
  const hash = String(task.meta?.res?.hash || "").trim();
  return task.protocol === "bt" && hash ? `magnet:?xt=urn:btih:${hash}` : "";
}
function canCloudOffline(task) {
  return task.status !== "done" && task.protocol !== "cloud" && !/^(?:nas:)?(?:bd:|cloud:|pp:|pp-|v:|v-)/.test(String(task.id)) && !!cloudTaskLink(task);
}
function cloudTarget(origin) { return String(origin || "").startsWith("nas:") ? "NAS" : "本机"; }
function cloudQuotaText(source) {
  const valid = (n) => typeof n === "number" && Number.isFinite(n) && n >= 0;
  const overLimit = valid(source.usedBytes) && valid(source.totalBytes) && source.usedBytes > source.totalBytes;
  const space = source.quotaKnown && valid(source.freeBytes)
    ? `${overLimit ? "空间已超额 · " : ""}可用 ${bytes(source.freeBytes)}${valid(source.totalBytes) ? ` / 总计 ${bytes(source.totalBytes)}` : ""}` : "可用空间未知";
  const file = valid(source.singleFileLimit) ? `单文件上限 ${bytes(source.singleFileLimit)}` : "单文件上限未知";
  const remaining = source.offlineQuota?.remaining;
  const offline = valid(remaining) ? `离线剩余 ${remaining} 次（额度周期以服务商为准）` : "离线次数限制未知";
  return [space, file, offline];
}
function invalidateCloudSources(origin) {
  const target=cloudTarget(origin);cloudSourceEpochs.set(target,(cloudSourceEpochs.get(target)||0)+1);cloudSourceSnapshots.delete(target);cloudProfiles.delete(target);
}
function queryCloudSources(task, refresh = false) {
  const link=cloudTaskLink(task),scheme=link.split(":")[0].toLowerCase(),size=Math.max(0,Number(task.meta?.res?.size)||0),target=cloudTarget(task.id),epoch=cloudSourceEpochs.get(target)||0;
  const key=JSON.stringify([target,size,scheme,epoch]);
  if(cloudSourceRequests.has(key))return cloudSourceRequests.get(key);
  const request=invoke("cloud_sources",{origin:task.id,size,scheme,refresh}).then(sources=>{
    if((cloudSourceEpochs.get(target)||0)===epoch){cloudSourceSnapshots.set(target,sources || []);const profile=cloudProfiles.get(target);if(profile)profile.sources=sources || [];}return sources;
  });
  cloudSourceRequests.set(key,request);request.finally(()=>{if(cloudSourceRequests.get(key)===request)cloudSourceRequests.delete(key)}).catch(()=>{});return request;
}
function cloudProfileTask(origin){return {id:origin || "",meta:{req:{url:"https://cloud-profile.invalid/"},res:{size:0}}};}
function cloudAccountState(source,origin){
  const state=source?.accountState;
  if(state==="disconnected")return {label:"NAS未连接",reason:"请先连接NAS",ready:false};
  if(state==="checking")return {label:"查询中…",reason:"正在查询账号状态",ready:false};
  if(state==="expired")return {label:"关联失效",reason:"请重新关联",ready:false};
  if(state==="connecting")return {label:"验证中…",reason:"正在验证关联",ready:false};
  if(state==="verify")return {label:"等待网页确认",reason:"请在网页完成登录",ready:false};
  if(state==="unknown")return {label:"查询失败",reason:"状态获取失败，请刷新",ready:false};
  if(state==="error")return {label:"关联异常",reason:"请重新关联",ready:false};
  if(!source?.loggedIn || state==="unlinked")return {label:"未关联",reason:"请关联",ready:false};
  return {label:"已关联",reason:source.quotaKnown?"":"空间获取失败，请刷新",ready:state==="ready"};
}
function cloudUnavailableReason(source,origin){const account=cloudAccountState(source,origin);return account.ready?`${cloudTarget(origin)} · ${source.reason || account.reason || "当前不可用"}`:account.reason;}
function cloudHasAccount(source){return !!source?.loggedIn || ["ready","expired","connecting","verify","error"].includes(source?.accountState);}
function cloudIsOffline(source){return typeof source?.canOffline==="boolean"?source.canOffline:CLOUD_OFFLINE_PROVIDERS.some(p=>p.id===source?.id);}
const CLOUD_HOME_URLS={
  pikpak:"https://mypikpak.com/drive/",guangya:"https://www.guangyapan.com/",pan115:"https://115.com/?mode=wangpan",
  pan123:"https://yun.123pan.cn/",xunlei:"https://pan.xunlei.com/",quark:"https://pan.quark.cn/",uc:"https://drive.uc.cn/",
  mobile:"https://yun.139.com/w/",baidu:"https://pan.baidu.com/disk/main",ali:"https://www.alipan.com/drive/file/all",
  tianyi:"https://cloud.189.cn/web/main",
};
async function openCloudHome(provider){
  const url=CLOUD_HOME_URLS[provider.id] || provider.loginUrl;
  if(!url)return toast("找不到该网盘的网页地址");
  try{await invoke("open_url",{url});}catch(error){toast(`未能打开${provider.name}：${String(error)}`);}
}
function cloudProfileSource(profile,provider){const stored=profile?.sources.find(source=>source.id===provider.id),account=profile?.accounts.find(account=>account.provider===provider.id);return stored?{...provider,...stored}:{...provider,loggedIn:account?.state==="ready",accountState:account?.state || "unlinked"};}
async function queryCloudProfile(origin,refresh=false){
  const target=cloudTarget(origin),epoch=cloudSourceEpochs.get(target)||0,key=JSON.stringify([target,epoch]);
  if(cloudProfileRequests.has(key))return cloudProfileRequests.get(key);
  const request=(async()=>{
    const metadata=await invoke("cloud_accounts",{origin,refresh});
    if(metadata?.scope && metadata.scope!==(target==="NAS"?"nas":"local"))throw new Error("云盘状态与当前执行端不一致，请刷新");
    const sources=Array.isArray(metadata?.sources)?metadata.sources:await queryCloudSources(cloudProfileTask(origin),refresh);
    const known=metadata?.providers || [],offline=new Set(CLOUD_OFFLINE_PROVIDERS.map(p=>p.id));
    const providers=[...CLOUD_OFFLINE_PROVIDERS.map(p=>({...p,canLink:false,...known.find(provider=>provider.id===p.id)})),...known.filter(p=>!offline.has(p.id))];
    const profile={providers,accounts:metadata?.accounts || [],sources:sources || [],error:""};
    if((cloudSourceEpochs.get(target)||0)===epoch){cloudProfiles.set(target,profile);cloudSourceSnapshots.set(target,profile.sources);}return profile;
  })();
  cloudProfileRequests.set(key,request);request.finally(()=>{if(cloudProfileRequests.get(key)===request)cloudProfileRequests.delete(key)}).catch(()=>{});return request;
}
function cloudModal(id, title) {
  let box = $(id);
  if (!box) {
    box = document.createElement("div"); box.id = id; box.className = "modal-mask cloud-mask";
    box.innerHTML = `<div class="modal cloud-modal" role="dialog" aria-modal="true" aria-labelledby="${id}-title"><button class="modal-x" data-cloud-close aria-label="关闭"><svg class="ic"><use href="#i-x"/></svg></button><h3 id="${id}-title"></h3><div class="cloud-body"></div><div class="modal-foot cloud-foot"></div></div>`;
    document.body.appendChild(box);
  }
  box.querySelector("h3").textContent = title;
  box.querySelector(".cloud-body").replaceChildren(); box.querySelector(".cloud-foot").replaceChildren();
  box.hidden = false; return box;
}
function cloudButton(label, action, primary = false) {
  const button = document.createElement("button"); button.type = "button"; button.className = primary ? "primary" : "ghost";
  button.textContent = label; button.addEventListener("click", action); return button;
}
const cloudLoginRequests = new Map(), cloudLoginStatus = new Map(), cloudSubmissions = new Map();
let cloudContextMenu = null;
function cloudStatusDot(source,origin){
  const dot=document.createElement("span"),account=cloudAccountState(source,origin);
  dot.className="cloud-status-dot "+(account.ready?"ready":["checking","connecting","verify"].includes(source?.accountState)?"pending":source?.accountState==="unlinked"?"idle":"error");
  dot.setAttribute("aria-hidden","true");return dot;
}
function cloudLoginKey(provider,origin){return cloudTarget(origin)+":"+provider;}
function cloudLoginLabel(source,origin){
  if(cloudAccountState(source,origin).ready)return "";
  return cloudLoginStatus.get(cloudLoginKey(source.id,origin)) || "";
}
async function startCloudLogin(provider,origin="",method,changeAccount=false){
  if(!invoke || provider.canLink!==true)return toast(provider.linkMessage || "此网盘暂不支持关联");
  const key=cloudLoginKey(provider.id,origin);
  if(cloudLoginRequests.has(key))return cloudLoginRequests.get(key);
  const preparing = method === "browser" ? "正在准备浏览器关联…" : method === "client" ? "正在打开客户端登录窗口…" : "正在打开网页…";
  cloudLoginStatus.set(key,preparing);
  toast(preparing);
  const pending=Promise.resolve().then(async()=>{
    try{
      const result=await invoke("cloud_account_link",{provider:provider.id,origin,method,changeAccount});
      if(["error","cancelled"].includes(result?.state))throw new Error(result.message || "关联未完成，请重试");
      cloudLoginStatus.set(key,result?.state==="ready"?"":"等待网页确认");
      if(result?.state==="ready")await onCloudAccountLinked({provider:provider.id,target:cloudTarget(origin)==="NAS"?"nas":"local"});
      else toast(result?.message || "请在网页中完成关联");
      return result;
    }catch(error){cloudLoginStatus.set(key,String(error));toast(String(error));}
    finally{cloudLoginRequests.delete(key);renderCloudAccountRow(provider.id,origin);}
  });
  cloudLoginRequests.set(key,pending);
  renderCloudAccountRow(provider.id,origin);
  return pending;
}
async function submitCloudTask(task,source){
  if(!invoke || !source.suitable)return;
  if(cloudSubmissions.has(task.id))return cloudSubmissions.get(task.id);
  toast(`正在交给${source.name}…`);
  const keep=keepCloudSpot(task.id,cloudTaskLink(task));
  const pending=(async()=>{
    try{const result=await invoke("cloud_offline",{provider:source.id,origin:task.id});toast(result?.message || `已交给${source.name}`);await keep(result?.id);}
    catch(error){toast(`未能交给${source.name}：${String(error)}`);}
    finally{cloudSubmissions.delete(task.id);}
  })();
  cloudSubmissions.set(task.id,pending);return pending;
}
function attachCloudSubmenu(menu,task){
  const target=cloudTarget(task.id);
  const wrap=document.createElement("div");wrap.className="ctx-branch";
  const trigger=document.createElement("button");trigger.type="button";trigger.className="ctx-item";
  setMenuLabel(trigger,"交给云盘","i-cloud");trigger.dataset.cloudTrigger="true";trigger.setAttribute("aria-haspopup","menu");trigger.setAttribute("aria-expanded","false");
  const arrow=document.createElement("span");arrow.className="ctx-arrow";arrow.textContent="›";trigger.appendChild(arrow);
  const sub=document.createElement("div");sub.className="ctx-menu ctx-submenu";sub.setAttribute("role","menu");sub.setAttribute("aria-label",`${target}云盘`);sub.hidden=true;
  const heading=document.createElement("div");heading.className="cloud-menu-heading";heading.textContent=target==="NAS"?"NAS 云盘":"本机云盘";heading.setAttribute("role","presentation");
  wrap.append(trigger,sub);menu.appendChild(wrap);
  const session=cloudContextMenu={task,menu,sub,trigger};
  const current=()=>cloudContextMenu===session && !menu.hidden;
  function position(){
    sub.style.left="";sub.style.right="";sub.style.top="0px";
    const bounds=sub.getBoundingClientRect();if(bounds.right>window.innerWidth-6){sub.style.left="auto";sub.style.right="100%";}
    if(bounds.bottom>window.innerHeight-6)sub.style.top=Math.min(0,window.innerHeight-6-bounds.bottom)+"px";
  }
  function show(){sub.hidden=false;trigger.setAttribute("aria-expanded","true");position();}
  function hide(){sub.hidden=true;trigger.setAttribute("aria-expanded","false");}
  wrap.addEventListener("mouseenter",show);wrap.addEventListener("mouseleave",hide);trigger.addEventListener("focus",show);
  trigger.addEventListener("click",event=>{event.stopPropagation();show();});
  trigger.addEventListener("keydown",event=>{if(event.key==="ArrowRight"){event.preventDefault();show();sub.querySelector("button:not(:disabled)")?.focus();}});
  sub.addEventListener("keydown",event=>{
    if(event.key==="Escape" || event.key==="ArrowLeft"){event.preventDefault();event.stopPropagation();hide();trigger.focus();hide();}
    if(["ArrowDown","ArrowUp"].includes(event.key)){event.preventDefault();const buttons=[...sub.querySelectorAll("button")].filter(b=>!b.disabled),index=buttons.indexOf(event.target);buttons[(index+(event.key==="ArrowDown"?1:-1)+buttons.length)%buttons.length]?.focus();}
  });
  function render(sources,loading=false,error=""){
    sub.replaceChildren(heading);
    const scheme=cloudTaskLink(task).split(":")[0].toLowerCase();
    const rows=(sources || []).filter(source=>!CLOUD_HIDDEN_PROVIDERS.has(source.id) && cloudIsOffline(source) && source.protocols?.includes(scheme) && (source.accountState==="expired" ||
      (source.loggedIn && ["ready","unknown","error"].includes(source.accountState))));
    if(!rows.length){
      const notice=document.createElement(error?"button":"div");
      notice.textContent=loading?"正在查询云盘…":error?"查询失败 · 点击重试":"暂无支持此链接的已关联网盘";
      if(error){
        notice.type="button";notice.className="ctx-item";notice.setAttribute("role","menuitem");
        notice.addEventListener("click",()=>load(true));
      }else{
        notice.className="cloud-menu-heading";notice.setAttribute("role","status");
      }
      sub.appendChild(notice);
    }
    const order=new Map(CLOUD_OFFLINE_PROVIDERS.map((p,index)=>[p.id,index]));
    for(const source of rows.sort((a,b)=>(order.get(a.id)??100)-(order.get(b.id)??100))){
      const button=document.createElement("button");button.type="button";button.className="ctx-item cloud-menu-item";button.setAttribute("role","menuitem");
      const name=document.createElement("span");name.className="cloud-menu-name";name.textContent=source.name;
      const note=document.createElement("span");note.className="cloud-menu-state";
      const account=cloudAccountState(source,task.id);
      const retry=!!error || source.accountState==="unknown";
      const available=source.suitable && account.ready;
      const canAssociate=source.canLink===true && ["expired","error"].includes(source.accountState);
      if(loading)note.textContent="查询中…";
      else if(retry)note.textContent="状态查询失败 · 点击重试";
      else if(available)note.textContent=source.id==="guangya"
        ? "非会员超过 10 MB，需用光鸭官方客户端"
        : cloudQuotaText(source)[0].split(" / 总计")[0];
      else if(canAssociate)note.textContent=`${account.label} · 重新关联`;
      else if(account.ready)note.textContent=source.reason || account.reason || "当前不可用";
      else note.textContent=`${account.label}${source.canLink===false?" · 暂不支持电脑关联":""}`;
      const info=document.createElement("span");info.className="cloud-menu-info";info.append(name,note);
      const dot=cloudStatusDot(loading?{accountState:"checking"}:source,task.id);if(!loading && account.ready && !available)dot.className="cloud-status-dot error";button.append(dot,info);
      button.disabled=loading || !(retry || available || canAssociate || account.ready);
      button.title=available && source.id==="guangya"
        ? "大于 10 MB 的文件已存入云盘后，请在光鸭官方客户端取回"
        : note.textContent;
      button.addEventListener("click",async()=>{
        if(retry){await load(true);return;}
        if(available){closeCtx();return submitCloudTask(task,source);}
        if(canAssociate){button.disabled=true;note.textContent="正在打开网页…";await startCloudLogin(source,task.id);if(current())closeCtx();return;}
        toast(source.reason || account.reason || "当前不可用，请检查空间或任务类型");
      });sub.appendChild(button);
    }
    if(!sub.hidden)position();
  }
  async function load(refresh=false){
    const epoch=cloudSourceEpochs.get(target)||0;
    const stillCurrent=()=>current() && epoch===(cloudSourceEpochs.get(target)||0);
    const cached=cloudSourceSnapshots.get(target);
    render(cached,true);
    try{const sources=await queryCloudSources(task,refresh);if(stillCurrent())render(sources);}
    catch(error){if(stillCurrent())render(cached,false,String(error));}
  }
  session.reload=()=>load(false);
  load(false);return session;
}
function openCloudChooser(task){
  openCtx(Math.round(window.innerWidth/2),Math.round(window.innerHeight/2),task.id);
  $("ctx-menu")?.querySelector("[data-cloud-trigger]")?.click();
}
function openCloudAccounts(origin="",onClose,preferredProvider=""){
  if(preferredProvider){const provider=cloudProfiles.get(cloudTarget(origin))?.providers.find(p=>p.id===preferredProvider);if(provider)return startCloudLogin(provider,origin);}
  cloudSettingsOrigin=origin;switchView("settings");
  $("cloud-settings-target")?.querySelectorAll("[data-cloud-target]").forEach(button=>button.classList.toggle("on",button.dataset.cloudTarget===(cloudTarget(origin)==="NAS"?"nas":"local")));
  $("cloud-accounts-card")?.scrollIntoView({block:"nearest"});return refreshCloudSettings(false);
}

function cloudSettingsVisible(){return typeof state!=="undefined" && state.view==="settings";}
function suspendCloudSettings(){
  cloudSettingsEpoch++;cloudSettingsLoading=false;
  const card=$("cloud-accounts-card");
  if(card)card.style.minHeight="";
}
function renderCloudAccountRow(id,origin){
  if(!cloudSettingsVisible() || cloudSettingsOrigin!==origin)return;
  const profile=cloudProfiles.get(cloudTarget(origin));
  if(profile)renderCloudSettings(profile,cloudSettingsLoading,id);
}
function forgetCloudAccount(origin,provider,renderedProfile){
  const target=cloudTarget(origin),profile=cloudProfiles.get(target) || renderedProfile;
  cloudSourceEpochs.set(target,(cloudSourceEpochs.get(target)||0)+1);
  const snapshot=cloudSourceSnapshots.get(target);
  if(snapshot)cloudSourceSnapshots.set(target,snapshot.filter(source=>source.id!==provider));
  if(profile)cloudProfiles.set(target,{...profile,
    sources:profile.sources.filter(source=>source.id!==provider),
    accounts:profile.accounts.filter(account=>account.provider!==provider),
  });
}
function renderCloudSettings(profile,loading=false,onlyProvider=null){
  const list=$("cloud-settings-list");if(!list)return;
  const origin=cloudSettingsOrigin,target=cloudTarget(origin),unsupported=$("cloud-settings-unsupported-list");
  const oldRow=onlyProvider && [...list.children].find(row=>row.dataset.cloudProvider===onlyProvider);
  if(onlyProvider && !oldRow)return;
  if(!onlyProvider){
    list.replaceChildren();
    unsupported?.replaceChildren();
    $("cloud-settings-scope").dataset.tip=`账号供${target==="NAS"?" NAS ":"本机"}使用。右键「交给云盘」只列能接收新任务的网盘。`;
  }
  for(const provider of profile?.providers || CLOUD_OFFLINE_PROVIDERS){
    if(CLOUD_HIDDEN_PROVIDERS.has(provider.id)) continue;
    if(onlyProvider && provider.id!==onlyProvider)continue;
    const source=profile?cloudProfileSource(profile,provider):{...provider,accountState:loading?"checking":"unknown"},account=cloudAccountState(source,origin);
    if(!cloudIsOffline(source) || (provider.canLink!==true && !cloudHasAccount(source))){
      oldRow?.remove();
      continue;
    }
    const row=document.createElement("div");row.className="set-row cloud-settings-row";row.dataset.cloudProvider=provider.id;
    const name=document.createElement("span");name.className="set-label";name.textContent=provider.name;
    const detail=document.createElement("span");detail.className="set-path cloud-settings-detail";
    const label=document.createElement("span");label.className="cloud-account-state";label.append(cloudStatusDot(source,origin));const text=document.createElement("span");text.textContent=account.label;label.appendChild(text);detail.appendChild(label);
    const space=document.createElement("span");space.className="cloud-settings-secondary";
    space.textContent=cloudLoginLabel(source,origin) || (account.ready?(source.quotaKnown?cloudQuotaText(source)[0].split(" / 总计")[0]:"空间获取失败，请刷新"):"");
    if(account.ready)space.title=cloudQuotaText(source).join("；");
    if(space.textContent)detail.appendChild(space);
    const use=document.createElement("span");
    use.className="cloud-settings-secondary cloud-settings-purpose";
    use.textContent=provider.id==="guangya" ? "网盘先下，大文件可尝试，需光鸭客户端" : "网盘先下，闪电可拉回";
    if(provider.id==="guangya")use.title="大文件可尝试交给光鸭。非会员网页下载超过 10 MB，请在光鸭客户端取回。";
    detail.appendChild(use);
    const actions=document.createElement("div");actions.className="set-actions";
    const loginKey=cloudLoginKey(provider.id,origin),loginBusy=cloudLoginRequests.has(loginKey);
    const choosesMethod = origin === "" && ["quark", "ali"].includes(provider.id);
    const action=cloudButton(account.ready?"打开网盘":source.accountState==="unknown"?"刷新状态":loginBusy?"打开中…":cloudLoginLabel(source,origin)==="等待网页确认"?"继续关联":source.accountState==="expired"?"重新关联":"关联",async(event)=>{
      if(account.ready)await openCloudHome(provider);
      else if(source.accountState==="unknown")await refreshCloudSettings(true);
      else if(choosesMethod)chooseCloudAssociation(event.currentTarget,method=>startCloudLogin(provider,origin,method));
      else await startCloudLogin(provider,origin);
    });
    action.disabled=loading || loginBusy || source.accountState==="disconnected" || (!account.ready && source.accountState!=="unknown" && provider.canLink!==true);actions.appendChild(action);
    if(choosesMethod && account.ready){
      const change=cloudButton("切换账号",event=>chooseCloudAssociation(event.currentTarget,method=>startCloudLogin(provider,origin,method,true)));
      change.disabled=loading || loginBusy;
      actions.appendChild(change);
    }
    if(provider.id==="pikpak" && target==="本机"){const tasks=cloudButton("任务",()=>loadPikpakTasks());tasks.disabled=loading || !account.ready;actions.appendChild(tasks);}
    if(cloudHasAccount(source)){
      const signingOut=cloudLogoutRequests.has(loginKey);
      const out=cloudButton(signingOut?"正在退出…":"退出",async()=>{
        if(out.disabled || cloudLogoutRequests.has(loginKey))return;
        cloudLogoutRequests.add(loginKey);
        out.disabled=true;out.textContent="正在退出…";
        try{
          await invoke("cloud_account_remove",{provider:provider.id,origin});
          cloudLoginStatus.delete(loginKey);
          cloudLinkedRefreshes.delete(loginKey);
          forgetCloudAccount(origin,provider.id,profile);
        }catch(error){toast(String(error));}
        finally{
          cloudLogoutRequests.delete(loginKey);
          out.disabled=false;out.textContent="退出";
          renderCloudAccountRow(provider.id,origin);
        }
      });out.disabled=loading || signingOut;actions.appendChild(out);
    }
    row.append(name,detail,actions);
    if(oldRow)oldRow.replaceWith(row);else list.appendChild(row);
  }
  if($("cloud-settings-unsupported"))$("cloud-settings-unsupported").hidden=!unsupported?.children.length;
}
async function refreshCloudSettings(refresh=false){
  if(!$("cloud-settings-list") || !cloudSettingsVisible())return;
  const origin=cloudSettingsOrigin,target=cloudTarget(origin),epoch=++cloudSettingsEpoch;
  const card=$("cloud-accounts-card"),scroller=card?.closest(".scroll");
  const button=$("cloud-settings-refresh"),status=$("cloud-settings-status");
  const draw=(profile,loading,message="")=>{
    const top=scroller?.scrollTop;
    const height=card?.getBoundingClientRect().height;
    if(height>0)card.style.minHeight=`${height}px`;
    renderCloudSettings(profile,loading);
    status.textContent=message;
    if(scroller && top!=null)scroller.scrollTop=top;
  };
  cloudSettingsLoading=false;
  try{
    if(target==="NAS" && typeof window.__nasUsable==="function" && !window.__nasUsable()){
      draw({providers:[],accounts:[],sources:[]},false,"NAS未连接，请先保存并连接NAS。");
      return;
    }
    const cached=cloudProfiles.get(target);
    cloudSettingsLoading=!cached;
    button.disabled=true;button.setAttribute("aria-busy","true");button.dataset.tip="正在刷新状态…";
    draw(cached,cloudSettingsLoading,cached?.error || "");
    const profile=await queryCloudProfile(origin,refresh);
    if(epoch!==cloudSettingsEpoch || !cloudSettingsVisible() || cloudSettingsOrigin!==origin)return;
    draw(cloudProfiles.get(target) || profile,false,profile.error || "");
  }catch(error){if(epoch===cloudSettingsEpoch && cloudSettingsVisible())status.textContent=String(error)}
  finally{
    if(epoch===cloudSettingsEpoch){
      cloudSettingsLoading=false;button.disabled=false;button.setAttribute("aria-busy","false");button.dataset.tip="刷新状态";
    }
  }
}
function initCloudSettings(){
  const card=$("cloud-accounts-card");if(!card)return;$("cloud-settings-target").hidden=!$("nav-nas");if(card.dataset.cloudBound)return;card.dataset.cloudBound="true";
  card.querySelectorAll("[data-cloud-target]").forEach(button=>button.addEventListener("click",()=>{const origin=button.dataset.cloudTarget==="nas"?"nas:":"";if(origin===cloudSettingsOrigin)return;cloudSettingsOrigin=origin;card.querySelectorAll("[data-cloud-target]").forEach(node=>node.classList.toggle("on",node===button));refreshCloudSettings();}));
  $("cloud-settings-refresh").addEventListener("click",()=>refreshCloudSettings(true));
}
function closeCloudTasks(){if(!cloudTasksPanel)return false;cloudTasksPanel.box.hidden=true;cloudTasksPanel=null;return true;}
async function loadPikpakTasks(){
  if(!invoke)return;if(cloudTasksPanel?.loading)return;const box=cloudModal("cloud-tasks","本机 · PikPak云端任务"),session=cloudTasksPanel={box,loading:false};const body=box.querySelector(".cloud-body"),foot=box.querySelector(".cloud-foot");
  const status=document.createElement("p");status.className="cloud-hint";status.setAttribute("role","status");const list=document.createElement("div");body.append(status,list);box.onclick=event=>{if(event.target===box || event.target.closest?.("[data-cloud-close]"))closeCloudTasks()};
  const refresh=cloudButton("刷新任务",load),done=cloudButton("完成",closeCloudTasks);foot.append(refresh,done);
  async function load(){if(session.loading)return;session.loading=true;refresh.disabled=true;status.textContent="正在读取本机PikPak云端任务…";
    try{const tasks=await invoke("pikpak_tasks",{origin:""});if(cloudTasksPanel!==session)return;list.replaceChildren();status.textContent=tasks?.length?"":"云端还没有任务";
      for(const task of tasks || []){const row=document.createElement("div");row.className="pp-row";const name=document.createElement("span");name.className="pp-name";name.textContent=task.name || "（无名）";const detail=document.createElement("span");detail.className="pp-pct";detail.textContent=`${bytes(task.size||0)} · ${task.state==="done"?"已就绪":task.state==="error"?"失败":`云端下载中 ${task.progress||0}%`}`;row.append(name,detail);
        if(task.state==="done")row.appendChild(cloudButton("拉回本地",async event=>{const button=event.currentTarget || event.target;button.disabled=true;status.textContent="正在拉回本机…";try{const result=await invoke("pikpak_pull",{id:task.id,origin:""});toast(result);refreshTasks();if(cloudTasksPanel===session)status.textContent="已提交拉回任务"}catch(error){if(cloudTasksPanel===session)status.textContent=String(error)}finally{button.disabled=false}}));
        row.appendChild(cloudButton("删除",async()=>{if(!await askYes("连 PikPak 云端里的文件一起删除？","","删除"))return;status.textContent="正在删除云端任务…";try{await invoke("pikpak_remove",{id:task.id,origin:""});if(cloudTasksPanel===session)await load()}catch(error){if(cloudTasksPanel===session)status.textContent=String(error)}}));list.appendChild(row);}
    }catch(error){if(cloudTasksPanel===session){status.textContent=`无法读取云端任务：${String(error)}`;if(/过期|重新关联|失效/.test(String(error))){invalidateCloudSources("");if(cloudSettingsVisible() && cloudSettingsOrigin==="")refreshCloudSettings(true)}}}
    finally{session.loading=false;refresh.disabled=false}
  }
  await load();
}
const cloudLinkedRefreshes=new Map();
async function onCloudAccountLinked(payload={}){
  const provider=payload.provider;
  if(!provider)return;
  const origin=payload.target==="nas" || String(payload.origin || "").startsWith("nas:")?"nas:":"";
  const target=cloudTarget(origin),key=cloudLoginKey(provider,origin);
  if(["error","cancelled"].includes(payload.state)){
    const message=payload.message || "关联未完成，请重试";
    cloudLoginStatus.set(key,message);toast(message);renderCloudAccountRow(provider,origin);
    return;
  }
  if(cloudLinkedRefreshes.has(key))return cloudLinkedRefreshes.get(key);
  cloudLoginStatus.delete(key);
  if(payload.state==="ready")toast(`已关联到${target}`);
  const visible=cloudSettingsVisible() && cloudSettingsOrigin===origin;
  if(!visible && !cloudProfiles.has(target)){invalidateCloudSources(origin);return;}
  const pending=Promise.resolve().then(async()=>{
    try{
      if(!cloudProfiles.has(target)){
        const profile=await queryCloudProfile(origin);
        if(cloudLinkedRefreshes.get(key)===pending && visible && cloudSettingsVisible() && cloudSettingsOrigin===origin && !cloudSettingsLoading)renderCloudSettings(cloudProfiles.get(target) || profile);
      } else {
        const scope=origin?"nas":"local";
        const result=await invoke("cloud_accounts",{origin,provider,refresh:false});
        if(cloudLinkedRefreshes.get(key)!==pending)return;
        if(result?.scope && result.scope!==scope)throw new Error("云盘状态与当前执行端不一致");
        const source=result?.sources?.find(item=>item.id===provider);
        if(!source)throw new Error("暂时无法读取网盘状态");
        const profile=cloudProfiles.get(target);
        if(!profile)return;
        const account=result.accounts?.find(item=>item.provider===provider);
        const replace=(items,key,value)=>[...items.filter(item=>item[key]!==provider),value];
        cloudSourceEpochs.set(target,(cloudSourceEpochs.get(target)||0)+1);
        cloudSourceSnapshots.delete(target);
        cloudProfiles.set(target,{...profile,sources:replace(profile.sources,"id",source),accounts:account?replace(profile.accounts,"provider",account):profile.accounts});
        renderCloudAccountRow(provider,origin);
      }
    }catch(error){if(cloudLinkedRefreshes.get(key)===pending && cloudSettingsVisible() && cloudSettingsOrigin===origin)toast(`网盘状态获取失败：${String(error)}`);}
  });
  cloudLinkedRefreshes.set(key,pending);
  try{await pending}finally{if(cloudLinkedRefreshes.get(key)===pending)cloudLinkedRefreshes.delete(key)}
}
async function loadPikpak(){return onCloudAccountLinked({provider:"pikpak",target:"local"});}
if(!DIALOG && window.__TAURI__?.event?.listen)window.__TAURI__.event.listen("cloud-account-linked",event=>onCloudAccountLinked(event.payload || {}));
document.addEventListener("keydown",event=>{if(event.key==="Escape" && closeCloudTasks()){event.preventDefault();event.stopImmediatePropagation()}},true);
initCloudSettings();

// ---------- 统一云盘界面结束 ----------

// LinkSwift 这类油猴脚本走 Aria2 RPC 推网盘直链：把地址/端口/路径/密钥一次性填好
let rpcInfo = null;
async function loadRpcInfo() {
  if (!invoke) return;
  try {
    rpcInfo = await invoke("rpc_info");
  } catch (e) {
    return;
  }
  const el = $("rpc-token");
  if (el) el.textContent = rpcInfo?.token || "引擎启动后显示";
  const path = $("rpc-path");
  if (path && rpcInfo) path.textContent = `本机：${rpcInfo.host}:${rpcInfo.port}`;
}

// 复制成一行行好对的文本，用户照着往 LinkSwift 里填就行
$("btn-copy-rpc")?.addEventListener("click", async () => {
  if (!rpcInfo) await loadRpcInfo();
  if (!rpcInfo) return toast("引擎还没启动，稍后再试");
  const text = [
    `地址：${rpcInfo.host}`,
    `端口：${rpcInfo.port}`,
    `路径：${rpcInfo.path}`,
    `密钥：${rpcInfo.token}`,
  ].join("\n");
  try {
    if (!(await copyText(text))) throw new Error("复制失败");
    toast("配置已复制，按内容填到 LinkSwift 的 Aria2 配置里");
  } catch (e) {
    toast("复制失败，请重试。");
  }
});

async function copyMcpConfig(codex) {
  try {
    const config = await invoke("mcp_config");
    const path = config.mcpServers.shandian.command;
    const command = path.includes("'") ? JSON.stringify(path.replaceAll("\\", "/")) : "'" + path + "'";
    const text = codex ? "[mcp_servers.shandian]\ncommand = " + command + '\nargs = ["--mcp"]'
      : JSON.stringify(config, null, 2);
    toast(await copyText(text) ? (codex ? "Codex 配置已复制" : "JSON 配置已复制") : "复制失败");
  } catch (error) {
    toast(String(error));
  }
}
$("btn-mcp-copy")?.addEventListener("click", () => copyMcpConfig(true));
$("btn-mcp-json")?.addEventListener("click", () => copyMcpConfig(false));

$("btn-linkswift")?.addEventListener("click", () => {
  if (!invoke) return;
  invoke("open_url", { url: "http://127.0.0.1:6800/linkswift-settings" })
    .catch((e) => toast("打不开连接设置：" + e));
});

// 设置页「GitHub 仓库」：交给系统默认浏览器打开（Rust 侧 open_url 只放行 http/https）
const aboutRepositoryUrl = "https://" + $("about-repo").textContent.trim();
$("btn-open-repo")?.addEventListener("click", () => {
  if (!invoke) return;
  invoke("open_url", { url: aboutRepositoryUrl })
    .catch((e) => toast("打不开仓库：" + e));
});

// ---------- 更新检查 ----------

let availableUpdate = null, checkingUpdate = false, downloadingUpdate = false;
const updateButton = $("btn-check-update");

function showUpdateState(message = "") {
  if (!updateButton) return;
  updateButton.disabled = checkingUpdate || downloadingUpdate;
  updateButton.textContent = checkingUpdate ? "正在检查" : downloadingUpdate ? "正在更新"
    : availableUpdate?.canInstall ? "立即更新" : "检查更新";
  const status = $("update-state");
  const text = message || (availableUpdate ? "发现 " + availableUpdate.version : "");
  status.textContent = text ? " · " + text : "";
  status.dataset.tip = availableUpdate?.message || "";
}

async function checkUpdate(silent = false) {
  if (!invoke || checkingUpdate || downloadingUpdate) return;
  checkingUpdate = true;
  if (!silent) showUpdateState();
  try {
    const update = await invoke("update_check", { force: !silent });
    if (downloadingUpdate) return;
    availableUpdate = update;
    if (!silent) toast(availableUpdate ? availableUpdate.message || "发现新版本 " + availableUpdate.version : "已是最新版本");
  } catch (error) {
    if (!silent) toast("检查更新失败：" + error);
  } finally {
    checkingUpdate = false;
    if (!downloadingUpdate) showUpdateState();
  }
}

updateButton?.addEventListener("click", async () => {
  if (!availableUpdate?.canInstall) return checkUpdate(false);
  downloadingUpdate = true;
  showUpdateState("正在确认最新版本…");
  try { await invoke("update_install", { version: availableUpdate.version }); }
  catch (error) {
    downloadingUpdate = false;
    showUpdateState(String(error));
    toast("更新失败：" + error);
  }
});

function buildReleaseNotesContent(releases) {
  const content = document.createElement("div");
  content.className = "upgrade-releases";
  for (const release of releases) {
    const heading = document.createElement("h4");
    heading.textContent = release.version;
    const items = document.createElement("ul");
    for (const point of release.points) {
      const item = document.createElement("li");
      item.textContent = point;
      items.append(item);
    }
    content.append(heading, items);
  }
  return content;
}

const updateHistoryButton = $("btn-update-history");
updateHistoryButton?.addEventListener("click", async () => {
  if (!invoke || DIALOG || updateHistoryButton.disabled) return;
  updateHistoryButton.disabled = true;
  try {
    const releases = await invoke("update_history");
    if (DIALOG) return;
    await askChoice({
      title: "更新记录",
      scrollContent: buildReleaseNotesContent(releases),
      buttons: [{ label: "关闭", value: true, primary: true }],
    });
  } catch (_) {
    toast("暂时无法读取更新记录");
  } finally {
    updateHistoryButton.disabled = false;
  }
});

let checkedUpgradeNotes = false;
async function showUpgradeNotes() {
  if (!invoke || DIALOG || checkedUpgradeNotes || document.hidden || !document.hasFocus()) return;
  checkedUpgradeNotes = true;
  try {
    const notice = await invoke("update_notes");
    if (!notice) return;
    if (document.hidden || !document.hasFocus()) {
      checkedUpgradeNotes = false;
      return;
    }
    await askChoice({
      title: `已更新到 ${notice.version}`,
      scrollContent: buildReleaseNotesContent(notice.releases),
      buttons: [{ label: "知道了", value: true, primary: true }],
    });
    await invoke("update_notes_seen");
  } catch (error) {
    console.warn("无法显示更新说明", error);
  }
}

// 启动后先探一次内核状态（可能上次退出了但进程还在），再开轮询
refreshEngine();
setInterval(refreshEngine, 2000);
// 内核是后台线程拉起的，页面通常比它快。头 15 秒查勤一点，起来了马上取数据，别等下一个 2 秒
{
  const bootPoll = setInterval(() => {
    if (state.engineRunning || performance.now() - BOOT_AT > 15000) clearInterval(bootPoll);
    else refreshEngine();
  }, 150);
}
setInterval(() => {
  const total = state.tasks
    .filter((t) => ACTIVE.has(t.status))
    .reduce((a, t) => a + (t.progress?.speed || 0), 0);
  const now = performance.now();
  state.speedPts.push({ t: now, v: total });
  // 超出窗口的老点丢掉，只留渐隐那一段需要的一点点余量
  while (state.speedPts.length > 2 && now - state.speedPts[0].t > SPARK_KEEP) {
    state.speedPts.shift();
  }
  ensureSparkLoop();
}, SPARK_TICK);
setInterval(() => {
  refreshTasks();
  // 速度卡跟着曲线走；曲线自己在逐帧跑，这里只更新数字
  renderSpeed();
}, 500);

let openingExtensionPage = false;

async function copyBrowserExtensionAddress(browser, fromFailedOpen = false) {
  const edge = browser === "edge";
  const page = edge ? "edge://extensions/" : "chrome://extensions/";
  const name = edge ? "Edge" : "Chrome";
  const copied = await copyText(page);
  const prefix = fromFailedOpen ? "未能确认扩展页已打开。" : "";
  toast(prefix + (copied
    ? "地址已复制，粘贴到 " + name + " 地址栏并按 Enter。"
    : "请在 " + name + " 地址栏输入 " + page));
}

async function openBrowserExtensions(browser) {
  const button = $("btn-ext-" + browser);
  if (!invoke || !button || button.hidden || openingExtensionPage) return;
  if (button.dataset.extensionPageAction !== "open") {
    await copyBrowserExtensionAddress(browser);
    return;
  }
  const buttons = ["chrome", "edge"];
  openingExtensionPage = true;
  for (const key of buttons) {
    const action = $("btn-ext-" + key);
    if (action) action.disabled = true;
  }
  button.textContent = "正在打开…";
  try {
    const opened = await invoke("open_browser_extensions", { browser }).catch(() => false);
    if (opened !== true) await copyBrowserExtensionAddress(browser, true);
  } finally {
    for (const key of buttons) {
      const action = $("btn-ext-" + key);
      if (action) {
        action.disabled = false;
        renderExtensionPageAction(action, key);
      }
    }
    openingExtensionPage = false;
  }
}

$("btn-ext-chrome")?.addEventListener("click", () => openBrowserExtensions("chrome"));
$("btn-ext-edge")?.addEventListener("click", () => openBrowserExtensions("edge"));
async function copyExtensionPath() {
  try {
    const dir = await invoke("extension_dir");
    const ok = !!dir && await copyText(dir);
    toast(ok ? "路径已复制。在浏览器的文件夹选择窗口，粘贴到地址栏后回车。" : "未能复制路径，可从「扩展文件夹」一栏查看。");
  } catch (_) { toast("未能读取扩展文件夹路径，请检查安装或解压是否完整。"); }
}

$("btn-ext-folder")?.addEventListener("click", async () => {
  const button = $("btn-ext-folder");
  if (!invoke || button.disabled) return;
  button.disabled = true;
  const label = button.textContent;
  button.textContent = "正在定位…";
  try {
    await invoke("extension_reveal");
  } catch (_) {
    toast("没能在资源管理器中选中扩展文件夹。可复制路径，在浏览器里直接选择。", {
      action: { label: "复制路径", run: copyExtensionPath },
    });
  } finally {
    button.textContent = label;
    button.disabled = false;
  }
});
$("btn-ext-copy")?.addEventListener("click", copyExtensionPath);
$("btn-ext-refresh")?.addEventListener("click", async (event) => {
  const button = event.currentTarget;
  button.disabled = true;
  button.textContent = "正在检查…";
  try { await refreshExt(); }
  finally {
    button.textContent = "重新检查";
    button.disabled = false;
  }
});
// 导入站点的 cookies.txt：选文件 → 按域名拆开存好 → 之后对应站的任务自动带上
$("btn-import-cookie")?.addEventListener("click", async () => {
  if (!invoke) return;
  try {
    const p = await invoke("pick_text_file", { title: "选择浏览器导出的 cookies.txt" });
    if (!p) return;
    const msg = await invoke("import_cookies", { path: p });
    toast(msg);
    renderCookies();
  } catch (e) {
    toast(String(e));
  }
});

// 进设置页就刷一次，之后每 10 秒跟着扩展的 ping 走
setInterval(() => {
  if (state.view === "settings") refreshExt();
}, 10000);

// 滚动条：默认隐形，鼠标靠近滚动区右缘、或正在滚动时才出现（样式见 style.css 的 .sb-show）
// 全局一套：任何可滚动的元素都一样，新加的弹窗、列表不用再接
function scrollerAt(el) {
  for (; el && el.nodeType === 1 && el !== document.documentElement; el = el.parentElement) {
    if (el.scrollHeight > el.clientHeight + 1 && /auto|scroll/.test(getComputedStyle(el).overflowY)) return el;
  }
  return null;
}
{
  const timers = new WeakMap();
  const hideLater = (el, ms) => {
    clearTimeout(timers.get(el));
    timers.set(el, setTimeout(() => el.classList.remove("sb-show"), ms));
  };
  let hovered = null;
  document.addEventListener("scroll", (e) => {
    if (e.target.nodeType !== 1) return;
    e.target.classList.add("sb-show");
    hideLater(e.target, 900);
  }, { capture: true, passive: true });
  document.addEventListener("mousemove", (e) => {
    const el = scrollerAt(e.target);
    if (hovered && hovered !== el) hideLater(hovered, 300);
    hovered = el;
    if (!el) return;
    if (e.clientX >= el.getBoundingClientRect().right - 30) {
      // 靠近右缘：一直显示
      clearTimeout(timers.get(el));
      el.classList.add("sb-show");
    } else if (el.classList.contains("sb-show")) {
      // 离开右缘：短暂延续后收起
      hideLater(el, 300);
    }
  }, { passive: true });
}

// 版权和协议（内容在 legal.js，安装器里用的是同一份）
if (window.LEGAL && $("about-copy")) $("about-copy").textContent = `© ${LEGAL.year} ${LEGAL.author}`;
$("btn-legal")?.addEventListener("click", () => openLegal("terms"));
function openLegal(tab) {
  let box = $("legal");
  if (!box) {
    box = document.createElement("div");
    box.className = "modal-mask";
    box.id = "legal";
    box.innerHTML = `<div class="modal legal-modal" role="dialog" aria-modal="true">
      <button class="modal-x" data-legal="close" aria-label="关闭"><svg class="ic"><use href="#i-x"/></svg></button>
      <h3>用户协议与隐私说明</h3>
      <div class="seg legal-tabs"><button type="button" data-tab="terms">用户协议</button><button type="button" data-tab="privacy">隐私说明</button></div>
      <div class="legal-body" id="legal-body"></div>
      <div class="modal-foot"><span class="legal-meta" id="legal-meta"></span><button class="primary" data-legal="close">关闭</button></div>
    </div>`;
    document.body.appendChild(box);
    box.addEventListener("click", (e) => {
      const tb = e.target.closest("[data-tab]");
      if (tb) return openLegal(tb.dataset.tab);
      if (e.target === box || e.target.closest('[data-legal="close"]')) box.hidden = true;
    });
  }
  $("legal-body").innerHTML = LEGAL[tab] || "";
  $("legal-body").scrollTop = 0;
  box.querySelectorAll(".legal-tabs button").forEach((b) => b.classList.toggle("on", b.dataset.tab === tab));
  // 作者信息只在「关于」里写，协议这里只标更新时间
  $("legal-meta").textContent = `更新于 ${LEGAL.updated}`;
  box.hidden = false;
}

// 版本直接读取主程序，避免升级后前端仍显示旧的硬编码版本。
if (window.__TAURI__?.app) {
  Promise.all([window.__TAURI__.app.getVersion(), invoke("is_dev_build")]).then(([version, dev]) => {
    $("about-ver").textContent = `v${version}${$("nav-nas") ? " NAS" : ""}${dev ? " · 开发版" : ""}`;
  }).catch(() => {});
}
applyTheme();
// 独立窗口到这里就够了：取内容、显示，其余启动工作归主窗口
if (DIALOG) startDialogWindow().catch((e) => {
  console.error("独立窗口初始化失败", e);
  window.__TAURI__.window.getCurrentWindow().show();
});
else {
// 启动就读一次设置：主题要在第一帧就定下来，不能等进设置页
loadSettings();
loadAutostart();
loadTrash();
// 启动时静默查一次更新，有新版只 toast 提一声
if (invoke) {
  setTimeout(() => checkUpdate(true), 8000);
  setInterval(() => checkUpdate(true), 6 * 60 * 60 * 1000);
}
loadRpcInfo();
// 按 state.view 切一次面板：只 renderAll() 的话，改动初始视图时界面不会跟着变
switchView(state.view);
// 内核还没起来时先显示上次的进行中任务，不让列表空着等
showTaskSnapshot();
// 首帧画完后回报一次，后端写进 startup.log（只用来量启动耗时）
requestAnimationFrame(() => {
  invoke?.("ui_ready", { uiMs: Math.round(performance.now()) }).catch(() => {});
  if (!DIALOG) {
    window.addEventListener("focus", showUpgradeNotes);
    void showUpgradeNotes().then(initPortableTools);
  }
});
}

async function feedbackInfo() {
  const report = await invoke("diagnostic_info");
  const edition = $("nav-nas") ? "NAS 版" : "普通版";
  return `${report}客户端：${edition}\n`;
}
$("btn-open-logs")?.addEventListener("click", () => invoke("open_logs_dir").catch(e => toast(String(e))));
$("btn-export-feedback-log")?.addEventListener("click", async (event) => {
  const button = event.currentTarget;
  if (button.disabled) return;
  button.disabled = true;
  button.textContent = "正在导出…";
  try {
    const path = await invoke("export_recent_logs");
    toast("脱敏日志已保存到「下载」文件夹");
    await invoke("reveal_path", { path }).catch(() => {});
  } catch (error) {
    toast(String(error));
  } finally {
    button.disabled = false;
    button.textContent = "导出脱敏日志";
  }
});
$("btn-report-issue")?.addEventListener("click", async () => {
  try {
    const report = await feedbackInfo();
    const issue = new URL(aboutRepositoryUrl + "/issues/new");
    if ($("nav-nas")) {
      issue.searchParams.set("body", `### 问题描述\n\n### 复现步骤\n1. \n\n### 预期与实际结果\n\n### 环境信息\n${report}\n### 日志或截图\n复现后请在「设置 → 诊断与维护 → 问题反馈」导出脱敏日志并附上生成的 .txt 文件。\n`);
    } else {
      issue.searchParams.set("template", "windows-bug.yml");
      const version = $("about-ver").textContent.trim();
      if (/^v?\d+\.\d+\.\d+$/.test(version)) issue.searchParams.set("version", version.replace(/^v/, ""));
      issue.searchParams.set("diagnostics", report);
    }
    await invoke("open_url", { url: issue.toString() });
  } catch (e) { toast(String(e)); }
});

window.addEventListener("error", () => invoke?.("log_ui_event", { kind: "script-error", detail: "", elapsedMs: 0 }).catch(() => {}));

$("btn-clean-cache")?.addEventListener("click", async () => {
  const button = $("btn-clean-cache");
  if (button.disabled) return;
  button.disabled = true;
  try {
    const info = await invoke("cache_info");
    if (!info.files) { toast("当前没有可清理的缓存"); return; }
    if (!await askYes("清理本地缓存？", `约可释放 ${bytes(info.bytes)}。清理封面缓存、浏览器磁盘缓存和过期临时文件；封面之后会重新生成。账号、下载记录、续传数据、设置和运行工具都会保留。浏览器缓存将在下次启动时清理，正在使用的文件会跳过。`, "清理缓存")) return;
    const result = await invoke("clear_cache");
    toast(`已清理 ${bytes(result.bytes)}${result.pendingBrowser ? "，浏览器缓存将在下次启动时清理" : ""}${result.skipped ? "，部分文件正在使用，已跳过" : ""}`);
  } catch (e) { toast(String(e)); }
  finally { button.disabled = false; }
});
