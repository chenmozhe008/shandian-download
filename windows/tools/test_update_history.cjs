const assert = require("node:assert/strict");
const fs = require("node:fs"), os = require("node:os"), path = require("node:path");
const { spawnSync } = require("node:child_process");
const { pathToFileURL } = require("node:url");
const ui = path.resolve(__dirname, "../ui");
const html = fs.readFileSync(path.join(ui, "index.html"), "utf8");
const css = fs.readFileSync(path.join(ui, "style.css"), "utf8");
const js = fs.readFileSync(path.join(ui, "app.js"), "utf8");
const slice = (text, a, b) => {
  const start = text.indexOf(a), end = text.indexOf(b, start + 1);
  assert.ok(start >= 0 && end > start, a);
  return text.slice(start, end);
};
const notes = fs.readFileSync(path.resolve(__dirname, "../CHANGELOG.md"), "utf8");
const releases = notes.split(/(?=^## )/m).map(section => {
  const version = section.match(/^## Windows (\d+\.\d+\.\d+)\b/)?.[1];
  return version && {version,points:section.split(/\r?\n/).filter(l => l.startsWith("- ")).map(l => l.slice(2))};
}).filter(Boolean);
const appVersion = JSON.parse(fs.readFileSync(path.resolve(__dirname, "../src-tauri/tauri.conf.json"),"utf8")).version;
assert.equal(releases[0]?.version, appVersion);
assert.ok(releases.length >= 4,"history must contain at least four release entries");
async function checkUI() {
  const wait = async predicate => {
    for (let n=0;n<30;n++) {
      if (predicate()) return;
      await new Promise(resolve => setTimeout(resolve, 15));
    }
    throw new Error("Timed out waiting for notes state");
  };
  const assert = (v, why) => { if (!v) throw new Error(why); };
  const versions = () => [...document.querySelectorAll(".upgrade-releases h4")].map(h => h.textContent).join(",");
  const body = $("choice-desc").parentElement;
  const pending = showUpgradeNotes();
  await wait(() => !$("choice").hidden);
  assert(versions() === releases.slice(0,3).map(r=>r.version).join(","), "upgrade must include all crossed versions");
  assert($("choice-desc").textContent.includes(releases[0].points[0]), "new version must be visible");
  for (const previous of releases.slice(1,3)) {
    assert(previous.points[0] && $("choice-desc").textContent.includes(previous.points[0]), "each previous version must include its notes");
  }
  assert(!$("choice-desc").textContent.includes("6 小时"), "cadence must not be listed");
  $("choice-foot").lastElementChild.click();
  await pending;
  assert(calls.filter(c=>c==="update_notes_seen").length === 1, "one dismissal");
  $("btn-update-history").click();
  await wait(() => !$("choice").hidden);
  assert($("choice-title").textContent === "更新记录" && versions().startsWith(releases.slice(0,4).map(r=>r.version).join(",")), "history renders prior versions too");
  assert(body.scrollHeight > body.clientHeight && getComputedStyle(body).overflowY === "auto", "history area must scroll independently");
  body.scrollTop = body.scrollHeight;
  assert(body.scrollTop > 0, "user can reach older versions");
  const foot = $("choice-foot").lastElementChild.getBoundingClientRect();
  assert(foot.bottom <= innerHeight, "close stays reachable at the bottom");
  $("choice-foot").lastElementChild.click();
  await wait(() => !$("btn-update-history").disabled);
  assert(calls.filter(c=>c==="update_notes_seen").length === 1, "history must not touch read status");
}
const browser = [process.env.INSTALLER_TEST_BROWSER,path.join(process.env["ProgramFiles(x86)"],"Microsoft/Edge/Application/msedge.exe")].find(p => p && fs.existsSync(p));
assert.ok(browser);
const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "shandian-update-history-"));
try {
  const file = path.join(tmp,"history.html");
  const fixture = '<!doctype html><meta charset="utf-8"><style>' + css + '</style>'
    + html.match(/<button class="ghost" id="btn-update-history"[^>]*>.*?<\/button>/)[0]
    + slice(html, '<div class="modal-mask" id="choice" hidden>', '<!-- 文件抽屉')
    + '<script>const $ = id => document.getElementById(id); let DIALOG = false; const calls = []; const toast = () => {};'
    + 'document.hasFocus = () => true; const releases = ' + JSON.stringify(releases) + ';'
    + 'const invoke = async name => { calls.push(name); if(name==="update_notes") return {version:releases[0].version,releases:releases.slice(0,3)}; if(name==="update_history") return releases; };'
    + slice(js, 'let choiceTail = Promise.resolve();', '/// 是/否。')
    + slice(js, 'function buildReleaseNotesContent(', '// 启动后先探一次')
    + '(' + checkUI.toString() + ')().then(() => document.body.setAttribute("data-result","passed"),e => document.body.setAttribute("data-result",e.message));</script>';
  fs.writeFileSync(file, fixture);
  const run = spawnSync(browser, ["--headless","--disable-gpu","--disable-background-networking","--no-first-run","--window-size=600,390",
    "--virtual-time-budget=4000","--dump-dom","--user-data-dir="+path.join(tmp,"profile"),pathToFileURL(file).href], {encoding:"utf8",windowsHide:true,timeout:20000,maxBuffer:4*1024*1024});
  assert.ifError(run.error);
  assert.equal(run.status,0,run.stderr);
  assert.match(run.stdout.match(/<body[^>]+>/)?.[0] || "", /data-result="passed"/);
  console.log("Cumulative notice and scrollable release history passed in headless Edge.");
} finally {
  if (path.dirname(tmp) === os.tmpdir() && path.basename(tmp).startsWith("shandian-update-history-")) fs.rmSync(tmp,{recursive:true,force:true,maxRetries:3,retryDelay:100});
}
