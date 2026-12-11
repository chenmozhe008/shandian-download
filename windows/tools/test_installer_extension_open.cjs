const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const vm = require("node:vm");

const source = fs.readFileSync(path.resolve(__dirname, "../browser-extension/background.js"), "utf8");
const start = source.indexOf('const INSTALLER_EXTENSIONS =');
const end = source.indexOf('// 弹出面板发来的请求', start);
assert.ok(start >= 0 && end > start);
const origin = "http://127.0.0.1:16748/installer-extensions";
const sender = {id:"fixture-extension",frameId:0,url:origin,tab:{id:1,windowId:20}};
const nonce = "a".repeat(32);

async function run(mode, browser = "edge") {
  const calls = [];
  const url = browser === "edge" ? "edge://extensions/" : "chrome://extensions/";
  let reads = 0;
  const ctx = vm.createContext({
    navigator: {userAgent: browser === "edge" ? "Chromium Edg/142" : "Chromium"},
    setTimeout: cb => cb(),
    fetch: async (url, config) => {
      const action = new URL(url).pathname.split("/").at(-1);
      calls.push([action, JSON.parse(config.body)]);
      return {ok:true, json: async () => ({ok:mode !== "claim-denied"})};
    },
    chrome: {
      runtime:{id:sender.id},
      tabs: {
        query: async () => mode === "already-open" ? [{id:9,url}] : [],
        create: async options => {
          assert.equal(options.url,url);
          calls.push(["create", options.url]);
          if (mode === "blocked") throw Error("Browser denied navigation");
          return {id:8};
        },
        update: async (id, opts) => {calls.push(["activate", id, opts.active]); return {id};},
        get: async () => {
          reads++;
          if (mode === "never-commits" || (mode === "new-tab" && reads===1)) return {active:true,pendingUrl:url,url:"about:blank"};
          return {active:true,url};
        },
        remove: async id => {calls.push(["close-landing", id]);},
      },
      windows:{update:async()=>{}},
    }
  });
  vm.runInContext(source.slice(start,end),ctx);
  const usedSender = mode === "untrusted" ? {...sender, url:origin+"/other"} : sender;
  const result = await ctx.openInstallerExtensions(nonce,usedSender);
  return {calls,result,reads};
}

(async () => {
  for (const browser of ["edge","chrome"]) {
    let x = await run("new-tab",browser);
    assert.equal(x.result.ok,true);
    assert.equal(x.reads,2,"pendingUrl is not proof");
    assert.deepEqual(x.calls.map(e => e[0]),["claim","create","result","close-landing"]);
    assert.equal(x.calls[2][1].opened,true);
  }
  let x = await run("already-open");
  assert.equal(x.result.ok,true);
  assert.deepEqual(x.calls.map(e=>e[0]),["claim","activate","result","close-landing"]);
  for (const mode of ["blocked","never-commits"]) {
    x = await run(mode);
    assert.equal(x.result.ok,false);
    assert.deepEqual(x.calls.map(e=>e[0]),["claim","create","result"]);
    assert.equal(x.calls.at(-1)[1].opened,false);
  }
  x = await run("claim-denied");
  assert.equal(x.result.ok,false);
  assert.deepEqual(x.calls.map(e=>e[0]),["claim"]);
  x = await run("untrusted");
  assert.equal(x.result.ok,false);
  assert.deepEqual(x.calls,[]);
  console.log("Confirmed Edge/Chrome management tabs and explicit failure reports passed");
})().catch(e => { console.error(e); process.exitCode = 1; });
