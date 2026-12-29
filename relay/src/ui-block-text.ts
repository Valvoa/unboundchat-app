// SPDX-License-Identifier: MIT
/** Preview-only source summaries. Search/copy/export keep their full text.
 * Fence recognition mirrors ui_message_segments.dart; JSON is ordinary code.
 */
const previewBlockTypes = [
  "chart", "table", "compare", "steps", "stats", "choices", "form", "calc",
  "checklist", "faq", "tabs", "recipe", "event", "links", "gallery", "callout",
  "facts", "proscons", "scorecard", "timeline", "place", "places", "dayplan",
  "weather", "news", "quote", "score", "booking", "flight", "contact", "ticker",
  "progress", "tree",
] as const;
const aliases = new Set<string>(previewBlockTypes);
const metadata = new Set(["type", "v", "kind", "tone", "status", "urgency", "id", "url", "image"]);
const object = (v: unknown): Record<string, unknown> =>
  v !== null && typeof v === "object" && !Array.isArray(v) ? v as Record<string, unknown> : {};
const field = (v: unknown): string => typeof v === "string" ? v.trim() : typeof v === "number" ? String(v) : "";
const join = (parts: string[], separator: string): string => parts.filter(Boolean).join(separator);
function firstWords(value: unknown): string {
  // The source-size limit bounds nodes and stack memory; JSON depth must not
  // consume the runtime call stack. Reverse pushes preserve field/array order.
  const pending: unknown[] = [value];
  while (pending.length) {
    const next = pending.pop();
    if (typeof next === "string") {
      const words = next.trim();
      if (words) return words;
      continue;
    }
    const children = Array.isArray(next) ? next : Object.entries(object(next))
      .filter(([key]) => !metadata.has(key)).map(([, child]) => child);
    for (let i = children.length - 1; i >= 0; i--) pending.push(children[i]);
  }
  return "";
}
function blockSummary(source: string, impliedType: string): string {
  if (source.length > 65536) return "";
  let decoded: unknown;
  try { decoded = JSON.parse(source); }
  catch { return ""; } // The caller's visible fallback replaces corrupt cards.
  const map = object(decoded), type = map.type ?? impliedType;
  const f = (key: string) => field(map[key]);
  const from = object(map.from), to = object(map.to);
  const home = object(map.home), away = object(map.away);
  let detail = "", primary = "";
  switch (type) {
    case "news": detail = f("summary"); break;
    case "booking": case "event": detail = f("start"); break;
    case "flight":
      detail = field(from.scheduled) || f("date");
      primary = join([f("number"), join([field(from.code), field(to.code)], " → ")], " ");
      break;
    case "ticker": primary = join([f("symbol"), f("price"), f("currency")], " "); break;
    case "score": primary = join([field(home.name),
      typeof home.score === "number" && typeof away.score === "number"
        ? `${field(home.score)} – ${field(away.score)}` : "vs", field(away.name)], " "); break;
    case "quote": primary = f("text"); detail = f("author"); break;
    case "weather": primary = f("location"); detail = field(object(map.now).condition); break;
  }
  const words = join([primary, detail], " — ");
  return f("title") ? join([f("title"), primary ? words : detail], " — ") : words || firstWords(map);
}

export function uiBlocksToPreviewText(text: string, fallback = ""): string {
  const lines = text.split("\n");
  const prose: string[] = [], blocks: string[] = [];
  let changed = false;
  for (let i = 0; i < lines.length;) {
    const opening = /^ {0,3}(`{3,}|~{3,})(.*)\r?$/.exec(lines[i]!);
    if (!opening) { prose.push(lines[i++]!); continue; }
    const marker = opening[1]!, type = opening[2]!.trim().toLowerCase();
    let end = i + 1;
    for (; end < lines.length; end++) {
      const close = /^ {0,3}(`{3,}|~{3,})[ \t]*\r?$/.exec(lines[end]!);
      if (close && close[1]![0] === marker[0] && close[1]!.length >= marker.length) break;
    }
    const source = lines.slice(i + 1, end).join("\n");
    const recognized = type === "ui" || aliases.has(type) &&
      (source.trimStart().startsWith("{") || end === lines.length && source.trim() === "");
    if (recognized) {
      changed = true;
      if (end < lines.length) {
        const summary = blockSummary(source, type);
        if (summary) blocks.push(summary);
      }
    } else {
      // Consume ordinary code whole, so nested examples stay shielded.
      prose.push(...lines.slice(i, Math.min(end + 1, lines.length)));
    }
    i = end + 1;
  }
  if (!changed) return text;
  return prose.join("\n").trim() || blocks.join(" · ") || fallback;
}

/** Same bounded Markdown cleanup as hermes_notification_preview.dart. */
export function visiblePreviewText(text: string, markdown: boolean): string {
  text = [...text].slice(0, 1024).join("");
  if (markdown) text = text
    .replace(/!?\[([^\]]*)\]\([^)]*\)/g, "$1")
    .replace(/^\s{0,3}(?:#{1,6}\s+|>\s?|[-+*]\s+)/gm, "")
    .replace(/^```[^\n]*$/gm, "")
    .replace(/(\*\*|__|~~|`|\*)(.+?)\1/g, "$2")
    .replace(/(^|\W)_([^_]+)_(?=\W|$)/g, "$1$2");
  return text.replace(/\s+/g, " ").trim();
}
