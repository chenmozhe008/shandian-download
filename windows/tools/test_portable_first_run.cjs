// Run with node --test windows/tools/test_portable_first_run.cjs
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const test = require("node:test");
const vm = require("node:vm");

const ui = path.join(__dirname, "../ui");
const js = fs.readFileSync(path.join(ui,"app.js"),"utf8");
const html = fs.readFileSync(path.join(ui,"index.html"),"utf8");
const a = js.indexOf("const PORTABLE_GUIDE_KEY"), b = js.indexOf("function renderSettings()",a);
assert.ok(a >= 0 && b > a);
assert.match(html, /id="portable-tools-card" hidden/);

async function load({available=true,focused=true,storage=new Map(),rejectOpen=false,blockedStorage=false}={}) {
  const calls=[], toasts=[], events=new Map(), nodes=new Map();
  for(const id of ["portable-tools-card","btn-portable-shortcuts","btn-portable-uninstall"]){
    assert.ok(html.includes('id="'+id+'"'));
    nodes.set(id,{hidden:true,onclick:null});
  }
  const context = vm.createContext({
    $:id=>nodes.get(id),
    document:{hasFocus:()=>focused},
    window:{addEventListener:(name,fn)=>events.set(name,fn)},
    localStorage:{
      getItem:name=>storage.get(name),
      setItem(name,value){if(blockedStorage)throw Error("blocked"); storage.set(name,value);}
    },
    toast:(msg,opts)=>toasts.push({msg,opts}),
    async invoke(name, opts) {
      calls.push({name,action:opts?.action});
      if (name === "portable_tools_available") return available;
      if (rejectOpen) throw Error("工具启动失败");
    },
  });
  await vm.runInContext(js.slice(a,b)+"\ninitPortableTools()",context);
  return {calls,toasts,nodes,focus(){focused=true;events.get("focus")?.();}};
}

test("regular installation shows no portable card or first-start tip", async()=>{
  const app = await load({available:false});
  app.focus();
  assert.equal(app.nodes.get("portable-tools-card").hidden,true);
  assert.equal(app.toasts.length,0);
  assert.deepEqual(app.calls,[{name:"portable_tools_available",action:undefined}]);
});

test("portable starts quietly until visible focus and only shows the tip once per profile",async()=>{
  const storage=new Map();
  const app=await load({focused:false,storage});
  assert.equal(app.nodes.get("portable-tools-card").hidden,false);
  assert.equal(app.toasts.length,0);
  assert.equal(storage.size,0);
  app.focus();
  app.focus();
  assert.equal(app.toasts.length,1);
  assert.deepEqual(app.calls,[{name:"portable_tools_available",action:undefined}]);
  assert.equal(app.toasts[0].opts.action.label,"创建快捷方式");
  assert.equal(app.toasts[0].opts.dismissLabel,"暂不创建");
  await app.toasts[0].opts.action.run();
  assert.deepEqual(app.calls[1],{name:"open_portable_tool",action:"shortcuts"});
  const next=await load({storage});
  assert.equal(next.toasts.length,0);
  await next.nodes.get("btn-portable-shortcuts").onclick();
  await next.nodes.get("btn-portable-uninstall").onclick();
  assert.deepEqual(next.calls.slice(1),[
    {name:"open_portable_tool",action:"shortcuts"},
    {name:"open_portable_tool",action:"uninstall"}
  ]);
});

test("missing persistent storage suppresses the welcome but keeps a working settings entry", async()=>{
  const app=await load({blockedStorage:true,rejectOpen:true});
  assert.equal(app.toasts.length,0);
  assert.equal(app.nodes.get("portable-tools-card").hidden,false);
  await app.nodes.get("btn-portable-uninstall").onclick();
  assert.match(app.toasts[0].msg,/工具启动失败/);
});

test("real portable card and first-start action are visible in isolated Chromium",()=>{
  const {spawnSync}=require("node:child_process");
  const {pathToFileURL}=require("node:url");
  const os=require("node:os");
  const browser=[process.env.INSTALLER_TEST_BROWSER,path.join(process.env["ProgramFiles(x86)"]||"","Microsoft/Edge/Application/msedge.exe"),
    path.join(process.env.ProgramFiles||"","Google/Chrome/Application/chrome.exe")].find(p=>p&&fs.existsSync(p));
  assert.ok(browser,"Set INSTALLER_TEST_BROWSER to Chromium");
  const p=html.indexOf('        <div class="set-card" id="portable-tools-card"');
  const q=html.indexOf('        <div class="set-card" id="browser-extension-card"',p);
  assert.ok(p>=0 && q>p);
  const toastStart=js.indexOf("let toastSequence = 0;"), toastEnd=js.indexOf('$("toast").addEventListener',toastStart);
  assert.ok(toastStart>=0 && toastEnd>toastStart);
  const tempParent=fs.realpathSync(os.tmpdir()), temp=fs.mkdtempSync(path.join(tempParent,"shandian-portable-first-ui-"));
  try {
    for(const mode of ["create","dismiss","timeout"]) {
      const fixture=path.join(temp,"portable-"+mode+".html");
      fs.writeFileSync(fixture,'<!doctype html><meta charset="utf-8"><style>'+
        fs.readFileSync(path.join(ui,"style.css"),"utf8")+'</style><main class="main">'+html.slice(p,q)+
        '<div id="toast" class="toast" hidden></div></main><script>'+
        'const mode='+JSON.stringify(mode)+';'+
        'const $=id=>document.getElementById(id);let inlineToastClose=()=>{},toastTimer,toastHide;'+
        'document.hasFocus=()=>true;const calls=[];const invoke=async(name,payload)=>{calls.push([name,payload?.action]);return true;};'+
        js.slice(toastStart,toastEnd)+js.slice(a,b)+
        'initPortableTools().then(async()=>{const box=$("toast"),act=box.querySelector(".toast-act:not(.toast-dismiss)"),dismiss=box.querySelector(".toast-dismiss");'+
        'const visible=el=>el&&!el.hidden&&el.getBoundingClientRect().width>0&&el.getBoundingClientRect().height>0;'+
        'if(!visible($("portable-tools-card"))||!visible(box)||!visible(act)||!visible(dismiss)||dismiss.textContent!=="暂不创建") throw Error("first-run choices not visible");'+
        'if(mode==="create"){act.click();if(!box.hidden||calls[1]?.[1]!=="shortcuts")throw Error("create did not launch the tool");}'+
        'if(mode==="dismiss"){dismiss.click();if(!box.hidden||calls.length!==1)throw Error("skip created a shortcut or left the tip visible");}'+
        'if(mode==="timeout"){await new Promise(resolve=>setTimeout(resolve,15500));if(!box.hidden||calls.length!==1)throw Error("tip no longer times out");}'+
        'window.dispatchEvent(new Event("focus"));if(!box.hidden)throw Error("tip appeared again");'+
        'const prior=calls.length;$("btn-portable-shortcuts").click();$("btn-portable-uninstall").click();'+
        'if(calls.slice(prior).map(v=>v[1]).join()!=="shortcuts,uninstall")throw Error("settings entry no longer works");'+
        // The new optional button should not appear on ordinary one-action or text-only toasts.
        'toast("普通提示",{action:{label:"查看",run:()=>toast("下一条提示")}});'+
        'const follow=box.querySelector(".toast-act");if(box.querySelector(".toast-dismiss")||!visible(follow))throw Error("ordinary toast actions changed");'+
        'follow.click();if(box.hidden||!box.textContent.includes("下一条提示"))throw Error("the old action dismissed a new toast");'+
        'document.body.dataset.fixture="passed";}).catch(e=>document.body.dataset.fixture=e.message);</script>');
      const result=spawnSync(browser,["--headless","--disable-gpu","--disable-background-networking","--no-first-run",
        "--user-data-dir="+path.join(temp,"profile-"+mode),"--window-size=680,620","--virtual-time-budget=18000",
        "--dump-dom",pathToFileURL(fixture).href],{encoding:"utf8",timeout:18000,maxBuffer:2*1024*1024,windowsHide:true});
      assert.ifError(result.error);
      assert.equal(result.status,0,result.stderr);
      assert.match(result.stdout.match(/<body[^>]*>/)?.[0]||"",/data-fixture="passed"/,mode);
    }
  } finally {
    if(path.dirname(fs.realpathSync(temp))===tempParent&&path.basename(temp).startsWith("shandian-portable-first-ui-"))
      fs.rmSync(temp,{recursive:true,force:true,maxRetries:3,retryDelay:100});
  }
});
