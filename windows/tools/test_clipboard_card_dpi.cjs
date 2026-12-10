// Uses the real floating-card HTML with a fake clipboard payload. Does not touch the system clipboard.
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const os = require("node:os");
const { spawnSync } = require("node:child_process");
const { pathToFileURL } = require("node:url");

const browser = [process.env.INSTALLER_TEST_BROWSER,
  path.join(process.env["ProgramFiles(x86)"] || "", "Microsoft/Edge/Application/msedge.exe"),
  path.join(process.env.ProgramFiles || "", "Google/Chrome/Application/chrome.exe"),
].find(p => p && fs.existsSync(p));
assert.ok(browser, "Set INSTALLER_TEST_BROWSER to Chromium");
const ui = path.join(__dirname, "../ui");
const popup = fs.readFileSync(path.join(ui, "float.html"), "utf8")
  .replace('<script src="theme.js"></script>', '<script>window.__TAURI__={core:{invoke:async(action)=>action==="float_pending" ? [{title:"示例长地址：https://example.test/"+"w".repeat(100),kind:"测试直链",dir:"临时测试目录"}] : null},event:{listen(){}}};</script>')
  .replace('<link rel="stylesheet" href="accent.css">', '<style>:root{--tint:#dd8800;--on-tint:#fff;--tint-press:#cc6600}</style>');
// Recreate the old sizing rules: the title wrapped, and no compact layout protected the progress strip.
const old = popup.replace("    letter-spacing: 0.1px;\n    white-space: nowrap;\n    overflow: hidden;\n    text-overflow: ellipsis;",
  "    letter-spacing: 0.1px;").replace(/  \/\* 窗口刚跨屏[\s\S]+?(?=<\/style>)/, "");
assert.notEqual(old, popup);

function inspect() {
  const d = document.querySelector("iframe").contentDocument;
  const a = Object.fromEntries([".card",".logo",".head",".name",".meta",".acts",".go",".no",".bar"].map(
    selector=>[selector,d.querySelector(selector).getBoundingClientRect().toJSON()]));
  const data = {h:d.documentElement.clientHeight, a, loaded:d.querySelector("#name").textContent.startsWith("示例")};
  document.body.setAttribute("data-card",JSON.stringify(data));
}

const parent = fs.realpathSync(os.tmpdir()), dir = fs.mkdtempSync(path.join(parent, "shandian-float-dpi-"));
try {
  function openPage(name, source, w, h) {
    const fixture = path.join(dir, name + ".html");
    const escaped = source.replaceAll("&", "&amp;").replaceAll('"', "&quot;");
    fs.writeFileSync(fixture, '<!doctype html><meta charset="utf-8"><body><script>'+inspect.toString()+'</script><iframe srcdoc="'+escaped+'" style="border:0;width:'+w+'px;height:'+h+'px" onload="setTimeout(inspect,100)"></iframe>');
    const result = spawnSync(browser, ["--headless", "--disable-gpu", "--disable-background-networking",
      "--no-first-run", "--user-data-dir="+path.join(dir,"profile"), "--virtual-time-budget=1600",
      "--dump-dom", pathToFileURL(fixture).href], {encoding:"utf8",timeout:18000,maxBuffer:2*1024*1024,windowsHide:true});
    assert.ifError(result.error);
    assert.equal(result.status,0,result.stderr);
    const data = result.stdout.match(/data-card="([^"]+)"/)?.[1];
    assert.ok(data, "card fixture didn't load");
    const measured = JSON.parse(data.replaceAll("&quot;",'"'));
    assert.ok(measured.loaded);
    return measured.a;
  }
  const before = openPage("before", old, 325, 92);
  assert.ok(before[".head"].height > 26, "old title needs more than one line");
  assert.ok(before[".meta"].bottom > before[".bar"].top, "old metadata gets pushed into the timer");

  for(const [name,w,h,logoSize] of [["normal",488,138,50],["125-percent",390,110,34],
     ["150-percent",325,92,34],["175-percent",279,79,29],["200-percent",244,69,29]]) {
    const a = openPage(name,popup,w,h);
    assert.equal(a[".logo"].width,logoSize,name+" icon size");
    assert.ok(a[".head"].height <= 20,name+" one-line title");
    assert.ok(a[".name"].bottom <= a[".bar"].top,name+" text must not overlap the progress");
    if(a[".meta"].height) assert.ok(a[".meta"].bottom <= a[".bar"].top,name+" meta must not overlap the progress");
    assert.ok(a[".no"].bottom <= a[".bar"].top,name+" buttons must remain above the timer");
    assert.ok(a[".acts"].right <= a[".card"].right,name+" buttons must not clip");
  }
  console.log("Clipboard card: old overlap reproduced; fixed layout at normal and four constrained viewport sizes.");
} finally {
  if(path.dirname(fs.realpathSync(dir))===parent&&path.basename(dir).startsWith("shandian-float-dpi-"))
    fs.rmSync(dir,{recursive:true,force:true,maxRetries:3,retryDelay:100});
}
