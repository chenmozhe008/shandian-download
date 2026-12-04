(() => {
  const bridge = "http://127.0.0.1:6800/wechat-channel";
  if (window.top !== window || location.href.split("#")[0] !== bridge) return;
  const ticket = location.hash.slice(1);
  history.replaceState(null, "", location.pathname);
  const status = document.getElementById("channel-status");
  const button = document.getElementById("channel-retry");
  if (!status || !button) return;
  if (!/^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i.test(ticket)) {
    status.textContent = T("请求已过期，请回到闪电重新点击下载。");
    return;
  }
  async function download() {
    status.textContent = T("正在通过腾讯元宝解析视频号…");
    button.disabled = true;
    let result;
    try { result = await chrome.runtime.sendMessage({ type: "startWeChatHandoff", ticket }); }
    catch (_) {}
    status.textContent = result?.ok ? T("已交给闪电全能下载，请在应用中查看进度。") :
      result?.login ? T("请登录腾讯元宝，然后继续下载这个视频。") :
      result?.retry ? T("腾讯元宝暂时未能解析此视频，可继续下载重试。") :
      T("请求已过期，请回到闪电重新点击下载。");
    button.hidden = !result?.retry;
    button.disabled = !result?.retry;
  }
  button.textContent = T("继续下载视频号");
  button.addEventListener("click", event => { if (event.isTrusted) void download(); });
  void download();
})();
