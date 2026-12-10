// Runs the actual installer HTML in isolated Chromium with mocked Tauri and clipboard APIs.
// node windows/tools/test_installer_scope_ui.cjs (or set INSTALLER_TEST_BROWSER)
const assert = require("node:assert/strict");
const { spawnSync } = require("node:child_process");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");

const ui = path.join(__dirname, "../installer/app/ui");
const original = fs.readFileSync(path.join(ui, "index.html"), "utf8");
const browser = [
  process.env.INSTALLER_TEST_BROWSER,
  path.join(process.env["ProgramFiles(x86)"] || "", "Microsoft/Edge/Application/msedge.exe"),
  path.join(process.env.ProgramFiles || "", "Google/Chrome/Application/chrome.exe"),
].find(candidate => candidate && fs.existsSync(candidate));
assert.ok(browser, "Set INSTALLER_TEST_BROWSER to a Chromium browser executable");

async function testInstaller(scenario) {
  const upgrade = scenario === "upgrade";
  const reinstall = scenario.startsWith("reinstall-");
  const check = (condition, message) => {
    if (!condition) throw new Error(message);
  };
  const el = id => document.getElementById(id);
  const checkPrimaryText = button => check(getComputedStyle(button).color === "rgb(255, 255, 255)", button.textContent + " must use white primary-button text");
  const checkVisible = id => {
    const bounds = el(id).getBoundingClientRect();
    check(bounds.width > 0 && bounds.right <= document.documentElement.clientWidth && bounds.height > 0 && bounds.bottom <= window.innerHeight, id + " must fit in the viewport");
  };
  const wait = async predicate => {
    for (let i = 0; i < 20; i++) {
      if (predicate()) return;
      await new Promise(resolve => setTimeout(resolve, 10));
    }
    throw new Error("Expected UI state did not appear");
  };
  const { calls, userDir, machineDir, extensionDir, clipboard } = window.testData;
  const invoked = command => calls.filter(([name]) => name === command).map(([, payload]) => payload);
  if (scenario === "portable-tools" || scenario === "portable-shortcuts" || scenario === "portable-tools-error") {
    const direct = scenario === "portable-shortcuts";
    if (!direct) {
      await wait(() => !el("p-portable").hidden);
      checkVisible("t-shortcuts");
      checkVisible("t-uninstall");
      const checkHeadingFocus = id => {
        const heading = el(id);
        check(document.activeElement === heading, id + " should receive focus for assistive technology");
        check(getComputedStyle(heading).outlineStyle === "none", id + " must not draw a visible focus rectangle");
      };
      checkHeadingFocus("t-title");
      const shortcutButton = el("t-shortcuts");
      shortcutButton.focus();
      check(getComputedStyle(shortcutButton).outlineStyle !== "none", "real controls must keep a visible keyboard focus");
      check(!invoked("create_portable_shortcuts").length && !invoked("uninstall").length, "opening the portable tool must not change any files");
      el("t-uninstall").click();
      check(!el("p-uninstall").hidden && !el("u-data").checked, "uninstall opens the existing page with data retention selected");
      checkHeadingFocus("u-title");
      el("u-data").click();
      el("u-cancel").click();
      checkHeadingFocus("t-title");
      el("t-uninstall").click();
      check(!el("u-data").checked && !el("u-note").textContent && !invoked("uninstall").length, "back and reopen must clear consent and never uninstall");
      el("u-cancel").click();
      el("t-shortcuts").click();
      el("t-shortcuts").click();
    }
    await wait(() => !el("p-result").hidden);
    check(invoked("create_portable_shortcuts").length === 1, "the shortcut command runs exactly once");
    check(!invoked("uninstall").length && !invoked("elevate_install").length, "shortcut creation must not uninstall or request elevation");
    if (scenario === "portable-tools-error") {
      check(el("r-title").textContent.includes("未能创建") && el("r-text").textContent.includes("快捷方式被其它程序占用"), "shortcut errors must show the actual reason");
    } else {
      check(el("r-title").textContent.includes("快捷方式已就绪"), "shortcut creation should show a branded result");
    }
    if (!direct) {
      el("r-foot").firstElementChild.click();
      check(!el("p-portable").hidden, "shortcut result should allow returning to the tools");
    }
    return;
  }
  if (scenario.startsWith("portable-") || scenario === "installed-uninstall") {
    const portable = scenario.startsWith("portable-");
    const hasData = scenario !== "portable-no-data";
    await wait(() => !el("p-uninstall").hidden);
    checkVisible("u-go");
    check(!el("u-data").checked && el("u-data-row").hidden === !hasData, "uninstall must default to retaining data and show the option when available");
    check(el("u-title").textContent.includes("便携版") === portable, "uninstall screen must identify which edition it is handling");
    if (portable) check(el("u-summary").textContent.includes("正在下载的任务会中断"), "portable uninstall warns before closing this copy");
    const clear = scenario === "portable-clear";
    if (clear) {
      el("u-data").click();
      check(el("u-note").textContent.includes("安装版") && el("u-note").textContent.includes("不能恢复") && el("u-note").textContent.includes("已下载的文件保留"), "shared-data choice must explain scope, permanence and download retention");
      el("u-go").click();
      await wait(() => invoked("uninstall").length === 1 && !el("p-uninstall").hidden);
      check(el("u-data").checked && el("p-result").hidden, "declining the native data confirmation must return to the uninstall screen without a success result");
    }
    el("u-go").click();
    el("u-go").click();
    await wait(() => !el("p-result").hidden);
    check(invoked("uninstall").length === (clear ? 2 : 1) && invoked("uninstall").at(-1).removeData === clear, "uninstall must pass the explicit data selection once per attempt");
    if (portable) {
      check(!invoked("running_in").length && el("r-title").textContent.includes("回收解压文件夹"), "portable flow must not run the installed edition preflight or claim files have been removed");
      check(el("r-text").textContent.includes(clear ? "共享的闪电用户数据已清除" : "任务、设置和账号已保留"), "result must reflect the data choice");
      el("r-foot").lastElementChild.click();
      await wait(() => invoked("close_app").length === 1);
      check(calls.findIndex(([name]) => name === "reveal_portable_folder") < calls.findIndex(([name]) => name === "close_app"), "portable result must reveal the verified path before closing");
    } else {
      check(el("r-title").textContent === "已卸载" && !invoked("reveal_portable_folder").length, "installed uninstall must retain its existing completion path");
    }
    return;
  }
  await wait(() => !el("p-install").hidden);
  const installButton = el("i-go");
  checkVisible("i-go");
  checkPrimaryText(installButton);

  if (scenario === "fresh") {
    check(el("i-user").checked && installButton.textContent === "开始安装", "current user should have an active install action");
    document.querySelector("label.scope:has(#i-machine)").click();
    check(el("i-machine").checked && installButton.textContent === "为所有用户安装" && el("i-dir").value === machineDir, "scope choice should update destination and action");
    check(!el("p-install").hidden && !invoked("normalize_dir").length && !invoked("needs_admin").length && !invoked("elevate_install").length, "choosing a scope must not start installation or request elevation");
    installButton.click();
    await wait(() => !installButton.disabled);
    check(invoked("elevate_install")[0].opts.machine && !invoked("install").length, "all-user scope must request elevation; cancellation must not install");
    check(el("i-note").textContent.includes("仅为我安装"), "elevation cancellation must explain the current-user fallback");
    el("i-user").click();
    check(el("i-dir").value === userDir && installButton.textContent === "开始安装", "scope fallback must restore the per-user destination");
    el("i-dir").value = " ";
    installButton.click();
    check(el("i-dir").getAttribute("aria-invalid") === "true" && document.activeElement === el("i-dir"), "blank destination must show and focus validation");
    check(el("i-note").textContent.includes("请选择或输入"), "blank destination needs a recovery instruction");
    el("i-pick").click();
    await wait(() => el("i-dir").value === userDir);
    check(!el("i-dir").hasAttribute("aria-invalid"), "a valid picker result must clear the error");
  } else if (upgrade || reinstall) {
    check(el("i-scopes").hidden && el("i-dir").readOnly && el("i-pick").hidden, "existing installs must lock the selected scope and path");
    check(installButton.textContent === (reinstall ? "重新安装" : "升级"), "same-version and upgrade installs must be distinguished");
  }

  installButton.click();
  installButton.click();
  await wait(() => !el("p-result").hidden);
  check(invoked("install").length === 1 && invoked("install")[0].opts.dir === userDir && !invoked("install")[0].opts.machine, "a single install must use the selected or locked scope and directory");
  if (upgrade) check(!invoked("normalize_dir").length, "upgrade path must not be normalized or changed");
  const next = el("r-foot").lastElementChild;
  checkPrimaryText(next);
  if (reinstall) {
    check(next.disabled && next.textContent === "正在检查扩展…", "same-version result is shown immediately but cannot bypass the check");
    check(invoked("ext_info").length === 1, "reinstall must check the browser once even when the bundle is unchanged");
    await wait(() => !next.disabled);
    if (scenario === "reinstall-present") {
      check(el("r-ext-row").hidden && next.textContent === "完成", "an already enabled extension does not need reinstalling");
      next.click();
      await wait(() => invoked("close_app").length === 1);
      check(el("p-ext").hidden, "a same-version reinstall with a current extension should finish directly");
      return;
    }
    if (scenario === "reinstall-older" || scenario === "reinstall-older-folder") {
      check(el("r-ext-title").textContent === "检测到旧版浏览器扩展" && next.textContent === "下一步：更新扩展",
        "same app version must never skip a detected older browser build");
      check(el("r-ext-update").textContent.includes("Edge 0.2.50"), "show the public version of the older extension");
      next.click();
      await wait(() => !el("p-ext").hidden);
      check(el("e-title").textContent === "更新浏览器扩展" && el("e-address").value === "edge://extensions/",
        "open the outdated browser even if the other browser is already current");
      const replace = scenario === "reinstall-older-folder";
      check(replace ? !el("e-folder").hidden && el("e-step-two").textContent.includes("移除旧")
        : el("e-folder").hidden && el("e-step-two").textContent.includes("重新加载"),
        "an outdated external directory must use the new folder; the bundled directory can reload");
      return;
    }
    if (scenario === "reinstall-check-failed") {
      check(!el("r-ext-row").hidden && el("r-ext-title").textContent === "未能检查浏览器扩展",
        "an unreadable inventory should offer help without claiming the extension is absent");
      check(next.textContent === "下一步：查看扩展", "browser check failure must remain actionable");
      return;
    }
  }
  check(!el("r-ext-row").hidden && el("r-ext").checked, "the extension reminder must be visible and selected");
  checkVisible("r-ext-row");
  const hasExtension = ["edge-added", "edge-open", "edge-clipboard-busy", "upgrade"].includes(scenario);
  if (scenario !== "missing-folder") {
    await wait(() => el("r-ext-title").textContent === (hasExtension ? "检测到已添加浏览器扩展" : "完整下载功能需要浏览器扩展"));
    check(next.textContent === (hasExtension ? "下一步：管理扩展" : "下一步：安装扩展"), "result action must reflect actual browser detection");
  }
  el("r-ext").click();
  check(next.textContent === "完成", "skipping the guide must be possible");
  if (scenario === "skip") {
    next.click();
    await wait(() => invoked("close_app").length === 1);
    check(el("p-ext").hidden && invoked("launch").length === 1 && !invoked("open_ext_page").length, "skipping must finish normally without opening the extension guide or browser");
    return;
  }
  el("r-ext").click();
  next.click();
  await wait(() => !el("p-ext").hidden);
  checkPrimaryText(el("e-foot").lastElementChild);
  const guide = el("p-ext");
  const stepRows = [...guide.querySelectorAll(".steps > li")];
  const columns = stepRows.map(row => row.querySelector(".step-body").getBoundingClientRect().left);
  check(guide.getBoundingClientRect().width <= 550 && invoked("fit_window").some(call => call.extensionGuide),
    "only the extension guide requests the compact width");
  check(stepRows.map(row => row.querySelector(".step-number").textContent).join("") === "1234" &&
    Math.max(...columns) - Math.min(...columns) < 1, "step numbers and text form two coherent columns");
  const addr = el("e-address").getBoundingClientRect();
  check(el("e-step-two").getBoundingClientRect().top - addr.bottom >= 10,
    "the address row leaves clear spacing before step 2");
  check(el("p-ext").querySelector(".pin-guide-title").textContent === "固定到扩展栏（推荐）", "pinning is recommended, not required");
  const keys = [...el("p-ext").querySelectorAll(".steps > li:first-child .step-body > b, .pin-guide-title > b")];
  check(keys.map(key => key.textContent).join("|") === "扩展管理页|固定" &&
    keys.every(key => +getComputedStyle(key).fontWeight > +getComputedStyle(key.parentElement).fontWeight),
    "only the action keywords should be heavier in steps 1 and 4");
  const hint = el("e-foot").firstElementChild;
  check(hint.textContent === "可在 设置 → 浏览器扩展 管理扩展、查看安装指引。", "footer must name management and the setup guide");
  const range = document.createRange();
  range.selectNodeContents(hint);
  const [hintRow] = range.getClientRects();
  check(range.getClientRects().length === 1 && hintRow.right < el("e-foot").lastElementChild.getBoundingClientRect().left,
    "the footer hint stays on one line to the left of 完成");
  check(!invoked("launch").length && !invoked("close_app").length, "the guide must remain open until the user chooses 完成");
  const selectBrowser = key => el("e-browsers").querySelector('[data-browser="' + key + '"]').click();
  if (hasExtension) {
    check(el("e-requirement").hidden && el("e-folder").hidden && el("e-step-two").textContent.includes("重新加载"), "existing browser extension must get reload guidance even after a fresh app installation");
    const step = el("e-step-two");
    const note = el("e-reload-note");
    check(step.querySelector("b").textContent === "重新加载" &&
      el("e-step-three").querySelector("b").textContent === "刷新" &&
      getComputedStyle(note).fontWeight === getComputedStyle(step).fontWeight,
      "reload and refresh keywords are emphasized without bolding the whole line");
    check(note.textContent.includes("先开左下角 开发人员模式"), "existing Edge guide must name and locate the toggle");
    const developer=note.querySelector("b");
    check(developer?.textContent === "开发人员模式" && +getComputedStyle(developer).fontWeight > +getComputedStyle(note).fontWeight
      && !/[「」]/.test(step.textContent), "developer mode is emphasized and brackets are absent");
    const noteRow = note.getBoundingClientRect();
    const lineHeight = parseFloat(getComputedStyle(step).lineHeight);
    check(noteRow.height <= lineHeight + 1 && noteRow.top >= step.querySelector("b").getBoundingClientRect().bottom
      && Math.abs(noteRow.left - step.getBoundingClientRect().left) < 1,
      "the notes must start aligned on the next line and must not wrap");
    check(el("e-address").value === "edge://extensions/" && el("e-open").textContent === "打开 Edge 扩展页", "detected browser must be selected with its own actions");
    check(el("e-browsers").querySelector('[data-browser="edge"]').textContent.includes("已添加"), "browser selector must mark the detected extension");
    window.testData.failClipboard = scenario === "edge-clipboard-busy";
    const open = el("e-open");
    const originalWidth = open.getBoundingClientRect().width;
    const originalNextStepTop = el("e-step-two").getBoundingClientRect().top;
    open.click();
    check(open.disabled && open.textContent === "正在打开…" && !el("e-browser-note").textContent, "opening feedback should stay on the button");
    if (scenario === "edge-open") {
      await wait(() => open.textContent === "已打开Edge扩展页");
      check(open.classList.contains("opened") && getComputedStyle(open).color === "rgb(28, 113, 52)", "positive browser confirmation must display a green button");
      check(!open.disabled && open.getBoundingClientRect().width === originalWidth, "success keeps the action clickable and the row stable");
      check(getComputedStyle(el("e-browser-note")).display === "none" && el("e-step-two").getBoundingClientRect().top === originalNextStepTop, "confirmed success must not add a status line or move the next step");
      check(!clipboard.length, "successful opening must not change the clipboard");
    } else if (scenario === "edge-clipboard-busy") {
      await wait(() => document.activeElement === el("e-address"));
      check(!clipboard.length && el("e-browser-note").textContent.includes("Ctrl+C"), "a failed native copy must leave an explicit manual copy fallback");
      window.testData.failClipboard = false;
    } else {
      await wait(() => el("e-browser-note").textContent.startsWith("已复制。"));
      check(!el("e-browser-note").textContent.includes("已打开"), "a failed or unconfirmed launch must not say the page opened");
      check(clipboard.length === 1 && clipboard[0] === "edge://extensions/", "opening failure must automatically copy the selected browser's precise URL");
    }
    check(invoked("open_ext_page").at(-1).browser === "edge", "automatic opening must target Edge");
    check(el("e-address").getBoundingClientRect().width >= 150, "URL must stay legible");
    if (scenario !== "edge-open") {
      const gap = el("e-browser-note").getBoundingClientRect().top - el("e-address").getBoundingClientRect().bottom;
      check(!el("e-open").classList.contains("opened") && gap >= 0 && gap < 15, "failure feedback must stay next to the URL without showing a green success");
    }
    el("e-copy-address").click();
    await wait(() => el("e-browser-note").textContent.includes("已复制"));
    check(clipboard.at(-1) === "edge://extensions/" && !el("e-folder-note").textContent, "copy must explicitly copy Edge URL with only local feedback");
    window.testData.failClipboard = true;
    el("e-copy-address").click();
    await wait(() => document.activeElement === el("e-address"));
    check(el("e-address").selectionEnd === el("e-address").value.length && el("e-browser-note").textContent.includes("Ctrl+C"), "clipboard denial must select the displayed browser URL");
    window.testData.failClipboard = false;
    selectBrowser("chrome");
    check(!el("e-browser-note").textContent.includes("Edge") && el("e-open").hidden, "first-time Chrome must get independent guidance");
  }
  checkVisible("e-requirement");
  check(el("e-requirement").nextElementSibling.classList.contains("steps"), "the installation requirement must appear before the numbered steps");
  check(el("e-requirement-title").textContent.includes("全部下载功能") && el("e-requirement-title").textContent.includes("请安装扩展"), "the callout must explicitly require the extension for full functionality");
  check(["闪电下载按钮", "浏览器下载接管", "手动添加链接"].every(text => el("e-requirement").textContent.includes(text)), "the callout must explain affected features and the manual alternative");
  check(el("e-step-two").textContent === "在扩展页右上角开启 开发者模式", "Chrome guide must name and locate the toggle");
  check(el("e-step-three").textContent.includes("加载未打包的扩展程序"), "Chrome guide must use its exact button label");
  if (!hasExtension) {
    selectBrowser("edge");
    check(el("e-step-two").textContent === "在扩展页左下角开启 开发人员模式" && el("e-step-three").textContent.includes("加载解压缩的扩展"), "Edge guide must use its exact button label");
    check(el("e-open").hidden && el("e-address").value === "edge://extensions/", "fresh Edge must offer a direct copy instruction rather than falsely promise automatic opening");
    if (scenario !== "missing-folder") {
      const file=el("e-dir").getBoundingClientRect();
      const stepText=el("e-step-three").getBoundingClientRect();
      const actions=[el("e-copy"),el("e-reveal")].map(node=>node.getBoundingClientRect());
      check(!el("e-folder").hidden && !el("e-folder").querySelector("label") && file.left===stepText.left
        && file.top-stepText.bottom<13 && actions.every(action=>action.top===file.top && action.height===file.height),
        "fresh Edge has no duplicate folder heading and its two actions share the path row");
    }
    const pinGuide=el("e-step-pin").querySelector(".pin-guide");
    const pinIcons=()=>[...pinGuide.querySelectorAll("use")].map(node=>node.getAttribute("href")).join();
    const guideLogo=pinGuide.querySelector("img");
    await wait(() => guideLogo.complete);
    const pinTitle=el("e-step-pin").querySelector(".pin-guide-title");
    const pinRow=pinGuide.getBoundingClientRect();
    const pinHeading=pinTitle.getBoundingClientRect();
    check(pinRow.top>=pinHeading.bottom-1 && Math.abs(pinRow.left-pinHeading.left)<=1, "the pin steps start on a new line aligned with the title");
    const pinCenters=[...pinGuide.children].map(child=>{
      const rect=child.getBoundingClientRect();
      return rect.top+rect.height/2;
    });
    check(Math.max(...pinCenters)-Math.min(...pinCenters)<=1 && pinGuide.scrollWidth<=pinGuide.clientWidth, "the three pin instructions fit on one line at installer width");
    check(pinIcons()==="#i-ext,#i-pin-next,#i-pin-next,#i-pin" &&
      guideLogo.getAttribute("src")===el("p-ext").querySelector(".brand img").getAttribute("src") &&
      guideLogo.naturalWidth>0, "Edge guide uses the extension icon, standard logo and pin");
    selectBrowser("chrome");
    check(pinIcons()==="#i-ext,#i-pin-next,#i-pin-next,#i-pin", "Chrome shares the same pin guide");
  }
  if (scenario === "missing-folder") {
    check(el("e-folder").hidden && el("e-note").textContent.includes("程序设置安装"), "a missing extension directory must explain how to install later");
    checkVisible("e-foot");
    el("e-foot").lastElementChild.click();
    await wait(() => invoked("close_app").length === 1);
    return;
  }
  check(!el("e-folder").hidden && el("e-dir").value === extensionDir, "first-time setup must display the exact extension path");
  checkVisible("e-copy");
  checkVisible("e-reveal");
  const dirRect = el("e-dir").getBoundingClientRect();
  const addressRect = el("e-address").getBoundingClientRect();
  const thirdStep = el("e-step-three").getBoundingClientRect();
  const copyRect = el("e-copy").getBoundingClientRect();
  const revealRect = el("e-reveal").getBoundingClientRect();
  check(!el("e-folder").querySelector("label") && el("e-dir").getAttribute("aria-label")==="扩展文件夹",
    "folder path has an accessible name with no duplicate visible heading");
  check(dirRect.left === addressRect.left && dirRect.left === thirdStep.left &&
    dirRect.top - thirdStep.bottom < 13, "path actions follow directly below the instruction without a duplicate row");
  check(dirRect.top === copyRect.top && dirRect.top === revealRect.top && dirRect.height === copyRect.height && dirRect.height === revealRect.height, "path field and both actions share top and bottom edges");
  check(revealRect.right === el("e-copy-address").getBoundingClientRect().right, "the two action rows have the same right edge");
  el("e-copy").click();
  await wait(() => el("e-folder-note").textContent.includes("已复制"));
  check(clipboard.at(-1) === extensionDir, "copy must preserve spaces, Chinese and Windows separators exactly");
  window.testData.failClipboard = true;
  el("e-copy").click();
  await wait(() => document.activeElement === el("e-dir"));
  check(el("e-dir").selectionEnd === extensionDir.length && el("e-folder-note").textContent.includes("Ctrl+C"), "clipboard denial must select a manually copyable path");
  window.testData.failClipboard = false;
  el("e-reveal").click();
  check(invoked("reveal_ext").at(-1).dir === extensionDir, "locate must use the same extension folder");
  el("e-copy-address").click();
  await wait(() => clipboard.at(-1) === "chrome://extensions/");
  checkVisible("e-foot");
  el("e-foot").lastElementChild.click();
  await wait(() => invoked("close_app").length === 1);
  check(invoked("launch").length === 1, "completion can still open the installed app");
}

function mockNative(scenario) {
  const upgrade = scenario === "upgrade";
  const reinstall = scenario.startsWith("reinstall-");
  const portable = scenario.startsWith("portable-");
  const userDir = String.raw`C:\Users\Fixture User\AppData\Local\Programs\闪电全能下载`;
  const machineDir = String.raw`C:\Program Files\闪电全能下载`;
  const extensionDir = userDir + "\\BrowserExtension";
  const data = window.testData = { userDir, machineDir, extensionDir, calls: [], clipboard: [] };
  Object.defineProperty(navigator, "clipboard", {
    value: { async writeText(text) {
      if (data.failClipboard) throw new Error("mock clipboard denied");
      data.clipboard.push(text);
    } },
  });
  window.__TAURI__ = {
    event: { listen() {} },
    core: { async invoke(command, payload) {
      data.calls.push([command, payload]);
      switch (command) {
        case "setup_info": if (portable || scenario === "installed-uninstall") return {
          mode: scenario === "portable-tools-error" ? "portable-tools" :
            ["portable-tools", "portable-shortcuts"].includes(scenario) ? scenario : "uninstall", portable, hasData: scenario !== "portable-no-data", dir: portable ? String.raw`D:\便携 空格\闪电` : userDir,
        }; return {
          mode: "install", version: "2", versionCmp: reinstall ? "same" : "upgrade", sizeMb: 64,
          machine: false, userDir, machineDir, dir: userDir, installedVersion: reinstall ? "2" : upgrade ? "1" : null,
        };
        case "fit_window": return;
        case "normalize_dir": return payload.dir;
        case "running_in": return [];
        case "needs_admin": return payload.machine;
        case "elevate_install": throw "cancelled";
        case "pick_dir": return userDir;
        case "install": return { exe: userDir + "\\fixture.exe", extensionChanged: !reinstall, extensionFrom: reinstall ? "2" : upgrade ? "1" : null, extensionTo: "2" };
        case "create_portable_shortcuts":
          if (scenario === "portable-tools-error") throw "快捷方式被其它程序占用";
          return;
        case "uninstall":
          if (scenario === "portable-clear" && data.calls.filter(([name]) => name === "uninstall").length === 1) return null;
          return { left: 0, dir: userDir };
        case "ext_info":
          if (reinstall) await new Promise(resolve => setTimeout(resolve, 45));
          if (["missing-folder", "reinstall-check-failed"].includes(scenario)) throw new Error("fixture extension info unavailable");
          return { dir: extensionDir, browsers: [
            { key: "chrome", name: "Chrome", hasExtension: scenario.startsWith("reinstall-older"), versionStatus: "current" },
            { key: "edge", name: "Edge", hasExtension: ["edge-added", "edge-open", "edge-clipboard-busy", "upgrade", "reinstall-present"].includes(scenario) || scenario.startsWith("reinstall-older"),
              versionStatus: scenario.startsWith("reinstall-older") ? "older" : "current", versionLabel: "0.2.50", replaceFolder: scenario === "reinstall-older-folder" },
          ] };
        case "open_ext_page":
          await new Promise(resolve => setTimeout(resolve, 50));
          if (scenario === "edge-added") throw new Error("mock browser bridge did not reply");
          return scenario === "edge-open";
        case "copy_ext_address":
          if (data.failClipboard) throw new Error("mock native clipboard busy");
          data.clipboard.push(payload.browser + "://extensions/");
          return;
        case "reveal_ext": case "launch": case "close_app": case "reveal_portable_folder": return;
        default: throw new Error("Unexpected native command " + command);
      }
    } },
  };
}

const tempParent = fs.realpathSync(os.tmpdir());
const temp = fs.mkdtempSync(path.join(tempParent, "shandian-installer-ui-"));
try {
  const html = original
    .replace(/src="logo\.svg"/g, `src="data:image/svg+xml;base64,${fs.readFileSync(path.join(ui, "logo.svg")).toString("base64")}"`)
    .replace(/<script src="(?:legal|window-frame)\.js"><\/script>/g, "");
  for (const scenario of ["fresh", "upgrade", "reinstall-removed", "reinstall-present", "reinstall-older", "reinstall-older-folder", "reinstall-check-failed", "edge-added", "edge-open", "edge-clipboard-busy", "skip", "missing-folder", "portable-default", "portable-clear", "portable-no-data", "portable-tools", "portable-shortcuts", "portable-tools-error", "installed-uninstall"]) {
    const file = path.join(temp, `installer-${scenario}.html`);
    fs.writeFileSync(file, html
      .replace("<body ", `<script>(${mockNative})(${JSON.stringify(scenario)});</script><body `)
      .replace("</body>", `<script>(${testInstaller})(${JSON.stringify(scenario)}).then(
        () => document.body.setAttribute("data-fixture", "passed"),
        e => document.body.setAttribute("data-fixture", e.message));</script></body>`));
    const result = spawnSync(browser, [
      "--headless", "--disable-gpu", "--disable-background-networking", "--no-first-run",
      `--user-data-dir=${path.join(temp, "profile")}`, "--window-size=600,900",
      "--virtual-time-budget=3500", "--dump-dom", require("node:url").pathToFileURL(file).href,
    ], { encoding: "utf8", maxBuffer: 2 * 1024 * 1024, timeout: 20000, windowsHide: true });
    assert.ifError(result.error);
    assert.equal(result.status, 0, result.stderr);
    assert.match(result.stdout.match(/<body[^>]+>/)?.[0] || "", /data-fixture="passed"/);
    console.log(`Installer ${scenario} UI passed in mocked Chromium`);
  }
} finally {
  // Only remove the isolated random directory allocated above, never a browser profile or repo path.
  if (path.dirname(fs.realpathSync(temp)) === tempParent && path.basename(temp).startsWith("shandian-installer-ui-")) {
    fs.rmSync(temp, { recursive: true, force: true, maxRetries: 3, retryDelay: 100 });
  }
}
