const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

const root = path.resolve(__dirname, '../..');
const bgCode = fs.readFileSync(path.join(root, 'browser-extension/background.js'), 'utf8');
const btnCode = fs.readFileSync(path.join(root, 'browser-extension/video-button.js'), 'utf8');

function loadSendToApp(fetchImpl) {
  const slice = bgCode.slice(bgCode.indexOf('async function sendToApp('), bgCode.indexOf('const SMALL ='));
  const ctx = vm.createContext({
    APP: 'http://127.0.0.1:6800/extension/add',
    headersFor: async () => ({}),
    loginCookies: async () => undefined,
    launchApp: async () => false,
    fetch: fetchImpl,
    setTimeout,
    AbortSignal: { timeout: () => undefined },
    URL,
  });
  vm.runInContext(slice, ctx);
  return ctx;
}

test('sendToApp retries once on transient network error and succeeds', async () => {
  let calls = 0;
  const ctx = loadSendToApp(async () => {
    calls++;
    if (calls === 1) throw new TypeError('Failed to fetch');
    return { ok: true, status: 200 };
  });
  const ok = await ctx.sendToApp('https://example.com/v.mp4', 'https://example.com', 'v.mp4', 1);
  assert.equal(ok, true);
  assert.equal(calls, 2);
  assert.equal(ctx.__shandianLastSendError, null);
});

test('sendToApp reports offline, timeout, and rejected accurately', async () => {
  const offlineCtx = loadSendToApp(async () => { throw new TypeError('Failed to fetch'); });
  assert.equal(await offlineCtx.sendToApp('https://example.com/v.mp4', 'https://example.com', 'v.mp4', 1), false);
  assert.equal(offlineCtx.__shandianLastSendError, 'offline');

  const timeoutCtx = loadSendToApp(async () => { const e = new Error('timed out'); e.name = 'TimeoutError'; throw e; });
  assert.equal(await timeoutCtx.sendToApp('https://example.com/v.mp4', 'https://example.com', 'v.mp4', 1), false);
  assert.equal(timeoutCtx.__shandianLastSendError, 'timeout');

  const rejectedCtx = loadSendToApp(async () => ({ ok: false, status: 400 }));
  assert.equal(await rejectedCtx.sendToApp('https://example.com/v.mp4', 'https://example.com', 'v.mp4', 1), false);
  assert.equal(rejectedCtx.__shandianLastSendError, 'rejected');
});

test('video-button.js parses cleanly and includes recovery hints', () => {
  assert.doesNotThrow(() => new vm.Script(btnCode, { filename: 'video-button.js' }));
  assert.match(btnCode, /扩展已更新，请刷新网页后重试/);
  assert.match(btnCode, /未连上闪电全能下载，请确认软件已打开/);
  assert.match(btnCode, /扩展刚唤醒未响应/);
  assert.match(btnCode, /未找到可下载视频/);
  assert.match(btnCode, /sendWithRetry/);
  assert.match(btnCode, /retire/);
  assert.match(btnCode, /const isAlive = \(\) => \{\s*try \{ return Boolean\(chrome\.runtime\?\.id\); \}/);
  assert.match(bgCode, /if \(details\?\.reason === "install" \|\| details\?\.reason === "update"\) \{\s*void refreshOpenVideoButtonTabs\(\)/);
  assert.doesNotMatch(bgCode, /^chrome\.tabs\.query\?\.\(\{ url: VIDEO_BUTTON_URLS \}\)/m);
});
