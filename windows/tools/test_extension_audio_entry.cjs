// Run with: node --test windows/tools/test_extension_audio_entry.cjs
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const test = require("node:test");
const vm = require("node:vm");

const extension = path.join(__dirname, "../browser-extension");
const read = name => fs.readFileSync(path.join(extension, name), "utf8");
const html = read("popup.html"), popupJs = read("popup.js"), batchJs = read("batch-ui.js");
test("Aigei empty capture hint labels the website's blue playback button and next step",()=>{
  assert.match(popupJs,/点击网页上的播放按钮 <svg class="aigei-play-icon"[^>]+aria-label="播放"[^>]*><circle[^>]+fill="#5a88cc"/);
  assert.match(popupJs,/<\/svg> 试听，再回扩展查看、试听、勾选下载。/);
});

const settled = () => new Promise(setImmediate);

async function loadPopup(url, replies) {
  const nodes = new Map(), calls = [], permissionCalls = [];
  let focused;
  class Element {
    constructor(tagName, hidden = false) {
      Object.assign(this, {
        tagName, hidden, children: [], textContent: "", disabled: false, open: false, style: {},
        classList: { add() {}, replace() {}, toggle() {} }
      });
    }
    append(...children) {
      for (const child of children) {
        if (child.parent) child.parent.children = child.parent.children.filter(el => el !== child);
        child.parent = this;
        this.children.push(child);
      }
    }
    appendChild(child) { this.append(child); }
    replaceChildren() { this.children = []; }
    contains(el) { return this.children.includes(el); }
    after(el) { this.parent.append(el); }
    querySelector(selector) {
      return selector.startsWith("#") ? nodes.get(selector.slice(1))
        : this.children.find(el => el.tagName === selector);
    }
    focus() { focused = this; }
    click() { if (!this.disabled) return this.onclick?.(); }
    addEventListener() {}
  }
  for (const [markup, tag, id] of html.matchAll(/<([a-z]+)\b[^>]*\bid="([^"]+)"[^>]*>/g)) {
    nodes.set(id, new Element(tag, /\shidden\b/.test(markup)));
  }
  const get = id => nodes.get(id);
  get("page").append(get("batch"), get("more"), get("download-tools"));
  get("download-tools").append(new Element("summary"));
  const context = vm.createContext({
    URL,
    document: { body: new Element("body"), getElementById: get, createElement: tag => new Element(tag) },
    chrome: {
      tabs: { query: async () => [{ id: 42, url, title: "Test" }] },
      storage: { local: { get: async () => ({}), set: async () => {} } },
      runtime: {
        async sendMessage(message) {
          assert.equal(message.tabId, 42);
          calls.push(message.type);
          return replies[message.type];
        }
      },
      permissions: { request: async options => { permissionCalls.push(options); return false; } }
    },
    ShSources: { label: () => "", socialVideo: () => false },
    isBaiduSharePage: () => false, extraCloudSite: () => null,
    cloudAccountLinkSite: () => null, huggingFaceTree: () => false
  });
  await vm.runInContext(popupJs, context, { filename: "popup.js" });
  await vm.runInContext(batchJs, context, { filename: "batch-ui.js" });
  return { get, calls, permissionCalls, focused: () => focused };
}

test("direct MP3/WAV links stay in the download-links results", async () => {
  const items = ["mp3", "wav"].map(ext => ({
    url: `https://example.test/audio.${ext}`, title: `audio.${ext}`, kind: ext.toUpperCase()
  }));
  const { get, calls } = await loadPopup("https://example.test", { scanLinks: { items } });
  await get("batch").click();
  assert.deepEqual(get("results").children.map(row => row.children[0].value), items.map(item => item.url));
  assert.equal(get("batch-actions").hidden, false);
  assert.equal(get("download-selected").disabled, false);
  assert.equal(get("scan-media-fallback").hidden, true);
  assert.equal(calls.filter(type => type === "scanMedia").length, 0);
});

test("empty direct-link results lead to the existing media scan without starting detection", async () => {
  const replies = { scanLinks: { items: [] }, scanMedia: { items: [], captureActive: false } };
  // A known video host keeps the scanner in the collapsible tools section.
  // No test performs network requests or loads that site.
  const { get, calls, permissionCalls, focused } = await loadPopup("https://vimeo.com/123", replies);
  const tools = get("download-tools");
  assert.equal(tools.contains(get("more")), true);
  tools.open = true;
  await get("batch").click();
  assert.match(get("hint").textContent, /直接下载.*MP3、WAV.*网页播放器/);
  assert.equal(get("batch-actions").hidden, true);
  assert.equal(get("scan-media-fallback").hidden, false);
  assert.equal(get("capture").hidden, true);

  tools.open = false;
  get("scan-media-fallback").click();
  assert.equal(tools.open, true);
  assert.equal(get("scan-media-fallback").hidden, true);
  assert.equal(get("hint").textContent, "");
  assert.equal(focused(), get("media-hint"));
  await settled();
  assert.equal(calls.filter(type => type === "scanMedia").length, 1);
  assert.equal(calls.includes("startCapture"), false);
  assert.deepEqual(permissionCalls, []);
  assert.equal(get("capture").hidden, false);
  assert.match(get("media-hint").textContent, /开始播放侦测.*原网页.*播放.*试听.*再回来查找/);

  replies.scanMedia = { items: [{ ext: "wav", label: "网页音频" }], captureActive: true };
  await get("scan").click();
  assert.equal(get("media-results").children[0].textContent, "网页音频 · WAV");
});

test("specialized attachment results and link-scan errors do not show the fallback", async () => {
  const { get } = await loadPopup("https://docs.qingque.cn/example", { scanLinks: { items: [] } });
  await get("batch").click();
  assert.equal(get("scan-media-fallback").hidden, true);

  const replies = { scanLinks: { items: [] } };
  const generic = await loadPopup("https://example.test", replies);
  await generic.get("batch").click();
  assert.equal(generic.get("scan-media-fallback").hidden, false);
  replies.scanLinks = { error: "读取服务异常" };
  await generic.get("batch").click();
  assert.equal(generic.get("hint").textContent, "读取服务异常");
  assert.equal(generic.get("scan-media-fallback").hidden, true);
});
