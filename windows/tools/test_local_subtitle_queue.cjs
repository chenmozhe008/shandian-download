// Tests the same UI queue and event callback used by the local subtitle drawer.
// Run with: node windows/tools/test_local_subtitle_queue.cjs
const assert = require("node:assert/strict");
const fs = require("node:fs");
const vm = require("node:vm");
const path = require("node:path");
const src = fs.readFileSync(path.join(__dirname, "../ui/app.js"), "utf8");
const section = (from, to) => {
  const start = src.indexOf(from), end = src.indexOf(to, start + from.length);
  assert(start >= 0 && end > start);
  return src.slice(start, end);
};

async function testQueue() {
  const waiting = new Map(), listeners = new Map(), calls = [], updates = [];
  let capacity = 2, token = 0;
  const cancellations = [], toasts = [];
  let cancelError = null;
  const pending = { id: "probe", video: "probe.mp4", status: "ready" };
  const alone = { id: "alone", video: "alone.mp4", status: "ready", language: "ja" };
  const child = { id: "child", video: "child.mp4", folder: "group", status: "ready", language: "en" };
  const last = { id: "last", video: "last.mp4", folder: "group", status: "ready", language: "ja" };
  const ctx = vm.createContext({
    REFERENCES: { jobs: [last, child, alone, pending], waiting },
    saveLocalSubtitleTasks() {},
    renderLocalSubtitleBadge() {},
    toast(message) { toasts.push(String(message)); },
    state: {view:"downloads"},
    defaultSubLook: () => ({}),
    invoke(command, args) {
      if (command === "local_subtitle_capacity") return Promise.resolve(capacity);
      if (command === "prepare_local_subtitle_run") return Promise.resolve(++token);
      if (command === "cancel_local_subtitle_run") {
        cancellations.push(args.token);
        return cancelError ? Promise.reject(cancelError) : Promise.resolve(true);
      }
      assert.equal(command, "generate_local_subtitle");
      calls.push(args);
      return new Promise((resolve, reject) => waiting.set(args.id, { resolve, reject }));
    },
    updateLocalSubtitleProgress(id, message) { updates.push({id, message}); },
    localSubtitleSourceIssue(job) { return job.missing ? "源文件找不到" : ""; },
    window: { __TAURI__: { event: { listen(type, fn) { listeners.set(type, fn); } } } }
  });
  vm.runInContext([
    'const localSubtitleDeleting=new Set(), localSubtitleTasks=REFERENCES.jobs, localLanguagePending=new Map([["probe", true]])',
    'const SUBTITLE_ACTIONS={generate:{pending:"Preparing",done:"Done"}}',
    'const LOCAL_SUBTITLE_PAIRS={generate:["zh","original"]}',
    section('let localSubtitleInFlight', 'let localLanguageQueue'),
    section('function queueLocalSubtitleJobs(', 'function openLocalSubtitleMenu('),
    section('function localSubtitleStageWaiting(', 'function localSubtitleFilterHit('),
    section('function localSubtitleGroupStats(', 'function handleLocalSubtitleGroupAction('),
    section('function episodeSortKey(', 'const textOrder ='),
    section('const textOrder =', 'function doneComparer('),
    'const localSubtitleSort={key:"status",dir:1}, localSubtitleOrder=new Map(), LOCAL_SUBTITLE_STATUS_ORDER={wait:1}',
    'const localSubtitleJobKey=id=>"job:"+id, localSubtitleGroupKey=id=>"group:"+id',
    section('const localSubtitleDisplayName =', 'function reorderLocalSubtitleSiblings('),
    section('let localSubtitlePendingOrder =', 'function updateLocalSubtitleProgress('),
    section('function canPauseLocalSubtitle(', 'function canRemoveLocalSubtitle('),
    'globalThis.queue=queueLocalSubtitleJobs; globalThis.run=runLocalSubtitleQueue; globalThis.stats=localSubtitleGroupStats;',
    'globalThis.preflightDone=id=>localLanguagePending.delete(id);',
    'globalThis.pause=pauseLocalSubtitleJobs; globalThis.resume=resumeLocalSubtitleJobs;',
    'globalThis.preparing=id=>localLanguagePending.set(id,true);'
  ].join("\n"), ctx);
  ctx.queue([pending, alone], "generate", false);
  ctx.queue([child, last], "generate", true, true);
  await new Promise(setImmediate);
  assert.deepEqual(calls.map(x => x.id), ["alone", "child"]);
  assert.equal(pending.status, "wait");
  assert.equal(last.status, "wait");
  assert.equal(child.proofread, true);
  const progress = listeners.get("local-subtitle-progress");
  const sendProgress = (id,message,oldToken) => progress({payload:{id,message,runToken:
    oldToken ?? calls.findLast(call=>call.id===id)?.runToken}});
  sendProgress("child","在线翻译 25%");
  sendProgress("alone","转写 62%");
  sendProgress("last","ignored");
  assert.deepEqual(updates.map(x=>x.id), ["child","alone"]);
  assert.equal(child.detail, "在线翻译 25%");
  assert.equal(alone.detail, "转写 62%");
  await waiting.get("alone").reject(new Error("test failure"));
  await new Promise(setImmediate);
  assert.deepEqual(calls.map(x=>x.id), ["alone","child","last"]);
  assert.equal(alone.status, "error");
  sendProgress("last","转写 75%");
  assert.equal(ctx.stats([child,last]).percent,50);
  assert.equal(ctx.stats([child,last]).running,2);
  pending.language="ja";
  ctx.preflightDone("probe");
  ctx.run();
  assert.equal(pending.status,"wait");
  waiting.get("child").resolve({path:"child.ass",sourceLanguage:"ko",proofreadSkipped:0,reviewSkipped:0});
  await new Promise(setImmediate);
  assert.equal(child.status,"done");
  assert.equal(child.language,"ko");
  assert.equal(pending.status,"running");
  sendProgress("child","late event must be ignored");
  assert.equal(child.detail,"Done");
  waiting.get("last").resolve({path:"last.ass"});
  waiting.get("probe").resolve({path:"probe.ass"});
  await new Promise(setImmediate);
  assert.equal(ctx.stats([child,last]).percent,100);
  assert.equal(pending.output,"probe.ass");

  // Higher hardware capacities still keep one shared queue.
  capacity = 9;
  vm.runInContext("localSubtitleCapacityRequested = false", ctx);
  const batch = Array.from({length: 10}, (_, i) => ({id:"fast-"+i,video:"fast-"+i+".mp4",status:"ready"}));
  ctx.REFERENCES.jobs.splice(0, ctx.REFERENCES.jobs.length, ...batch);
  ctx.queue(batch, "generate", false);
  await new Promise(setImmediate);
  assert.equal(batch.filter(x=>x.status==="running").length,9);
  assert.equal(batch.filter(x=>x.status==="wait").length,1);
  for (const job of batch.filter(x=>x.status==="running")) waiting.get(job.id).resolve({path:job.id+".ass"});
  await new Promise(setImmediate);
  const remaining = batch.find(x=>x.status==="running");
  waiting.get(remaining.id).resolve({path:remaining.id+".ass"});
  await new Promise(setImmediate);
  assert(batch.every(x=>x.status==="done"));

  capacity = 2;
  vm.runInContext("localSubtitleCapacityRequested = false", ctx);
  const episode = n => ({id:"e"+n,video:"Series S01E"+n+".mp4",status:"ready",language:"ja",folder:"Series"});
  const first=episode(1), second=episode(2), third=episode(3);
  ctx.REFERENCES.jobs.splice(0,ctx.REFERENCES.jobs.length,third,second,first);
  ctx.preparing(first.id);
  const before = calls.length;
  ctx.queue([first,second,third],"generate",true,false,true);
  await new Promise(setImmediate);
  assert.equal(calls.length,before,"a later episode cannot jump a pending first episode");
  ctx.preflightDone(first.id);
  ctx.run();
  await new Promise(setImmediate);
  assert.deepEqual(calls.slice(before).map(x=>x.id),["e1","e2"]);
  const firstToken = calls[before].runToken;
  const firstPause = ctx.pause([first,third]);
  assert.equal(toasts.at(-1),"正在暂停 2 项…");
  assert.equal(first.status,"pausing");
  assert.equal(third.status,"paused");
  await new Promise(setImmediate);
  assert.deepEqual(cancellations,[firstToken]);
  assert.equal(first.status,"pausing","the acknowledgement alone does not release the running slot");
  waiting.get(first.id).reject(Error("stopped"));
  await firstPause;
  assert.equal(toasts.at(-1),"已暂停 2 项");
  assert.equal(first.status,"paused");
  assert.deepEqual(calls.slice(before).map(x=>x.id),["e1","e2"]);
  ctx.resume([first,third]);
  await new Promise(setImmediate);
  assert.equal(first.status,"running");
  assert.equal(third.status,"wait");
  const next = calls.at(-1);
  assert.notEqual(next.runToken,firstToken);
  assert.equal(next.proofread,true);
  assert.equal(next.forceTranscribe,true);
  sendProgress("e1","Late previous run",firstToken);
  assert.notEqual(first.detail,"Late previous run");
  ctx.pause([first]);
  await new Promise(setImmediate);
  waiting.get(first.id).resolve({path:"completed-before-stop.ass"});
  waiting.get(second.id).resolve({path:"e2.ass"});
  await new Promise(setImmediate);
  assert.equal(first.status,"done","a result already saved remains a success");
  assert.equal(first.output,"completed-before-stop.ass");
  waiting.get(third.id).resolve({path:"e3.ass"});
  await new Promise(setImmediate);
  assert.equal(third.status,"done");

  const failed = {id:"failed-cancel",video:"failed-cancel.mp4",status:"ready"};
  ctx.REFERENCES.jobs.push(failed);
  ctx.queue([failed],"generate",false);
  await new Promise(setImmediate);
  cancelError = Error("test cancellation failure");
  await ctx.pause([failed], true);
  assert.equal(toasts.at(-1),"1 项未暂停");
  assert.equal(failed.status,"running","a failed cancellation must not claim success or wait for natural completion");
  waiting.get(failed.id).resolve({path:"kept.ass"});
  await new Promise(setImmediate);
  assert.equal(failed.status,"done");
}
testQueue().then(()=>console.log("Local subtitle queue: PASS")).catch(error=>{
  console.error(error);
  process.exitCode=1;
});
