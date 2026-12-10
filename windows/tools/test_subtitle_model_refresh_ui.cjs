// Tests the real Settings UI with isolated Chromium and mocked Tauri calls.
const assert = require("node:assert/strict");
const { spawnSync } = require("node:child_process");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { pathToFileURL } = require("node:url");

function seed(providerId) {
  const dir = {display:"Downloads", path:"C:/Fixtures", isDefault:true};
  window.modelRequests = [];
  window.localCheck = {id:"ollama", available:true, models:["model-before"], model:"model-before", message:"Ollama 可用"};
  window.__TAURI__ = {
    core:{invoke: async (command, args) => {
      switch (command) {
        case "get_settings": return {movie:dir,video:dir,other:dir,settings:{}};
        case "tools_status":
        case "list_tasks":
        case "list_trash": return [];
        case "subtitle_ai_settings": return {
          selected:providerId,
          providers:[{id:providerId,name:providerId === "ollama" ? "Ollama" : "自定义",models:[]}],
          accounts:providerId === "ollama" ? {} : {[providerId]:{hasKey:true}},
        };
        case "subtitle_ai_status":
          if (!args.force) return providerId === "ollama" ? localCheck
            : {id:providerId,available:false,message:"请先配置字幕服务"};
          break;
        case "subtitle_ai_models": break;
        default: return null;
      }
      return new Promise((resolve, reject) => modelRequests.push({resolve,reject}));
    }},
    event:{listen: async () => () => {}},
  };
}

async function check(id) {
  const ok = (condition, message) => { if (!condition) throw Error(message); };
  const until = async (predicate, message) => {
    for (let i = 0; i < 60; i++) {
      if (predicate()) return;
      await new Promise(resolve => setTimeout(resolve, 16));
    }
    throw Error(message);
  };
  $("nav-settings").click();
  const button = $("subtitle-ai-refresh-models");
  const model = id === "ollama" ? $("set-polish-model") : $("subtitle-ai-model-choice");
  const note = $("subtitle-ai-note");
  const connection = $("subtitle-ai-connection");
  const manual = $("subtitle-ai-model-manual-row");
  await until(() => $("subtitle-ai-provider").value === id && !connection.hidden && connection.dataset.state !== "pending",
    "settings did not finish loading");
  const card = $("subtitle-tools-heading").closest(".set-card");
  const next = card.nextElementSibling;
  const bounds = id => $(id).getBoundingClientRect();
  const aligns = (a,b) => Math.abs(a-b)<.5;
  const reference = bounds("btn-yt-dlp");
  const sameSize = id => {
    const rect = bounds(id);
    ok(reference.width > 0 && aligns(rect.width, reference.width) && aligns(rect.height, reference.height),
      id + " must match the video-tool action button size (" + rect.width + "x" + rect.height + ")");
    ok(rect.left >= card.getBoundingClientRect().left && rect.right <= card.getBoundingClientRect().right,
      id + " must fit inside the settings card");
  };
  for (const id of ["btn-ffmpeg", "btn-import-cookie", "whisper-install", "subtitle-ai-refresh-models", "subtitle-ai-test", "subtitle-ai-save"]) sameSize(id);
  for (const id of ["btn-ffmpeg", "btn-import-cookie", "whisper-install"]) {
    ok(aligns(bounds(id).left, reference.left) && aligns(bounds(id).right, reference.right),
      id + " must share the same right column");
  }
  const y = () => next.offsetTop;
  if (id === "ollama") {
    const rows = [$("polish-row"), $("polish-mode-row")];
    const positions = () => [y(), ...rows.map(row => row.offsetTop)];
    const before = positions();
    ok(model.value === "model-before" && rows.every(row => !row.hidden), "initial Ollama models and options must be visible");
    button.click();
    ok(connection.dataset.state === "pending" && button.disabled, "Ollama refresh must show real pending status");
    ok(model.value === "model-before" && rows.every(row => !row.hidden) && String(positions()) === String(before),
      "Ollama refresh must keep the previous model and lower setting rows in place while pending");
    modelRequests.shift().resolve({...localCheck, models:["model-before","model-after"]});
    await until(() => !button.disabled, "Ollama refresh did not finish");
    ok(model.options.length === 2 && connection.dataset.state === "ready" && String(positions()) === String(before),
      "successful Ollama refresh must update choices without moving rows");
    button.click();
    modelRequests.shift().resolve({...localCheck,available:false,models:[],model:"",message:"Ollama 无法连接"});
    await until(() => !button.disabled, "Ollama failure did not finish");
    ok(connection.dataset.state === "error" && rows.every(row => row.hidden), "an actual unavailable service must still be shown as unavailable");
  } else {
    const input = $("subtitle-ai-model");
    const provider = $("subtitle-ai-provider").parentElement.querySelector(".select-btn").getBoundingClientRect();
    const refresh = bounds("subtitle-ai-refresh-models"), clear = bounds("subtitle-ai-forget");
    const check = bounds("subtitle-ai-test"), save = bounds("subtitle-ai-save");
    sameSize("subtitle-ai-forget");
    ok(aligns(refresh.left, reference.left) && aligns(refresh.right, reference.right), "refresh shares the video-tool right column");
    ok(!clear.width || (aligns(refresh.left,clear.left) && aligns(refresh.right,clear.right)), "refresh and clear share the right action column");
    ok(clear.width && aligns(save.left,refresh.left) && aligns(save.right,refresh.right), "save aligns with refresh and clear");
    ok(aligns(check.left,provider.left) && aligns(save.right,provider.right), "button pair and provider selector share their outer edges");
    ok(!manual.hidden && model.value === MANUAL_SUBTITLE_MODEL, "manual model ID row must be active");
    input.value = "manual-model";
    const before = y();
    button.click();
    ok(note.textContent.includes("正在获取") && y() === before && !manual.hidden, "remote loading feedback must stay in place");
    modelRequests.shift().resolve(["manual-model","extra-model"]);
    await until(() => !button.disabled, "remote refresh did not finish");
    ok(!manual.hidden && input.value === "manual-model" && y() === before && model.options.length === 3,
      "refresh must not replace a manual draft or collapse the model ID row when the ID is in the new list");
    button.click();
    const error = "接口连接失败，".repeat(40);
    modelRequests.shift().reject(error);
    await until(() => !button.disabled, "remote failure did not finish");
    ok(note.dataset.tip.includes(error) && note.scrollWidth > note.clientWidth && y() === before && !manual.hidden,
      "keep full remote error in the tooltip without making the row jump");
    ok(input.value === "manual-model" && model.options.length === 3, "failed refresh must retain the model and options");
  }
  document.body.dataset.subtitleModelRefresh = "passed";
}

const ui = path.join(__dirname, "../ui");
const browser = [process.env.INSTALLER_TEST_BROWSER, path.join(process.env["ProgramFiles(x86)"] || "", "Microsoft/Edge/Application/msedge.exe")]
  .find(candidate => candidate && fs.existsSync(candidate));
assert.ok(browser, "Edge or INSTALLER_TEST_BROWSER required");
const tempRoot = fs.realpathSync(os.tmpdir());
const tmp = fs.mkdtempSync(path.join(tempRoot, "shandian-subtitle-model-refresh-"));
try {
  for (const width of [880,1120]) for (const id of ["ollama","custom"]) {
    const file = path.join(tmp, id+"-"+width+".html");
    const html = fs.readFileSync(path.join(ui,"index.html"),"utf8")
      .replace(/<head>/i, '<head><base href="'+pathToFileURL(ui+path.sep).href+'">')
      .replace('<script src="app.js"></script>', () => '<script>('+seed.toString()+')('+JSON.stringify(id)+');</script><script src="app.js"></script>')
      .replace(/<\/body>/i, () => '<script>('+check.toString()+')('+JSON.stringify(id)+').catch(error=>document.body.dataset.subtitleModelRefresh=error.stack);</script></body>');
    fs.writeFileSync(file,html);
    const run = spawnSync(browser,["--headless","--disable-gpu","--disable-background-networking","--no-first-run",
      "--window-size="+width+",900","--allow-file-access-from-files","--virtual-time-budget=6000","--dump-dom",
      "--user-data-dir="+path.join(tmp,"profile-"+id+"-"+width),pathToFileURL(file).href],
      {encoding:"utf8",windowsHide:true,timeout:24000,maxBuffer:4*1024*1024});
    assert.ifError(run.error);
    assert.equal(run.status,0,run.stderr);
    const result = run.stdout.match(/data-subtitle-model-refresh="([^"]*)"/)?.[1] || "";
    assert.equal(result,"passed",id+" at "+width+" px");
  }
  console.log("Ollama and remote subtitle button size, alignment, and refresh feedback pass in Edge at 880 and 1120 px.");
} finally {
  const target = fs.realpathSync(tmp);
  if (path.dirname(target) === tempRoot && path.basename(target).startsWith("shandian-subtitle-model-refresh-")) {
    fs.rmSync(target,{recursive:true,force:true,maxRetries:3,retryDelay:100});
  }
}
