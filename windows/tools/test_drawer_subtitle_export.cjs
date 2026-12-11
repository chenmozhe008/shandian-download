const assert = require("node:assert/strict");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { spawnSync } = require("node:child_process");
const { pathToFileURL } = require("node:url");

function seed() {
  window.fixtureExportCalls = [];
  window.fixtureReveal = [];
  window.fixtureExportActive = 0;
  window.fixtureExportPeak = 0;
  window.fixtureCancelBatch = false;
  window.__TAURI__ = {
    core: {invoke: async (command, args) => {
      if (command === "list_tasks") return [];
      if (command === "local_subtitle_capacity") return 4;
      if (command === "reveal_path") {
        fixtureReveal.push(args.path);
        return;
      }
      if (command !== "export_subtitled_video") return null;
      fixtureExportCalls.push(args);
      const id = args.id;
      const output = "C:/Fixture/"+id.split(":").pop()+".zh.mp4";
      const conflict = revision => ({kind:"conflict", path:output, revision});
      fixtureExportPeak = Math.max(fixtureExportPeak, ++fixtureExportActive);
      await new Promise(resolve => setTimeout(resolve, fixtureCancelBatch && id === "v:clean" ? 250 : 70));
      fixtureExportActive--;
      if (id === "v:copy") return args.choice ? {kind:"done",path:"C:/Fixture/copy.zh-2.mp4"} : conflict("copy-v1");
      if (id === "v:locked") return conflict(null);
      if (id === "v:overwrite") {
        if (args.choice?.revision === "changed") return {kind:"done",path:output};
        return conflict(args.choice ? "changed" : "original");
      }
      if (id === "v:failure") throw "测试导出失败";
      if (id === "v:clean") return {kind:"done",path:output};
      throw Error("unexpected video " + id);
    }},
    event: {listen: async () => () => {}},
  };
}

async function check() {
  const equal = (got, expected, label) => {
    if (JSON.stringify(got) !== JSON.stringify(expected)) throw Error(label+": "+JSON.stringify(got));
  };
  const ok = (result, label) => { if (!result) throw Error(label); };
  const until = async (predicate, label) => {
    for (let i=0; i<60; i++) {
      if (predicate()) return;
      await new Promise(resolve => setTimeout(resolve, 16));
    }
    throw Error(label);
  };
  const episode = (id, flags={}) => ({
    id, name:id.split(":").pop()+".mp4", kind:"本地任务", protocol:"video", status:"done",
    meta:{req:{labels:{}},res:{size:100,files:[]}}, progress:{downloaded:100},
    subs:"中文字幕", subtitleExportLocal:true, ...flags,
  });
  rawTasks = [
    episode("v:copy"), episode("v:locked"), episode("v:overwrite"),
    episode("v:failure"), episode("v:late"), episode("v:clean"), episode("v:unselected"),
    episode("nas:remote", {subtitleExportLocal:false}), episode("v:missing",{missing:true}),
    episode("v:pending",{status:"wait"}),
  ];
  const group = {
    id:"grp:fixture-export", name:"Fixture collection", status:"done", kind:"合集",
    collectionFiles:rawTasks.map((task,index) => ({
      index, taskId:task.id, name:task.name, status:task.status, selected:true,
      missing:task.missing, mediaReady:task.status==="done",
    })),
  };
  taskGroups = [{id:group.id,ids:rawTasks.map(task=>task.id),collection:{items:rawTasks.map(task=>({id:task.id}))}}];
  state.engineRunning = false;
  state.tasks = [group];
  await switchView("done");
  openFilesPanel(group.id);
  await until(()=>$("files-list").querySelector(".fd-row"),"collection drawer did not populate");
  $("files-all").click();
  $("files-list").querySelector('[data-i="6"]').click(); // unselect a genuinely eligible episode
  const menu = $("ctx-menu");
  const batchButton = () => [...menu.querySelectorAll("button")].find(button=>button.textContent.startsWith("批量导出带字幕视频"));
  const openMenu = () => {
    $("files-list").querySelector(".fd-row").dispatchEvent(new MouseEvent("contextmenu", {
      bubbles:true, cancelable:true, clientX:500, clientY:300,
    }));
    return batchButton();
  };
  const toastText = () => $("toast").textContent;
  const choices = () => [...$("choice-foot").querySelectorAll("button")];
  const choose = label => choices().find(button=>button.textContent===label)?.click();
  const atConflict = filename => !$("choice").hidden && $("choice-desc").textContent.includes(filename);

  ok(openMenu()?.textContent.includes("（6 集）"),"menu counts only checked eligible local episodes");
  batchButton().click();
  ok(toastText().includes("已加入导出队列：6 集") && pendingSubtitleExports.has("v:copy"),"click gives immediate queued feedback");
  // An already queued episode must not be submitted a second time.
  await exportSubtitledVideo(rawTasks[0]);
  rawTasks = rawTasks.map(task=>task.id==="v:late" ? {...task,fileState:"offline"} : task);
  await until(()=>atConflict("copy.zh.mp4"),"first conflict appears");
  equal(choices().map(button=>button.textContent),["取消剩余","跳过本集","覆盖","另存一份"],"explicit conflict choices");
  ok(choices().find(button=>button.classList.contains("primary"))?.textContent==="另存一份","overwrite is not the default");
  ok(pendingSubtitleExports.get("v:copy")==="等待选择导出方式…","current episode is waiting for a decision");
  await until(()=>fixtureExportCalls.some(call=>call.id==="v:clean") && !pendingSubtitleExports.has("v:clean"),
    "a clean episode completes while another conflict dialog remains unanswered");
  ok(atConflict("copy.zh.mp4") && fixtureExportPeak===3,"native capacity permits exactly three simultaneous calls");
  equal(fixtureExportCalls.filter(call=>call.id==="v:copy"),[{id:"v:copy",choice:null}],"no duplicate or overwrite before consent");
  choose("另存一份");

  await until(()=>atConflict("locked.zh.mp4"),"unreplaceable output prompts separately");
  ok(!choices().some(button=>button.textContent==="覆盖"),"non-replaceable video never offers overwrite");
  choose("跳过本集");
  await until(()=>atConflict("overwrite.zh.mp4"),"second conflict does not replace the first");
  choose("覆盖");
  await until(()=>fixtureExportCalls.filter(c=>c.id==="v:overwrite").length===2 && atConflict("overwrite.zh.mp4"),
    "a changed output requires a new decision");
  equal(fixtureExportCalls.find(c=>c.choice?.kind==="overwrite"),{
    id:"v:overwrite",choice:{kind:"overwrite",path:"C:/Fixture/overwrite.zh.mp4",revision:"original"},
  },"first overwrite is bound to output path and revision");
  choose("覆盖");
  await until(()=>toastText().includes("批量导出结束"),"final outcome follows last episode");
  equal(fixtureExportCalls.filter(c=>c.id==="v:overwrite").map(c=>c.choice?.revision || null),[null,"original","changed"],
    "each overwrite uses exactly the confirmed revision");
  equal(fixtureExportCalls.filter(c=>c.id==="v:copy").map(c=>c.choice?.kind || null),[null,"copy"],"numbered copy does not overwrite");
  ok(!fixtureExportCalls.some(c=>["v:late","v:unselected","nas:remote","v:missing","v:pending"].includes(c.id)),
    "offline, unselected and unsupported sources never dispatched");
  ok(toastText().includes("已导出 3 集，跳过 2 集，失败 1 集") && toastText().includes("failure.mp4：测试导出失败"),
    "summary counts independently");
  $("toast").querySelector("button").click();
  equal(fixtureReveal,["C:/Fixture/overwrite.zh.mp4"],"summary locates the last completed export");
  ok(pendingSubtitleExports.size===0,"busy markers clear");

  fixtureExportCalls.length = 0;
  fixtureCancelBatch = true;
  subtitleExportCapacity = 1;
  const requested = ["v:copy","v:clean","v:overwrite"].map(id=>findSubtitleTask(id));
  void exportSelectedSubtitledVideos(requested);
  await until(()=>atConflict("copy.zh.mp4") && fixtureExportCalls.some(c=>c.id==="v:clean"),
    "in-flight clean episode continues while the first awaits a decision");
  choose("取消剩余");
  await until(()=>toastText().includes("已取消剩余导出"),"cancel reports cancelled queue after in-flight export settles");
  ok(toastText().includes("已导出 1 集，跳过 2 集，失败 0 集"),"cancel preserves in-flight output and counts untouched episodes");
  equal(fixtureExportCalls,[{id:"v:copy",choice:null},{id:"v:clean",choice:null}],"cancel never starts the third queued output");
  ok(pendingSubtitleExports.size===0 && activeSubtitleExportAttempts===0,"cancel clears busy state and native admission slots");
  document.body.dataset.drawerSubtitleExport = "passed";
}

const ui = path.join(__dirname, "../ui");
const browser = [process.env.INSTALLER_TEST_BROWSER, path.join(process.env["ProgramFiles(x86)"]||"","Microsoft/Edge/Application/msedge.exe")]
  .find(candidate => candidate && fs.existsSync(candidate));
assert.ok(browser, "Edge or INSTALLER_TEST_BROWSER required");
const tempRoot = fs.realpathSync(os.tmpdir());
const tmp = fs.mkdtempSync(path.join(tempRoot, "shandian-drawer-subtitle-export-"));
const file = path.join(tmp, "preview.html");
try {
  const html = fs.readFileSync(path.join(ui,"index.html"),"utf8")
    .replace(/<head>/i, '<head><base href="'+pathToFileURL(ui+path.sep).href+'">')
    .replace('<script src="app.js"></script>', () => '<script>('+seed.toString()+')();</script><script src="app.js"></script>')
    .replace(/<\/body>/i, () => '<script>('+check.toString()+')().catch(error=>document.body.dataset.drawerSubtitleExport=error.message);</script></body>');
  fs.writeFileSync(file,html);
  const ret = spawnSync(browser,["--headless","--disable-gpu","--disable-background-networking","--no-first-run",
    "--window-size=1050,990","--allow-file-access-from-files","--virtual-time-budget=5000","--dump-dom",
    "--user-data-dir="+path.join(tmp,"profile"),pathToFileURL(file).href],
    {encoding:"utf8",windowsHide:true,timeout:22000,maxBuffer:4*1024*1024});
  assert.ifError(ret.error);
  assert.equal(ret.status,0,ret.stderr);
  assert.match(ret.stdout.match(/<body[^>]*>/)?.[0]||"",/data-drawer-subtitle-export="passed"/);
  console.log("Collection drawer parallel subtitle export, isolated conflicts, stale items, failures and cancellation passed in Edge.");
} finally {
  const target = fs.realpathSync(tmp);
  if (path.dirname(target) === tempRoot && path.basename(target).startsWith("shandian-drawer-subtitle-export-")) {
    fs.rmSync(target,{recursive:true,force:true,maxRetries:3,retryDelay:100});
  }
}
