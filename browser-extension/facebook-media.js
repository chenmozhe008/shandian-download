// Shared by the worker, popup, and the video overlay. Self-contained so the
// worker can also run the same probe in the active tab's isolated world.
function facebookVideoSelection(page, doc = null, hovered = null) {
  const parse = (raw, base) => {
    try {
      const u = new URL(raw, base);
      if (!["http:", "https:"].includes(u.protocol) || u.username || u.password || u.port) return null;
      return u;
    } catch (_) { return null; }
  };
  const face = (h) => h === "facebook.com" || h.endsWith(".facebook.com");
  const permalink = (raw, base) => {
    const u = parse(raw, base);
    if (!u) return null;
    if (u.hostname === "fb.watch" && /^\/[a-z0-9_-]{3,64}\/?$/i.test(u.pathname)) return "https://fb.watch" + u.pathname.replace(/\/$/, "") + "/";
    if (!face(u.hostname)) return null;
    const stem = "https://www.facebook.com";
    const p = u.pathname;
    const id = /^\d{1,24}$/;
    if (/^\/(?:watch|video\.php)\/?$/i.test(p) && id.test(u.searchParams.get("v") || "")) return stem + "/watch/?v=" + u.searchParams.get("v");
    const reel = /^\/(?:[a-z0-9_.-]+\/)?reels?\/(\d{1,24})\/?$/i.exec(p);
    if (reel) return stem + "/reel/" + reel[1] + "/";
    const video = /^\/(?:[a-z0-9_.-]+\/)?videos\/(\d{1,24})\/?$/i.exec(p);
    if (video) return stem + "/watch/?v=" + video[1];
    const share = /^\/share\/(v|r)\/([a-z0-9_-]{3,64})\/?$/i.exec(p);
    if (share) return stem + "/share/" + share[1].toLowerCase() + "/" + share[2] + "/";
    return null;
  };
  if (doc === "active-document") {
    doc = document;
    // Do not accept a stale URL after a single-page navigation.
    page = doc.location.href;
  }
  const current = parse(page);
  if (!current || !(face(current.hostname) || current.hostname === "fb.watch")) return { facebook: false, url: null };
  const readable = (raw, width) => {
    if (typeof raw !== "string") return "";
    const text = raw.slice(0, 1000)
      .replace(/https?:\/\/[^\s，。]+/gi, " ") // never use a link, CDN token or raw filename as a title
      .replace(/[\u0000-\u001f\u007f\u200b-\u200f\u202a-\u202e]/g, " ")
      .replace(/\s+/g, " ").trim();
    if (!text || /^(?:Facebook(?: Watch| Reels?)?|Video|Reels?|视频|影片|短片|播放视频|Watch Video|Play Video|更多|查看更多)$/i.test(text) ||
        /(?:[?&](?:oh|oe|_nc_[a-z_]+|sig|token|bytestart|byteend)=|%[0-9a-f]{2}|\.(?:mp4|m4v|m4s|mpd|webm|aac)(?:\s|$)|\b[0-9a-f]{16,}\b|\b[A-Za-z0-9_-]{28,}\b)/i.test(text) ||
        /^(?:\d{1,3}\s*(?:小时前|分钟前|天前|hrs?\.?|hours? ago|days? ago)|Yesterday|昨天|Sponsor(?:ed)?|赞助内容)$/i.test(text) ||
        /^(?:\(\d+\+?\)\s*)?Facebook(?: Watch| Reels?| Videos?)?$/i.test(text) || !/\p{L}/u.test(text)) return "";
    return Array.from(text).slice(0, width).join("");
  };
  const detail = permalink(current.href);
  if (detail) {
    const title = readable(doc?.querySelector?.('meta[property="og:title"]')?.content || doc?.title, 80);
    return { facebook: true, url: detail, title, author: "" };
  }
  if (!doc) return { facebook: true, url: null, reason: "noPlayer" };

  const cardSelector = 'article,[role="article"],[data-pagelet^="FeedUnit"]';
  const visiblePlayer = (v, explicit = false) => {
    if (!v?.isConnected || (!explicit && v.ended) || !v.getBoundingClientRect) return false;
    const rect = v.getBoundingClientRect();
    const win = doc.defaultView || { innerWidth: Infinity, innerHeight: Infinity };
    const w = Math.min(rect.right, win.innerWidth) - Math.max(rect.left, 0);
    const h = Math.min(rect.bottom, win.innerHeight) - Math.max(rect.top, 0);
    return w >= 180 && h >= 140 && w >= rect.width * 0.45 && h >= rect.height * 0.45;
  };
  const visible = hovered
    ? (visiblePlayer(hovered, true) ? [hovered] : [])
    : Array.from(doc.querySelectorAll("video")).filter(v => visiblePlayer(v));
  const playing = hovered ? visible : visible.filter(v => !v.paused && v.currentTime > 0);
  // A single visible paused post can already have its own permalink. Multiple
  // paused videos are ambiguous, so don't silently pick one after a user click.
  const selected = playing.length ? playing : visible.length === 1 ? visible : [];
  if (selected.length !== 1) return { facebook: true, url: null, reason: visible.length > 1 ? "ambiguous" : "noPlayer" };
  const player = selected[0];
  const card = player.closest(cardSelector);
  const sponsor = '[aria-label="Sponsored"],[aria-label="赞助内容"],[aria-label="贊助內容"]';
  if (!card || card.closest(sponsor) || card.querySelector?.(sponsor)) return { facebook: true, url: null, reason: "missingLink" };
  const postBody = '[data-ad-preview="message"],[data-ad-comet-preview="message"],[data-testid="post_message"]';
  const samePost = (node) => node.closest?.(cardSelector) === card && !node.closest?.('[role="comment"],' + sponsor);
  const postText = Array.from(card.querySelectorAll(postBody)).find(samePost);
  const authorNode = Array.from(card.querySelectorAll('[data-testid="post_author"] a,header h2 a,header h3 a,h2 a,h3 a,h4 a'))
    .find(node => samePost(node) && !permalink(node.href, page) && readable(node.textContent, 40));
  const title = readable(postText?.textContent, 80) || readable(player.getAttribute?.("aria-label"), 80);
  const author = readable(authorNode?.textContent, 40);
  const result = (url, reason) => url ? { facebook: true, url, title, author } : { facebook: true, url: null, reason };

  // A URL around the exact video has the strongest association. Otherwise only
  // its own article, never the whole feed or a nested comment/other article.
  const enclosingAnchor = player.closest("a[href]");
  const explicit = enclosingAnchor && card.contains(enclosingAnchor) && permalink(enclosingAnchor.href, page);
  if (explicit) return result(explicit);
  const cardPlayers = Array.from(card.querySelectorAll("video")).filter(v => v.closest(cardSelector) === card);
  if (cardPlayers.length !== 1) return result(null, "ambiguous");
  const body = '[role="comment"],[data-ad-preview="message"],[data-ad-comet-preview="message"],[data-testid="post_message"]';
  const timestampRegion = 'header,[role="heading"],[data-testid="post_timestamp"],[data-testid="story-subtitle"]';
  const relative = value => {
    const text = value.replace(/[\s\u200b-\u200f\u202a-\u202e]+/g, " ").trim().slice(0, 130);
    if (!text) return false;
    // Facebook may render "8小时，8小时前" as plain spans rather than <time>.
    // Require an entire relative timestamp, not a substring of post text.
    const parts = text.split(/[，,]/).map(x => x.trim());
    const relativeTime = /^(?:刚刚|剛剛|昨天|\d{1,3}\s*(?:秒(?:钟|鐘)?|分钟|分鐘|小[时時]|天|周|週|星期|个?月|個月|年)\s*(?:前)?|just now|yesterday|\d{1,3}\s*(?:s|mins?|m|hrs?|hours?|h|days?|d|weeks?|w|months?|years?|y)\s*(?:ago)?)$/i;
    if (parts.length === 1 && /^(\d{1,3})\s*(秒|分钟|分鐘|小[时時]|天|周|週|星期|个?月|個月|年)\s*\1\s*\2\s*前$/.test(text)) return true;
    return parts.length <= 2 && parts.every(x => relativeTime.test(x)) &&
      (parts.length === 1 || (!!parts[0].match(/^\d+/) && parts[0].match(/^\d+/)?.[0] === parts[1].match(/^\d+/)?.[0]));
  };
  const getAccessibleTime = link => {
    const names = [link.getAttribute?.("aria-label"), link.getAttribute?.("title"), link.textContent];
    const labeled = (link.getAttribute?.("aria-labelledby") || "").trim().split(/\s+/).slice(0, 3);
    for (const id of labeled) {
      if (!id) continue;
      const sibling = doc.getElementById?.(id);
      if (sibling && card.contains(sibling) && !sibling.closest?.(body)) names.push(sibling.textContent);
    }
    return names.some(name => typeof name === "string" && relative(name));
  };
  const choices = new Set();
  for (const link of card.querySelectorAll("a[href]")) {
    if (link.closest(cardSelector) !== card || link.closest(body + ',' + sponsor)) continue;
    const url = permalink(link.href, page);
    if (!url) continue;
    const label = (link.getAttribute?.("aria-label") || "").trim();
    const inPlayer = player.parentElement !== card && player.parentElement?.contains(link) === true;
    const region = link.closest(timestampRegion);
    const beforePlayer = (link.compareDocumentPosition?.(player) & 4) !== 0;
    const linkRect = link.getBoundingClientRect?.();
    const playerRect = player.getBoundingClientRect();
    const nearPlayerHeader = beforePlayer && linkRect && linkRect.width > 0 && linkRect.height > 0 &&
      linkRect.bottom <= playerRect.top + 12 && linkRect.bottom >= playerRect.top - 420 &&
      linkRect.right > playerRect.left && linkRect.left < playerRect.right;
    const isTimeLink = Boolean(link.querySelector?.("time,abbr[data-utime]")) ||
      ((Boolean(region && card.contains(region)) || nearPlayerHeader) && getAccessibleTime(link));
    const isVideoControl = /^(?:play|watch) (?:(?:the|this|full) )?video$|^(?:观看|播放)(?:此|该|完整)?视频$/i.test(label);
    if (!inPlayer && !isTimeLink && !isVideoControl) continue;
    choices.add(url);
    if (choices.size > 1) return result(null, "ambiguous");
  }
  return result([...choices][0], "missingLink");
}

function facebookSelectedName({ title = "", author = "" } = {}, videoLabel = "Facebook 视频") {
  const check = (value, max) => {
    if (typeof value !== "string") return "";
    const text = value.replace(/[\\/:*?"<>|\x00-\x1f\u007f\u200b-\u200f\u202a-\u202e]/g," ").replace(/\s+/g," ").trim();
    if (!text || /(?:https?:|www\.|\.com\b|fbcdn|[?&]|%[0-9a-f]{2}|\.(?:mp4|m4s|mpd|m4a|aac|webm)\b|\b[0-9a-f]{16,}\b|\b[A-Za-z0-9_-]{28,}\b)/i.test(value) ||
        /^(?:Facebook(?: Watch| Reels?)?|Video|Reels?|视频|影片|短片|播放视频|Watch Video|Play Video|更多|查看更多)$/i.test(text) ||
        /^(?:\(\d+\+?\)\s*)?Facebook(?: Watch| Reels?| Videos?)?$/i.test(text) || !/\p{L}/u.test(text)) return "";
    return Array.from(text).slice(0, max).join("");
  };
  const subject = check(title, 68), person = check(author, 36);
  if (subject) return person && subject !== person ? subject + " - " + person : subject;
  return person ? videoLabel + " - " + person : "";
}
