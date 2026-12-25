const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const source = fs.readFileSync('browser-extension/popup.js', 'utf8');
const popupHTML = fs.readFileSync('browser-extension/popup.html', 'utf8');
async function run(url, reply, video = false) {
  const element = () => ({
    textContent: '', style: {}, children: [], value: '', hidden: false,
    classList: { contains() { return false; }, toggle() {}, add() {}, remove() {} },
    focus() {},
    appendChild(child) { this.children.push(child); },
    replaceChildren() { this.children = []; }
  });
  const ids = Array.from(popupHTML.matchAll(/\bid="([^"]+)"/g), match => match[1]);
  const elements = Object.fromEntries(ids.map(id => [id, element()]));
  const requests = [];
  const chrome = { scripting: { executeScript: async () => [{result:video}] }, tabs: { query: async () => [{ id: 5, url, title: '页面标题' }] }, runtime: { sendMessage: async msg => { requests.push(msg); return typeof reply === 'function' ? reply(msg) : reply; } }, storage: { local: { get: async () => ({}) } }, permissions: { request: async () => true, remove: async () => true } };
  const page = { querySelector: key => elements[key.slice(1)] };
  const document = { getElementById: id => id === 'page' ? page : elements[id], createElement: element, body: { classList: { add() {}, remove() {} } } };
  vm.runInNewContext(source, { chrome, document, URL, setTimeout() {}, window: {} });
  await new Promise(resolve => setImmediate(resolve));
  return { elements, requests, click: async (id = 'dl') => { await elements[id].onclick(); return requests.at(-1); } };
}
(async () => {
  let p = await run('https://movie.douban.com/trailer/326598/#content', { ok: true });
  assert.equal((await p.click()).requireVideo, false);
  assert.match(p.elements.dl.textContent, /已交给/);
  p = await run('https://example.com/article', { ok: false, noVideo: true });
  assert.equal(p.elements.dl.hidden, true);
  assert.equal(p.elements.capture.textContent, '开始播放检测');
  assert.match(p.elements.hint.textContent, /未检测到音视频/);
  assert.equal(p.requests.some(r => r.type === 'downloadPage'), false);
  p = await run('https://example.com/blocked', ({ type }) => type === 'scanMedia' ? { items: [], accessError: true } : {});
  assert.equal(p.elements.dl.hidden, true);
  assert.match(p.elements.hint.textContent, /权限/);
  for (const url of ['https://www.youtube.com/', 'https://www.youtube.com/results?search_query=git', 'https://www.bilibili.com/', 'https://x.com/author/status/12345', 'https://www.xiaohongshu.com/explore/abc123def123abc123def123']) {
    p = await run(url, { items: [] });
    assert.equal(p.elements.dl.hidden, true, url);
  }
  p = await run('https://www.youtube.com/watch?v=y-an0v208A0', { ok: true });
  assert.equal(p.elements.dl.hidden, false);
  assert.equal((await p.click()).requireVideo, false);
  for (const url of ['https://x.com/SecRubio/status/2131378598170755296', 'https://twitter.com/i/web/status/123?s=20']) {
    p = await run(url, { ok: true }, true);
    assert.equal(p.elements.dl.hidden, false);
    const request = await p.click();
    assert.equal(request.type, 'downloadPage');
    assert.equal(request.requireVideo, false);
  }
  p = await run('edge://settings', {});
  assert.equal(p.elements.dl.style.display, 'none');
  p = await run('https://yuanbao.tencent.com/', { ok: true });
  assert.equal(p.elements['wechat-toggle'].hidden, false);
  p.elements.wechat.hidden = true;
  p.elements['wechat-toggle'].onclick();
  assert.equal(p.elements.wechat.hidden, false);
  p.elements['wechat-toggle'].onclick();
  assert.equal(p.elements.wechat.hidden, true);
  p.elements['wechat-toggle'].onclick();
  p.elements['wechat-link'].value = 'https://weixin.qq.com/sph/AnYC9T2a4d';
  await p.elements['wechat-download'].onclick();
  assert.match(p.elements.hint.textContent, /已交给/);
  p.elements['wechat-link'].value = 'https://example.com/sph/test';
  await p.elements['wechat-download'].onclick();
  assert.match(p.elements.hint.textContent, /完整的/);
  const first = { url: 'https://example.com/first.mp4', title: '第一段', kind: '视频', ext: 'mp4' };
  const second = { url: 'https://example.com/second.mp4', title: '第二段', kind: '视频', ext: 'mp4' };
  const items = [first, second];
  const labels = popup => popup.elements.results.children.map(card => {
    const info = card.children[0].children.find(child => child.className === 'media-info');
    return info.children.map(child => child.textContent);
  });
  p = await run('https://example.com/article', ({ type }) => type === 'scanMedia' ? { items } : { ok: true });
  assert.deepEqual(labels(p).map(([name]) => name), ['第一段', '第二段']);
  assert.doesNotMatch(labels(p)[0][1], /最新/);
  assert.equal(p.elements.dl.hidden, true);
  p = await run('https://example.com/article', ({ type }) => type === 'scanMedia' ? { items: [first] } : { ok: true });
  assert.equal(p.elements.dl.hidden, false);
  assert.equal((await p.click()).item, first);
  assert.equal(p.elements.results.children[0].children[0].children.some(x => x.className === 'media-dl'), false);
  let active = true, captured = items;
  p = await run('https://example.com/embedded', ({ type }) => {
    if (type === 'captureStatus') return { active, items: captured };
    if (type === 'stopCapture') { active = false; return { ok: true }; }
    if (type === 'clearCapture') { captured = []; return { ok: true }; }
    return { ok: true };
  });
  assert.deepEqual(labels(p).map(([name]) => name), ['第二段', '第一段']);
  assert.equal(p.elements.dl.hidden, true);
  await p.click('capture');
  assert.match(p.elements.hint.textContent, /结果仍可下载/);
  assert.equal(p.elements.results.children.length, 2);
  await p.click('clear-capture');
  assert.equal(p.elements.results.children.length, 0);
  assert.equal(p.elements['clear-capture'].hidden, true);
  for (const size of [50, 100, 1000]) {
    const items = Array.from({ length: size }, (_, n) => ({ ...first, title: '测试资源 ' + (n + 1), url: 'https://example.com/v' + n + '.mp4',
      variants: n === 40 ? [{ url: 'https://example.com/v40.srt', kind: '字幕', ext: 'srt' }] : [] }));
    p = await run('https://example.com/library', ({ type }) => type === 'scanMedia'
      ? { items: items.slice(0, 100), truncated: size > 100 } : { ok: true });
    const cappedTotal = Math.min(size, 100);
    assert.equal(p.elements.results.children.length, 30);
    assert.equal(p.elements['media-more'].hidden, false);
    assert.equal(p.elements['media-more'].textContent, `继续加载（已加载 30 / ${cappedTotal} 条，还有 ${cappedTotal - 30} 条）`);
    assert.equal(p.elements['media-download-selected'].disabled, true);
    if (size > 100) assert.match(p.elements['media-count'].textContent, /显示 30 \/ 100 条 · 仅保留前 100 条/);
    else assert.equal(p.elements['media-count'].textContent, '显示 30 / ' + size + ' 条');
    await p.click('media-more');
    const afterFirstMore = Math.min(60, cappedTotal);
    assert.equal(p.elements.results.children.length, afterFirstMore);
    if (cappedTotal > 60) assert.equal(p.elements['media-more'].textContent, `继续加载（已加载 60 / ${cappedTotal} 条，还有 ${cappedTotal - 60} 条）`);
    else assert.equal(p.elements['media-more'].hidden, true);
    p.elements['media-type'].value = '字幕';
    p.elements['media-type'].onchange();
    assert.deepEqual(labels(p).map(([name]) => name), ['测试资源 41']);
    p.elements['media-type'].value = '';
    p.elements['media-type'].onchange();
    p.elements['media-search'].value = '测试资源 42';
    p.elements['media-search'].oninput();
    assert.deepEqual(labels(p).map(([name]) => name), ['测试资源 42']);
    p.elements['media-search'].value = '';
    p.elements['media-search'].oninput();
    p.elements['media-select-all'].checked = true;
    p.elements['media-select-all'].onchange();
    await p.click('media-download-selected');
    assert.equal(p.requests.some(x => x.type === 'downloadMediaZip'), false);
    assert.match(p.elements['media-confirm-text'].textContent, /30 条/);
    await p.click('media-confirm-ok');
    assert.equal(p.requests.find(x => x.type === 'downloadMediaZip').items.length, 30);
  }
  const feishu = 'https://example.feishu.cn/wiki/TestDoc';
  const files = Array.from({ length: 24 }, (_, i) => ({ id: String(i), name: `视频 ${i + 1}.mp4`, size: 1024 }));
  p = await run(feishu, ({ type }) => type === 'scanFeishuMedia'
    ? { ok: true, title: '飞书文档标题', items: files }
    : { ok: true });
  assert.equal(p.elements.title.textContent, '飞书文档标题');
  assert.equal(p.elements.dl.hidden, true);
  assert.equal(p.elements.results.children.length, 24);
  assert.equal(p.elements['feishu-selected'].textContent, '已选 24 / 24');
  assert.equal(p.elements['media-download-selected'].textContent, '下载到文件夹');
  const selectAll = p.elements['media-select-all'];
  selectAll.checked = false;
  selectAll.onchange();
  assert.equal(p.elements['media-download-selected'].disabled, true);
  assert.equal(p.elements['feishu-selected'].textContent, '已选 0 / 24');
  const checked = p.elements.results.children[23].children[0];
  checked.checked = true;
  checked.onchange();
  assert.equal(selectAll.indeterminate, true);
  await p.elements['feishu-rescan'].onclick();
  const lastRow = p.elements.results.children[23];
  assert.equal(lastRow.children[1].textContent, '视频 24.mp4');
  assert.equal(lastRow.children[2].textContent, '1 KB');
  assert.equal(p.elements['feishu-selected'].textContent, '已选 1 / 24');
  assert.equal(p.elements['media-download-selected'].textContent, '下载原文件');
  const download = await p.click('media-download-selected');
  assert.equal(download.type, 'downloadFeishuMedia');
  assert.equal(download.tabId, 5);
  assert.deepEqual(Array.from(download.ids), ['23']);
  assert.equal(p.elements['media-download-selected'].disabled, true);

  p = await run('https://pan.baidu.com/s/11sYM1cri4rjEHfW9SwKVKg?pwd=hpyr#list/path=%2F&vmode=list');
  assert.equal(p.elements.dl.textContent, '用闪电下载这个百度网盘分享');
  const baiduMsg = await p.click('dl');
  assert.equal(baiduMsg.type, 'downloadCloudShare');
  assert.equal(baiduMsg.url, 'https://pan.baidu.com/s/11sYM1cri4rjEHfW9SwKVKg?pwd=hpyr');

  p = await run('https://pan.xunlei.com/s/VOx5JWDWdgTCPIXSqUEPOlmkA1?pwd=wt54');
  assert.equal(p.elements.dl.style.display, 'none');
  assert.match(p.elements.hint.textContent + (p.elements['cloud-notice-title']?.textContent || ''), /暂不支持闪电直接下载/);

  p = await run('https://www.rrdynb.com/movie/2026/0510/59090.html', ({ type }) => {
    if (type === 'scanMedia') return { items: [] };
    if (type === 'scanLinks') {
      return {
        items: [
          { url: 'https://pan.baidu.com/s/11sYM1cri4rjEHfW9SwKVKg?pwd=hpyr', title: '百度网盘', kind: '百度网盘', cloud: 'baidu', passcode: 'hpyr' },
          { url: 'https://pan.quark.cn/s/ab12cd34ef56?pwd=9x8y', title: '夸克网盘', kind: '夸克网盘', cloud: 'quark', passcode: '9x8y' },
        ],
      };
    }
    return { ok: true };
  });
  assert.equal(p.elements.dl.hidden, true);
  assert.equal(p.elements.results.children.length, 2);
  assert.match(p.elements.hint.textContent, /发现 2 个下载资源/);

  console.log('扩展弹窗测试通过：豆瓣、普通网页无视频、浏览器内部页面、百度/迅雷网盘分享页、资源页自动识别');
})().catch(error => { console.error(error); process.exitCode = 1; });
