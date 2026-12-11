const assert = require("node:assert/strict");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const {spawnSync} = require("node:child_process");
const {pathToFileURL} = require("node:url");

function seed() {
  let runToken = 0;
  const source = id => "C:/Fixtures/" + id + ".mp4";
  const tick = (i, reason = "noResponse") => ({first:i, last:i, startMs:i*1000, endMs:i*1000+750, reason});
  const proofreadDetails = [
    {first:1, last:4, startMs:50250, endMs:62000, reason:"noResponse"},
    tick(7,"invalidReply"), tick(11,"unmatchedSource"), tick(18,"rejectedEdit"),
    ...Array.from({length:60}, (_, i) => tick(30 + i*2)),
  ];
  window.retryCalls = [];
  window.editCalls = [];
  const reviewRow = {number:9,startMs:9040,endMs:9560,source:"Sample source",zh:"初译样本",en:"English draft",reason:"emptyTranslation"};
  window.__TAURI__ = {core:{invoke:async (cmd,args) => {
    if (cmd === "local_subtitle_review_details") return [reviewRow];
    if (cmd === "edit_local_subtitle_review") {
      editCalls.push(args);
      if (editCalls.length===1) throw Error("模拟保存失败");
      return {key:null,passed:1,rows:[]};
    }
    if (cmd === "retry_local_subtitle_review") {
      retryCalls.push(args);return {key:null,passed:1,rows:[]};
    }
    if (cmd === "local_subtitle_sources") return args.paths.map(() => ({state:"available",sizeBytes:10,stamp:"1"}));
    if (cmd === "list_tasks" || cmd === "list_trash") return [];
    if (cmd === "local_subtitle_capacity") return 2;
    if (cmd === "prepare_local_subtitle_run") return ++runToken;
    if (cmd === "generate_local_subtitle") {
      return await new Promise(resolve => { window.finishProofread = () => resolve({
        path:"C:/Fixtures/new.zh-en.ass", proofreadSkipped:67, proofreadDetails, reviewSkipped:1, reviewKey:"fixture-review",
      }); });
    }
    return null;
  }},event:{listen:async () => () => {}}};
  const job = (id, status, extra = {}) => ({id, status, video:source(id), language:"en", created:Date.now(), ...extra});
  localStorage.setItem("sd.localSubtitleTasks", JSON.stringify([
    job("new","ready"),
    job("old","done",{detail:"已生成双语字幕，40 条未完成原文校对，已保留原文"}),
    job("clean","done",{detail:"已生成双语字幕"}),
    job("review","done",{detail:"已生成双语字幕，1 条未完成复审，已保留初译",output:source("review")+".ass",reviewKey:"review-only"}),
    job("review-legacy","done",{detail:"已生成双语字幕，1 条未完成复审，已保留初译"}),
    job("review-edit","done",{detail:"已生成双语字幕",output:source("review-edit")+".ass",reviewKey:"review-edit",reviewSkipped:1}),
  ]));
}

async function check() {
  const ok = (yes, why) => { if (!yes) throw Error(why); };
  const wait = () => new Promise(resolve => setTimeout(resolve, 100));
  const row = id => document.querySelector('[data-subtitle-job="'+id+'"]');
  const link = id => row(id)?.querySelector('[data-local-subtitle="proofread-details"]');
  const close = () => $("choice-foot").querySelector(".primary").click();
  switchView("local-subtitle");
  await wait();
  ok(!link("clean"),"无校对问题的任务不显示详情入口");
  ok(!link("new"),"未生成任务不显示校对结果");
  const job = localSubtitleTasks.find(j => j.id === "new");
  queueLocalSubtitleJobs([job], "generate", true);
  await wait();
  ok(job.status === "running" && !link("new"), "生成前仍显示进度，不显示旧校对结果");
  finishProofread();
  await wait();
  ok(row("new").querySelector(".main-val").textContent.includes("已完成"), "状态仍然是正常完成");
  ok(link("new")?.textContent === "校对详情", "生成成功后就地显示入口");
  const saved = JSON.parse(localStorage.getItem("sd.localSubtitleTasks"));
  ok(saved.find(j=>j.id==="new").proofreadDetails.length === 64, "时间码详情随任务持久化");
  link("new").click();
  await wait();
  const desc = $("choice-desc"), body = desc.parentElement;
  ok(!$("choice").hidden, "点击打开共享详情框");
  ok($("choice-title").textContent === "原文校对详情", "标题区分生成和校对");
  ok(desc.textContent.includes("字幕已生成。67 条沿用了原文") && desc.textContent.includes("不一定有错"), "明确成品和跳过含义");
  ok(desc.textContent.includes("00:00:50.250 – 00:01:02.000") && desc.textContent.includes("第 1–4 条"), "显示毫秒时间码和原文序号");
  ok([...desc.querySelectorAll("button")].some(b=>b.textContent==="复审详情"), "校对详情可转到独立复审弹窗");
  for (const reason of ["未收到可用的模型回复","条目编号不符","唯一的原文片段","超出原文校对范围"]) {
    ok(desc.textContent.includes(reason), "显示具体跳过原因：" + reason);
  }
  ok(desc.querySelectorAll("li").length === 64 && body.scrollHeight > body.clientHeight, "长列表滚动，保留所有位置");
  body.scrollTop = body.scrollHeight;
  ok(body.scrollTop > 0 && $("choice-foot").querySelector(".primary").getBoundingClientRect().bottom <= innerHeight, "滚动时关闭按钮仍可见");
  close();
  await wait();
  ok($("choice").hidden && document.activeElement === link("new"), "关闭后回到任务入口");
  link("old").click();
  await wait();
  ok(desc.textContent.includes("40 条") && desc.textContent.includes("旧版任务只记录了条数") && !desc.querySelector("li"), "历史记录不伪造时间码或原因");
  close();
  await wait();
  const reviewLink=id=>row(id)?.querySelector('[data-local-subtitle="review-details"]');
  ok(!row("review").outerHTML.includes("未完成复审"), "任务卡和 hover 不显示复审失败数量");
  reviewLink("review").click();
  await wait();
  ok($("choice-title").textContent==="译文复审详情" && desc.textContent.includes("00:00:09.040")
     && desc.textContent.includes("第 9 条") && desc.textContent.includes("初译样本")
     && desc.textContent.includes("模型返回了空译文"), "弹窗显示时间码、原文、初译和具体原因");
  const reasonsBelow = [...desc.querySelector("li").querySelectorAll(":scope > div:not(.subtitle-review-actions)")].map(line=>line.textContent);
  ok(reasonsBelow.at(-1)==="未通过原因：模型返回了空译文" && reasonsBelow[0].startsWith("原文："),
    "复审原因跟在原文和初译下方");
  [...desc.querySelectorAll("button")].find(b=>b.textContent==="重试这句").click();
  await wait();
  ok(retryCalls.length===1 && retryCalls[0].number===9 && retryCalls[0].key==="review-only",
     "点击只重试这一句");
  ok(desc.textContent.includes("本次有 1 条通过") && !reviewLink("review"), "重试完成不弹额外提醒，移除不再需要的详情入口");
  close();
  reviewLink("review-legacy").click();
  await wait();
  ok(desc.textContent.includes("没有保存逐条记录") && !desc.querySelector("button"), "旧记录不伪造细节或提供无效重试");
  close();
  reviewLink("review-edit").click();
  await wait();
  [...desc.querySelectorAll("button")].find(b=>b.textContent==="编辑这句").click();
  const editor=desc.querySelector(".subtitle-review-edit");
  const entry=editor.querySelector("input");
  entry.value="用户校正";entry.dispatchEvent(new Event("input",{bubbles:true}));
  editor.querySelector('button[type="submit"]').click();
  await wait();
  ok(desc.textContent.includes("模拟保存失败") && reviewLink("review-edit")
     && desc.querySelector(".subtitle-review-edit input").value==="用户校正", "保存失败不清记录或草稿");
  desc.querySelector('.subtitle-review-edit button[type="submit"]').click();
  await wait();
  ok(editCalls.length===2 && editCalls.every(call=>call.number===9 && call.zh==="用户校正") && retryCalls.length===1,
    "手动编辑走独立保存，只修改选中的字幕，不调用 AI");
  ok(desc.textContent.includes("已保存校正") && !reviewLink("review-edit"), "保存成功才移除未过记录");
  close();
  await wait();
  document.body.dataset.result = "passed";
}

const ui = path.join(__dirname,"../ui");
const browser = [process.env.INSTALLER_TEST_BROWSER, path.join(process.env["ProgramFiles(x86)"] || "", "Microsoft/Edge/Application/msedge.exe")].find(p => p && fs.existsSync(p));
assert.ok(browser, "Edge or INSTALLER_TEST_BROWSER required");
const tmp = fs.mkdtempSync(path.join(os.tmpdir(),"shandian-proofread-ui-"));
const file = path.join(tmp,"preview.html");
try {
  const html = fs.readFileSync(path.join(ui,"index.html"),"utf8")
    .replace(/<head>/i, '<head><base href="' + pathToFileURL(ui + path.sep).href + '">')
    .replace('<script src="app.js"></script>', () => '<script>('+seed.toString()+')();</script><script src="app.js"></script>')
    .replace(/<\/body>/i, () => '<script>('+check.toString()+')().catch(err=>document.body.dataset.result=err.stack);</script></body>');
  fs.writeFileSync(file, html);
  const run = spawnSync(browser,["--headless","--disable-gpu","--disable-background-networking","--no-first-run","--window-size=900,650",
    "--allow-file-access-from-files","--virtual-time-budget=7000","--dump-dom","--user-data-dir="+path.join(tmp,"profile"),pathToFileURL(file).href],
    {encoding:"utf8", windowsHide:true, timeout:26000, maxBuffer:4*1024*1024});
  assert.ifError(run.error);
  assert.equal(run.status, 0, run.stderr);
  assert.match(run.stdout.match(/<body[^>]+>/)?.[0] || "", /data-result="passed"/);
  console.log("Proofread details: passed in Edge (new, saved, legacy, and unaffected tasks).");
} finally {
  if (path.dirname(tmp)===os.tmpdir() && path.basename(tmp).startsWith("shandian-proofread-ui-")) fs.rmSync(tmp,{recursive:true,force:true,maxRetries:3,retryDelay:100});
}
