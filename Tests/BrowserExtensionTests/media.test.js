const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const code = fs.readFileSync('browser-extension/background.js', 'utf8');
const fragment = code.slice(code.indexOf('function collectPageMedia()'), code.indexOf('// 刷新标签页并等它加载完'));
const track = { src: 'https://cdn.example/sub.vtt', label: '中文', srclang: 'zh' };
const video = { tagName: 'VIDEO', videoWidth: 1280, videoHeight: 720, currentSrc: 'https://cdn.example/video.mp4?sig=1', src: '', querySelectorAll: selector => selector === 'source' ? [{ src: 'https://cdn.example/list.m3u8' }, { src: 'blob:https://example/123' }] : [track] };
const audio = { tagName: 'AUDIO', currentSrc: 'https://cdn.example/play?id=42', src: '', querySelectorAll: () => [] };
const context = { URL, location: { href: 'https://example.com/page' }, document: { title: '测试', querySelectorAll: () => [video, audio] }, performance: { getEntriesByType: () => [{name:'https://cdn.example/live/master.m3u8?token=test'}, {name:'https://cdn.example/live/stream.mpd'}, {name:'https://cdn.example/sound/effect.mp3?e=1'}, {name:'https://cdn.example/sound/chunk.m4s'}] }, chrome: { scripting: { executeScript: async () => [{ result: context.collectPageMedia() }, { result: context.collectPageMedia() }] } } };
vm.createContext(context);
vm.runInContext(fs.readFileSync("browser-extension/media-groups.js", "utf8") + "\n" + fragment, context);
(async () => {
  const { items: found } = await context.scanPageMedia(1);
  // 每个媒体元素只取最优地址：视频 currentSrc、音频 currentSrc、字幕，加上页面资源里的动态清单与音频，共 6 条
  assert.equal(found.length, 5);
  assert.equal(found[0].kind, '视频');
  assert.equal(found[0].ext, 'mp4');
  const subtitle = found[0].variants.find(x => x.kind === '字幕');
  assert.ok(found[0].variants.some(x => x.url.endsWith('/list.m3u8')));
  assert.equal(subtitle.ext, 'vtt');
  assert.equal(subtitle.referrer, 'https://example.com/page');
  assert.ok(found.some(x => x.ext === 'm3u8'));
  assert.ok(found.some(x => x.ext === 'mpd'));
  assert.ok(found.some(x => x.kind === '音频' && x.url === 'https://cdn.example/play?id=42' && x.ext === 'mp3'));
  assert.ok(found.some(x => x.kind === '音频' && x.url === 'https://cdn.example/sound/effect.mp3?e=1' && x.ext === 'mp3'));
  assert.ok(found.every(x => !x.url.startsWith('blob:') && !x.url.endsWith('.m4s')));
  // Simulate 50, 100 and 1,000 actual page video elements.
  for (const n of [50, 100, 1000]) {
    context.document.querySelectorAll = () => Array.from({length:n}, (_, i) => ({
      tagName: "VIDEO", currentSrc: "https://cdn.example/play.mp4?id=" + i, querySelectorAll: () => []
    }));
    context.performance.getEntriesByType = () => [];
    const scan = await context.scanPageMedia(11);
    assert.equal(scan.items.length, Math.min(n,100));
    assert.equal(scan.truncated, n>100);
    assert.equal(new Set(scan.items.map(x=>x.url)).size, Math.min(n,100));
  }
  const strict = context.mergeMediaGroups([
    {kind:"视频", url:"https://cdn.example/film-480p.mp4?id=7&sig=x"},
    {kind:"视频", url:"https://cdn.example/film-720p.mp4?id=7&sig=y"},
    {kind:"视频", url:"https://cdn.example/film-480p.mp4?id=8&sig=z"}
  ]);
  assert.equal(strict.items.length, 2);
  assert.equal(strict.items[0].variants.length, 1);
  context.chrome.scripting.executeScript = async () => { throw Error("policy denied"); };
  const denied = await context.scanPageMedia(1);
  assert.equal(denied.accessError, true);
  console.log("50 / 100 / 1000 page resources: cap, exact count and filters passed");
  console.log('媒体扫描测试通过：动态清单、音频资源、多帧去重、视频和字幕');
})().catch(e => { console.error(e); process.exitCode = 1; });
