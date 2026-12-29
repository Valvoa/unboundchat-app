// SPDX-License-Identifier: MIT
import { parseCronDelivery } from "./cron-delivery";
import { stripMessageButtons } from "./message-buttons";

/** Mirrors lib/features/chat/domain/hermes_tool_activity.dart.
 * Consume the whole message; uncertain text must still wake the owner.
 */
export type NotifyClass = "final" | "needs_input" | "silent";

export function classifyOutboundNotification(action: Record<string, unknown>): NotifyClass {
  if (action.op === "prompt") return "needs_input";
  if (action.op === "react" || action.op === "edit") return "silent";
  const metadata = action.metadata as Record<string, unknown> | undefined;
  if (metadata?.notify === false) return "silent";
  if (action.op === "send_media") return "final";
  return typeof action.content === "string" && stockAnswerText(action.content) === null
    ? "silent" : "final";
}

const literals = new Set([
  "✅ Approved once", "✅ Approved for session", "✅ Approved permanently",
  "🔒 Always approve", "Resolved", "❌ Denied", "❌ Cancelled",
  "⌛ Approval expired — no command was waiting.",
  "⌛ That prompt is no longer waiting for an answer. Send your reply as a normal message.",
  "✏️ Type your answer:",
]);
const prefixes = ["⏳ Working — ", "⚠️ No activity for ", "⛔ /"];

export function isStockLifecycleAck(content: string): boolean {
  const text = content.trim();
  // No prompt option labels are available here. An arbitrary ✅ answer is final.
  return !text.includes("\n") && (literals.has(text) || prefixes.some(
    (prefix) => text.startsWith(prefix) && text.length > prefix.length,
  ));
}

const verbs = new Set([
  "Searching the web", "Reading", "Browsing", "Clicking", "Typing", "Writing",
  "Editing", "Searching files", "Running", "Running code", "Generating image",
  "Generating video", "Generating speech", "Looking at the image",
  "Searching past sessions", "Reading skill", "Listing skills", "Updating skill",
  "Delegating", "Scheduling", "Asking", "Updating memory", "Updating tasks",
]);

function glyphLength(line: string): number {
  if (line.startsWith("video")) return 5;
  if (!line || line.charCodeAt(0) < 0x80 || !/^\p{S}/u.test(line)) return 0;
  let end = String.fromCodePoint(line.codePointAt(0)!).length;
  while (end < line.length) {
    const rune = line.codePointAt(end)!;
    if (rune === 0xfe0e || rune === 0xfe0f || rune === 0x20e3 ||
        rune >= 0x1f3fb && rune <= 0x1f3ff) {
      end += String.fromCodePoint(rune).length;
    } else if (rune === 0x200d && end + 1 < line.length) {
      end += 1 + String.fromCodePoint(line.codePointAt(end + 1)!).length;
    } else break;
  }
  return end;
}

function withoutDedup(line: string): string {
  const match = / \(×([0-9]+)\)$/.exec(line);
  return match !== null && Number(match[1]) >= 2
    ? line.slice(0, match.index) : line;
}

function header(raw: string): { hasSpec: boolean; hasKeys: boolean; strong: boolean } | null {
  const line = withoutDedup(raw);
  const end = glyphLength(line);
  if (end === 0 || line[end] !== " ") return null;
  const rest = line.slice(end + 1);
  const name = /^(?:mcp__[A-Za-z0-9_]{1,120}|[a-z][a-z0-9_]{0,63})/.exec(rest);
  if (name !== null) {
    const spec = rest.slice(name[0].length);
    if (spec === "") return { hasSpec: false, hasKeys: false, strong: false };
    const keys = /^\(\[([^\]]*)\]\)$/.exec(spec);
    if (keys !== null) return {
      hasSpec: true, strong: true, hasKeys: /'[^']*'|"[^"]*"/.test(keys[1]!),
    };
    if (spec === "()" || spec === "..." || /^: ".*"$/.test(spec)) {
      return { hasSpec: true, hasKeys: false, strong: spec === "()" };
    }
    return null;
  }
  if (verbs.has(rest) || ["Searching the web for ", "Searching files for "].some(
    (prefix) => rest.startsWith(prefix) && rest.length > prefix.length,
  )) return { hasSpec: true, hasKeys: false, strong: false };
  return null;
}

const isFence = (line: string) => line.trim() === "```";

type Piece = { lines: string[]; step: boolean; strong: boolean };

// Mirrors parseHermesToolActivity's mixed-message rule: only argument lists,
// () and terminal fences are strong when real prose is present.
function toolPieces(content: string): Piece[] {
  const lines = content.trim().split("\n"), pieces: Piece[] = [];
  const leadingTerminal = lines[0]?.trimStart().startsWith("```") &&
    lines.some(line => header(line)?.strong);
  let terminal = false;
  function addText(part: string[]) {
    const last = pieces.at(-1);
    if (last && !last.step) last.lines.push(...part);
    else pieces.push({ lines: part, step: false, strong: false });
    terminal = false;
  }
  function fenceEnd(open: number): number {
    let end = open + 1;
    while (end < lines.length && !isFence(withoutDedup(lines[end]!))) end++;
    return Math.min(end + 1, lines.length);
  }
  for (let i = 0; i < lines.length;) {
    const line = lines[i]!;
    if (!line.trim()) {
      if (pieces.at(-1)?.step === false) pieces.at(-1)!.lines.push(line);
      i++; continue;
    }
    if (isFence(line) && (terminal || pieces.length === 0 && leadingTerminal)) {
      const end = fenceEnd(i);
      pieces.push({ lines: lines.slice(i, end), step: true, strong: true });
      terminal = true; i = end; continue;
    }
    if (line.trimStart().startsWith("```")) {
      const end = fenceEnd(i);
      addText(lines.slice(i, end)); i = end; continue;
    }
    const parsed = header(line), next = lines[i + 1];
    if (!parsed) { addText([line]); i++; continue; }
    if (next !== undefined && isFence(next)) {
      const end = fenceEnd(i + 1);
      pieces.push({ lines: lines.slice(i, end), step: true, strong: true });
      terminal = true; i = end; continue;
    }
    if (!parsed.hasSpec) { addText([line]); i++; continue; }
    const end = parsed.hasKeys && next !== undefined && /^[{[]/.test(next.trimStart()) ? i + 2 : i + 1;
    pieces.push({ lines: lines.slice(i, end), step: true, strong: parsed.strong });
    terminal = false; i = end;
  }
  return pieces;
}

function toolProse(content: string): string {
  const pieces = toolPieces(content), mixed = pieces.some(piece => !piece.step);
  const isStep = (piece: Piece) => piece.step && (!mixed || piece.strong);
  // Dart returns null when no step survives; its caller keeps the original
  // text, including the whitespace counted by the normalization budget.
  if (!pieces.some(isStep)) return content;
  const runs: string[] = [];
  let lines: string[] = [];
  function flush() {
    const words = lines.join("\n").trim();
    if (words) runs.push(words);
    lines = [];
  }
  for (const piece of pieces) {
    if (isStep(piece)) flush();
    else lines.push(...piece.lines);
  }
  flush();
  return runs.join("\n\n");
}

export function isStockToolProgress(content: string): boolean {
  const pieces = toolPieces(content);
  return pieces.some(piece => piece.step) && !pieces.some(piece => !piece.step);
}

/** Same answer rule as ConversationUnread.hermesHasVisibleContent. Null means
 * known machinery only; ordinary words such as "thinking" are never guessed. */
export function stockAnswerText(content: string): string | null {
  const marker = "[unbound:limited_copy]\n\n";
  if (content.startsWith(marker)) content = content.slice(marker.length);
  content = parseCronDelivery(content)?.body ?? content;
  const body = stripMessageButtons(content);
  // Only a closed, accepted buttons block grants the same override as Dart.
  const removed = content.slice(body.length).trim();
  let labels = "";
  if (/^(```|~~~)buttons[ \t]*\r?\n/.test(removed) && /(```|~~~)\s*$/.test(removed)) {
    const source = removed.slice(removed.indexOf("\n") + 1, removed.lastIndexOf("\n"));
    try {
      const rows = JSON.parse(source) as ({ text: string } | { text: string }[])[];
      labels = rows.flat().map(button => button.text).join(" · ");
    } catch { labels = ""; } // Rejected buttons provide no visible action labels.
  }
  if (!labels && isStockLifecycleAck(body)) return null;
  const prose = toolProse(body).split("\n")
    .filter(line => !line.trim().startsWith("💬 ")).join("\n");
  return prose.trim() ? prose : labels || null;
}
