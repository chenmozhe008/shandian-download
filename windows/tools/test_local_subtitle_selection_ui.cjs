const assert = require("node:assert/strict");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const {spawnSync} = require("node:child_process");
const {pathToFileURL} = require("node:url");

// Open the real Windows frontend, with only its native invoke bridge mocked.
function seed() {
  window.calls = [];
  window.fileCalls = [];
  window.subtitleRunFixtures = new Map();
  window.subtitleStopFixtures = [];
  window.subtitleExportFixtures = new Map();
  window.subtitleListeners = new Map();
  let runToken = 0;
  window.__TAURI__ = {
    core: {invoke: async (cmd, args) => {
      calls.push(cmd);
      if (cmd === "local_subtitle_sources") return args.paths.map(() => ({state:"available",sizeBytes:10,stamp:"1"}));
      if (cmd === "list_tasks" || cmd === "list_trash") return [];
      if (cmd === "local_subtitle_capacity") return 2;
      if (cmd === "prepare_local_subtitle_run") return ++runToken;
      if (cmd === "generate_local_subtitle") return new Promise((resolve,reject) =>
        subtitleRunFixtures.set(args.id,{token:args.runToken,resolve,reject}));
      if (cmd === "export_local_subtitled_video") return new Promise((resolve,reject) =>
        subtitleExportFixtures.set(args.id,{resolve,reject}));
      if (cmd === "cancel_local_subtitle_run") { subtitleStopFixtures.push(args.token); return true; }
      if (cmd === "local_subtitle_open_source" || cmd === "local_subtitle_open_folder") {
        fileCalls.push([cmd,args]);
        return null;
      }
      if (cmd === "local_subtitle_recycle") {
        fileCalls.push([cmd,args]);
        const failed = args.mediaPath.endsWith("/c.mp4");
        return {items:[args.mediaPath,...args.subtitlePaths].map(path=> failed ?
          {path,status:"failed",error:"此测试盘不支持回收站"} : {path,status:"recycled"})};
      }
      return null;
    }},
    event: {listen: async (type,fn) => {subtitleListeners.set(type,fn);return ()=>subtitleListeners.delete(type);}},
  };
  if (sessionStorage.getItem("reloaded")) return;
  const job = (id, created, folder, status = "ready", name = id) => ({
    id, created, folder, status, video:"C:/Fixtures/"+name+".mp4", output:status === "done" ? "C:/Fixtures/"+name+".ass" : undefined,
  });
  localStorage.setItem("sd.localSubtitleTasks", JSON.stringify([
    job("a",90,"","ready","match-a"), job("b",80,""), job("e1",70,"Clips","ready","match-e1"),
    job("e2",60,"Clips","ready","match-e2"), job("e3",50,"Clips","done","match-e3"),
    job("hidden",45,"Clips"), job("c",40,""), job("z",30,"Other"),
  ]));
}

async function check() {
  const same = (actual, expected, why) => {
    if (JSON.stringify(actual) !== JSON.stringify(expected)) throw Error(why+": "+JSON.stringify(actual));
  };
  const ok = (yes, why) => { if (!yes) throw Error(why); };
  const wait = (ms = 80) => new Promise(resolve => setTimeout(resolve,ms));
  const scroller = document.querySelector("#pane-local-subtitle .scroll");
  const row = key => document.querySelector('[data-local-subtitle-row="'+CSS.escape(key)+'"]');
  const checked = () => [...scroller.querySelectorAll(".task.sel")].map(r => r.dataset.localSubtitleRow);
  const root = () => [...$("local-subtitle-tasks").children].map(el => (el.matches("article") ? el : el.firstElementChild).dataset.localSubtitleRow);
  const children = () => [...row("group:Clips").parentElement.querySelectorAll("[data-subtitle-job]")].map(r => r.dataset.subtitleJob);
  const pt = el => { const b = el.getBoundingClientRect(); return {clientX:b.left+40,clientY:b.top+b.height/2}; };
  const ptr = (el, type, pos, mods = {}) => el.dispatchEvent(new PointerEvent(type,{bubbles:true,cancelable:true,pointerType:"mouse",pointerId:1,isPrimary:true,button:0,...pos,...mods}));
  const key = (el,value,mods = {}) => el.dispatchEvent(new KeyboardEvent("keydown",{bubbles:true,cancelable:true,key:value,...mods}));
  const click = (r, mods = {}) => {
    ptr(r,"pointerdown",pt(r),mods);
    r.focus({preventScroll:true});  // Dispatching a synthetic pointer event does not perform its native focus action.
    ptr(r,"pointerup",pt(r),mods);
    r.dispatchEvent(new MouseEvent("click",{bubbles:true,cancelable:true,...mods}));
  };
  const drag = (target, from, to, mods = {}) => {
    ptr(target,"pointerdown",from,mods);
    ptr(window,"pointermove",to,mods);
    ptr(window,"pointerup",to,mods);
  };
  const after = el => { const b = el.getBoundingClientRect(); return {clientX:b.left+40,clientY:b.bottom-4}; };
  const input = $("search");
  const search = value => { input.value = value; input.dispatchEvent(new Event("input",{bubbles:true})); };

  document.querySelector('.nav-item[data-view="local-subtitle"]').click();
  await wait();
  row("group:Clips").querySelector('[data-local-subtitle="group-expand"]').click();
  if (!sessionStorage.getItem("reloaded")) {
    const tasks = Object.fromEntries(localSubtitleTasks.map(job => [job.id,job]));
    tasks.a.status = tasks.e1.status = "wait";
    tasks.c.status = tasks.e2.status = "running";
    renderLocalSubtitleTasks();
    same(root().slice(0,3),["group:Clips","job:c","job:a"],"default puts running videos and collection before newer queued jobs");
    same(children(),["e1","e2","hidden","e3"],"collection retains episode order across statuses");
    tasks.e2.detail = "等待 AI 校对原文…";
    renderLocalSubtitleTasks();
    ok(row("job:e2").querySelector(".main-val").textContent === "等待中", "a proofread waiter is not presented as actively generating");
    ok(!row("job:e2").querySelector(".bar").classList.contains("indet"), "waiting does not roll the progress bar");
    ok(row("group:Clips").querySelector(".main-val").textContent === "排队中", "a group with no active worker is shown waiting");
    tasks.e2.detail = "正在校对原文 25/100 条";
    updateLocalSubtitleProgress("e2",tasks.e2.detail);
    ok(row("job:e2").querySelector(".main-val").textContent === "正在生成", "taking the model slot resumes generating status");
    ok(row("job:e2").querySelector(".bar i").style.width === "25%", "proofread count maps to a determinate bar");
    ok(row("group:Clips").querySelector(".main-val").textContent === "正在生成", "group status updates live");
    tasks.e2.detail = "";
    same(localSubtitleTasks.map(job=>job.id),["a","b","e1","e2","e3","hidden","c","z"],"sorting does not reorder the scheduler array");
    localSubtitleSort = { key:"time", dir:-1 };
    renderLocalSubtitleTasks();
    same(root().slice(0,3),["job:a","job:b","group:Clips"],"explicit time sort stays chronological");
    tasks.a.status = tasks.c.status = tasks.e1.status = tasks.e2.status = "ready";
    renderLocalSubtitleTasks();
    same(root(),["job:a","job:b","group:Clips","job:c","group:Other"],"initial root order");
    click(row("job:a"));
    click(row("job:b"),{ctrlKey:true});
    same(checked(),["job:a","job:b"],"Ctrl click");
    click(row("job:a"),{ctrlKey:true});
    same(checked(),["job:b"],"Ctrl toggles off");
    click(row("job:e1"),{shiftKey:true});
    same(checked(),["job:a","job:b","group:Clips","job:e1"],"shift range follows anchor");
    click(row("job:a"));
    const b = row("job:b").getBoundingClientRect(), a = row("job:a").getBoundingClientRect();
    drag(row("job:b"),{clientX:b.left+5,clientY:b.top+3},{clientX:b.left+96,clientY:b.bottom-3},{ctrlKey:true});
    same(checked(),["job:a","job:b"],"Ctrl marquee appends");
    await wait();
    drag(scroller,{clientX:a.left-2,clientY:a.top+4},{clientX:b.left+96,clientY:b.bottom-3});
    same(checked(),["job:a","job:b"],"blank area marquee");
    await wait();
    key(row("job:a"),"a",{ctrlKey:true});
    same(checked(),["job:a","job:b","group:Clips","job:e1","job:e2","job:e3","job:hidden","job:c","group:Other"],"select visible, exclude collapsed children");
    ok(key(input,"a",{ctrlKey:true}),"text input owns Ctrl+A");
    click(row("job:b"));
    drag(row("job:b"),pt(row("job:b")),after(row("job:c")));
    same(root(),["job:a","group:Clips","job:c","job:b","group:Other"],"standalone reordered across root groups");
    ok(JSON.parse(localStorage.getItem("sd.localSubtitleSort")).key === "manual","drag changes active sort");
    await wait();
    click(row("job:e1"));
    drag(row("job:e1"),pt(row("job:e1")),after(row("job:e3")));
    same(children(),["e2","e3","e1","hidden"],"reordered inside collection");
    await wait();
    drag(row("job:e1"),pt(row("job:e1")),after(row("job:b")));
    same(children(),["e2","e3","e1","hidden"],"child cannot be moved out of collection");
    await wait();
    click(row("group:Clips"));
    click(row("job:c"),{ctrlKey:true});
    drag(row("group:Clips"),pt(row("group:Clips")),after(row("job:b")));
    same(root(),["job:a","job:b","group:Clips","job:c","group:Other"],"selected root group and sibling move as a block");
    same(children(),["e2","e3","e1","hidden"],"moving group preserves internal order");
    same(reorderLocalSubtitleSiblings(["hidden-a","a","hidden-b","b"],["a","b"],["b","a"]),["hidden-a","b","hidden-b","a"],
      "filtered sibling reorder retains hidden slots");
    const actualOrder = localSubtitleTasks.map(item => item.id);
    same(actualOrder,["a","b","e1","e2","e3","hidden","c","z"],"display reorder does not affect queue's task order");
    sessionStorage.setItem("reloaded","1");
    location.reload();
    return;
  }

  same(root(),["job:a","job:b","group:Clips","job:c","group:Other"],"root manual order survives reload");
  same(children(),["e2","e3","e1","hidden"],"collection manual order survives reload");
  localSubtitleTasks.find(job => job.id === "e2").status = "running";
  localSubtitleExports.set("e3","Export fixture");
  search("match");
  key(row("job:a"),"a",{ctrlKey:true});
  same(checked(),["job:a","group:Clips","job:e2","job:e3","job:e1"],"Ctrl+A uses visible search results");
  key(row("job:a"),"Delete");
  await wait();
  ok(!$("choice").hidden && $("choice-desc").textContent.includes("移除 2 条"),"deduped group rows and protected active tasks in confirmation");
  ok($("choice-desc").textContent.includes("不会删除源文件") && $("choice-desc").textContent.includes("筛选之外"),"confirm record-only scope");
  $("choice-foot").querySelector(".primary").click();
  await wait();
  same(localSubtitleTasks.map(job => job.id),["b","e2","e3","hidden","c","z"],"Delete preserves active and excluded records");
  ok(!JSON.parse(localStorage.getItem("sd.localSubtitleOrder")).flatMap(([, keys]) => keys).some(value => value === "job:a" || value === "job:e1"),
    "removed records do not remain in the persisted manual order");
  ok(!calls.some(cmd => /delete|remove|trash_(?!list)/.test(cmd)), "record-only removal called a native deletion command");
  search("");
  await wait();
  const context = r => r.dispatchEvent(new MouseEvent("contextmenu",{bubbles:true,cancelable:true,...pt(r),button:2}));
  const action = label => [...$("ctx-menu").querySelectorAll("button")].find(b=>b.textContent.trim()===label);
  const choose = label => [...$("choice-foot").querySelectorAll("button")].find(b=>b.textContent.trim()===label);
  copyText = async text => { fileCalls.push(["copy",text]); return true; };
  row("job:b").dispatchEvent(new MouseEvent("dblclick",{bubbles:true}));
  await wait();
  same(fileCalls.at(-1),["local_subtitle_open_source",{path:"C:/Fixtures/b.mp4"}],"double-click source file");
  context(row("job:b"));
  ok(!!action("删除任务和文件"), "single-task menu matches the download deletion label");
  action("打开所在文件夹").click();
  await wait();
  same(fileCalls.at(-1),["local_subtitle_open_folder",{path:"C:/Fixtures/b.mp4",directory:false}],"opens existing source parent");
  context(row("group:Clips"));
  action("复制路径").click();
  await wait();
  same(fileCalls.at(-1),["copy","Clips"],"copy group folder path");
  localSubtitleTasks.find(job=>job.id==="b").output = "C:/Fixtures/b.zh.ass";
  click(row("job:b"));
  click(row("job:c"),{ctrlKey:true});
  context(row("job:b"));
  same(checked(),["job:b","job:c"],"right-click preserves multiselection");
  action("删除任务和文件（2 项）").click();
  await wait();
  ok(!$("choice").hidden && $("choice-desc").textContent.includes("b.zh.ass"),"file removal previews the actual subtitle paths");
  ok($("choice-desc").textContent.includes("系统回收站"), "recycling is explained in the confirmation instead of the menu");
  ok(!fileCalls.some(([cmd])=>cmd==="local_subtitle_recycle"),"no recycling before confirmation");
  choose("取消").click();
  await wait();
  ok(!fileCalls.some(([cmd])=>cmd==="local_subtitle_recycle"),"cancel must not recycle");
  context(row("job:b"));
  action("删除任务和文件（2 项）").click();
  await wait();
  choose("移入回收站").click();
  await wait();
  same(fileCalls.filter(([cmd])=>cmd==="local_subtitle_recycle").map(([,args])=>args),[
    {mediaPath:"C:/Fixtures/b.mp4",subtitlePaths:["C:/Fixtures/b.zh.ass"]},
    {mediaPath:"C:/Fixtures/c.mp4",subtitlePaths:[]},
  ],"only selected assets sent to recycle");
  ok(!localSubtitleTasks.some(job=>job.id==="b") && localSubtitleTasks.find(job=>job.id==="c").fileRemovalError,"partial failure leaves task and error");
  // Release the fixture that represented protected background work in the removal checks.
  localSubtitleExports.delete("e3");
  localSubtitleTasks.find(job => job.id === "e2").status = "done";
  const active = {id:"ongoing",video:"C:/Fixtures/ongoing.mp4",status:"ready",folder:"",language:"en"};
  localSubtitleTasks.push(active);
  queueLocalSubtitleJobs([active],"original",false);
  await wait();
  const firstRun = subtitleRunFixtures.get(active.id);
  const badge = $("c-local-subtitle");
  ok(!badge.hidden && badge.textContent==="1" && badge.dataset.tip==="生成中 1 项","sidebar counts a running subtitle task");
  await switchView("done");
  ok(!badge.hidden && badge.textContent==="1","sidebar badge stays visible while viewing completed downloads");
  await switchView("local-subtitle");
  ok(firstRun && row("job:ongoing").querySelector('[data-local-subtitle="remove"]'),"a running row exposes record removal");
  row("job:ongoing").querySelector('[data-local-subtitle="pause"]').click();
  await wait();
  same(subtitleStopFixtures,[firstRun.token],"pause cancels the actual active attempt");
  ok(row("job:ongoing").querySelector(".main-val").textContent === "正在暂停","UI waits for active work to end");
  firstRun.reject(Error("cancelled"));
  await wait();
  ok(row("job:ongoing").querySelector(".main-val").textContent === "已暂停","paused after worker settled");
  ok(badge.hidden && !badge.textContent,"paused and completed jobs do not contribute to the sidebar count");
  row("job:ongoing").querySelector('[data-local-subtitle="resume"]').click();
  await wait();
  const secondRun = subtitleRunFixtures.get(active.id);
  ok(secondRun.token !== firstRun.token,"resume launches a fresh attempt");
  const fileCallsBeforeStop = fileCalls.length;
  row("job:ongoing").querySelector('[data-local-subtitle="remove"]').click();
  await wait();
  choose("移除").click();
  await wait();
  same(subtitleStopFixtures,[firstRun.token,secondRun.token],"record removal stops the matching attempt");
  ok(row("job:ongoing"),"the task remains while stop is still settling");
  secondRun.reject(Error("cancelled"));
  await wait();
  ok(!row("job:ongoing"),"only the record is removed after cancellation");
  same(fileCalls.length,fileCallsBeforeStop,"active record removal does not recycle files");

  const automatic = {id:"badge-auto",video:"C:/Fixtures/badge-auto.mp4",status:"ready",language:"en"};
  const manual = {id:"badge-manual",video:"C:/Fixtures/badge-manual.mp4",output:"C:/Fixtures/badge-manual.ass",status:"done",language:"en"};
  localSubtitleTasks.push(automatic,manual);
  queueLocalSubtitleJobs([automatic],"original",false,false,false,false,true);
  await wait();
  ok(badge.textContent==="1" && !badge.hidden,"an auto-export job counts once while generating subtitles");
  const transitions=[];
  const observer=new MutationObserver(records=>transitions.push(...records));
  observer.observe(badge,{attributes:true,attributeFilter:["hidden"],attributeOldValue:true});
  await switchView("done");
  subtitleRunFixtures.get(automatic.id).resolve({path:"C:/Fixtures/badge-auto.ass",sourceLanguage:"en"});
  await wait();
  ok(automatic.status==="done" && subtitleExportFixtures.has(automatic.id) &&
    badge.textContent==="1" && badge.dataset.tip==="导出中 1 项","automatic hand-off keeps the sidebar badge visible on other pages");
  ok(!transitions.some(change=>change.oldValue===null),"the sidebar never hides between generating and exporting");
  observer.disconnect();
  const secondExport=exportLocalSubtitleVideo(manual,true);
  await wait();
  ok(!subtitleExportFixtures.has(manual.id) && badge.textContent==="2" &&
     badge.dataset.tip==="导出中 1 项 · 待导出 1 项","queued and active video exports both count");
  subtitleListeners.get("local-subtitle-export-progress")({payload:{id:automatic.id,message:"导出视频 63%"}});
  ok(badge.textContent==="2","export progress does not double-count the same task");
  subtitleExportFixtures.get(automatic.id).resolve({kind:"done",path:"C:/Fixtures/badge-auto-result.mp4"});
  await wait();
  ok(badge.textContent==="1" && subtitleExportFixtures.has(manual.id),"finishing an export removes only that task");
  subtitleExportFixtures.get(manual.id).reject(Error("fixture export failure"));
  await secondExport;
  ok(badge.hidden && !badge.textContent && manual.status==="done" && manual.output.endsWith(".ass"),
    "finished or failed export clears the badge without losing the subtitle");
  await switchView("local-subtitle");

  // A batch can include queued, running and already completed jobs. A running
  // job may also finish successfully before the stop takes effect.
  const ready = [1,2,3].map(i => ({
    id:"pause-fixture-"+i, video:"C:/Fixtures/pause-"+i+".mp4", status:"ready", language:"en",
  }));
  const done = localSubtitleTasks.find(job => job.id === "e3");
  localSubtitleTasks.push(...ready);
  queueLocalSubtitleJobs(ready,"original",false);
  await wait();
  const running = ready.filter(job => job.status === "running");
  const queued = ready.find(job => job.status === "wait");
  ok(running.length === 2 && !!queued,"pause fixture must include two running jobs and one queued job");
  ok(!badge.hidden && badge.textContent==="3" && badge.dataset.tip==="生成中 2 项 · 排队 1 项",
    "badge combines the actual running and queued items, regardless of selected rows");
  const testRow = job => row("job:"+job.id);
  const toastText = () => $("toast").querySelector(".toast-text")?.textContent;
  click(testRow(done));
  for (const job of ready) click(testRow(job),{ctrlKey:true});
  context(testRow(running[0]));
  const btnOf = (job, action) => testRow(job).querySelector('[data-local-subtitle="'+action+'"]');
  ok(btnOf(running[0],"pause").dataset.tip==="暂停所选（3 项）",
    "multiselect hover uses the same count style as remove and excludes completed items");
  const batchPause = action("批量暂停生成（3 项）");
  ok(!!batchPause,"menu counts only pausable jobs");
  batchPause.click();
  same(toastText(),"正在暂停 3 项…","batch immediately shows a pending count");
  same(queued.status,"paused","selected waiting job pauses before any slot opens");
  await wait();
  same(running.map(job => job.status),["pausing","pausing"],"request acknowledgement is not a pause result");
  subtitleRunFixtures.get(running[0].id).reject(Error("cancelled"));
  subtitleRunFixtures.get(running[1].id).resolve({path:"C:/Fixtures/completed-before-stop.ass"});
  await wait();
  same(toastText(),"已暂停 2 项，1 项未暂停","count only actual pauses and preserve work that finishes first");
  same(running.map(job => job.status),["paused","done"],"finished and paused outcomes stay distinct");
  ok(btnOf(running[0],"resume").getAttribute("aria-label")==="继续生成所选（2 项）",
    "resume tooltip counts only actually paused members");
  closeCtx();
  btnOf(running[0],"resume").dispatchEvent(new MouseEvent("mouseover",{bubbles:true}));
  ok(!$("tip").hidden && $("tip").textContent.includes("继续生成所选（2 项）") && !!$("tip").style.getPropertyValue("--tip-arrow-x"),
    "continue action uses the existing anchored tooltip");
  hideTip();

  // Clicking the row button still has batch scope when only one selected job can pause.
  queued.status = "wait";
  renderLocalSubtitleTasks();
  click(testRow(done));
  click(testRow(queued),{ctrlKey:true});
  testRow(queued).querySelector('[data-local-subtitle="pause"]').click();
  same(toastText(),"已暂停 1 项","inline batch action counts the eligible queued job");
  same(done.status,"done","already completed tasks are not changed");
  ok(badge.hidden,"the sidebar hides the empty active count");
  click(testRow(queued));
  ok(btnOf(queued,"resume").dataset.tip==="继续生成","single row restores its original tooltip");
  const resumeFolder = "C:/Fixtures/ResumeGroup";
  const resumeItems = [1,2,3].map(n=>({id:"resume-"+n,video:"C:/Fixtures/S01E0"+n+".mp4",
    folder:resumeFolder,status:n===3?"done":"paused",mode:"original",language:"en"}));
  localSubtitleTasks.push(...resumeItems);
  saveLocalSubtitleTasks();
  const groupCard = () => row("group:"+resumeFolder);
  const resumeGroup = groupCard().querySelector('[data-local-subtitle="group-resume"]');
  ok(resumeGroup?.getAttribute("aria-label")==="继续合集（2 项）","collapsed card has a direct resume action and count");
  ok(groupCard().querySelector('[data-local-subtitle="group-expand"]').getAttribute("aria-expanded")==="false",
    "no need to open the collection");
  resumeGroup.click();
  same(toastText(),"已继续 2 项","group card confirms all paused jobs were requeued");
  await wait();
  ok(resumeItems.slice(0,2).every(job=>subtitleRunFixtures.has(job.id) && job.status==="running"),"both paused episodes resume");
  ok(resumeItems[2].status==="done" && queued.status==="paused","completed and unrelated paused jobs are unchanged");
  ok(!groupCard().querySelector('[data-local-subtitle="group-resume"]'),"no direct resume action remains when nothing is paused");
  for (const job of resumeItems.slice(0,2)) subtitleRunFixtures.get(job.id).resolve({path:job.video+".en.ass"});
  await wait();
  document.body.dataset.result = "passed";
}

const ui = path.join(__dirname,"../ui");
const browser = [process.env.INSTALLER_TEST_BROWSER, path.join(process.env["ProgramFiles(x86)"] || "", "Microsoft/Edge/Application/msedge.exe")].find(p => p && fs.existsSync(p));
assert.ok(browser,"Edge or INSTALLER_TEST_BROWSER required");
const tmp = fs.mkdtempSync(path.join(os.tmpdir(),"shandian-subtitle-selection-"));
try {
  const file = path.join(tmp,"preview.html");
  const base = pathToFileURL(ui + path.sep).href;
  const html = fs.readFileSync(path.join(ui,"index.html"),"utf8")
    .replace(/<head>/i,`<head><base href="${base}">`)
    .replace('<script src="app.js"></script>', () => '<script>('+seed.toString()+')();</script><script src="app.js"></script>')
    .replace(/<\/body>/i, () => '<script>('+check.toString()+')().catch(err=>document.body.dataset.result=err.stack);</script></body>');
  fs.writeFileSync(file,html);
  const run = spawnSync(browser,["--headless","--disable-gpu","--disable-background-networking","--no-first-run","--window-size=1050,1160",
    "--allow-file-access-from-files","--virtual-time-budget=6500","--dump-dom","--user-data-dir="+path.join(tmp,"profile"),pathToFileURL(file).href],{
    encoding:"utf8",windowsHide:true,timeout:26000,maxBuffer:4*1024*1024});
  assert.ifError(run.error);
  assert.equal(run.status,0,run.stderr);
  const body = run.stdout.match(/<body[^>]+>/)?.[0] || "";
  assert.match(body,/data-result="passed"/);
  console.log("Local subtitle selection, persistent reorder, context actions, confirmation and partial recycling passed in Edge.");
} finally {
  if (path.dirname(tmp)===os.tmpdir() && path.basename(tmp).startsWith("shandian-subtitle-selection-")) fs.rmSync(tmp,{recursive:true,force:true,maxRetries:3,retryDelay:100});
}
