const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const test = require('node:test');
const code = fs.readFileSync('browser-extension/background.js', 'utf8');
const body = code.slice(code.indexOf('async function downloadVideoInTab('), code.indexOf('function videoPageURL('));
test('X posts hand off the permalink even with an unrelated captured video', async () => {
  const sent = [];
  const env = {
    URL, sendToApp: async (url, _ref, name) => { sent.push({ url, name }); return url; },
    pickInTab: async () => ({src:'https://example.org/advert.mp4'}),
    capturedForTab: async () => ({active:true,items:Array.from({length:4}, (_, i)=>({url:'https://example.org/reply-' + i + '.mp4'}))})
  };
  vm.runInNewContext(body, env);
  for (const url of ['https://x.com/SecRubio/status/2131378598170755296',
                     'https://mobile.twitter.com/i/web/status/123?lang=en',
                     'https://x.com/author/status/123/video/1']) {
    assert.equal(await env.downloadVideoInTab({id:7,url}), url);
    assert.equal(await env.downloadVideoInTab({id:7,url}, true), null);
  }
  for (const url of ['https://notx.com/author/status/123', 'https://x.com/home']) {
    assert.equal(await env.downloadVideoInTab({id:7,url}), 'https://example.org/advert.mp4');
  }
  assert.equal(
    await env.downloadVideoInTab({id:7,url:'https://x.com/home'}, false, null, 'https://x.com/dashiAIxz/status/123456789'),
    'https://x.com/dashiAIxz/status/123456789'
  );
  assert.equal(
    await env.downloadVideoInTab({id:7,url:'https://x.com/home'}, false, null, 'https://x.com/MiraLuxoria/status/2133956530202349869/video/1', null, '纽伦堡1561 - 官方预告片 - TUPACABRA'),
    'https://x.com/MiraLuxoria/status/2133956530202349869/video/1'
  );
  assert.equal(sent.at(-1).name, '纽伦堡1561 - 官方预告片 - TUPACABRA');
});
