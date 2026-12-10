const {test}=require("node:test");
const assert=require("node:assert/strict");
const fs=require("node:fs"), os=require("node:os"), path=require("node:path"), vm=require("node:vm");
const {spawnSync}=require("node:child_process");
const {pathToFileURL}=require("node:url");
const ui=path.join(__dirname,"../ui");
const js=fs.readFileSync(path.join(ui,"app.js"),"utf8");
const page=fs.readFileSync(path.join(ui,"index.html"),"utf8");
function block(start,end){
  const i=js.indexOf(start),j=js.indexOf(end,i+start.length);
  assert(i>=0&&j>i,start);
  return js.slice(i,j);
}
const states=block("let extensionStatusRequest", "async function loadAutostart()");
const actions=block("let openingExtensionPage", "// 导入站点的 cookies.txt");
const settingsFilter=block("let settingsSearching", "\n  if (key) pane.querySelector")+
  '\n  if (key) pane.querySelector(".scroll").scrollTop = 0;\n}';
const cloudMarkup=page.match(/<div class="set-card" id="cloud-accounts-card">[\s\S]*?(?=<div class="set-card">\s*<h2 id="subtitle-tools-heading")/)?.[0];
assert(cloudMarkup);

const markup=page.match(/<div class="set-card" id="browser-extension-card">[\s\S]*?(?=<div class="set-card" id="cloud-accounts-card")/)?.[0];
assert(markup);
const rows=[
  {browser:"chrome",state:"older",version:"0.2.50",bundledVersion:"0.2.51"},
  {browser:"edge",state:"enabled"},
];
function deferred(){
  let resolve,reject;
  const promise=new Promise((a,b)=>{resolve=a;reject=b;});
  return {resolve,reject,promise};
}
function sandbox(inputs={}){
  const calls={invokes:[],toasts:[],clipboard:[]};
  const elements={};
  for(const id of ["ext-state-chrome","ext-state-edge","btn-ext-chrome","btn-ext-edge","btn-ext-folder","btn-ext-copy","btn-ext-refresh","ext-dir"]){
    assert(markup.includes('id="'+id+'"'));
    elements[id]={textContent:id==="btn-ext-folder"?"定位文件夹":id.startsWith("btn-ext-")?"复制地址":"正在检查…",hidden:false,dataset:{},
      setAttribute(name,value){this[name]=value;},
      classList:{values:new Set(),toggle(k,on){if(on)this.values.add(k);else this.values.delete(k);}},
      addEventListener(event,fn){this[event]=fn;}};
  }
  const fixtureDir="C:\\测试 安装目录\\BrowserExtension";
  const ctx=vm.createContext({
    $:id=>elements[id],
    invoke:(name,args)=>{
      calls.invokes.push(name);
      if(name==="open_browser_extensions") {
        calls.open=args.browser;
        return Promise.resolve(inputs.open?.promise ?? false);
      }
      return Promise.resolve(name==="extension_reveal"?inputs.reveal?.promise:
        name==="extension_browser_status"?inputs.status?.promise??rows:fixtureDir);
    },
    copyText:async value=>{calls.clipboard.push(value);return inputs.copyWorks!==false;},
    toast:(value,options)=>calls.toasts.push({value,options}),
  });
  vm.runInContext(states+actions,ctx);
  return {ctx,calls,elements,fixtureDir};
}
test("shows Chrome and Edge independently, and deduplicates a pending refresh",async()=>{
  const request=deferred();
  const {ctx,calls,elements}=sandbox({status:request});
  const a=ctx.refreshExt(),b=ctx.refreshExt();
  assert.equal(a,b);
  assert.match(elements["ext-state-chrome"].textContent,/正在检查/);
  request.resolve(rows);
  await a;
  assert.match(elements["ext-state-chrome"].textContent,/需重新加载.+0\.2\.50/);
  assert.match(elements["ext-state-chrome"].title,/随包版本：0\.2\.51/);
  assert.equal(elements["ext-state-edge"].textContent,"已启用，尚未连接");
  assert.equal(elements["btn-ext-chrome"].textContent,"复制地址");
  assert.equal(elements["btn-ext-edge"].textContent,"打开扩展页");
  assert.deepEqual(calls.invokes,["extension_browser_status"]);
  ctx.renderExtensionStatus([{browser:"chrome",state:"connected",version:"0.2.51"},{browser:"edge",state:"notDetected"}]);
  assert.equal(elements["ext-state-chrome"].textContent,"已连接 · 0.2.51");
  assert(elements["ext-state-chrome"].classList.values.has("ok"));
  assert.equal(elements["ext-state-edge"].textContent,"未检测到扩展");
  ctx.renderExtensionStatus([{browser:"edge",state:"older",bundledVersion:"0.2.51"}]);
  assert.equal(elements["ext-state-edge"].textContent,"需重新加载");
  assert.match(elements["ext-state-edge"].title,/随包版本：0\.2\.51/);
});
test("heartbeat sends the internal and browser-visible versions separately",async()=>{
  const ext=["../browser-extension","../../browser-extension"].map(dir=>path.join(__dirname,dir))
    .find(dir=>fs.existsSync(path.join(dir,"background.js")));
  assert.ok(ext);
  const bg=fs.readFileSync(path.join(ext,"background.js"),"utf8");
  const manifest=JSON.parse(fs.readFileSync(path.join(ext,"manifest.json"),"utf8"));
  const ping=bg.slice(bg.indexOf("async function ping()"),bg.indexOf("chrome.alarms.create("));
  let payload;
  const ctx=vm.createContext({
    chrome:{runtime:{getManifest:()=>manifest}},
    PING:"fixture",fetch:async(_,opts)=>{payload=JSON.parse(opts.body);},
  });
  await vm.runInContext(ping+"\nping()",ctx);
  assert.equal(payload.extensionVersion,manifest.version);
  assert.equal(payload.extensionVersionName,manifest.version_name);
  assert.notEqual(payload.extensionVersion,payload.extensionVersionName);
});
test("query failure and browser missing do not look like extension uninstall",async()=>{
  const request=deferred();
  const {ctx,elements}=sandbox({status:request});
  const pending=ctx.refreshExt();
  request.reject(Error("fixture"));
  await pending;
  assert.equal(elements["ext-state-chrome"].textContent,"暂时无法检查");
  ctx.renderExtensionStatus([{browser:"edge",state:"browserMissing"}]);
  assert.match(elements["ext-state-edge"].textContent,/未检测到浏览器/);
  assert.equal(elements["btn-ext-edge"].hidden,true);
});
test("rendering keeps disabled extensions and unavailable inventory separate from browser missing",()=>{
  const {ctx,elements}=sandbox();
  ctx.renderExtensionStatus([{browser:"chrome",state:"disabled"},{browser:"edge",state:"unavailable"}]);
  assert.equal(elements["ext-state-chrome"].textContent,"扩展已停用");
  assert.equal(elements["ext-state-edge"].textContent,"暂时无法检查");
  assert.equal(elements["btn-ext-chrome"].hidden,false);
  assert.equal(elements["btn-ext-edge"].hidden,false);
});
test("waits for management tab confirmation and deduplicates repeated Settings clicks",async()=>{
  const open=deferred();
  const {ctx,calls,elements}=sandbox({open});
  ctx.renderExtensionStatus([{browser:"chrome",state:"enabled"},{browser:"edge",state:"enabled"}]);
  const chrome=elements["btn-ext-chrome"],edge=elements["btn-ext-edge"];
  const pending=chrome.click();
  assert.equal(chrome.textContent,"正在打开…");
  assert.equal(chrome.disabled,true);
  assert.equal(edge.disabled,true);
  await edge.click();
  assert.deepEqual(calls.invokes,["open_browser_extensions"]);
  assert.equal(calls.open,"chrome");
  assert.deepEqual(calls.clipboard,[]);
  // A background status refresh must preserve the in-flight label and restore the latest mode.
  ctx.renderExtensionStatus([{browser:"chrome",state:"notDetected"},{browser:"edge",state:"enabled"}]);
  assert.equal(chrome.textContent,"正在打开…");
  open.resolve(true);
  await pending;
  assert.equal(chrome.textContent,"复制地址");
  assert.equal(chrome.disabled,false);
  assert.equal(edge.disabled,false);
  assert.deepEqual(calls.clipboard,[]);
  assert.deepEqual(calls.toasts,[]);
});
test("first installation and legacy builds copy the proper URL without trying to open it",async()=>{
  const {ctx,calls,elements}=sandbox();
  ctx.renderExtensionStatus([{browser:"chrome",state:"older"},{browser:"edge",state:"notDetected"}]);
  await elements["btn-ext-edge"].click();
  await elements["btn-ext-chrome"].click();
  assert.deepEqual(calls.invokes,[]);
  assert.deepEqual(calls.clipboard,["edge://extensions/","chrome://extensions/"]);
  assert.match(calls.toasts[0].value,/已复制.+Edge 地址栏.+Enter/);
  assert.doesNotMatch(calls.toasts[0].value,/未能确认/);
});
test("an unsuccessful confirmed-open attempt falls back to copying or displaying the URL",async()=>{
  const eligible=[{browser:"edge",state:"enabled"},{browser:"chrome",state:"enabled"}];
  const {ctx,calls,elements}=sandbox();
  ctx.renderExtensionStatus(eligible);
  await elements["btn-ext-edge"].click();
  assert.deepEqual(calls.invokes,["open_browser_extensions"]);
  assert.deepEqual(calls.clipboard,["edge://extensions/"]);
  assert.match(calls.toasts[0].value,/未能确认.+已复制.+Edge 地址栏/);
  const open=deferred();
  const bad=sandbox({open,copyWorks:false});
  bad.ctx.renderExtensionStatus(eligible);
  const pending=bad.elements["btn-ext-chrome"].click();
  open.reject(Error("fixture: browser launch failed"));
  await pending;
  assert.deepEqual(bad.calls.clipboard,["chrome://extensions/"]);
  assert.match(bad.calls.toasts[0].value,/地址栏输入 chrome:\/\/extensions\//);
  assert.doesNotMatch(bad.calls.toasts[0].value,/已复制/);
});
test("reveal shows pending once, then offers the exact copy-path action on failure",async()=>{
  const reveal=deferred();
  const {calls,elements,fixtureDir}=sandbox({reveal});
  const button=elements["btn-ext-folder"],pending=button.click();
  assert.equal(button.textContent,"正在定位…");
  assert.equal(button.disabled,true);
  await button.click();
  assert.deepEqual(calls.invokes,["extension_reveal"]);
  reveal.reject(Error("fixture"));
  await pending;
  assert.equal(button.textContent,"定位文件夹");
  assert.equal(button.disabled,false);
  assert.match(calls.toasts[0].value,/没能.*选中/);
  assert.equal(calls.toasts[0].options.action.label,"复制路径");
  await calls.toasts[0].options.action.run();
  assert.deepEqual(calls.clipboard,[fixtureDir]);
});
test("refresh button waits for the existing status check without opening a browser",async()=>{
  const request=deferred();
  const {elements,calls}=sandbox({status:request});
  const button=elements["btn-ext-refresh"];
  const pending=button.click({currentTarget:button});
  assert.equal(button.disabled,true);
  request.resolve([{browser:"chrome",state:"connected",version:"0.2.51"}]);
  await pending;
  assert.equal(button.disabled,false);
  assert.equal(button.textContent,"重新检查");
  assert.equal(elements["ext-state-chrome"].textContent,"已连接 · 0.2.51");
  assert.deepEqual(calls.invokes,["extension_browser_status"]);
});
test("successful reveal hands off to Explorer without a misleading program toast",async()=>{
  const {calls,elements}=sandbox();
  await elements["btn-ext-folder"].click();
  assert.deepEqual(calls.invokes,["extension_reveal"]);
  assert.deepEqual(calls.toasts,[]);
});
const browser=[process.env.INSTALLER_TEST_BROWSER,
  path.join(process.env["ProgramFiles(x86)"]||"","Microsoft/Edge/Application/msedge.exe"),
  path.join(process.env.ProgramFiles||"","Google/Chrome/Application/chrome.exe")].find(p=>p&&fs.existsSync(p));
test("real HTML and shared CSS leave room for both browser states and actions",{skip:!browser},()=>{
  const root=fs.realpathSync(os.tmpdir()),dir=fs.mkdtempSync(path.join(root,"shandian-ext-status-"));
  const inspect=function(){
    const card=document.getElementById("browser-extension-card");
    const guide=document.getElementById("extension-install-guide");
    const summary=guide.querySelector("summary");
    const pathBox=document.getElementById("ext-dir");
    const defaultClosed=!guide.open && !pathBox.getClientRects().length;
    const compactHeight=card.getBoundingClientRect().height;
    summary.click();
    const manualOpened=guide.open && !!pathBox.getClientRects().length && card.getBoundingClientRect().height>compactHeight+110;
    const nodes=["chrome","edge"].map(key=>[document.getElementById("ext-state-"+key),document.getElementById("btn-ext-"+key)]);
    const sizes=[920,560,380].map(w=>{
      card.style.width=w+"px";
      return nodes.map(([s,b])=>({text:s.textContent,w:s.clientWidth,need:s.scrollWidth,
        gap:b.getBoundingClientRect().left-s.getBoundingClientRect().right,
        visible:b.getBoundingClientRect().width>0,top:b.closest(".extension-browser").getBoundingClientRect().top}));
    });
    const callouts=[...card.querySelectorAll(".extension-location")].map(node=>[...node.children].map(text=>text.textContent));
    const stepCount=card.querySelectorAll(".extension-step-number").length;
    const delimiter=getComputedStyle(card.querySelector(".extension-step-body")).borderBottomStyle;
    const path=document.getElementById("ext-dir");
    path.textContent="C:\\Very Long Example Folder\\Browser Extension Settings\\Profiles\\BrowserExtension";
    const pathRow=path.parentElement.getBoundingClientRect();
    const pathControls=[...path.parentElement.querySelectorAll("button")].every(button=>button.getBoundingClientRect().right<=pathRow.right);
    renderExtensionStatus([{browser:"edge",state:"connected",version:"0.2.51"},{browser:"chrome",state:"older"}]);
    const loadedLabel=nodes[1][0].textContent;
    const distinctStates=nodes[1][0].classList.contains("ok") && nodes[0][0].classList.contains("ext-attention");
    document.documentElement.dataset.theme="dark";
    const accent=getComputedStyle(card.querySelector(".extension-step-number")).backgroundColor;
    renderExtensionStatus([{browser:"chrome",state:"enabled"},{browser:"edge",state:"browserMissing"}]);
    const steps=[...card.querySelectorAll(".extension-steps > li")].map(el=>el.innerText);
    const enabledTip=nodes[0][0].title;
    const pinFlow=card.querySelector(".pin-guide");
    const pinIcons=[...pinFlow.querySelectorAll("use")].map(el=>el.getAttribute("href"));
    const pinSequence=[...pinFlow.querySelectorAll(":scope > span")].map(el=>el.textContent.replace(/扩展图标|图钉/g,""));
    const pinLogo=pinFlow.querySelector("img.pin-guide-logo");
    const pinColorLogo=pinLogo.getAttribute("src")==="assets/logo.svg" && pinLogo.complete && pinLogo.naturalWidth>0 && getComputedStyle(pinLogo).filter==="none";
    const pinFits=pinFlow.scrollWidth<=card.clientWidth &&
      [...pinFlow.querySelectorAll("svg")].every(el=>el.getBoundingClientRect().width>0);
    card.style.width="920px";
    const iconCenters=[...pinFlow.querySelectorAll("svg,img")].map(el=>{
      const rect=el.getBoundingClientRect();
      return Math.round(rect.top+rect.height/2);
    });
    const pinOneLine=Math.max(...iconCenters)-Math.min(...iconCenters)<=1;
    const edgeHidden=nodes[1][1].getBoundingClientRect().width===0;
    const cloud=document.getElementById("cloud-accounts-card");
    const direct=document.getElementById("cloud-direct-row");
    const grouped=direct.closest(".set-card")===cloud && direct.previousElementSibling.matches("hr.set-divider") && direct.parentElement.lastElementChild===direct;
    const rpcTip=direct.querySelector(".info").dataset.tip;
    const compactCloud=direct.querySelector("#rpc-path").parentElement===direct &&
      !direct.textContent.includes("AppKey") && rpcTip.includes("分享链接可直接粘贴") &&
      rpcTip.includes("读取自己的百度网盘文件时，才需要");
    summary.click();
    const manualClosed=!guide.open && !pathBox.getClientRects().length;
    filterSettings("开发人员模式");
    const completeGuide=guide.open && !card.classList.contains("search-miss") && !card.querySelector(".extension-steps .search-miss")
      && !card.querySelector(".extension-browser-options .search-miss");
    filterSettings("固定到扩展栏");
    const pinSearch=guide.open && !card.classList.contains("search-miss");
    filterSettings("LinkSwift");
    const cloudSearch=!guide.open && card.classList.contains("search-miss") && !cloud.classList.contains("search-miss") && !direct.classList.contains("search-miss");
    filterSettings("");
    summary.click();
    filterSettings("开发人员模式");
    filterSettings("");
    const preservedOpen=guide.open;
    document.body.dataset.inspect=JSON.stringify({sizes,edgeHidden,steps,enabledTip,pinSearch,pinIcons,pinSequence,pinColorLogo,pinFits,pinOneLine,grouped,compactCloud,completeGuide,cloudSearch,callouts,stepCount,delimiter,pathControls,distinctStates,loadedLabel,accent,defaultClosed,manualOpened,manualClosed,preservedOpen});
  };
  try {
    const fixture=path.join(dir,"fixture.html");
    fs.writeFileSync(fixture,'<!doctype html><meta charset="utf-8"><base href="'+pathToFileURL(ui+path.sep).href+'"><link rel="stylesheet" href="'+
      pathToFileURL(path.join(ui,"accent.css")).href+'"><link rel="stylesheet" href="'+
      pathToFileURL(path.join(ui,"style.css")).href+'"><body><main id="pane-settings"><div class="scroll">'+markup+cloudMarkup+'</div></main>'+
      '<script>const $=id=>document.getElementById(id),setSearchCount=()=>{};'+states+settingsFilter+
      ';renderExtensionStatus('+JSON.stringify(rows)+'); window.addEventListener("load",()=>('+inspect.toString()+')());</script>');
    const run=spawnSync(browser,["--headless","--disable-gpu","--disable-background-networking","--no-first-run",
      "--user-data-dir="+path.join(dir,"profile"),"--virtual-time-budget=1600","--dump-dom",pathToFileURL(fixture).href],
      {encoding:"utf8",windowsHide:true,timeout:18000,maxBuffer:2*1024*1024});
    assert.ifError(run.error);
    assert.equal(run.status,0,run.stderr);
    const value=JSON.parse(run.stdout.match(/data-inspect="([^"]+)"/)?.[1].replaceAll("&quot;",'"'));
    for(const pair of value.sizes) for(const item of pair){
      assert(item.w>=item.need&&item.gap>=0&&item.visible,JSON.stringify(item));
    }
    assert.equal(value.edgeHidden,true);
    assert.equal(value.defaultClosed,true);
    assert.equal(value.manualOpened,true);
    assert.equal(value.manualClosed,true);
    assert.equal(value.preservedOpen,true);
    assert.deepEqual(value.steps.map(step=>step[0]),["1","2","3","4"]);
    assert.equal(value.sizes[0][0].top,value.sizes[0][1].top,"wide uses the same row");
    assert(value.sizes[2][0].top<value.sizes[2][1].top,"narrow stacks browser cards");
    assert.deepEqual(value.callouts,[["Chrome","右上角","「开发者模式」"],["Edge","左下角","「开发人员模式」"]]);
    assert.equal(value.stepCount,4);
    assert.equal(value.delimiter,"solid");
    assert.equal(value.pathControls,true);
    assert.equal(value.distinctStates,true);
    assert.equal(value.loadedLabel,"已连接 · 0.2.51");
    assert.notEqual(value.accent,"rgba(0, 0, 0, 0)");
    assert.match(value.steps[2],/BrowserExtension/);
    assert.doesNotMatch(value.steps[2],/重新检查/);
    assert.doesNotMatch(value.steps.join("\n"),/发起一次下载/);
    assert.match(value.enabledTip,/还没收到连接信号.*稍后点/);
    assert.match(value.steps[3],/固定到扩展栏（推荐）/);
    assert.deepEqual(value.pinIcons,["#i-ext","#i-pin-next","#i-pin-next","#i-pin"]);
    assert.deepEqual(value.pinSequence,["点击浏览器地址栏右侧","找到闪电全能下载","点击右侧固定"]);
    assert.equal(value.pinColorLogo,true);
    assert.equal(value.pinFits,true);
    assert.equal(value.pinOneLine,true);
    assert.equal(value.pinSearch,true);
    assert.equal(value.grouped,true);
    assert.equal(value.compactCloud,true);
    assert.equal(value.completeGuide,true);
    assert.equal(value.cloudSearch,true);
  } finally {
    if(path.dirname(fs.realpathSync(dir))===root&&path.basename(dir).startsWith("shandian-ext-status-"))
      fs.rmSync(dir,{recursive:true,force:true,maxRetries:3,retryDelay:100});
  }
});
