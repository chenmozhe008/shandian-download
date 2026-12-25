const assert = require("node:assert/strict");
const fs = require("node:fs");
const vm = require("node:vm");

const support = fs.readFileSync("browser-extension/flowmusic-media.js", "utf8");
const background = fs.readFileSync("browser-extension/background.js", "utf8");
const scan = background.slice(background.indexOf("async function scanPageMedia("), background.indexOf("// 只在用户点击时读取"));

function makeRow({ href, text, ariaLabel = "", inMain = false, inLibrary = false }) {
  const anchor = href == null ? null : {
    textContent: text,
    getAttribute: (name) => (name === "href" ? href : null)
  };
  return {
    getAttribute: (name) => (name === "aria-label" ? ariaLabel : null),
    querySelector: (selector) => (selector === 'a[href*="/song/"]' ? anchor : null),
    closest: (selector) => {
      if (selector.includes("data-library-panel") && inLibrary) return {};
      if (selector === "main" && inMain) return {};
      return null;
    }
  };
}

function runWithPage({ href, title = "Google Flow Music", rows = [], heading = "", preview = [] }) {
  const context = {
    URL,
    location: { href },
    document: {
      title,
      querySelectorAll: (selector) => (selector === '[data-clip-row="true"]' ? rows : []),
      querySelector: (selector) => (selector === "main h1, h1" && heading ? { textContent: heading } : null)
    },
    collectPageMedia: () => preview,
    chrome: { scripting: { executeScript: async ({ func }) => [{ result: await func() }] } }
  };
  vm.createContext(context);
  vm.runInContext(support + "\n" + fs.readFileSync("browser-extension/media-groups.js", "utf8") + "\n" + scan, context);
  return context.scanPageMedia(1, href);
}

(async () => {
  // 1. 会话页：只抓取主对话区的生成歌曲，排除右侧曲库，并正确处理同名和重复 UUID
  const sessionUrl = "https://www.flowmusic.app/session/03586ac2-b985-4f69-8c66-cad416d99185";
  const rows = [
    makeRow({ href: "/song/1462b5ba-0311-45ff-9169-bf669a8b1df7", text: "Grid Dawn", inMain: true }),
    makeRow({ href: "/song/32b2322f-0d57-4d55-ae88-42d1ea6180ce", text: "Terra Scale", inMain: true }),
    // 同名第二版
    makeRow({ href: "/song/90d47631-776c-4cd8-9cf0-cc996c666e54", text: "Grid Dawn", inMain: true }),
    // 重复 UUID 应去重
    makeRow({ href: "/song/1462b5ba-0311-45ff-9169-bf669a8b1df7", text: "Grid Dawn", inMain: true }),
    // 右侧曲库里的歌不应混入当前会话结果
    makeRow({ href: "/song/26ccaf30-bb30-4fd7-92d9-13121894a46d", text: "Library Only Track", inMain: false, inLibrary: true })
  ];
  const sessionRes = await runWithPage({ href: sessionUrl, rows });
  assert.equal(sessionRes.items.length, 3);
  assert.equal(sessionRes.items[0].url, "https://media.flowmusic.app/clips/1462b5ba-0311-45ff-9169-bf669a8b1df7.m4a");
  assert.equal(sessionRes.items[0].trackTitle, "Grid Dawn");
  assert.equal(sessionRes.items[0].filename, "Grid Dawn");
  assert.equal(sessionRes.items[0].ext, "m4a");
  assert.equal(sessionRes.items[0].source, "flowmusic-track");
  assert.equal(sessionRes.items[1].trackTitle, "Terra Scale");
  assert.equal(sessionRes.items[2].trackTitle, "Grid Dawn (2)");

  // 2. 单曲页兜底：没有 data-clip-row 也能按 URL UUID + h1 提取
  const singleRes = await runWithPage({
    href: "https://www.flowmusic.app/song/43012362-d366-4262-aaa9-0f6ce706d6ae",
    rows: [],
    heading: "Radiant Horizons"
  });
  assert.equal(singleRes.items.length, 1);
  assert.equal(singleRes.items[0].url, "https://media.flowmusic.app/clips/43012362-d366-4262-aaa9-0f6ce706d6ae.m4a");
  assert.equal(singleRes.items[0].trackTitle, "Radiant Horizons");

  // 3. 非 flowmusic 站点不触发，走通用扫描
  const preview = [{ url: "https://cdn.example/demo.mp3", kind: "音频", ext: "mp3" }];
  const otherRes = await runWithPage({ href: "https://example.org/session/123", rows, preview });
  assert.equal(otherRes.items.length, 1);
  assert.equal(otherRes.items[0].url, preview[0].url);

  // 4. flowmusic 页面如果没扫到任何歌曲卡片，回退通用扫描
  const fallbackRes = await runWithPage({ href: sessionUrl, rows: [], preview });
  assert.equal(fallbackRes.items.length, 1);
  assert.equal(fallbackRes.items[0].url, preview[0].url);

  console.log("Flow Music 媒体测试通过：会话隔离、真实歌名、同名去重、单曲页与回退扫描");
})().catch((error) => { console.error(error); process.exitCode = 1; });
