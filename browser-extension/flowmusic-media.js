// Google Flow Music (flowmusic.app) 会话页只在用户点击试听时才请求对应 .m4a，
// 且音频 URL 文件名为随机 UUID。这里直接从当前会话的歌曲卡片提取全部生成曲目与真实歌名，
// 排除右侧曲库面板，避免数量不全、来源混杂或退化成「Google Flow Music」。
// 此函数由 executeScript 注入，不能引用外部变量。
function collectFlowMusicMedia() {
  let page;
  try { page = new URL(location.href); } catch (_) { return []; }
  if (!/^(?:www\.)?flowmusic\.app$/i.test(page.hostname)) return [];

  const cleanText = (value) => String(value || "")
    .replace(/[\\/:*?"<>|\r\n]/g, " ")
    .replace(/\s+/g, " ")
    .trim()
    .slice(0, 80);

  const extractClipId = (rawHref) => {
    if (!rawHref) return "";
    try {
      const u = new URL(rawHref, page.origin);
      if (!/^(?:www\.)?flowmusic\.app$/i.test(u.hostname)) return "";
      const match = u.pathname.match(/^\/song\/([0-9a-f-]{16,})(?:\/|$)/i);
      return match ? match[1].toLowerCase() : "";
    } catch (_) {
      return "";
    }
  };

  const titleFromRow = (row, anchor) => {
    const anchorTitle = cleanText(anchor?.textContent);
    if (anchorTitle) return anchorTitle;
    const aria = cleanText((row?.getAttribute?.("aria-label") || "").replace(/^Play\s+/i, ""));
    if (aria) return aria;
    return "";
  };

  const allRows = [...document.querySelectorAll('[data-clip-row="true"]')];
  const inLibrary = (el) => !!el.closest?.('[data-library-panel], aside');
  const isSessionPage = /^\/session\//i.test(page.pathname);
  const singleSongId = extractClipId(page.pathname);

  let targetRows = [];
  if (isSessionPage) {
    const mainRows = allRows.filter((el) => !inLibrary(el) && !!el.closest?.("main"));
    const nonLibraryRows = allRows.filter((el) => !inLibrary(el));
    targetRows = mainRows.length ? mainRows : (nonLibraryRows.length ? nonLibraryRows : allRows);
  } else if (singleSongId) {
    const matched = allRows.filter((el) => {
      const a = el.querySelector?.('a[href*="/song/"]');
      return extractClipId(a?.getAttribute?.("href")) === singleSongId;
    });
    targetRows = matched;
  } else {
    targetRows = allRows;
  }

  const seenIds = new Set();
  const rawTracks = [];

  for (const row of targetRows) {
    const anchor = row.querySelector?.('a[href*="/song/"]');
    const clipId = extractClipId(anchor?.getAttribute?.("href"));
    if (!clipId || seenIds.has(clipId)) continue;
    seenIds.add(clipId);
    const title = titleFromRow(row, anchor) || cleanText(document.title) || clipId;
    rawTracks.push({ clipId, title });
    if (rawTracks.length >= 100) break;
  }

  // 单曲详情页可能没有 data-clip-row 卡片，直接从地址栏 UUID + 页面主标题兜底。
  if (!rawTracks.length && singleSongId) {
    const heading = cleanText(document.querySelector?.("main h1, h1")?.textContent)
      || cleanText((document.title || "").replace(/\s*[-|·]\s*Google Flow Music$/i, ""))
      || singleSongId;
    rawTracks.push({ clipId: singleSongId, title: heading });
  }

  if (!rawTracks.length) return [];

  const nameCounts = new Map();
  return rawTracks.map(({ clipId, title }) => {
    const count = (nameCounts.get(title) || 0) + 1;
    nameCounts.set(title, count);
    const displayTitle = count > 1 ? `${title} (${count})` : title;
    return {
      url: `https://media.flowmusic.app/clips/${clipId}.m4a`,
      referrer: page.href,
      kind: "音频",
      label: "音频 · Flow Music",
      ext: "m4a",
      title: displayTitle,
      filename: displayTitle,
      trackTitle: displayTitle,
      source: "flowmusic-track"
    };
  });
}
