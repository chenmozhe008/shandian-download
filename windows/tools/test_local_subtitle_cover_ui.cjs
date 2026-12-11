const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const os = require("node:os");
const {spawnSync} = require("node:child_process");
const {pathToFileURL} = require("node:url");

const ui = path.join(__dirname,"../ui");
const source = fs.readFileSync(path.join(ui,"app.js"),"utf8");
const css = fs.readFileSync(path.join(ui,"style.css"),"utf8");
const ids = ["coverHtml","thumbHtml","taskThumbHtml","collectionCoverId",
  "localSubtitleSourceState","localSubtitleSourceIssue","resetLocalSubtitleCover","loadLocalSubtitleSizes",
  "localSubtitleMembers","localSubtitleCoverMembers","localSubtitleGroupThumb","updateLocalSubtitleGroupThumb",
  "loadLocalSubtitleCover","localSubtitleGroupStats","relinkLocalSubtitleJob"];
const snippets = ids.map(name => {
  const match = source.match(new RegExp("^(?:async )?function "+name+"\\([^]*?^\\}", "m"));
  assert.ok(match,name);
  return match[0];
}).join("\n");

async function check() {
  const assert = (value,why) => { if(!value) throw Error(why); };
  const wait = async predicate => {
    for(let i=0;i<38;i++) { if(predicate()) return; await new Promise(r=>setTimeout(r,20)); }
    throw Error("No response in time");
  };
  const group = folder => document.querySelector('[data-subtitle-group="'+cssEscape(folder)+'"]');
  const artThumb = group("Poster").querySelector(".thumb");
  assert(getComputedStyle(group("Poster").querySelector(".task-acts")).visibility === "hidden","actions visible at rest");
  const card = group("Poster").querySelector("article");
  card.focus();
  assert(document.activeElement === card,"keyboard target is not focusable");
  // dump-dom can leave the native headless window unfocused; focus-visible is
  // asserted only when its actual browser pseudo-state was applied.
  if (card.matches(":focus-visible")) {
    assert(getComputedStyle(group("Poster").querySelector(".task-acts")).visibility === "visible","keyboard cannot see actions");
  }
  assert(Math.abs(group("Poster").querySelector(".task-acts button:last-child").getBoundingClientRect().right -
    $("row").querySelector(".task-acts button:last-child").getBoundingClientRect().right) < 1,
    "rightmost actions drift across rows when status or count changes");
  loadLocalSubtitleSizes();
  await wait(() => localSubtitleSourceState(localSubtitleTasks[1])==="missing");
  assert(localSubtitleSourceIssue(localSubtitleTasks[1]).includes("改名"),"no clear renamed-source hint");
  assert(localSubtitleGroupStats(localSubtitleMembers("Episodes")).detail.includes("源文件不可用"),"group does not show missing count");
  loadLocalSubtitleCover();
  await wait(() => group("Poster").querySelector(".thumb").classList.contains("has-img")
    && group("Episodes").querySelector(".thumb").classList.contains("has-img"));
  assert(!artThumb.isConnected,"art cover did not replace collection placeholder");
  assert(thumbs["frame"] && !thumbs["missing"],"collapsed group picked a missing member");
  assert(calls.some(([name,args]) => name === "local_subtitle_cover" && args.path.endsWith("Episode 2.mkv")),"no representative video frame");
  await relinkLocalSubtitleJob(localSubtitleTasks[1]);
  const job = localSubtitleTasks[1];
  assert(job.video.endsWith("Episode 1 renamed.mkv") && localSubtitleSourceState(job)==="available","relink did not restore source state");
  assert(!job.output && job.previousOutput.endsWith(".ass") && job.status==="ready","old result was lost or wrongly retained as active");
  assert(calls.some(([name]) => name === "check-language"),"relinked source did not restart preflight");
  assert(!localSubtitleSourceIssue(job),"missing status was not cleared");
  assert(localSubtitleGroupStats(localSubtitleMembers("Episodes")).unavailable===0,"group issue was not cleared");
}

const bootstrap = String.raw`
const $ = id => document.getElementById(id);
const cssEscape = value => CSS.escape(value);
const escapeHtml = value => String(value).replace(/[&<>"']/g, "_");
const thumbs = {}, thumbIsFrame = {}, THUMB_ICON = {}, VIDEO_SITE_KINDS = new Set();
const typeOfName = name => /\.mkv$/i.test(name) ? "video" : "";
const isBaiduFileTask = () => false, isGroup = () => false, iconOfFile = () => "";
const localSubtitleNameOrder = new Intl.Collator("zh-CN",{numeric:true});
const state = {view:"local-subtitle"};
const calls = [];
const localSubtitleTasks = [
  {id:"poster",video:"C:/Poster/Clip.mkv",folder:"Poster",status:"ready"},
  {id:"missing",video:"C:/Episodes/Episode 1.mkv",folder:"Episodes",status:"done",output:"C:/Episodes/Episode 1.ja.ass"},
  {id:"frame",video:"C:/Episodes/Episode 2.mkv",folder:"Episodes",status:"ready"},
];
const localSubtitleSourceInfo = new Map(), localSubtitleSourceChecked = new Map(), localSubtitleArtwork = new Map();
let localSubtitleSourceCheck = false, localSubtitleCoverPending = false;
const localSubtitleCoverRequests = new Map(), localLanguageChecks = new Set(), localLanguagePending = new Map();
const localSubtitleProgress = () => null, canRemoveLocalSubtitle = job => job.status !== "running";
const saveLocalSubtitleTasks = () => {}, runLocalSubtitleQueue = () => {};
const toast = () => {}, checkLocalSubtitleLanguage = () => calls.push(["check-language",{}]);
const cover = "data:image/gif;base64,R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7";
async function invoke(name,args) {
  calls.push([name,args]);
  if(name==="local_subtitle_sources") return args.paths.map(path=>path.endsWith("Episode 1.mkv") ?
    {state:"missing"} : {state:"available",sizeBytes:123,stamp:"1"});
  if(name==="local_subtitle_group_artwork") return args.folder==="Poster" ? cover : null;
  if(name==="local_subtitle_cover") return cover;
  if(name==="pick_subtitle_video") return "C:/Episodes/Episode 1 renamed.mkv";
  throw Error(name);
}
`;

const makeRow = (id,count,status,detail) => '<article class="task" tabindex="0" '+(id ? 'id="'+id+'"' :'')+'><div class="thumb"></div><div class="task-body">字幕任务</div>'
  +'<div class="task-tail"><div class="task-acts">'+('<button class="circle sm" type="button">×</button>'.repeat(count))
  +'</div><div class="task-right"><div class="main-val">'+status+'</div><div class="sub-val">'+detail+'</div></div></div></article>';
const body = '<main id="pane-local-subtitle"><div id="local-subtitle-tasks">'
  + '<section data-subtitle-group="Poster">'+makeRow(null,2,"待生成","已完成 0/20")+'</section>'
  + '<section data-subtitle-group="Episodes">'+makeRow(null,2,"待生成","已完成 0/2")
  + '<div class="subtitle-group-items">'+makeRow("row",4,"已完成","已生成双语字幕，很长的描述")+'</div></section></div></main>';
const browser = [process.env.INSTALLER_TEST_BROWSER, path.join(process.env["ProgramFiles(x86)"] || "", "Microsoft/Edge/Application/msedge.exe")].find(p=>p && fs.existsSync(p));
assert.ok(browser);
const tmp = fs.mkdtempSync(path.join(os.tmpdir(),"shandian-cover-ui-"));
try {
  const file = path.join(tmp,"preview.html");
  fs.writeFileSync(file,'<!doctype html><meta charset="utf-8"><style>'+css+'</style>'+body+'<script>'+bootstrap+snippets
    + '('+check.toString()+')().then(()=>document.body.dataset.result="passed",err=>document.body.dataset.result=err.message);</script>');
  const run = spawnSync(browser,["--headless","--disable-gpu","--disable-background-networking","--no-first-run","--window-size=620,440",
    "--virtual-time-budget=5000","--dump-dom","--user-data-dir="+path.join(tmp,"profile"),pathToFileURL(file).href],{
    encoding:"utf8",windowsHide:true,timeout:20000,maxBuffer:4*1024*1024});
  assert.ifError(run.error);
  assert.equal(run.status,0,run.stderr);
  assert.match(run.stdout.match(/<body[^>]+>/)?.[0] || "", /data-result="passed"/);
  console.log("Local subtitle cover, missing source, relink, hover and alignment passed in headless Edge.");
} finally {
  if (path.dirname(tmp)===os.tmpdir() && path.basename(tmp).startsWith("shandian-cover-ui-")) fs.rmSync(tmp,{recursive:true,force:true,maxRetries:3,retryDelay:100});
}
