// Runs the real in-page button and preview observer with isolated Chromium and fake playback/local gateway.
const assert = require("node:assert/strict");
const { spawnSync } = require("node:child_process");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { pathToFileURL } = require("node:url");

const extension = path.join(__dirname, "../browser-extension");
const read = name => fs.readFileSync(path.join(extension, name), "utf8");
const network = read("network-capture.js"), bg = read("background.js");
const slice = (s, start, end) => {
  const a = s.indexOf(start), b = s.indexOf(end, a + 1);
  assert.ok(a >= 0 && b > a, start);
  return s.slice(a, b);
};

async function testAigei() {
  const check = (condition, msg) => { if (!condition) throw Error(msg); };
  const wait = async predicate => {
    for (let i=0;i<240;i++) {
      if (predicate()) return;
      await new Promise(resolve=>setTimeout(resolve,15));
    }
    throw Error("expected state was not reached");
  };
  const AGO = performance.now();
  const row = id => document.getElementById("audioItemBox_" + id);
  const button = id => row(id).querySelector(".shandian-site-download");
  const playback = id => row(id).querySelector(".audio-player-btn");
  const msgs=[], files=[], played=[];
  let nativeClicks = 0, handler, startHandler, requestNo=0, permissions=0, allowCapture=true, captureState=null, captureListenerAttached=false;
  let removals=0, badgeChanges=0;
  const captureTTL=5*60*1000;
  const restoreCapture=Promise.resolve();
  const networkPermissionLeases=new Set();
  function retainNetworkPermission(owner){ networkPermissionLeases.add(owner); }
  async function releaseNetworkPermission(owner){ networkPermissionLeases.delete(owner); removals++; }
  const storeCapture=()=>{};
  const updateCaptureBadge=()=>{badgeChanges++;};
  document.querySelectorAll("[id='audioDropMenu']").forEach(el=>el.addEventListener("click",()=>nativeClicks++));
  const location=new URL("https://www.aigei.com/sound/ui/example?private-page=fixture");
  const clean="https://www.aigei.com/sound/ui/example";
  const signedCached="https://s5.aigei.com/src/aud/mp3/previous-preview?e=1893456000&token=fictional-cached-token-123456789";
  const sender={url:location.href,frameId:0,tab:{id:5},documentId:"fixture"};
  const media="https://s8.aigei.com/pvaud/aud/mp3/public-preview?e=1893456000&token=fictional-preview-token-123456789";
  const emit=(url, overrides={})=>{
    const event={tabId:5,documentId:"fixture",frameId:0,initiator:location.origin,requestId:String(++requestNo),
      timeStamp:Date.now(),url,method:"GET",statusCode:206,responseHeaders:[
        {name:"Content-Type",value:"audio/mpeg"},{name:"Content-Length",value:"64"},
        {name:"Content-Range",value:"bytes 0-63/81342"},
      ],...overrides};
    startHandler?.(event); handler?.(event);
  };
  for(let i=1;i<=5;i++) playback(i).addEventListener("click",()=>{
    played.push(i);
    for(let j=1;j<=5;j++)playback(j).firstElementChild.className="icon-play";
    playback(i).firstElementChild.className="icon-spinner";
    setTimeout(()=>{
      playback(i).firstElementChild.className="icon-pause";
      if(i===2){
        emit("https://cdn.aigei.com/preview/alternate");
        emit("https://cdn.aigei.com/preview/another");
      } else if(i===4) {
        emit("https://cdn.aigei.com/preview/auth?signature=fixture");
      } else {
        emit("https://cdn.aigei.com/preview/mislabeled",{documentId:"other"});
        emit("https://cdn.aigei.com/preview/foreign",{initiator:"https://example.test"});
        emit("https://cdn.aigei.com/preview/pre-existing",{timeStamp:Date.now()-2000});
        emit(media);
        // Typical short effects can finish before background ownership is queried.
        setTimeout(()=>playback(i).firstElementChild.className="icon-play",35);
      }
    },35);
  });
  const APP="http://127.0.0.1:6800/extension/add";
  const fetch=async (url,opts)=>{
    check(url===APP,"must use singular local download command");
    files.push(JSON.parse(opts.body));
    return {ok:true,json:async()=>({ok:true})};
  };
  const chrome={
    runtime:{onMessage:{addListener(){}},async sendMessage(msg){
      msgs.push(msg);
      check(msg.type==="downloadAigeiPreview","single click must not start or query batch UI");
      return handoffAigeiPreview(msg,sender);
    }},
    permissions:{async request(args){check(args.permissions[0]==="webRequest","wrong permission requested");permissions++;return allowCapture;}},
    webRequest:{onBeforeRequest:{
      hasListener(listener){return startHandler===listener;},addListener(listener){startHandler=listener;},
      removeListener(listener){if(startHandler===listener)startHandler=null;},
    },onHeadersReceived:{
      addListener(listener){check(typeof listener==="function","real shared handler expected");handler=listener;},
      removeListener(listener){if(handler===listener)handler=null;},
    }},
    scripting:{async executeScript({target,world,func,args}) {
       if (world==="MAIN") {check(target.documentIds[0]==="fixture","wrong document targeted");}
       return [{result:await func(...args),documentId:"fixture"}];
    }},
    storage:{local:{get:async()=>({})},onChanged:{addListener(){}}},
    tabs:{get:async()=>({url:location.href})},
  };
  /* __EXTENSION_SCRIPTS__ */
  await wait(()=>button(1));
  const started=performance.now();
  button(1).click(); button(1).click();
  check(button(1).disabled && button(1).getAttribute("aria-busy")==="true","must show immediate progress");
  await wait(()=>!button(1).disabled);
  check(files.length===1 && files[0].url===media && files[0].name==="样本1.mp3",
    "shared network response must deliver the audio even without a filename suffix or HTML audio event");
  check(performance.now()-started<850,"a valid network response should not wait for the timeout");
  check(msgs.length===1 && played.join()==="1" && !nativeClicks && !handler && captureState===null && badgeChanges===0 && removals===1,
    "only the selected item is requested and single does not start batch");
  check(files[0].sizeBytes===81342,"send the full file size from Content-Range, not the returned chunk length");
  check(files[0].page===clean && files[0].headers?.Referer===clean && Object.keys(files[0].headers).length===1 && !("cookies" in files[0]),"only the clean public source page may be forwarded");
  const replay=performance.now();
  button(1).click();
  await wait(()=>!button(1).disabled);
  check(files.length===2 && files[1].url===media && files[1].sizeBytes===81342 && played.join()==="1" && performance.now()-replay<300,
    "repeat click must use the same row's validated preview even if the browser makes no new request");
  check(cachedAigeiItem(5,"other","audioItemBox_1",clean)===null && cachedAigeiItem(5,"fixture","audioItemBox_2",clean)===null,
    "a single-capture cache cannot cross documents or cards");
  const expired = {...cachedAigeiItem(5,"fixture","audioItemBox_1",clean),url:media.replace("1893456000","1234567890")};
  check(!aigeiPreviewStillValid(expired,Date.now()), "expired preview cannot be reused");
  button(2).click();
  await wait(()=>!button(2).disabled);
  check(files.length===2 && button(2).title.includes("多条音频"),"matching must not pick an arbitrary background response");

  captureState={tabId:5,pageURL:clean,aigei:true,expires:Date.now()+6000,items:[
    {kind:"音频",ext:"mp3",url:media,trackId:"audioItemBox_3",trackDocumentId:"other"},
    {kind:"音频",ext:"mp3",url:signedCached,trackId:"audioItemBox_3",trackDocumentId:"fixture",trackTitle:"样本3",aigeiPlayerResponse:true},
  ]};
  attachCaptureListener();
  const before=performance.now(), previousRequests=permissions;
  button(3).click();
  await wait(()=>!button(3).disabled);
  check(files.length===3 && files[2].url===signedCached && permissions===previousRequests &&
    performance.now()-before<300 && !played.includes(3) && handler===handleCapturedResponse,
    "the existing per-card batch cache is instant and stays active");
  playback(2).firstElementChild.className="icon-pause";
  button(2).click();
  setTimeout(()=>{captureState.items.push({kind:"音频",ext:"mp3",url:signedCached,trackId:"audioItemBox_2",
    trackDocumentId:"fixture",trackTitle:"样本2",aigeiPlayerResponse:true});},90);
  await wait(()=>!button(2).disabled);
  check(files.length===4 && files[3].url===signedCached && files[3].name==="样本2.mp3",
    "already playing should accept the matching batch result when it arrives shortly after the click");
  check(!("sizeBytes" in files[2]) && !("sizeBytes" in files[3]),"unknown size must not become a guessed number or zero");
  captureState=null; detachCaptureListener();
  button(4).click();
  await wait(()=>!button(4).disabled);
  check(files.length===4 && button(4).title.includes("未返回"),"signed or unidentified addresses cannot be submitted");
  allowCapture=false;
  const denied=performance.now();
  button(5).click();
  await wait(()=>!button(5).disabled);
  check(files.length===4 && !played.includes(5) && performance.now()-denied<300 && button(5).title.includes("允许"),
    "if permission is unavailable do not play the page or enter a timed loop");
  check(aigeiFileStem("原名.mp3","mp3")==="原名" && aigeiFileStem("原名试听.wav","mp3")==="原名试听.wav",
    "use the source name, neither adding a label nor deleting one that is part of the actual title");
  check(!nativeClicks && performance.now()>AGO,"never activate the website download control");
}

const scripts = [
  slice(network, "const singleAigeiCapture", "// Temporary address observers"),
  slice(network, "function classifyCapturedMedia(", "// Record the clicked card"),
  slice(network, "function recordCapturedMedia(", "async function startNetworkCapture("),
  slice(bg, "function knownFileBytes(", "async function capturedFileSizes("),
  slice(bg, "const aigeiPreviewTabs", "async function submitCapturedMedia("),
  read("hover.js")
].join("\n");
const see = process.env["ProgramFiles(x86)"] || "";
const browser = [process.env.INSTALLER_TEST_BROWSER,path.join(see,"Microsoft/Edge/Application/msedge.exe"),
  path.join(process.env.ProgramFiles || "","Google/Chrome/Application/chrome.exe")].find(p=>p && fs.existsSync(p));
assert.ok(browser, "A Chromium browser is required");
const parent = fs.realpathSync(os.tmpdir());
const temp = fs.mkdtempSync(path.join(parent,"shandian-aigei-preview-"));
try {
  const file = path.join(temp,"fixture.html");
  const rows = [1,2,3,4,5].map(id => '<div id="audioItemBox_'+id+'"><div class="title-name">样本'+id+'</div><div class="audio-wave-player"><button class="audio-player-btn"><i class="icon-play"></i>试听</button></div><div class="audio-download-box audio-download-box-common"><span class="dropdown"><button id="audioDropMenu" class="js-down-btn-with-drop-down">原站下载</button></span><button class="fav-btn">收藏</button></div></div>').join("");
  const source = testAigei.toString().replace("/* __EXTENSION_SCRIPTS__ */",()=>scripts);
  fs.writeFileSync(file,'<!doctype html><meta charset="utf-8"><body>'+rows+'<script>('+source+
    ')().then(()=>document.body.dataset.state="passed",e=>document.body.dataset.state=e.message);</script></body>');
  const result = spawnSync(browser,["--headless","--disable-gpu","--disable-background-networking","--no-first-run",
    "--user-data-dir="+path.join(temp,"profile"),"--virtual-time-budget=9500","--dump-dom",pathToFileURL(file).href],
    {encoding:"utf8",maxBuffer:2*1024*1024,timeout:24000,windowsHide:true});
  assert.ifError(result.error);
  assert.equal(result.status,0,result.stderr);
  assert.match(result.stdout.match(/<body[^>]+>/)?.[0] || "",/data-state="passed"/);
  console.log("Aigei preview: shared network response, instant row cache, privacy, and isolated batch verified.");
} finally {
  if (path.dirname(fs.realpathSync(temp))===parent && path.basename(temp).startsWith("shandian-aigei-preview-"))
    fs.rmSync(temp,{recursive:true,force:true,maxRetries:3,retryDelay:100});
}
