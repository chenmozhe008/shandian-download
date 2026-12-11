const assert = require("node:assert/strict");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const {spawnSync} = require("node:child_process");
const {pathToFileURL} = require("node:url");

function seed() {
  window.episodeStarts = [];
  let runToken = 0;
  window.episodeEnds = new Map();
  window.downloadStarts = [];
  window.episodeChecks = [];
  window.episodeEvents = new Map();
  window.__TAURI__ = {
    core: {invoke: async (command, args) => {
      if (command === "list_tasks" || command === "list_trash") return [];
      if (command === "local_subtitle_sources") return args.paths.map(() => ({state:"available",sizeBytes:10,stamp:"1"}));
      if (command === "local_subtitle_capacity") return 2;
      if (command === "scan_local_subtitle_folders") return [{folder:args.paths[0],videos:window.episodeDropVideos}];
      if (command === "detect_local_subtitle_language") { episodeChecks.push(args.path); return "ja"; }
      if (command === "prepare_local_subtitle_run") return ++runToken;
      if (command === "generate_local_subtitle") {
        episodeStarts.push(args.id);
        return new Promise(resolve => episodeEnds.set(args.id, () => resolve({path:args.path+".ass"})));
      }
      if (command === "add_task") {
        downloadStarts.push(args.url);
        return "v:"+args.url.split("/").pop();
      }
      return null;
    }},
    event: {listen: async (event, f) => { episodeEvents.set(event, f); return () => {}; }},
  };
  const job = (id, name, created) => ({id, video:"C:/Fixtures/"+name+".mp4", created, folder:"Season Collection", status:"ready", language:"ja"});
  localStorage.setItem("sd.localSubtitleTasks", JSON.stringify([
    job("s2", "00 S02E01", 90), job("e10", "A S1E010", 80), job("extra", "N Teaser", 75),
    job("e2", "Z S01-E2", 70), job("e1", "Y S01E01", 65), job("ready10", "B S01E10", 60),
    job("ready2", "X S01E02", 55), job("ready1", "D S01E01", 40),
  ]));
}

async function check() {
  const eq = (actual, expected, why) => {
    if (JSON.stringify(actual) !== JSON.stringify(expected)) {
      throw Error(why+": "+JSON.stringify(actual));
    }
  };
  const until = async (predicate, why) => {
    for (let i = 0; i < 40; i++) {
      if (predicate()) return;
      await new Promise(resolve => setTimeout(resolve, 16));
    }
    throw Error(why);
  };
  document.querySelector('.nav-item[data-view="local-subtitle"]').click();
  const rows = () => [...document.querySelectorAll('.subtitle-group-items [data-subtitle-job]')].map(row => row.dataset.subtitleJob);
  await until(()=>$("local-subtitle-tasks").querySelector('[data-local-subtitle="group-expand"]'),"local subtitle collection did not render");
  $("local-subtitle-tasks").querySelector('[data-local-subtitle="group-expand"]').click();
  const jobs = Object.fromEntries(localSubtitleTasks.map(job => [job.id, job]));
  jobs.e10.status = jobs.e2.status = jobs.extra.status = jobs.e1.status = "running";
  jobs.e1.detail = "等待 AI 校对原文…";
  renderLocalSubtitleTasks();
  eq(rows(), ["e1","extra","ready1","e2","ready2","e10","ready10","s2"],
    "collection episodes stay in season/episode order across statuses; unrecognized rows keep their slot");
  const sortBy = label => {
    $("sort-btn").click();
    [...$("ctx-menu").querySelectorAll("button")].find(button=>button.textContent.startsWith(label)).click();
  };
  sortBy("添加时间");
  eq(rows().filter(id=>id!=="extra"), ["e1","ready1","e2","ready2","e10","ready10","s2"], "top-level time does not reverse episodes");
  sortBy("名称");
  eq(rows().filter(id=>id!=="extra"), ["ready1","e1","ready2","e2","e10","ready10","s2"], "top-level name cannot put E10 before E01");
  const manual = ["e10","s2","e2","extra","e1","ready10","ready1","ready2"];
  localSubtitleOrder = new Map([["Season Collection", manual.map(localSubtitleJobKey)]]);
  sortBy("手动排序");
  eq(rows(), manual, "manual sort keeps the chosen row order");
  eq(localSubtitleTasks.map(job=>job.id), ["s2","e10","extra","e2","e1","ready10","ready2","ready1"], "display never changes task storage order");

  sortBy("添加时间");
  const folder = "C:/Fixtures/Imported Collection";
  const expected = [
    "Example.Series.S01E01.mp4", "Example Series S01E02.mp4",
    "Example.Series.S01E03.mp4", "Example Series S01E04.mp4",
    "Example.Series.S01E05.mp4", "Example Series S01E06.mp4",
    "Example.Series.S01E07.mp4", "Example Series S01E08.mp4",
    "Example.Series.S01E09.mp4", "Example Series S01E10.mp4",
  ];
  window.episodeDropVideos = [9,5,4,3,1,0,8,7,6,2].map(index => folder + "/" + expected[index]);
  episodeEvents.get("subtitle-folder-drop")({payload:[folder]});
  const imported = () => document.querySelector('[data-subtitle-group="' + folder + '"]');
  await until(() => imported(), "folder drop did not create a collection");
  imported().querySelector('[data-local-subtitle="group-expand"]').click();
  const importedNames = () => [...imported().querySelectorAll(".subtitle-group-items .task-name")].map(node => node.textContent);
  eq(importedNames(), expected, "mixed separators are sorted before generation even when time descending is kept");
  sortBy("手动排序");
  eq(importedNames(), expected, "manual order in another collection does not change this collection");
  await until(() => episodeChecks.length === expected.length, "language prechecks did not finish");
  eq(episodeChecks.map(path => path.split("/").at(-1)), expected, "folder import submits prechecks in episode order");
  const ep7 = localSubtitleTasks.find(job => job.video.endsWith(expected[6]));
  ep7.status = "done";
  renderLocalSubtitleTasks();
  eq(importedNames(), expected, "an episode finishing early must not move inside its collection");

  const makeJob = (id, file, folder="Queue Collection") =>
    ({id,video:"C:/Fixtures/"+file+".mp4",folder,status:"ready",language:"ja"});
  const q = [
    makeJob("hold","hold",""), makeJob("q10","A S01E010"), makeJob("standalone","E42",""),
    makeJob("q1","ZZ S01E01"), makeJob("q2","Mid-S1E2"), makeJob("q201","B S02E01"),
  ];
  localSubtitleTasks.splice(0, localSubtitleTasks.length, ...q.slice().reverse());
  queueLocalSubtitleJobs([q[0]],"generate",false);
  queueLocalSubtitleJobs(q.slice(1),"generate",false);
  await until(()=>episodeStarts.length===2, "initial queue slots did not start");
  eq(episodeStarts, ["hold","q1"], "only the available slot starts, with the earliest episode");
  for (const [finish, starts] of [["q1","standalone"],["standalone","q2"],["q2","q10"],["q10","q201"]]) {
    const n = episodeStarts.length;
    episodeEnds.get(finish)();
    await until(()=>episodeStarts.length > n, "queue did not start "+starts);
    eq(episodeStarts.at(-1), starts, "episode reorder respects the unrelated slot across worker completions");
  }
  eq(q[0].status,"running","the already-running job was untouched");
  episodeEnds.get("hold")();
  episodeEnds.get("q201")();
  await until(()=>q.every(job=>job.status === "done"), "fixture did not finish");

  const episodes = [
    ["s2", "00 S02E01"], ["e10", "A S1E010"], ["extra", "N Teaser"], ["e2", "Z S01-E2"], ["e1", "Y S01E01"],
  ];
  const groups = episodes.map(([id,name], index) => ({index, taskId:"v:"+id, name, status:"done", size:100, selected:true, mediaReady:true}));
  const group = {id:"grp:episode-fixture", name:"Downloaded collection", kind:"合集", status:"done",
    collectionFiles:groups, collectionProgress:1, meta:{req:{},res:{size:500}}, progress:{downloaded:500}};
  state.tasks = [group];
  await switchView("done");
  const chip = $("task-list").querySelector('[data-act="files"]');
  if (chip) chip.click();
  else throw Error("collection file chip did not render");
  await until(()=>$("files-list").querySelector(".fd-row"), "downloaded collection drawer did not render");
  eq([...$("files-list").querySelectorAll(".fd-row input")].map(input=>Number(input.dataset.i)), [4,3,2,1,0],
    "download drawer uses episode order but binds rows to their original index");
  $("files-list").querySelector('[data-i="4"]').click();
  eq([...drawerFileSelection], ["v:e1"], "selection follows original file identity after sorting");
  eq(group.collectionFiles.map(file=>file.index), [0,1,2,3,4], "drawer does not mutate stored file order");

  const download = {id:"grp:register-fixture", dir:"C:/Fixtures/Downloads", ids:["v:registered"],
    collection:{parent:"C:/Fixtures",items:episodes.map(([id,name])=>({url:"https://fixture.example/"+id,name}))}};
  download.collection.items.push({id:"v:registered",name:"S01E00",url:"https://fixture.example/registered"});
  scheduleCollection(download);
  await collectionSubmissions.get(download.id);
  eq(downloadStarts.map(url=>url.split("/").pop()), ["e1","e2","extra","e10","s2"], "registers only new downloads in episode order");
  document.body.dataset.episodeSort = "passed";
}

const ui = path.join(__dirname,"../ui");
const browser = [process.env.INSTALLER_TEST_BROWSER, path.join(process.env["ProgramFiles(x86)"] || "", "Microsoft/Edge/Application/msedge.exe")]
  .find(candidate => candidate && fs.existsSync(candidate));
assert.ok(browser, "Edge or INSTALLER_TEST_BROWSER required");
const tempRoot = fs.realpathSync(os.tmpdir());
const tmp = fs.mkdtempSync(path.join(tempRoot, "shandian-episode-sort-"));
const file = path.join(tmp, "preview.html");
try {
  const html = fs.readFileSync(path.join(ui,"index.html"),"utf8")
    .replace(/<head>/i, '<head><base href="'+pathToFileURL(ui+path.sep).href+'">')
    .replace('<script src="app.js"></script>', () => '<script>('+seed.toString()+')();</script><script src="app.js"></script>')
    .replace(/<\/body>/i, () => '<script>('+check.toString()+')().catch(error=>document.body.dataset.episodeSort=error.stack);</script></body>');
  fs.writeFileSync(file,html);
  const run = spawnSync(browser,["--headless","--disable-gpu","--disable-background-networking","--no-first-run",
    "--window-size=1050,1160","--allow-file-access-from-files","--virtual-time-budget=5000","--dump-dom",
    "--user-data-dir="+path.join(tmp,"profile"),pathToFileURL(file).href],
    {encoding:"utf8",windowsHide:true,timeout:24000,maxBuffer:4*1024*1024});
  assert.ifError(run.error);
  assert.equal(run.status,0,run.stderr);
  assert.match(run.stdout.match(/<body[^>]*>/)?.[0]||"",/data-episode-sort="passed"/);
  console.log("Episode sort, explicit sorting, queue slots, and downloaded collection drawer pass in Edge.");
} finally {
  const target = fs.realpathSync(tmp);
  if (path.dirname(target) === tempRoot && path.basename(target).startsWith("shandian-episode-sort-")) {
    fs.rmSync(target,{recursive:true,force:true,maxRetries:3,retryDelay:100});
  }
}
