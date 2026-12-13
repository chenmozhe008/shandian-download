// Bounded media groups. Never normalize semantic URL parameters such as id, file or language.
const MEDIA_GROUP_LIMIT = 100;
const MEDIA_VARIANT_LIMIT = 8;
function mediaIdentity(item, group = false) {
  try {
    const u = new URL(item.url);
    u.hash = "";
    for (const key of [...u.searchParams.keys()]) {
      if (/^(?:sig(?:nature)?|token|auth_key|expires|x-amz-(?:signature|date|expires|security-token)|x-goog-(?:signature|date|expires))$/i.test(key)) {
        u.searchParams.delete(key);
      }
      if (group && item.kind === "视频" && /^(res(?:olution)?|height|quality)$/i.test(key) &&
          /^(?:\d{3,4}p?|sd|hd|fhd|uhd|4k)$/i.test(u.searchParams.get(key) || "")) u.searchParams.delete(key);
    }
    u.searchParams.sort();
    if (group && item.kind === "视频") {
      u.pathname = u.pathname.replace(/[-_.](?:[1-9]\d{2,3}p|4k)(?=\.(?:m3u8|mpd|mp4|webm|m4v|mov)$)/i, "");
    }
    return item.kind + ":" + u.href;
  } catch (_) { return item.kind + ":" + item.url; }
}
function mergeMediaGroups(items, alreadyTruncated = false) {
  const groups = new Map(), playerKeys = new Map();
  let truncated = alreadyTruncated;
  for (const entry of items) {
    if (!entry?.url) continue;
    const mediaKey = mediaIdentity(entry, true);
    const key = (entry.playerKey && playerKeys.get(entry.playerKey)) || mediaKey;
    if (entry.playerKey && entry.kind !== "字幕") playerKeys.set(entry.playerKey, key);
    const existing = groups.get(key);
    if (!existing && groups.size >= MEDIA_GROUP_LIMIT) { truncated = true; continue; }
    const alternatives = Array.isArray(entry.variants) ? entry.variants : [];
    const { variants, variantCount, playerKey, ...primary } = entry;
    const group = existing || { ...primary, variants: [] };
    for (const candidate of existing ? [primary, ...alternatives] : alternatives) {
      if (group.variants.length >= MEDIA_VARIANT_LIMIT) break;
      if (!candidate?.url) continue;
      const { variants: unused, playerKey: ignored, ...item } = candidate;
      const id = mediaIdentity(item);
      if (id === mediaIdentity(group) || group.variants.some(v => mediaIdentity(v) === id)) continue;
      group.variants.push(item);
    }
    groups.set(key, group);
  }
  return { items: [...groups.values()].map(g => ({ ...g, variantCount: g.variants.length })), truncated };
}
