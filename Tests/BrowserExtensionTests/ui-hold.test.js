const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const code = fs.readFileSync('browser-extension/background.js', 'utf8');
const fragment = code.slice(code.indexOf('const SMALL ='), code.indexOf('chrome.contextMenus.onClicked'));

let listener, appAccepts = true, state = 'done';
const ui = [], events = [];
const context = {
  URL, Date, Map, Set, STATUS: 'http://127.0.0.1/status',
  setTimeout: (fn, ms) => { if (ms !== 2500) fn(); return 0; },
  postBrowserHandoff: async () => appAccepts ? "accepted" : "rejected",
  enabled: async () => true,
  automaticHandoffReady: async () => "fixture-epoch",
  refreshBadge: async () => {},
  crypto: require("node:crypto"), AbortSignal, clearTimeout: () => {},
  chrome: {
    runtime: { id: 'self', getPlatformInfo: async () => ({}) },
    downloads: {
      onChanged: { addListener() {} }, onCreated: { addListener: fn => { listener = fn; } },
      setUiOptions: async ({ enabled }) => { ui.push(enabled); },
      pause: async id => { events.push(['pause', id]); },
      resume: async id => { events.push(['resume', id]); },
      cancel: async id => { events.push(['cancel', id]); },
      erase: async () => {},
      download: () => {},
    },
  },
  fetch: async () => ({ ok: true, json: async () => ({ state }) }),
};
vm.createContext(context);
vm.runInContext(fragment, context);

const page = 'https://example.com/downloads';
const takeOver = async (id, url) => {
  context.rememberDownloadClick({ url, time: Date.now() }, { url: page, tab: { incognito: false } });
  await listener({ id, url, incognito: false, referrer: page, startTime: new Date(Date.now() + 5).toISOString(), mime: 'video/mp4', totalBytes: 180e6 });
  await new Promise(r => setImmediate(r));
  await new Promise(r => setImmediate(r));
};

(async () => {
  // 脚本载入时先恢复一次，避免上次没来得及恢复
  assert.deepEqual(ui, [true]);

  // 闪电收到字节后：接管期间关闭浏览器下载气泡，浏览器原任务暂停后取消，最后恢复显示
  await takeOver(1, 'https://cdn.example/a.mp4');
  assert.deepEqual(ui, [true, false, true]);
  assert.deepEqual(events.map(e => e[0]), ['pause', 'cancel']);

  // 闪电没接住：恢复浏览器原任务，也要恢复下载气泡
  events.length = 0; ui.length = 0; appAccepts = false;
  await takeOver(2, 'https://cdn.example/b.mp4');
  assert.deepEqual(ui, [false, true]);
  assert.deepEqual(events.map(e => e[0]), ['pause', 'resume']);

  // 闪电后来失败：交回浏览器，同样恢复下载气泡
  events.length = 0; ui.length = 0; appAccepts = true; state = 'failed';
  await takeOver(3, 'https://cdn.example/c.mp4');
  assert.deepEqual(ui, [false, true]);
  assert.deepEqual(events.map(e => e[0]), ['pause', 'resume']);

  console.log('下载气泡测试通过：接管期间隐藏浏览器下载提示，成功、被拒、失败都会恢复');
})().catch(e => { console.error(e); process.exitCode = 1; });
