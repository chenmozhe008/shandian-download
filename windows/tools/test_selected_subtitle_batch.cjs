const assert = require("node:assert/strict");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const {spawnSync} = require("node:child_process");
const {pathToFileURL} = require("node:url");

function seed() {
  let runToken = 0;
  window.batchCalls = [];
  window.batchListeners = new Map();
  window.autoExportFixture = new Map();
  const make = (id, file, folder, completed = true, language = "en") => ({
    id, video:"C:/Fixtures/"+file, folder, created:Date.now(), status:completed?"done":"ready",
    language, mode:"generate", output:completed?"C:/Fixtures/"+file.slice(0,-4)+".zh-en.ass":undefined,
    proofread:true, forceTranscribe:id==="e1",
  });
  const fixtures = [
    {...make("outside","outside.mp4",""),detail:"已生成双语字幕，40 条未完成原文校对，已保留原文"},
    make("e2","S01E02.mkv","C:/Fixtures/Series"),
    make("e1","S01E01.mkv","C:/Fixtures/Series",true,"ja"), make("ready","S01E03.mkv","C:/Fixtures/Series",false),
    make("sound","sound.wav",""), make("stale","stale.mp4",""),
  ];
  localStorage.setItem("sd.localSubtitleTasks", JSON.stringify(fixtures));
  window.__TAURI__ = {
    core:{invoke: async(cmd,args) => {
      if (["open_dialog","style_local_subtitle","generate_local_subtitle","export_local_subtitled_video","export_subtitled_video","polish_task"].includes(cmd))
        batchCalls.push([cmd,args]);
      if (cmd === "local_subtitle_sources") return args.paths.map(p=>p.endsWith("stale.mp4")?{state:"missing"}:{state:"available",sizeBytes:100,stamp:"1"});
      if (cmd === "local_subtitle_capacity") return 2;
      if (cmd === "list_tasks" || cmd === "list_trash") return [];
      if (cmd === "open_dialog") return "dialog-"+batchCalls.length;
      if (cmd === "style_local_subtitle") return args.path;
      if (cmd === "prepare_local_subtitle_run") return ++runToken;
      if (cmd === "generate_local_subtitle") {
        if (args.id === "outside") throw Error("模型不可用");
        if (args.id.startsWith("auto-")) return new Promise((resolve,reject)=>autoExportFixture.set(args.id,{resolve,reject}));
        return {path:args.path.replace(/\.mkv$/, ".zh-ja (1).ass"),sourceLanguage:args.sourceLanguage};
      }
      if (cmd === "export_local_subtitled_video") {
        if (args.id==="auto-fast") throw Error("测试空间不足");
        if (args.id==="e1" && !args.choice) return {kind:"conflict",path:"C:/Fixtures/S01E01.zh-ja.mp4",revision:"existing"};
        return {kind:"done", path:args.media.replace(/\.(mp4|mkv)$/, ".export.mp4")};
      }
      if (cmd === "export_subtitled_video") return {kind:"done",path:"C:/Fixtures/" + args.id + ".mp4"};
      if (cmd === "polish_task") return true;
      return null;
    }},
    event:{listen:(name,fn)=>{batchListeners.set(name,fn);return Promise.resolve(()=>{});}},
  };
}

async function check() {
  const ok = (value, why) => { if (!value) throw Error(why); };
  const eq = (value, expected, why) => ok(JSON.stringify(value)===JSON.stringify(expected),why+": "+JSON.stringify(value));
  const wait = (ms=60) => new Promise(resolve=>setTimeout(resolve,ms));
  const until = async(predicate,why) => {
    for(let i=0;i<25;i++){if(predicate())return;await wait(30);}
    throw Error(why);
  };
  const id = s => localSubtitleTasks.find(j=>j.id===s);
  const row = s => document.querySelector('[data-subtitle-job="'+s+'"]');
  const folder = () => document.querySelector('[data-local-subtitle-row^="group:"]');
  const btn = (el,name) => el.querySelector('[data-local-subtitle="'+name+'"]');
  const item = part => [...ctxEl().querySelectorAll("button")].find(b=>b.textContent.includes(part));
  const choose = label => [...$("choice-foot").querySelectorAll("button")].find(b=>b.textContent===label);
  const requests = cmd => batchCalls.filter(([c])=>c===cmd).map(([,args])=>args);
  const click = (el,ctrlKey=false) => el.dispatchEvent(new MouseEvent("click",{bubbles:true,cancelable:true,ctrlKey}));
  const context = el=>el.dispatchEvent(new MouseEvent("contextmenu",{bubbles:true,cancelable:true,button:2,clientX:400,clientY:250}));
  switchView("local-subtitle");
  subtitleServiceStatus={available:true};
  await wait();
  ok($("subtitle-batch-btn").hidden, "nothing selected means no top batch button");
  click(btn(folder(),"group-action"));
  ok(item("批量调整字幕样式")&&item("批量重新生成字幕")&&item("批量导出带字幕视频")&&item("批量生成字幕"),
    "collapsed collection offers style/regenerate/export as well as generating its pending episode");
  const staleAnchor = btn(folder(),"group-action");
  renderLocalSubtitleTasks();
  ok(!staleAnchor.isConnected,"refresh replaced the action button");
  item("批量重新生成字幕").click();
  ok(Number.parseInt(ctxEl().style.left,10)>0,"submenu stays anchored after the initial row redraw");
  closeCtx();
  click(btn(folder(),"group-expand"));
  await wait();
  click(row("e1"));
  click(row("e2"),true);
  ok(!$("subtitle-batch-btn").hidden, "top-level batch action visible on selecting two episodes");
  context(row("e2"));
  ok(item("批量调整字幕样式")&&item("批量重新生成字幕")&&item("批量导出带字幕视频"),
    "inside-collection multiselect has the same operations");
  closeCtx();
  click(folder());
  click(row("e1"),true);
  click(row("outside"),true);
  click(row("sound"),true);
  click(row("stale"),true);
  $("subtitle-batch-btn").click();
  ok(item("批量调整字幕样式").textContent.includes("（4 项）"), "cross-selection lists 4 unique styleable outputs, includes audio, excludes missing sources");
  ok(item("批量导出带字幕视频").textContent.includes("（3 项）"), "export action excludes audio, unfinished, inaccessible, and duplicates");
  item("批量调整字幕样式").click();
  await until(()=>requests("open_dialog").length===1,"one shared batch style dialog");
  const dialog = requests("open_dialog")[0].payload;
  eq([...dialog.ids].sort(),["e1","e2","outside","sound"],"correct task IDs in dialog payload");
  batchListeners.get("dialog-submit")({payload:{label:"dialog-1",result:{substyle:{localBatch:{key:dialog.localSubtitle.batchKey,look:{font:"Test Font",scale:1.5}}}}}});
  await until(()=>requests("style_local_subtitle").length===4 && localSubtitleStyling.size===0,"batch style applies to all eligible selected outputs");
  ok(id("e1").look.font==="Test Font" && id("e2").nextLook.scale===1.5, "style response updates per-job options without rerunning ASR");

  // Only those two selected completed outputs are re-created; failure retains its old result.
  click(row("e1")); click(row("outside"),true);
  subtitleServiceStatus={available:true};
  $("subtitle-batch-btn").click();
  item("批量重新生成字幕").click();
  ok(ctxEl().textContent.includes("会保留已有字幕"),"regeneration menu explains no overwrite");
  item("沿用各自设置重新生成").click();
  await until(()=>requests("generate_local_subtitle").length===2 && activeLocalSubtitles.size===0,
    "both items go through regeneration queue: " + JSON.stringify(localSubtitleTasks.map(j=>[j.id,j.status,j.detail])) + JSON.stringify(requests("generate_local_subtitle")));
  const regen = requests("generate_local_subtitle");
  eq(regen.map(r=>r.id).sort(),["e1","outside"],"only selected jobs regenerated");
  ok(regen.every(r=>r.saveCopy&&r.proofread) && regen.find(r=>r.id==="e1").forceTranscribe,"no-overwrite and per-job choices forwarded");
  ok(id("e1").output.endsWith("zh-ja (1).ass") && id("e1").status==="done","new subtitle copy is set as task output");
  ok(id("outside").status==="done" && id("outside").output.endsWith("outside.zh-en.ass")
    && id("outside").detail.includes("保留原字幕") && id("outside").proofreadSkipped===40,
    "failed regeneration keeps previous usable subtitle and historical proofread count");
  click(row("e1")); click(row("e2"),true);
  $("subtitle-batch-btn").click();
  item("批量导出带字幕视频").click();
  await until(()=>!$("choice").hidden && !!choose("另存一份"),"same-name export opens existing conflict dialog");
  const first = requests("export_local_subtitled_video")[0];
  ok(first.id==="e1" && first.subtitle.endsWith("zh-ja (1).ass") && !first.choice,"batch exports the newly generated explicit subtitle without overwrite");
  ok(!!choose("跳过本项") && !!choose("取消剩余"),"conflict gives skip and cancel in addition to save-copy/overwrite");
  choose("另存一份").click();
  await until(()=>requests("export_local_subtitled_video").length===3 && localSubtitleExports.size===0,"batch save-copy resumes and goes to the next item");
  eq(requests("export_local_subtitled_video").map(r=>[r.id,r.choice?.kind||null]),[["e1",null],["e2",null],["e1","copy"]],"a conflict releases the export slot even on a one-worker PC");

  const done = id => ({id,name:id+".mp4",protocol:"video",status:"done",subtitleGenerateLocal:true,subtitleExportLocal:true,subs:"中英字幕",
    filePath:"C:/Fixtures/"+id+".mp4",stage:"",progress:{}});
  await switchView("done");
  state.tasks=[done("v:main-a"),done("v:main-b")];
  state.selIds=new Set(state.tasks.map(t=>t.id));
  syncSelUi();
  ok(!$("subtitle-batch-btn").hidden,"completed downloads also expose a visible top batch control");
  $("subtitle-batch-btn").click();
  ok(item("批量重新生成字幕")&&item("批量导出带字幕视频")&&item("字幕样式"),"downloads completed page multiselect also offers all three operations");
  item("批量导出带字幕视频").click();
  await until(()=>requests("export_subtitled_video").length===2 && pendingSubtitleExports.size===0,"completed download main page uses existing batch export pipeline");
  await switchView("local-subtitle");

  // Exercise the actual multiselection menu; an audio task must never export.
  const autoJob = (name,ext) => ({
    id:"auto-"+name,video:"C:/Fixtures/"+name+"."+ext,status:"ready",language:"en",created:Date.now(),
  });
  const fast=autoJob("fast","mp4"), slow=autoJob("slow","mp4"), audio=autoJob("audio","wav");
  localSubtitleTasks.push(slow,audio,fast);
  renderLocalSubtitleTasks();
  click(row(audio.id));
  $("subtitle-batch-btn").click();
  item("批量生成字幕").click();
  ok(!ctxEl().querySelector("[data-subtitle-auto-export]"),"audio-only generation offers no video export");
  closeCtx();
  click(row(fast.id)); click(row(slow.id),true); click(row(audio.id),true);
  $("subtitle-batch-btn").click();
  item("批量生成字幕").click();
  const autoCheck=ctxEl().querySelector("[data-subtitle-auto-export]");
  ok(autoCheck && !autoCheck.checked && autoCheck.parentElement.textContent==="生成后导出视频","auto export visible and off by default");
  autoCheck.click();
  item("英文字幕").click();
  await until(()=>autoExportFixture.has(fast.id),"generation reaches the first video");
  const fastCaption = "C:/Fixtures/fast.en (1).ass";
  autoExportFixture.get(fast.id).resolve({path:fastCaption,sourceLanguage:"en"});
  await until(()=>requests("export_local_subtitled_video").some(req=>req.subtitle===fastCaption)
    && !localSubtitleExports.has(fast.id), "first video enters export using its new subtitle without waiting for the whole selection");
  ok(slow.status==="running" || slow.status==="wait","the other video is still generating or queued");
  ok(fast.status==="done" && fast.output===fastCaption && $("toast").textContent.includes("字幕已生成，视频导出失败"),
    "export failure preserves the subtitle and reports just the failed video export");
  await until(()=>autoExportFixture.has(slow.id)&&autoExportFixture.has(audio.id),"other generation jobs reach native code");
  autoExportFixture.get(slow.id).reject(Error("字幕生成失败"));
  autoExportFixture.get(audio.id).resolve({path:"C:/Fixtures/audio.en.ass",sourceLanguage:"en"});
  await until(()=>slow.status==="error" && audio.status==="done","subtitle generation outcomes settle");
  ok(!requests("export_local_subtitled_video").some(req=>req.id===slow.id || req.id===audio.id),
    "failed generation and audio outputs never start a video export");
  click(row(fast.id));
  click(btn(row(fast.id),"generate"));
  ok(ctxEl().querySelector("[data-subtitle-auto-export]")?.checked===false,"later regeneration starts unchecked");
  closeCtx();

  const guideId = "open-subtitle-service-settings";
  ok(!$(guideId) && !$("pane-local-subtitle").querySelector(".subtitle-service-guide"), "no guide with existing tasks");
  localSubtitleQuery = "no_match_any_task";
  renderLocalSubtitleTasks();
  ok(!$(guideId) && $("local-subtitle-tasks").textContent.includes("没有匹配"), "filtered results are not an empty task library");
  localSubtitleQuery = "";
  localSubtitleTasks.splice(0);
  renderLocalSubtitleTasks();
  renderLocalSubtitleTasks();
  const guide = $(guideId);
  ok(guide?.textContent.trim() === "配置模型" && document.querySelectorAll("#"+guideId).length===1, "compact button in empty state after rerender");
  const empty = guide.closest(".subtitle-setup-empty");
  ok(guide.previousElementSibling.matches(".subtitle-glyph") && guide.nextElementSibling.matches('[data-local-subtitle="pick"]'), "button between icon and choose media");
  const a=empty.querySelector(".subtitle-glyph").getBoundingClientRect(), b=guide.getBoundingClientRect(), c=guide.nextElementSibling.getBoundingClientRect();
  ok(a.bottom<=b.top && c.top-b.bottom<=6, "compact spacing keeps the primary action accessible");
  ok(["Ollama","llama.cpp","DeepSeek","OpenAI"].every(word=>guide.dataset.tip.includes(word)), "supported provider explanation is in the tooltip");
  guide.dispatchEvent(new MouseEvent("mouseover",{bubbles:true}));
  ok(!$("tip").hidden && $("tip").classList.contains("tip-up") && $("tip").getBoundingClientRect().bottom<c.top, "directional tooltip above button does not cover primary action");
  guide.click();
  await until(()=>state.view==="settings" && document.activeElement===$("subtitle-tools-heading"),"configuration shortcut opens the correct settings section");
  document.body.dataset.result="passed";
}

const ui = path.join(__dirname,"../ui");
const browser = [process.env.INSTALLER_TEST_BROWSER, path.join(process.env["ProgramFiles(x86)"] || "", "Microsoft/Edge/Application/msedge.exe")].find(p => p && fs.existsSync(p));
assert.ok(browser, "Edge or INSTALLER_TEST_BROWSER required");
const tmp = fs.mkdtempSync(path.join(os.tmpdir(),"shandian-selected-subtitles-"));
const file = path.join(tmp,"preview.html");
try {
  const html = fs.readFileSync(path.join(ui,"index.html"),"utf8")
    .replace(/<head>/i, '<head><base href="' + pathToFileURL(ui + path.sep).href + '">')
    .replace('<script src="app.js"></script>', () => '<script>('+seed.toString()+')();</script><script src="app.js"></script>')
    .replace(/<\/body>/i, () => '<script>('+check.toString()+')().catch(err=>document.body.dataset.result=err.stack);</script></body>');
  fs.writeFileSync(file, html);
  const run = spawnSync(browser,["--headless","--disable-gpu","--disable-background-networking","--no-first-run","--window-size=1100,800",
    "--allow-file-access-from-files","--virtual-time-budget=7500","--dump-dom","--user-data-dir="+path.join(tmp,"profile"),pathToFileURL(file).href],
    {encoding:"utf8", windowsHide:true, timeout:26000, maxBuffer:5*1024*1024});
  assert.ifError(run.error);
  assert.equal(run.status, 0, run.stderr);
  assert.match(run.stdout.match(/<body[^>]+>/)?.[0] || "", /data-result="passed"/);
  console.log("Selected subtitles: collapsed/expanded collection, cross-selection, batch restyle, safe rerun and export passed in Edge.");
} finally {
  if (path.dirname(tmp)===os.tmpdir() && path.basename(tmp).startsWith("shandian-selected-subtitles-"))
    fs.rmSync(tmp,{recursive:true,force:true,maxRetries:3,retryDelay:100});
}
