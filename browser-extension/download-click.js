// 只记录用户实际激活的链接。网页脚本模拟点击、自动跳转和 iframe 下载没有这个记录。
function rememberDownloadClick(event) {
  if (!event.isTrusted || (event.type === "click" ? event.button !== 0 : event.button !== 1)) return;
  const link = event.composedPath().find(node => node instanceof HTMLAnchorElement && node.hasAttribute("href"));
  if (!link || !/^https?:/i.test(link.href)) return;
  chrome.runtime.sendMessage({ type: "downloadLinkClick", url: link.href, time: Date.now() }).catch(() => {});
}

document.addEventListener("click", rememberDownloadClick, true);
document.addEventListener("auxclick", rememberDownloadClick, true);
