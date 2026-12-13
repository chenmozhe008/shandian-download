const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const code = fs.readFileSync('browser-extension/background.js', 'utf8');
const fragment = code.slice(code.indexOf('const SMALL ='), code.indexOf('chrome.contextMenus.onClicked'));
let listener, sent = 0, cancelled = 0;
const context = {
  URL, Date, Map, Set, STATUS: 'http://127.0.0.1/status', setTimeout: (fn, ms) => { if (ms !== 2500) fn(); return 0; },
  postBrowserHandoff: async () => { sent++; return "accepted"; },
  enabled: async () => true,
  automaticHandoffReady: async () => "fixture-epoch",
  refreshBadge: async () => {},
  crypto: require("node:crypto"), AbortSignal, clearTimeout: () => {},
  chrome: {
    runtime: { id: 'self', getPlatformInfo: async () => ({}) },
    downloads: { onChanged: { addListener() {} }, onCreated: { addListener: fn => { listener = fn; } }, pause: async () => {}, cancel: async () => { cancelled++; }, erase: async () => {}, download: () => {} },
  },
  fetch: async () => ({ ok: true, json: async () => ({ state: 'done' }) }),
};
vm.createContext(context);
vm.runInContext(fragment, context);

const page = 'https://example.com/downloads';
const recordClick = (url, from = page, time = Date.now()) =>
  context.rememberDownloadClick({ url, time }, { url: from, tab: { incognito: false } });
const download = (properties, referrer = page, time = Date.now()) =>
  listener({ incognito: false, referrer, startTime: new Date(time).toISOString(), ...properties });
const wallpaper = { id: 1, url: 'https://cdn.example/img/MzA1Njk5NTc0MjYwNjk1MTE1MDMxNTI4Nw==', mime: '', totalBytes: 0 };
(async () => {
  // 别的扩展在后台发起、并反复重试同一个下载：一次都不接
  for (let i = 0; i < 30; i++) await listener({ ...wallpaper, byExtensionId: 'infinity' });
  assert.equal(sent, 0);
  // 扩展页面里触发的下载也不接
  await listener({ ...wallpaper, referrer: 'chrome-extension://infinity/newtab.html' });
  assert.equal(sent, 0);
  const installer = { id: 6, url: 'https://files.example/installer.dmg', totalBytes: 50e6 };
  await download(installer);
  recordClick(installer.url);
  await download(installer, page, Date.now() - 1000);
  await download(installer, 'https://unrelated.example/');
  assert.equal(sent, 0);
  assert.equal(cancelled, 0);
  await download(installer);
  assert.equal(context.consumeDownloadClick({ ...installer, incognito: false, referrer: page, startTime: new Date().toISOString() }), false);
  assert.equal(sent, 1);
  assert.equal(cancelled, 1);
  // 同一个链接两分钟内只接一次。
  for (let i = 0; i < 3; i++) {
    recordClick(wallpaper.url);
    await download(wallpaper);
  }
  assert.equal(sent, 2);
  // 用户正常点的另一个下载照常接
  recordClick('https://example.com/get?id=2#file');
  await download({ id: 2, url: 'https://example.com/get?id=2', finalUrl: 'https://cdn.example/file.zip', mime: 'application/zip', totalBytes: 50e6 }, 'https://example.com/');
  assert.equal(sent, 3);
  // 种子文件只有几十 KB 也要接（点种子弹出 App），按地址、文件名或类型认
  recordClick('https://bt.example/get?id=1');
  await download({ id: 3, url: 'https://bt.example/get?id=1', filename: 'Sintel.torrent', mime: '', totalBytes: 40e3 });
  recordClick('https://bt.example/a.torrent');
  await download({ id: 4, url: 'https://bt.example/a.torrent', mime: 'application/x-bittorrent', totalBytes: 30e3 });
  assert.equal(sent, 5);
  // 其他小文件照旧不接
  recordClick('https://example.com/readme.pdf');
  await download({ id: 5, url: 'https://example.com/readme.pdf', mime: 'application/pdf', totalBytes: 40e3 });
  assert.equal(sent, 5);
  // 现代网页按钮异步请求签名直链后导出（无 <a href> 指向最终 CDN URL）：有受信任交互时照常接管
  context.rememberPageAction({ time: Date.now() - 50 }, { url: 'https://app.example.com/project/1', tab: { incognito: false } });
  await download({ id: 7, url: 'https://cdn.volces.example/export/final.mp4?sign=xyz', mime: 'video/mp4', totalBytes: 74e6 }, 'https://app.example.com/project/1');
  assert.equal(sent, 6);
  console.log('接管测试通过：自动下载留给浏览器，点击重定向、按钮异步导出、种子、重复下载和小文件按规则处理');
})().catch(e => { console.error(e); process.exitCode = 1; });
