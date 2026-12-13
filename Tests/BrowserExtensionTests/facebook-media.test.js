const assert = require("node:assert/strict");
const fs = require("node:fs");
const vm = require("node:vm");
const test = require("node:test");
const helper = fs.readFileSync("browser-extension/facebook-media.js", "utf8");
const popup = fs.readFileSync("browser-extension/popup.js", "utf8");
const background = fs.readFileSync("browser-extension/background.js", "utf8");
const feed = "https://www.facebook.com/?filter=all&sk=h_chr";
const watch = "https://www.facebook.com/watch/?v=11111111";
const reel = "https://www.facebook.com/reel/22222222/";
const docRect = { left: 50, top: 50, right: 600, bottom: 375, width: 550, height: 325 };
const context = { URL };
vm.runInNewContext(helper, context);

function fakeCard(links, paused = false, other = {}) {
  const player = {
    isConnected: true, paused, ended: false, currentTime: 5,
    closest(query) { return query === "a[href]" ? null : card; },
    getBoundingClientRect() { return docRect; },
    ...other
  };
  const header = {};
  const card = {
    closest() { return null; },
    contains(node) { return node === header; },
    querySelectorAll(query) {
      if (query.includes("post_message")) return other.postTitle ? [{ textContent:other.postTitle, closest: sel=>sel.includes("article") ? card : null }] : [];
      if (query.includes("post_author")) return other.postAuthor ? [{ href:"https://www.facebook.com/creator", textContent:other.postAuthor, closest: sel=>sel.includes("article") ? card : null }] : [];
      return query === "video" ? [player] : links.map(entry => {
        const { href, label, inBody, region, text } = typeof entry === "string" ? { href:entry } : entry;
        return {
          href, textContent:text ?? "",
          closest(query) {
            if (query.includes("article")) return card;
            if (query.includes('role="comment"')) return inBody ? {} : null;
            if (query.startsWith("header")) return region ? header : null;
            return null;
          },
          getAttribute(key) { return key === "aria-label" ? label : null; },
          compareDocumentPosition() { return 4; },
          getBoundingClientRect() { return { left:55, right:80, top:10, bottom:24, width:25, height:14 }; },
          querySelector() { return !other.plainLinks && !href.includes("fbcdn.net") ? { tagName:"TIME" } : null; }
        };
      });
    }
  };
  return { player, card };
}
function documentWith(...videos) {
  return { title: "Facebook", defaultView: { innerWidth: 800, innerHeight: 650 }, querySelectorAll: () => videos };
}

test("only stock Facebook detail and share routes are canonical, not a feed or raw segment", () => {
  const sel = context.facebookVideoSelection;
  for (const url of [feed, "https://facebook.com/watch/", "https://facebook.com/profile", "https://facebook.com/share/p/abcd/", "https://www.facebook.com/videos/init.mp4?range=0-16383"]) {
    assert.equal(sel(url).facebook, true, url);
    assert.equal(sel(url).url, null, url);
  }
  for (const url of ["https://facebook.com.example.org/watch?v=1", "https://evilfacebook.com/watch?v=1", "http://user@facebook.com/watch?v=1", "https://video.xx.fbcdn.net/chunk.mp4"]) {
    assert.equal(sel(url).facebook, false, url);
  }
  assert.equal(sel("https://m.facebook.com/Example/videos/11111111/?fbclid=private").url, watch);
  assert.equal(sel("https://m.facebook.com/reels/22222222/?fbclid=private").url, reel);
  assert.equal(sel("https://www.facebook.com/share/r/qwerty_7/?mibextid=xyz").url, "https://www.facebook.com/share/r/qwerty_7/");
  assert.equal(sel("https://fb.watch/asdf_123/?mibextid=private").url, "https://fb.watch/asdf_123/");
  assert.equal(sel("https://www.facebook.com/video.php?v=11111111").url, watch);
});

test("active or hovered identification stays in its own post, with no preview or raw range fallback", () => {
  const sel = context.facebookVideoSelection;
  const raw = [...Array(25)].map((_,n)=>"https://video.xx.fbcdn.net/opaque.mp4?bytestart=" + n*16384 + "&byteend=" + ((n+1)*16384-1));
  const a = fakeCard(["/Example/videos/11111111/", "/watch/?v=11111111", ...raw]);
  const b = fakeCard([reel], true);
  const preview = fakeCard([reel], false, { getBoundingClientRect:()=>({left:0,top:0,right:60,bottom:35,width:60,height:35}) });
  const noPost = fakeCard(raw);
  const mixed = fakeCard([watch, reel, ...raw]);
  const plain = fakeCard([watch], false, { plainLinks:true });
  assert.equal(sel(feed, documentWith(a.player,b.player,preview.player)).url, watch);
  assert.equal(sel(feed, documentWith(a.player,b.player),b.player).url, reel);
  b.player.paused = false;
  assert.equal(sel(feed, documentWith(a.player,b.player)).url, null);
  assert.equal(sel(feed, documentWith(noPost.player)).url, null);
  assert.equal(sel(feed, documentWith(mixed.player)).url, null);
  assert.equal(sel(feed, documentWith(plain.player)).url, null);
  assert.equal(sel(feed, documentWith(preview.player)).url, null);
  assert.equal(sel(reel, documentWith(a.player)).url, reel);
});

test("Edge-like Facebook metadata timestamps work without a time element, while prose and ambiguous links do not", () => {
  const sel = context.facebookVideoSelection;
  const metadata = { href:reel, label:"8小时，8小时前", region:true };
  const unrelated = { href:watch, text:"8小时前", inBody:true, region:true };
  const card = fakeCard([metadata, unrelated],false,{plainLinks:true});
  assert.equal(sel(feed,documentWith(card.player)).url,reel);
  const flattened = fakeCard([{ href:reel, text:"8小时8小时前" }],false,{plainLinks:true});
  assert.equal(sel(feed,documentWith(flattened.player)).url,reel);
  const twoValid = fakeCard([metadata,{ href:watch, label:"4h, 4 hours ago", region:true }],false,{plainLinks:true});
  assert.equal(sel(feed,documentWith(twoValid.player)).url,null);
  const promotional = fakeCard([{ href:watch, text:"8小时前的新鲜内容" }],false,{plainLinks:true});
  assert.equal(sel(feed,documentWith(promotional.player)).url,null);
});

test("only the selected post supplies human-readable metadata; paused verified cards don't need play to download", () => {
  const sel = context.facebookVideoSelection, name = context.facebookSelectedName;
  const chromeOnly = { title: "(17) Facebook", querySelector: () => null };
  assert.equal(sel("https://www.facebook.com/reel/123456/", chromeOnly).title, "");
  assert.equal(name({title:"(17) Facebook"}), "");
  const active = fakeCard([reel], true, { postTitle:"街头咖啡馆里的一杯拿铁 https://cdn.example/signed/9382.mp4", postAuthor:"林间旅行" });
  const nearby = fakeCard([watch], true, { postTitle:"另一条视频名字", postAuthor:"其他作者" });
  const selected = sel(feed,documentWith(active.player),active.player);
  assert.equal(selected.url,reel);
  assert.equal(name(selected),"街头咖啡馆里的一杯拿铁 - 林间旅行");
  assert.equal(sel(feed,documentWith(active.player)).url,reel);
  assert.equal(sel(feed,documentWith(active.player,nearby.player)).reason,"ambiguous");
  assert.equal(name(sel(feed,documentWith(active.player,nearby.player),active.player)),"街头咖啡馆里的一杯拿铁 - 林间旅行");
  const opaque = fakeCard([watch],true,{ postTitle:"5d5296a6dd420c280ae7134c5.mp4", postAuthor:"Facebook" });
  assert.equal(name(sel(feed,documentWith(opaque.player),opaque.player)),"");
  assert.equal(name({ title:"https://cdn.example/v.mp4?bytestart=16000", author:"视频" }),"");
});

test("Facebook background never hands off retained raw byte ranges or the feed page", async () => {
  const chosen = [], ctx = {
    URL,
    sendToApp: async (url, referrer, name) => { chosen.push({url, name}); return true; },
    pickInTab: async () => { throw Error("raw page pick should not run for Facebook"); },
    capturedForTab: async () => { throw Error("raw range results should not be consulted"); },
    chrome: { scripting: { executeScript: async () => [{ result: { facebook: true, url: null } }] } }
  };
  const body = background.slice(background.indexOf("async function scanFacebookInTab"), background.indexOf("function videoPageURL("));
  vm.runInNewContext(helper + "\n" + body, ctx);
  assert.equal(await ctx.downloadVideoInTab({ id:5, url:feed }), null);
  assert.deepEqual(chosen, []);
  assert.equal(await ctx.downloadVideoInTab({ id:5, url:reel }), true);
  assert.deepEqual(chosen, [{url:reel,name:undefined}]);
  ctx.chrome.scripting.executeScript = async () => [{ result: { facebook: true, url: watch, title:"实拍咖啡馆", author:"林间旅行" } }];
  assert.equal(await ctx.downloadVideoInTab({ id:5, url:feed }), true);
  assert.deepEqual(chosen,[{url:reel,name:undefined},{url:watch,name:"实拍咖啡馆 - 林间旅行"}]);
  // Repeat controls share a successful result, failed attempts stay retryable.
  assert.deepEqual(await Promise.all([ctx.handoffFacebookVideo({ id:5 },watch),ctx.handoffFacebookVideo({ id:5 },watch)]),[true,true]);
  assert.deepEqual(chosen,[{url:reel,name:undefined},{url:watch,name:"实拍咖啡馆 - 林间旅行"}]);
  let failures = 0;
  ctx.sendToApp = async () => { failures++; return false; };
  await Promise.all([ctx.handoffFacebookVideo({ id:9 },watch),ctx.handoffFacebookVideo({ id:9 },watch)]);
  assert.equal(failures, 1);
  assert.equal(await ctx.handoffFacebookVideo({ id:9 },watch), false);
  assert.equal(failures, 2);
  const known = { facebook:true, url:watch };
  assert.equal(ctx.rememberFacebookSelection({ id:7,url:feed }, known), known);
  assert.equal(ctx.rememberFacebookSelection({ id:7,url:feed }), known);
  assert.equal(ctx.rememberFacebookSelection({ id:8,url:feed }), null);
  assert.equal(ctx.rememberFacebookSelection({ id:7,url:reel }), null);
});

test("Facebook popup shows pending then 0/1 and only submits the confirmed link", async () => {
  const els = Object.fromEntries(["title","scan","capture","dl","hint","media-count","capture-note","batch"].map(k => [k,{textContent:"",hidden:false,classList:{ add(){}, remove(){} }}]));
  const requests=[];
  let resolveScan;
  const ctx = {
    URL, setTimeout, clearTimeout, window: {close(){}},
    document: { getElementById: key=>els[key] },
    chrome: { runtime:{sendMessage: async msg => {
      requests.push(msg);
      if (msg.type === "scanFacebookVideo") return new Promise(resolve => {resolveScan = resolve;});
      return { ok:false, noVideo:true }; // the video scrolled away in the meantime
    } } }
  };
  vm.runInNewContext(helper + "\n" + popup.slice(0,popup.lastIndexOf("main();")),ctx);
  ctx.setupFacebookVideo({ id:5 });
  assert.match(els.hint.textContent,/正在识别/);
  assert.equal(els.capture.hidden,true);
  assert.match(els["media-count"].textContent,/0 条/);
  assert.equal(els.dl.hidden,true);
  resolveScan({ facebook:true, url:null, reason:"missingLink", items:Array(100).fill({ url:"https://video.xx.fbcdn.net/opaque.mp4?byteend=16383" }) });
  await new Promise(resolve=>setImmediate(resolve));
  assert.match(els.hint.textContent,/详情页/);
  assert.equal(els.dl.hidden,true);
  const scanned = els.scan.onclick();
  resolveScan({ facebook:true, url:reel, title:"带你看海边落日", author:"海岸视频", items:[] });
  await scanned;
  assert.equal(els.dl.hidden,false);
  assert.match(els["media-count"].textContent,/1 条/);
  assert.equal(els.title.textContent,"带你看海边落日 - 海岸视频");
  await els.dl.onclick();
  assert.equal(requests.at(-1).type,"downloadFacebookVideo");
  assert.equal(requests.at(-1).url,reel);
  assert.equal(els.dl.hidden,true);
  assert.equal(requests.some(r=>["startCapture","captureStatus","scanMedia","downloadPage"].includes(r.type)),false);
});

test("failed confirmed handoff offers explicit exact-details button and never navigates automatically", async () => {
  const els = Object.fromEntries(["title","scan","capture","dl","hint","media-count","capture-note","batch","media-status","media-status-action","media-status-title","media-status-body"].map(k => [k,{textContent:"",hidden:false,classList:{ add(){}, remove(){} }}]));
  const navigations=[];
  const ctx = {
    URL, setTimeout, clearTimeout, window: {close(){}},
    document: { getElementById: key=>els[key] },
    chrome: {
      runtime:{sendMessage: async msg => msg.type === "scanFacebookVideo" ? { facebook:true,url:reel } : {ok:false}},
      tabs:{create: async ({url}) => { navigations.push(url); }}
    }
  };
  vm.runInNewContext(helper + "\n" + popup.slice(0,popup.lastIndexOf("main();")),ctx);
  ctx.setupFacebookVideo({ id:5 });
  await new Promise(resolve=>setImmediate(resolve));
  await els.dl.onclick();
  assert.deepEqual(navigations,[]);
  assert.equal(els["media-status"].hidden,false);
  els["media-status-action"].onclick();
  assert.deepEqual(navigations,[reel]);
});

test("known Facebook details enable download immediately without waiting for playback or title lookup", async () => {
  const els = Object.fromEntries(["title","scan","capture","dl","hint","media-count","capture-note","batch"].map(k => [k,{textContent:"",hidden:false}]));
  const requests=[];
  let finishLookup;
  const ctx = {
    URL, setTimeout, clearTimeout, window: {close(){}},
    document: { getElementById: key=>els[key] },
    chrome: { runtime:{sendMessage: async msg => {
      requests.push(msg);
      return msg.type === "scanFacebookVideo" ? new Promise(resolve => { finishLookup=resolve; }) : { ok:true };
    } } }
  };
  vm.runInNewContext(helper + "\n" + popup.slice(0,popup.lastIndexOf("main();")),ctx);
  ctx.setupFacebookVideo({ id:5,url:reel });
  assert.equal(els.dl.hidden,false);
  assert.equal(els.capture.hidden,true);
  assert.equal(els.scan.hidden,true);
  assert.match(els.hint.textContent,/直接下载/);
  await els.dl.onclick();
  assert.equal(requests.at(-1).url,reel);
  assert.equal(requests.at(-1).type,"downloadFacebookVideo");
  finishLookup({facebook:true,url:watch,title:"错误视频"});
  await new Promise(resolve=>setImmediate(resolve));
  assert.notEqual(els.title.textContent,"错误视频");
});

test("popup handoff keeps the identified post across pause or a new feed video, but rejects stale navigation", async () => {
  const sent = [];
  let activePage = feed, activeSelection = reel;
  const env = {
    URL,
    sendToApp: async (url, referrer, name) => { sent.push({url,name}); return true; },
    chrome: {
      tabs: {get: async id => ({id,url:activePage})},
      runtime: {getURL: file => "chrome-extension://test/" + file },
      scripting: {executeScript: async () => [{result:{facebook:true,url:activeSelection,title:"自己的贴文",author:"作者"}}]}
    }
  };
  const helperEnd = background.indexOf("// Send the post permalink");
  const handlerStart = background.indexOf('  if (msg.type === "scanFacebookVideo")');
  const handlerEnd = background.indexOf('  if (msg.type === "downloadPage")', handlerStart);
  vm.runInNewContext(helper + "\n" +
    background.slice(background.indexOf("async function scanFacebookInTab"),background.indexOf("async function downloadVideoInTab")) +
    "\nfunction dispatch(msg, _sender, reply) {" + background.slice(handlerStart,handlerEnd) + "\n}",env);
  const call = (type, option = {}) => new Promise(resolve => env.dispatch({type,tabId:6,...option},{url:env.chrome.runtime.getURL("popup.html")},resolve));
  assert.equal((await call("scanFacebookVideo")).url,reel);
  activeSelection = watch; // a different post starts playing, but user clicks on saved exact choice
  assert.equal((await call("downloadFacebookVideo",{url:reel})).ok,true);
  assert.deepEqual(sent,[{url:reel,name:"自己的贴文 - 作者"}]);
  activePage = "https://www.facebook.com/?sk=following";
  assert.equal((await call("downloadFacebookVideo",{url:reel})).ok,false);
  assert.equal(sent.length,1);
});
