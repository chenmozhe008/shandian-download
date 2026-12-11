const assert = require("node:assert/strict");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const {spawnSync} = require("node:child_process");
const {pathToFileURL} = require("node:url");

function seed() {
  const task = (id, name, flags) => ({
    id, name, kind:"天翼云盘", protocol:"http", status:"done", created:100,
    meta:{req:{labels:{}},res:{name,size:104000000,files:[]}},
    progress:{downloaded:104000000}, ...flags,
  });
  window.fixtureTasks = [
    task("fixture-local","clip.mp4",{subtitleGenerateLocal:true}),
    task("fixture-video","subbed.mp4",{subtitleGenerateLocal:true,subtitleExportLocal:true,subs:"英文字幕"}),
    task("fixture-nas","remote.mp4",{}),
    task("fixture-list","batch.mp4",{collectionFiles:[],subtitleGenerateLocal:true}),
  ];
  window.fixtureCalls = [];
  window.fixtureEvents = new Map();
  window.__TAURI__ = {
    core:{invoke: async (cmd,args) => {
      if (cmd === "list_tasks") return structuredClone(window.fixtureTasks.slice(0,3));
      if (cmd === "subtitle_ai_status") return {available:true,id:"fixture"};
      if (cmd === "detect_task_subtitle_language") {
        fixtureCalls.push([cmd,args]);
        await new Promise(resolve=>setTimeout(resolve,70));
        return ["fixture-local","v:fixture-english"].includes(args.id) ? "en" : "ja";
      }
      if (cmd === "open_dialog") { fixtureCalls.push([cmd,args]); return "fixture-style-dialog"; }
      if (cmd === "polish_task") {
        fixtureCalls.push([cmd,args]); return true;
      }
      if (cmd === "export_subtitled_video") {
        fixtureCalls.push([cmd,args]);
        if (args.generatedCaption) return {kind:"done",path:"C:/Fixture/new.zh-en.mp4"};
        return args.choice ? {kind:"done",path:"C:/Fixture/subbed.en-2.mp4"}
          : {kind:"conflict",revision:"verified-old",path:"C:/Fixture/subbed.en.mp4"};
      }
      return null;
    }},
    event:{listen:async (name,callback)=>{fixtureEvents.set(name,callback);return ()=>{};}},
  };
}
async function check() {
  const ok = (value,label) => { if (!value) throw Error(label); };
  const until = async (predicate,label) => {
    for(let i=0;i<50;i++){if(predicate())return;await new Promise(resolve=>setTimeout(resolve,16));}
    throw Error(label);
  };
  state.engineRunning = false;
  subtitleServiceStatus = {available:true,id:"fixture"};
  state.tasks = structuredClone(fixtureTasks.slice(0,3));
  await switchView("done");
  const row = id => $("task-list").querySelector('.task[data-id="'+id+'"]');
  const button = (id,action) => row(id)?.querySelector('.task-subtitle-acts [data-subtitle-action="'+action+'"]');
  const menu = $("ctx-menu"), items=()=>[...menu.querySelectorAll("button")];
  const labels=()=>items().map(b=>b.textContent.trim());
  ok(button("fixture-local","choose-generate"),"standalone video has hover generation button");
  ok(!button("fixture-local","export"),"no export without usable sidecar");
  ok(!button("fixture-nas","choose-generate") && !button("fixture-nas","export"),"unsupported row has no new controls");
  ok(!renderCompletedSubtitleActions(fixtureTasks[3]),"collection remains unchanged");
  ok(!row("fixture-local").querySelector(".task-meta [data-subtitle-action='choose-generate']"),"no duplicate inline generator");
  button("fixture-local","choose-generate").click();
  ok(menu.textContent.includes("正在识别原声…"),"immediate source preflight feedback");
  const hover = control => {
    control.dispatchEvent(new MouseEvent("mouseover",{bubbles:true}));
    const tip = $("tip"), popup = menu.getBoundingClientRect(), bubble = tip.getBoundingClientRect();
    ok(!tip.hidden && tip.textContent===control.dataset.tip,"the shared tooltip shows the control help");
    ok(bubble.right<=popup.left || bubble.left>=popup.right,"menu tooltip stays outside the options");
    ok(tip.classList.contains("tip-menu-left") || tip.classList.contains("tip-menu-right"),"tooltip arrow points back to the menu row");
    control.dispatchEvent(new MouseEvent("mouseout",{bubbles:true}));
    ok(tip.hidden,"mouseleave hides menu help");
  };
  for (const control of [
    menu.querySelector("[data-subtitle-proofread]").closest("label"),
    menu.querySelector("[data-subtitle-force-transcribe]").closest("label"),
    menu.querySelector("[data-subtitle-auto-export]").closest("label"),
    items().find(button=>button.textContent.trim()==="自定义组合…"),
  ]) hover(control);
  menu.querySelector("[data-subtitle-proofread]").click();
  ok(!menu.querySelector("[data-subtitle-force-transcribe]").checked,"reuses matching captions by default");
  menu.querySelector("[data-subtitle-force-transcribe]").click();
  ok(!menu.querySelector("[data-subtitle-auto-export]").checked,"automatic export is opt-in");
  menu.querySelector("[data-subtitle-auto-export]").click();
  await until(()=>menu.textContent.includes("原声：英语"),"detected language refreshed the same menu");
  const expected=["中文字幕","英文字幕","中英字幕","英中字幕","自定义组合…"];
  ok(expected.every(x=>labels().includes(x)) && !labels().includes("生成原文字幕"),"uses AI page presets and ordered names");
  ok(menu.querySelector("[data-subtitle-proofread]").checked,"keeps proofread choice after probe");
  ok(menu.querySelector("[data-subtitle-force-transcribe]").checked,"keeps audio-only choice after language probe");
  ok(menu.querySelector("[data-subtitle-auto-export]").checked,"keeps this run's export choice after language probe");
  items().find(b=>b.textContent.trim()==="英中字幕").click();
  await until(()=>fixtureCalls.some(([cmd])=>cmd==="polish_task"),"generation reached native command");
  const [,req]=fixtureCalls.find(([cmd])=>cmd==="polish_task");
  ok(req.id==="fixture-local" && req.action==="originalchinese" && req.sourceLanguage==="en" && req.proofread===true && req.forceTranscribe===true,"generation carried exact ordered mode, language, proofreading and audio-only choice");
  await until(()=>!pendingPolish.has("fixture-local"),"generation cleared busy state");
  ok(req.autoExport===true && !fixtureCalls.some(([cmd])=>cmd==="export_subtitled_video"),
    "request opts in but does not export old subtitles before the native success event");
  const savedPath = "C:/Fixture/clip.en-zh (1).ass";
  fixtureEvents.get("task-subtitle-auto-export")({payload:{id:"fixture-local",path:savedPath,sourceLanguage:"en"}});
  await until(()=>fixtureCalls.some(([cmd,args])=>cmd==="export_subtitled_video" && args.generatedCaption===savedPath)
    && !pendingSubtitleExports.has("fixture-local"),"the saved sidecar, including its copy suffix, is the exact export source");
  renderTasks();
  button("fixture-local","choose-generate").click();
  ok(!menu.querySelector("[data-subtitle-auto-export]").checked,"next request is not opted in");
  items().find(b=>b.textContent.trim()==="自定义组合…").click();
  ok(!menu.querySelector("[data-subtitle-auto-export]").checked,"custom combination retains the current unchecked choice");
  menu.querySelector('[aria-label="主字幕"] [data-lang="original"]').click();
  menu.querySelector('[aria-label="副字幕"] [data-lang="zh"]').click();
  menu.querySelector('button[type="submit"]').click();
  await until(()=>fixtureCalls.filter(([cmd])=>cmd==="polish_task").length===2,"same custom primary/secondary form calls generation");
  ok(fixtureCalls.filter(([cmd])=>cmd==="detect_task_subtitle_language").length===1,"language preflight is reused");
  button("fixture-video","choose-generate").click();
  await until(()=>menu.textContent.includes("原声：日语"),"Japanese speech prompt");
  ok(["日文字幕","中日字幕","日中字幕"].every(x=>labels().includes(x)),"Japanese controls use the same presets as the local AI menu");
  items().find(b=>b.textContent.trim()==="日文字幕").click();
  await until(()=>$("choice-title").textContent.includes("重新生成字幕")&&!$("choice").hidden,"existing subtitles get regenerate confirmation");
  const cancel=[...$("choice-foot").querySelectorAll("button")].find(b=>b.textContent==="取消");
  ok(cancel,"regeneration is cancellable");
  cancel.click();
  await until(()=>$("choice").hidden,"canceled regeneration closes confirmation");
  ok(fixtureCalls.filter(([cmd])=>cmd==="polish_task").length===2,"cancel did not generate or replace subtitles");
  const exp=button("fixture-video","export");
  ok(exp?.dataset.tip==="导出带字幕视频","film icon uses the shared directional tooltip");
  exp.click();
  await until(()=>$("choice-foot").textContent.includes("另存一份"),"uses shared output conflict confirmation");
  [...$("choice-foot").querySelectorAll("button")].find(b=>b.textContent==="另存一份").click();
  await until(()=>fixtureCalls.filter(([cmd,args])=>cmd==="export_subtitled_video" && !args.generatedCaption).length===2,"copy choice reaches native exporter");
  const exports=fixtureCalls.filter(([cmd,args])=>cmd==="export_subtitled_video" && !args.generatedCaption).map(([,args])=>args);
  ok(exports[0].choice===null && exports[1].choice.kind==="copy" && exports[1].id==="fixture-video","export preserves no-overwrite-before-confirmation behavior");
  const episode = {...fixtureTasks[1],id:"v:fixture-episode",name:"episode.mp4",protocol:"video"};
  const absent = {...episode,id:"v:fixture-missing",name:"offline.mp4",missing:true};
  const notReady = {...episode,id:"v:fixture-wait",name:"queued.mp4",status:"wait"};
  const english = {...episode,id:"v:fixture-english",name:"second-episode.mp4"};
  rawTasks = [episode,english,absent,notReady];
  const group = {id:"grp:fixture-series",name:"Fixture series",status:"done",kind:"合集",collectionFiles:rawTasks.map((task,index)=>({
    index, taskId:task.id, name:task.name, status:task.status, selected:true, missing:task.missing, mediaReady:task.status==="done"
  }))};
  taskGroups = [{id:group.id,ids:rawTasks.map(task=>task.id),collection:{items:rawTasks.map(task=>({id:task.id}))}}];
  state.tasks.push(group);
  openFilesPanel(group.id);
  const drawerButtons=(id,action)=>$("files-list").querySelector('[data-task-id="'+id+'"][data-subtitle-action="'+action+'"]');
  ok(drawerButtons(episode.id,"choose-generate") && drawerButtons(episode.id,"export"),"ready local episode has both drawer controls");
  ok(!drawerButtons(absent.id,"choose-generate")&&!drawerButtons(absent.id,"export")&&!drawerButtons(notReady.id,"choose-generate"),"no drawer controls for missing or unfinished files");
  drawerButtons(episode.id,"choose-generate").click();
  ok(menu.dataset.subtitleDrawer===group.id&&menu.textContent.includes("正在识别原声"),"drawer anchor owns the pending menu");
  closeFilesPanel();
  await new Promise(resolve=>setTimeout(resolve,130));
  ok(menu.hidden,"late preflight does not reopen a closed drawer");
  openFilesPanel(group.id);
  drawerButtons(episode.id,"choose-generate").click();
  await until(()=>menu.textContent.includes("原声：日语"),"drawer uses verified episode language");
  ok(labels().includes("中日字幕")&&labels().includes("日中字幕"),"drawer reuses source-aware ordered presets");
  items().find(b=>b.textContent.trim()==="中日字幕").click();
  await until(()=>$("choice-title").textContent.includes("重新生成字幕")&&!$("choice").hidden,"drawer uses same safe confirmation");
  [...$("choice-foot").querySelectorAll("button")].find(b=>b.textContent==="重新生成").click();
  await until(()=>fixtureCalls.some(([cmd,args])=>cmd==="polish_task"&&args.id===episode.id),"only the clicked episode is submitted");
  const [,episodeReq]=fixtureCalls.find(([cmd,args])=>cmd==="polish_task"&&args.id===episode.id);
  ok(episodeReq.action==="generate"&&episodeReq.sourceLanguage==="ja"&&episodeReq.saveCopy===true,
    "drawer sends the clicked episode and selected order without overwriting old subtitles");
  await until(()=>!pendingPolish.has(episode.id),"single drawer request has cleared");
  drawFilesRows();
  for (const [offset,file] of group.collectionFiles.slice(0,3).entries()) {
    const row = $("files-list").querySelector('[data-i="' + file.index + '"]').closest(".fd-row");
    row.dispatchEvent(new MouseEvent("click",{bubbles:true,cancelable:true,ctrlKey:offset>0}));
  }
  ok(drawerFileSelection.size===3,"click then Ctrl-click selects the three rows");
  const footerBatch = $("files-fill-subtitles");
  ok(!footerBatch.hidden && footerBatch.textContent==="批量字幕","selected rows expose the same subtitle actions from the drawer footer");
  footerBatch.click();
  items().find(b=>b.textContent.trim()==="字幕样式…（2）").click();
  await until(()=>fixtureCalls.some(([cmd])=>cmd==="open_dialog"),"drawer sends one batch style dialog");
  const st = fixtureCalls.find(([cmd])=>cmd==="open_dialog")[1];
  ok(st.kind==="substyle" && st.payload.ids.join(",")===[episode.id,english.id].join(","),"style receives only the two available selected episodes");
  drawerButtons(episode.id,"choose-generate").click();
  ok(items().some(b=>b.textContent.includes("批量导出带字幕视频")),"selected row action also works on the drawer multiselection");
  closeCtx();
  footerBatch.click();
  const startBatch = items().find(b=>/^批量(?:重新)?生成字幕…（2 集）$/.test(b.textContent.trim()));
  const batchExport = items().find(b=>b.textContent.trim()==="批量导出带字幕视频…（2 集）");
  ok(startBatch&&batchExport,"multiselect shows unified generation and export only for eligible episodes");
  ok(!labels().includes("生成原文字幕（2 集）"),"old preset duplicates are not shown for eligible selected episodes");
  startBatch.click();
  ok(menu.textContent.includes("2 集 · 按原声逐集处理"),"mixed or unknown language batch clearly identifies its scope");
  menu.querySelector("[data-subtitle-proofread]").click();
  menu.querySelector("[data-subtitle-force-transcribe]").click();
  items().find(b=>b.textContent.trim()==="自定义组合…").click();
  menu.querySelector('[aria-label="主字幕"] [data-lang="en"]').click();
  menu.querySelector('[aria-label="副字幕"] [data-lang="original"]').click();
  menu.querySelector('button[type="submit"]').click();
  await until(()=>$("choice-title").textContent==="批量生成字幕？"&&!$("choice").hidden,"existing batch subtitles prompt only once");
  const priorBatchCount=fixtureCalls.length;
  [...$("choice-foot").querySelectorAll("button")].find(b=>b.textContent==="生成字幕").click();
  await until(()=>fixtureCalls.slice(priorBatchCount).filter(([cmd])=>cmd==="polish_task").length===2,"batch submitted exactly two eligible jobs");
  const batchRequests=fixtureCalls.slice(priorBatchCount).filter(([cmd])=>cmd==="polish_task").map(([,args])=>args);
  ok(batchRequests.every(req=>req.saveCopy===true), "existing outputs are preserved for each selected episode");
  ok(batchRequests.some(req=>req.id===episode.id&&req.action==="englishoriginal"&&req.sourceLanguage==="ja"&&req.proofread===true&&req.forceTranscribe===true),"Japanese episode receives English first and its own original as secondary");
  ok(batchRequests.some(req=>req.id===english.id&&req.action==="original"&&req.sourceLanguage==="en"&&req.proofread===true&&req.forceTranscribe===true),"matching English and original collapse to a single track");
  await until(()=>!pendingPolish.has(episode.id)&&!pendingPolish.has(english.id),"batch has cleared pending indicators");
  drawFilesRows();
  drawerButtons(episode.id,"export").closest(".fd-row").dispatchEvent(new MouseEvent("contextmenu",{bubbles:true,cancelable:true,button:2,clientX:600,clientY:200}));
  const exportStart=fixtureCalls.length;
  items().find(b=>b.textContent.trim()==="批量导出带字幕视频…（2 集）").click();
  await until(()=>$("choice-title").textContent.includes("1/2 集")&&!$("choice").hidden,"first selected episode shows the export conflict policy");
  [...$("choice-foot").querySelectorAll("button")].find(b=>b.textContent==="跳过本集").click();
  await until(()=>$("choice-title").textContent.includes("2/2 集")&&!$("choice").hidden,"skipping first episode continues to the next selected file");
  [...$("choice-foot").querySelectorAll("button")].find(b=>b.textContent==="另存一份").click();
  await until(()=>pendingSubtitleExports.size===0,"batch export clears status");
  const drawerExports=fixtureCalls.slice(exportStart).filter(([cmd])=>cmd==="export_subtitled_video").map(([,args])=>args);
  ok(drawerExports.length===3 && drawerExports[0].id===episode.id && drawerExports[0].choice===null
    && drawerExports[1].id===english.id && drawerExports[1].choice===null
    && drawerExports[2].id===english.id && drawerExports[2].choice.kind==="copy",
    "batch menu exports only the eligible selected episodes and never overrides a file implicitly");
  document.body.dataset.doneSubtitleResult="passed";
}
const ui=path.join(__dirname,"../ui");
const browser=[process.env.INSTALLER_TEST_BROWSER,path.join(process.env["ProgramFiles(x86)"]||"","Microsoft/Edge/Application/msedge.exe")].find(p=>p&&fs.existsSync(p));
assert.ok(browser,"Edge or INSTALLER_TEST_BROWSER required");
const tmp=fs.mkdtempSync(path.join(os.tmpdir(),"shandian-subtitle-completed-"));
const file=path.join(tmp,"preview.html");
try {
  const html=fs.readFileSync(path.join(ui,"index.html"),"utf8")
    .replace(/<head>/i,'<head><base href="'+pathToFileURL(ui+path.sep).href+'">')
    .replace('<script src="app.js"></script>',()=>'<script>('+seed.toString()+')();</script><script src="app.js"></script>')
    .replace(/<\/body>/i,()=>'<script>('+check.toString()+')().catch(e=>document.body.dataset.doneSubtitleResult=e.stack);</script></body>');
  fs.writeFileSync(file,html);
  const ret=spawnSync(browser,["--headless","--disable-gpu","--disable-background-networking","--no-first-run","--window-size=1050,990","--allow-file-access-from-files","--virtual-time-budget=5000","--dump-dom","--user-data-dir="+path.join(tmp,"profile"),pathToFileURL(file).href],{encoding:"utf8",windowsHide:true,timeout:22000,maxBuffer:4*1024*1024});
  assert.ifError(ret.error);
  assert.equal(ret.status,0,ret.stderr);
  assert.match(ret.stdout.match(/<body[^>]*>/)?.[0]||"", /data-done-subtitle-result="passed"/);
  console.log("Standalone and drawer subtitle menus, mixed-language batch generation, proofread, and export entry pass in Edge.");
} finally {
  const target=fs.realpathSync(tmp);
  if(path.dirname(target)===fs.realpathSync(os.tmpdir())&&path.basename(target).startsWith("shandian-subtitle-completed-"))
    fs.rmSync(target,{recursive:true,force:true,maxRetries:3,retryDelay:100});
}
