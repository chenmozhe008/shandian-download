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
vm.runInContext(fragment, context);
(async () => {
  const found = await context.scanPageMedia(1);
  // 每个媒体元素只取最优地址：视频 currentSrc、音频 currentSrc、字幕，加上页面资源里的动态清单与音频，共 6 条
  assert.equal(found.length, 6);
  assert.equal(found[0].kind, '视频');
  assert.equal(found[0].ext, 'mp4');
  const subtitle = found.find(x => x.kind === '字幕');
  assert.equal(subtitle.ext, 'vtt');
  assert.equal(subtitle.referrer, 'https://example.com/page');
  assert.ok(found.some(x => x.ext === 'm3u8'));
  assert.ok(found.some(x => x.ext === 'mpd'));
  assert.ok(found.some(x => x.kind === '音频' && x.url === 'https://cdn.example/play?id=42' && x.ext === 'mp3'));
  assert.ok(found.some(x => x.kind === '音频' && x.url === 'https://cdn.example/sound/effect.mp3?e=1' && x.ext === 'mp3'));
  assert.ok(found.every(x => !x.url.startsWith('blob:') && !x.url.endsWith('.m4s')));
  console.log('媒体扫描测试通过：动态清单、音频资源、多帧去重、视频和字幕');
})().catch(e => { console.error(e); process.exitCode = 1; });
