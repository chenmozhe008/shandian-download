const { test } = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const vm = require("node:vm");

const share = "https://weixin.qq.com/sph/Fixture01";
const ticket = "c55022ff-3d71-4d2e-944c-a99ad74ea04b";
const bridge = { id: 1, windowId: 2, url: "http://127.0.0.1:6800/wechat-channel", incognito: false };
const yuanbao = { id: 3, windowId: 2, url: "https://yuanbao.tencent.com/", incognito: false, status: "complete", active: false };
const code = fs.readFileSync("browser-extension/wechat-channel.js", "utf8");

function setup({ alreadyOpen = true } = {}) {
  const events = [];
  let signedIn = true;
  let phase = "waiting";
  const listener = { addListener() {}, removeListener() {} };
  const context = vm.createContext({
    URL, AbortSignal, setTimeout, clearTimeout, T: text => text,
    location: new URL(yuanbao.url),
    chrome: {
      tabs: {
        query: async () => alreadyOpen ? [yuanbao] : [],
        create: async options => { events.push(["create", options.active]); return yuanbao; },
        get: async id => id === bridge.id ? bridge : yuanbao,
        onUpdated: listener, onRemoved: listener,
        update: async id => { events.push(["activate", id]); },
        remove: async id => { events.push(["remove", id]); }
      },
      windows: { update: async () => {} },
      scripting: {
        executeScript: async options => {
          if (options.world !== "MAIN") { events.push(["show-continue"]); return []; }
          return [{result: await options.func(...options.args)}];
        }
      }
    },
    fetch: async (_, request) => {
      assert.equal(request.credentials, "include");
      events.push(["parse", JSON.parse(request.body).url]);
      return signedIn
        ? { status: 200, ok: true, json: async () => ({data: {playable_url: yuanbao.url, desc: "Sample"}}) }
        : { status: 401 };
    },
    extensionBatchRequest: async (route, data) => {
      assert.equal(data.ticket, ticket);
      if (route === "wechat") {
        assert.equal(phase, "parsing");
        assert.equal(data.share, share);
        phase = "done";
        events.push(["download", data.title]);
        return {ok: true};
      }
      if (data.action === "claim") {
        if (phase !== "waiting") throw new Error("already claimed");
        phase = "parsing";
        return {ok: true, share};
      }
      assert.equal(data.action, "login");
      phase = "waiting";
      return {ok: true};
    }
  });
  vm.runInContext(code, context);
  return {
    events,
    setSignedIn: value => { signedIn = value; },
    send: (type, tab = bridge) => new Promise(resolve => context.handleWeChatHandoff(
      { type, ticket, bridgeId: bridge.id }, { tab, url: tab.url, frameId: 0 }, resolve
    ))
  };
}

test("uses Yuanbao without activating its tab and completes only once", async () => {
  for (const alreadyOpen of [true, false]) {
    const fixture = setup({ alreadyOpen });
    assert.equal((await fixture.send("startWeChatHandoff")).ok, true);
    assert.equal((await fixture.send("startWeChatHandoff")).ok, false);
    assert.deepEqual(fixture.events, [
      ...(alreadyOpen ? [] : [["create", false]]),
      ["parse", share], ["download", "Sample"],
      ...(alreadyOpen ? [] : [["remove", yuanbao.id]]),
      ["remove", bridge.id]
    ]);
  }
});

test("opens Yuanbao on login and continues the same link", async () => {
  const fixture = setup();
  fixture.setSignedIn(false);
  const waiting = await fixture.send("startWeChatHandoff");
  assert.equal(waiting.login, true);
  assert.equal(waiting.retry, true);
  fixture.setSignedIn(true);
  assert.equal((await fixture.send("continueWeChatHandoff", yuanbao)).ok, true);
  assert.deepEqual(fixture.events, [
    ["parse", share], ["activate", yuanbao.id], ["show-continue"],
    ["parse", share], ["download", "Sample"], ["remove", bridge.id]
  ]);
});

test("web pages cannot start a desktop handoff", async () => {
  const fixture = setup();
  assert.equal((await fixture.send("startWeChatHandoff", {...bridge, url: "https://example.com/wechat-channel"})).ok, false);
  assert.deepEqual(fixture.events, []);
});
