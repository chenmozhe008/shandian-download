const assert = require("node:assert/strict");
const fs = require("node:fs");
const vm = require("node:vm");
const source = fs.readFileSync("browser-extension/background.js", "utf8");
const grab = (a, b) => source.slice(source.indexOf(a), source.indexOf(b));
const page = "https://github.com/team/project/releases/tag/v1";
const asset = "https://github.com/team/project/releases/download/v1/package-win64.zip";
const request = (url = asset) => ({ url, time: Date.now() });
const sender = { tab: { id: 7, incognito: false }, frameId: 0, url: page };
let ready = "app-epoch", enabled = true, response = [200], browser = [], sent = [], wait;
const fake = {
  URL, Date, Set, APP: "http://127.0.0.1/mock", AbortSignal,
  crypto: require("node:crypto"), headersFor: async () => ({}),
  loginCookies: async () => { throw Error("GitHub 直交不应读取 Cookie"); },
  enabled: async () => enabled, automaticHandoffReady: async () => ready,
  chrome: { downloads: { download: async ({ url }) => { browser.push(url); } } },
  fetch: async (_url, req) => {
    sent.push(JSON.parse(req.body));
    if (wait) await wait;
    const status = response.shift();
    if (status === "lost") throw Error("receipt lost");
    return { status, ok: status === 200 };
  },
};
vm.createContext(fake);
vm.runInContext(grab("async function postBrowserHandoff(", "// 图片、网页、文本") +
  grab("const directGitHubPackages", "// 弹出面板发来的请求"), fake);

function contentClick(href, details = {}) {
  class Link extends URL {
    hasAttribute(k) { return k === "href"; }
    get target() { return ""; }
  }
  const win = {}; win.top = win;
  const listeners = {}, messages = [];
  const ctx = { URL, HTMLAnchorElement: Link, window: win, Date,
    location: new URL(page),
    document: { addEventListener: (type, cb) => { listeners[type] = cb; } },
    chrome: { runtime: { sendMessage: async msg => { messages.push(msg); return { handled: true }; } } },
  };
  vm.createContext(ctx);
  vm.runInContext(fs.readFileSync("browser-extension/download-click.js", "utf8"), ctx);
  const evt = { type: "click", isTrusted: true, button: 0, composedPath: () => [new Link(href)],
    preventDefault() { this.prevented = true; }, stopImmediatePropagation() { this.stopped = true; },
    ...details,
  };
  listeners.click(evt);
  return { evt, messages };
}

(async () => {
  assert.equal((await fake.handleGitHubPackage(request(),sender)).handled,true);
  assert.deepEqual(browser,[]);
  assert.equal(sent.length,1);
  assert.equal(sent[0].name,"package-win64.zip");
  assert.equal(sent[0].cookies,undefined);

  ready = null;
  assert.equal((await fake.handleGitHubPackage(request(),sender)).handled,true);
  assert.deepEqual(browser,[asset]);
  ready = "app-epoch";
  response = [503];
  assert.equal((await fake.handleGitHubPackage(request(),sender)).handled,true);
  assert.deepEqual(browser,[asset,asset]);

  response = [409];
  assert.equal((await fake.handleGitHubPackage(request(),sender)).handled,true);
  assert.equal(browser.length,2);

  response = ["lost",503];
  assert.equal((await fake.handleGitHubPackage(request(),sender)).handled,false);
  assert.equal(browser.length,2);
  assert.equal(sent.at(-1).browserHandoffId,sent.at(-2).browserHandoffId);

  for (const replacement of [
    asset.replace("team/project", "other/project"), asset + "?token=hidden",
    asset.replace("package-win64", "abc%2Fdef"), asset.replace("package-win64.zip","SHA256SUMS.txt"),
    asset.replace("github.com","example.com"), asset.replace("github.com","user@github.com"),
  ]) assert.equal((await fake.handleGitHubPackage(request(replacement),sender)).handled,false);
  assert.equal((await fake.handleGitHubPackage(request(),{...sender,frameId:1})).handled,false);
  assert.equal((await fake.handleGitHubPackage(request(),{...sender,tab:{incognito:true}})).handled,false);

  let unblock; wait = new Promise(r => unblock = r); response=[200];
  const first = fake.handleGitHubPackage(request(),sender);
  await new Promise(r => setImmediate(r));
  const count=sent.length;
  assert.equal((await fake.handleGitHubPackage(request(),sender)).handled,true);
  assert.equal(sent.length,count);
  unblock(); await first;

  const direct = contentClick(asset);
  assert.equal(direct.evt.prevented,true);
  assert.equal(direct.evt.stopped,true);
  assert.equal(direct.messages[0].type,"githubReleasePackage");
  for (const [href,options] of [[asset,{metaKey:true}],[asset,{isTrusted:false}],
    [asset.replace("package-win64.zip","SHA256SUMS.txt"),{}],
    [asset.replace("package-win64","abc%2Fdef"),{}], [asset.replace("/download/","/tag/"),{}]]) {
    const result=contentClick(href,options);
    assert.equal(result.evt.prevented,undefined);
    assert.equal(result.messages.some(m=>m.type==="githubReleasePackage"),false);
  }
  console.log("GitHub 接管测试通过：点击前拦截、安全回退、失联不重复下载、保留原名");
})().catch(e => { console.error(e); process.exitCode = 1; });
