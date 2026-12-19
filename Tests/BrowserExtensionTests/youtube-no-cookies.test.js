const assert = require('node:assert/strict');
const fs = require('node:fs');
const test = require('node:test');
const vm = require('node:vm');

function worker() {
  const code = fs.readFileSync('browser-extension/background.js', 'utf8');
  const reads = [], posts = [];
  const context = {
    URL, AbortSignal, APP: 'http://127.0.0.1:6800/extension/add',
    navigator: { userAgent: 'test-browser' },
    chrome: { cookies: { getAll: async query => {
      reads.push(query);
      return [{ name: 'test', value: 'fixture', domain: query.domain || 'example.org' }];
    } } },
    fetch: async (_, request) => { posts.push(JSON.parse(request.body)); return { ok: true }; },
  };
  vm.runInNewContext(
    code.slice(code.indexOf('// 网盘、登录后'), code.indexOf('function pickPlayingVideo(')) +
    code.slice(code.indexOf('async function sendToApp('), code.indexOf('const SMALL =')), context);
  return { context, reads, posts };
}

test('YouTube 手动下载、自动接管和打包取头均不访问 Cookie', async () => {
  const { context, reads, posts } = worker();
  const youtube = 'https://www.youtube.com/watch?v=abcdefghijk';
  const cases = [
    [youtube, undefined], ['https://youtu.be/abcdefghijk', youtube],
    ['https://M.YouTube.Com./shorts/abcdefghijk', 'https://www.douyin.com/'],
    ['https://www.youtube-nocookie.com/embed/abcdefghijk', undefined],
    ['https://r1.example.googlevideo.com/videoplayback', 'https://example.org/'],
    ['https://cdn.example.org/sample.mp4', youtube],
  ];
  for (const [url, referrer] of cases) {
    assert.equal(await context.sendToApp(url, referrer, 'video'), true);
    assert.equal(await context.postBrowserHandoff(url, referrer, 'video', 7, '1', 'epoch'), 'accepted');
    assert.equal((await context.headersFor(url, referrer)).Cookie, undefined);
  }
  assert.equal(reads.length, 0);
  assert.equal(posts.length, cases.length * 2);
  for (const post of posts) {
    assert.equal('Cookie' in post.headers, false);
    assert.equal('cookies' in post, false);
    assert.equal(post.headers['User-Agent'], 'test-browser');
  }
});

test('其他站点照常交接；域名或查询参数碰巧包含 YouTube 不应误判', async () => {
  const { context, reads, posts } = worker();
  for (const site of ['douyin.com', 'xiaohongshu.com', 'xinpianchang.com']) {
    const referrer = 'https://www.' + site + '/';
    await context.sendToApp('https://cdn.example.org/test.mp4', referrer, 'video');
    assert.equal(reads.at(-1).domain, site);
    assert.equal(posts.at(-1).cookies[0].name, 'test');
    assert.equal(posts.at(-1).headers.Referer, referrer);
  }
  for (const url of ['https://youtube.com.example.org/test', 'https://notyoutube.com/', 'https://example.org/?from=youtube.com']) {
    await context.postBrowserHandoff(url, undefined, 'video', 7, '1', 'epoch');
    assert.equal(posts.at(-1).headers.Cookie, 'test=fixture');
  }
  assert.equal(reads.length, 9);
});

test('仅当 App 开启 YouTube 登录态辅助时才单独交出 YouTube 登录态，请求头仍不带 Cookie', async () => {
  const { context, reads, posts } = worker();
  context.fetch = async (_, request) => {
    if (!request.body) return { ok: true, json: async () => ({ youtubeLoginAssist: true }) };
    posts.push(JSON.parse(request.body));
    return { ok: true };
  };
  const youtube = 'https://www.youtube.com/watch?v=abcdefghijk';
  assert.equal(await context.sendToApp(youtube, undefined, 'video'), true);
  assert.equal(reads.at(-1).domain, 'youtube.com');
  assert.equal(posts.at(-1).cookies[0].name, 'test');
  assert.equal('Cookie' in posts.at(-1).headers, false);
});

test('Vimeo 会同步浏览器登录态 Cookie，伪造域名不会误匹配', async () => {
  const { context, reads, posts } = worker();
  await context.sendToApp('https://vimeo.com/160158690', 'https://vimeo.com/160158690', 'video');
  assert.equal(reads.at(-1).domain, 'vimeo.com');
  assert.equal(posts.at(-1).cookies[0].name, 'test');
  const count = reads.length;
  await context.sendToApp('https://evilvimeo.com/160158690', 'https://evilvimeo.com/160158690', 'video');
  assert.equal(posts.at(-1).cookies, undefined);
  assert.equal(reads.length, count + 1); // 仅 headersFor 读取 url 本身，不调用 domain 级 loginCookies
});
