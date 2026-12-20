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

test('xQuoteCardFor distinguishes sibling quoted photo cards from wrapping quote cards', () => {
  const btnCode = fs.readFileSync('browser-extension/video-button.js', 'utf8');
  const fnCode = btnCode.slice(btnCode.indexOf('function xQuoteCardFor('), btnCode.indexOf('function xQuoteTextAndAuthor('));
  const env = { Node: { DOCUMENT_POSITION_FOLLOWING: 4 } };
  vm.runInNewContext(fnCode, env);

  const outerUser = { id: 'outer-user' };
  const quotedUserAfter = {
    id: 'quoted-user-after',
    compareDocumentPosition: () => 2, // PRECEDING: video is before quoted card
    closest: () => siblingQuoteLink,
  };
  const siblingQuoteLink = { contains: () => false };
  const mediaAndQuoteWrapper = {
    parentElement: null,
    contains: (node) => node === siblingQuoteLink || node === outerVideo,
    querySelector: (sel) => (sel === '[data-testid="User-Name"]' ? quotedUserAfter : null),
  };
  const article1 = {
    querySelector: (sel) => (sel === '[data-testid="User-Name"]' ? outerUser : null),
  };
  mediaAndQuoteWrapper.parentElement = article1;
  const outerVideo = { parentElement: mediaAndQuoteWrapper };
  assert.equal(env.xQuoteCardFor(outerVideo, article1), null);

  const quotedUserBefore = {
    id: 'quoted-user-before',
    compareDocumentPosition: () => 4, // FOLLOWING: video is after quoted author
    closest: () => realQuoteCard,
  };
  const realQuoteCard = {
    parentElement: null,
    contains: (node) => node === realQuoteCard || node === innerVideo,
    querySelector: (sel) => (sel === '[data-testid="User-Name"]' ? quotedUserBefore : null),
  };
  const article2 = {
    querySelector: (sel) => (sel === '[data-testid="User-Name"]' ? outerUser : null),
  };
  realQuoteCard.parentElement = article2;
  const innerVideo = { parentElement: realQuoteCard };
  assert.equal(env.xQuoteCardFor(innerVideo, article2), realQuoteCard);
});
