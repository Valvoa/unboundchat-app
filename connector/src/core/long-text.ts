// SPDX-License-Identifier: MIT
import { descriptorFrame } from "../shared/wire";
/** Stock Hermes never splits a relay `send`: it sets `splits_long_messages`
 * because the connector splits against the advertised `max_message_length`
 * (stock gateway/relay/adapter.py `splits_long_messages`). This module is that
 * split. It is pure: no I/O, no clock, the same input gives the same parts.
 *
 * Limits, each with its reason:
 * - One durable event holds at most 10,000 UTF-16 units and 32,768 UTF-8 bytes
 *   (relay/src/conversation-protocol.ts `text` rule). Text that fits stays one
 *   bubble, exactly as before.
 * - A part aims at the advertised 4,096 (wire.ts `max_message_length`), cut
 *   at the best boundary in [2,048, 4,096]; a unit that cannot be cut keeps up
 *   to 10,000 in one part.
 * - LONG_TEXT_MAX_PARTS = 64. Every part is one sealed mailbox envelope.
 *   Stock waits 30 s for the `outbound_result` (ws_transport.py
 *   `_OUTBOUND_TIMEOUT_S`); all parts are queued in one commit, and 64
 *   sign/encrypt steps stay far below that on slow storage. A mailbox holds
 *   4,096 envelopes (relay/src/mailbox/mailbox.ts envelope quota): one answer
 *   may take at most 64 of them.
 * - LONG_TEXT_MAX_UNITS = 120,000. Stock frames are `json.dumps` with
 *   `ensure_ascii` (ws_transport.py `_send`), 6 bytes per non-ASCII UTF-16
 *   unit, so any text up to the cap fits the 1 MiB Hermes frame in every
 *   script (720,000 bytes plus the frame). 120,000 / 2,048 (the smallest
 *   window part) < 64, so the part cap binds only for pathological fences.
 *   Larger text gets a real `invalid_content`, which stock answers with its
 *   visible plain-text fallback instead of a dropped socket.
 */
export const STOCK_EVENT_MAX_UNITS = 10000;
export const STOCK_EVENT_MAX_BYTES = 32768;
export const LONG_TEXT_PART_UNITS: number = descriptorFrame.descriptor.max_message_length;
export const LONG_TEXT_MAX_PARTS = 64;
export const LONG_TEXT_MAX_UNITS = 120000;

/** The durable event content rule, without the lone-surrogate check that the
 * full event contract performs afterwards. */
export function fitsOneEvent(content: unknown): boolean {
  return typeof content === "string" && content.length <= STOCK_EVENT_MAX_UNITS && Buffer.byteLength(content) <= STOCK_EVENT_MAX_BYTES;
}

/** joins[k] is the cut between parts[k] and parts[k+1]: `closer` was appended
 * to parts[k], `opener` prepended to parts[k+1], and `separator` was dropped.
 * Removing both and rejoining with the separators gives the input back,
 * without the whitespace after its last visible character. */
export interface StockSplit {
  parts: string[];
  joins: { separator: string; closer: string; opener: string }[];
}

interface Fence { start: number; bodyStart: number; closeStart: number; end: number; opener: string; marker: string; json: boolean; buttons: boolean }
interface Cut { pos: number; end: number; rank: number; fence: Fence | null }
const PARAGRAPH = 0, LINE = 1, SENTENCE = 2, WORD = 3;
// Every regex of this module is one of these constants. Each must stay linear
// on any input: no two adjacent unbounded quantifiers may match the same
// characters before an anchor that can fail. long-text.test.ts times each one on a
// hostile input of 120,000 units and counts them, so a new regex needs a row.
// `.` never matches `\r`, so a CRLF line needs its own optional `\r`. The
// marker is matched in a lookahead and consumed by its backreference: a
// lookahead never backtracks, so a failing `\r?$` cannot hand marker
// characters to `(.*)` one at a time.
const OPENER = /^ {0,3}(?=(`{3,}|~{3,}))\1(.*)\r?$/;
const CLOSER = /^ {0,3}(`{3,}|~{3,})[ \t]*\r?$/;
const BUTTONS_OPENER = /^(```|~~~)buttons[ \t]*\r?$/;
const MARK = /^\p{M}/u;
const WHITESPACE = /\s/;
// Each match starts at punctuation, so a space run is scanned from one start only.
const SENTENCE_END = /([.!?…])([ \t]+)(?![ \t\r\n])/g;
const IDEOGRAPHIC_END = /[。！？](?=[^\s])/g;
const LINE_SPACE = new Set([" ", "\t", "\r"]);

/** Code fences use the app/preview grammar (relay/src/ui-block-text.ts): an
 * opener `^ {0,3}(```+|~~~+)info`, a closer of the same character and at least
 * the same length, an unclosed fence running to the end. */
function fences(text: string, longestOpener: number): Fence[] {
  const found: Fence[] = [];
  let pos = 0;
  while (pos < text.length) {
    // An opener too long to repeat in every part cannot be reopened; its
    // lines are cut like prose, so the text still arrives whole. The length
    // is checked first: OPENER and BUTTONS_OPENER never see a longer line.
    const lineEnd = indexOrEnd(text, "\n", pos);
    const open = lineEnd - pos <= longestOpener ? OPENER.exec(text.slice(pos, lineEnd)) : null;
    if (!open) { pos = lineEnd + 1; continue; }
    const marker = open[1]!, bodyStart = Math.min(lineEnd + 1, text.length);
    let closeStart = text.length, end = text.length;
    for (let p = bodyStart; lineEnd < text.length && p < text.length;) {
      const next = indexOrEnd(text, "\n", p), close = CLOSER.exec(text.slice(p, next));
      if (close && close[1]![0] === marker[0] && close[1]!.length >= marker.length) { closeStart = p; end = next; break; }
      p = next + 1;
    }
    const body = text.slice(bodyStart, closeStart).trimStart();
    found.push({
      start: pos, bodyStart, closeStart, end, opener: text.slice(pos, lineEnd), marker,
      // ui blocks, their aliases and buttons are JSON. A JSON-shaped fence is
      // kept whole up to one event, so a structured block is never halved.
      json: body.startsWith("{") || body.startsWith("["),
      buttons: BUTTONS_OPENER.test(text.slice(pos, lineEnd)),
    });
    pos = end + 1;
  }
  return found;
}

/** GFM tables and `$$` blocks lose their header or delimiter when cut at a
 * row: such lines are cut only when nothing better fits. */
function demotedLines(text: string, from: number, to: number, mark: (start: number, end: number) => void): void {
  const lines: { start: number; end: number }[] = [];
  for (let p = from; p < to;) { const e = Math.min(indexOrEnd(text, "\n", p), to); lines.push({ start: p, end: e }); p = e + 1; }
  const line = (i: number) => text.slice(lines[i]!.start, lines[i]!.end);
  for (let i = 0; i < lines.length; i++) {
    if (line(i).trim() === "$$") {
      let j = i + 1;
      while (j < lines.length && line(j).trim() !== "$$") j++;
      mark(lines[i]!.start, lines[Math.min(j, lines.length - 1)]!.end);
      i = j;
    } else if (line(i).includes("|") && i + 1 < lines.length && line(i + 1).includes("|") && isDelimiterRow(withoutLineEnd(line(i + 1)))) {
      let j = i + 2;
      while (j < lines.length && line(j).includes("|") && line(j).trim() !== "") j++;
      mark(lines[i]!.start, lines[j - 1]!.end);
      i = j - 1;
    }
  }
}

function cuts(text: string, found: Fence[], budget: number, cap: number): Cut[] {
  const out = new Map<number, Cut>();
  const add = (cut: Cut) => {
    // CRLF is one grapheme: a cut at its `\n` takes the `\r` with it.
    if (text[cut.pos] === "\n" && text[cut.pos - 1] === "\r") cut = { ...cut, pos: cut.pos - 1 };
    // Never separate a combining mark, ZWJ or variation selector from its base.
    if (joinsPrevious(text, cut.end)) return;
    const old = out.get(cut.pos);
    if (!old || cut.rank < old.rank) out.set(cut.pos, cut);
  };
  // Unescaped backticks so far on the current line: an odd count means the
  // position is inside an inline code span (stock base.py truncate_message).
  const ticks = new Int32Array(text.length + 1);
  for (let i = 0, n = 0; i < text.length; i++) {
    ticks[i] = n;
    const c = text[i];
    n = c === "\n" ? 0 : c === "`" && text[i - 1] !== "\\" ? n + 1 : n;
    ticks[i + 1] = n;
  }
  const lastNonWhitespace = lastVisible(text);
  // Per-position flags, so every candidate is checked in constant time: the
  // whole scan stays linear in the text (one answer must never stall the
  // connector's event loop, whatever its shape).
  const demoted = new Uint8Array(text.length + 1), afterButtons = new Uint8Array(text.length + 1);
  // Cutting where a part would end with a mid-message buttons fence would turn
  // that code into live buttons, which the app recognises only at a message's
  // end. Guard the whole whitespace run after its closer marker: trailing
  // spaces, a CRLF `\r` and the blank lines up to the next visible character.
  for (const fence of found) {
    if (!fence.buttons || fence.end > lastNonWhitespace) continue;
    let from = fence.end, to = fence.end;
    while (from > fence.closeStart && WHITESPACE.test(text[from - 1]!)) from--;
    while (to < text.length && WHITESPACE.test(text[to]!)) to++;
    afterButtons.fill(1, from, to + 1);
  }
  const prose = (from: number, to: number) => {
    demotedLines(text, from, to, (s, e) => demoted.fill(1, s, e));
    const inline = (pos: number) => ticks[pos]! % 2 === 1 || demoted[pos] === 1 || afterButtons[pos] === 1;
    // Line cuts: a run of `[ \t\r]*\n` groups, found by one forward pass (a
    // backtracking regex is quadratic on a long run of spaces).
    for (let scanned = from, nl = text.indexOf("\n", from); nl !== -1 && nl < to; nl = text.indexOf("\n", scanned)) {
      let pos = nl, end = nl + 1, newlines = 1;
      while (pos > scanned && LINE_SPACE.has(text[pos - 1]!)) pos--;
      for (let k = end; ; end = ++k, newlines++) {
        while (k < to && LINE_SPACE.has(text[k]!)) k++;
        if (k >= to || text[k] !== "\n") break;
      }
      scanned = end;
      if (afterButtons[pos] === 1) continue;
      // The next line's indentation goes with the separator: a part that
      // starts with four spaces would render as an indented code block.
      let indented = end;
      while (indented < to && (text[indented] === " " || text[indented] === "\t")) indented++;
      if (indented >= to || joinsPrevious(text, indented)) indented = end;
      add({ pos, end: indented, rank: demoted[pos] === 1 ? WORD : newlines >= 2 ? PARAGRAPH : LINE, fence: null });
    }
    for (const m of text.slice(from, to).matchAll(SENTENCE_END)) {
      const pos = from + m.index + m[1]!.length;
      if (!inline(pos) && pos + m[2]!.length < to) add({ pos, end: pos + m[2]!.length, rank: SENTENCE, fence: null });
    }
    for (const m of text.slice(from, to).matchAll(IDEOGRAPHIC_END)) {
      const pos = from + m.index + 1;
      if (!inline(pos)) add({ pos, end: pos, rank: SENTENCE, fence: null });
    }
    // Word cuts: each maximal run of spaces and tabs that a visible character
    // (not a line end) follows.
    for (let pos = from; pos < to;) {
      if (text[pos] !== " " && text[pos] !== "\t") { pos++; continue; }
      let end = pos;
      while (end < to && (text[end] === " " || text[end] === "\t")) end++;
      if (end < to && text[end] !== "\r" && text[end] !== "\n" && pos > 0 && text[pos - 1] !== "\n" && !inline(pos))
        add({ pos, end, rank: WORD, fence: null });
      pos = end;
    }
  };
  let pos = 0;
  for (const fence of found) {
    prose(pos, fence.start);
    // A fence that fits is one unit. A longer one is cut only between body
    // lines, closed with its marker and reopened with its original opener.
    if (fence.end - fence.start > (fence.json ? cap : budget)) {
      for (let p = text.indexOf("\n", fence.bodyStart); p !== -1 && p < fence.closeStart - 1; p = text.indexOf("\n", p + 1))
        add({ pos: p, end: p + 1, rank: LINE, fence });
    }
    pos = Math.min(fence.end, text.length);
  }
  prose(pos, text.length);
  return [...out.values()].sort((a, b) => a.pos - b.pos);
}

/** Cuts `text` into parts of at most `budget` UTF-16 units where a boundary
 * allows, never more than `cap`. Boundaries, best first: blank line, line,
 * sentence, word; a grapheme cut only when a unit exceeds `cap`. Whitespace
 * after the last visible character of a split text is dropped (it renders as
 * nothing). Returns null only when no representable cut exists: text that is
 * all whitespace, a closer line longer than an event, or a whitespace run
 * longer than an event that no line or word cut can drop (at the very start,
 * or of non-breaking spaces). */
export function planStockSplit(text: string, budget = LONG_TEXT_PART_UNITS, cap = STOCK_EVENT_MAX_UNITS): StockSplit | null {
  if (text.length <= budget) return { parts: [text], joins: [] };
  const lastNonWhitespace = lastVisible(text), end = lastNonWhitespace + 1;
  if (end === 0) return null;
  const found = fences(text, Math.floor(budget / 2)), all = cuts(text, found, budget, cap), half = Math.floor(budget / 2);
  const nextNonWhitespace = new Int32Array(text.length + 1);
  nextNonWhitespace[text.length] = text.length;
  for (let i = text.length - 1; i >= 0; i--) nextNonWhitespace[i] = WHITESPACE.test(text[i]!) ? nextNonWhitespace[i + 1]! : i;
  const reserve = 1 + found.reduce((longest, fence) => Math.max(longest, fence.marker.length), 0);
  const parts: string[] = [], joins: StockSplit["joins"] = [];
  let start = 0, prefix = "", first = 0;
  for (;;) {
    if (prefix.length + end - start <= budget) { parts.push(prefix + text.slice(start, end)); return { parts, joins }; }
    while (first < all.length && all[first]!.pos <= start) first++;
    const size = (cut: Cut) => prefix.length + cut.pos - start + (cut.fence ? 1 + cut.fence.marker.length : 0);
    let window: Cut | undefined, below: Cut | undefined, beyond: Cut | undefined;
    for (let i = first; i < all.length; i++) {
      const cut = all[i]!, length = size(cut);
      if (length > cap) break;
      // No empty or whitespace-only part on either side of a cut, and no
      // reopened fence that would hold only whitespace.
      if (cut.end > lastNonWhitespace || nextNonWhitespace[start]! >= cut.pos ||
        cut.fence && nextNonWhitespace[cut.end]! >= Math.min(cut.fence.closeStart, end)) continue;
      if (length > budget) { beyond = cut; break; }
      if (length >= half) { if (!window || cut.rank <= window.rank) window = cut; }
      else below = cut;
    }
    // A unit longer than the budget, such as an unbroken URL, keeps its own part.
    let cut = window ?? below ?? beyond;
    if (!cut && prefix.length + end - start <= cap) { parts.push(prefix + text.slice(start, end)); return { parts, joins }; }
    if (!cut) {
      const hard = graphemeCut(text, start, cap - prefix.length - reserve, found);
      if (!hard || nextNonWhitespace[start]! >= hard.pos || nextNonWhitespace[hard.end]! >= end) return null;
      cut = hard;
    }
    const closer = cut.fence ? "\n" + cut.fence.marker : "", opener = cut.fence ? cut.fence.opener + "\n" : "";
    // A reopened fence must leave room for its body.
    if (opener.length + closer.length >= budget) return null;
    parts.push(prefix + text.slice(start, cut.pos) + closer);
    joins.push({ separator: text.slice(cut.pos, cut.end), closer, opener });
    start = cut.end; prefix = opener;
  }
}

export function splitStockText(text: string): string[] | null {
  return planStockSplit(text)?.parts ?? null;
}

/** A unit with no boundary within one event is cut at the last grapheme
 * boundary that fits; inside a code fence that adds a line break. */
function graphemeCut(text: string, start: number, room: number, found: Fence[]): Cut | null {
  if (room <= 0) return null;
  let last = start;
  for (const { index } of new Intl.Segmenter("und", { granularity: "grapheme" }).segment(text.slice(start, start + room + 16))) {
    if (index > room) break;
    last = start + index;
  }
  if (last <= start) return null;
  const fence = found.find(f => last > f.start && last < f.end) ?? null;
  // Inside an opener or closer line there is no representable cut.
  if (fence && (last < fence.bodyStart || last > fence.closeStart)) return null;
  return { pos: last, end: last, rank: WORD, fence };
}

/** A combining mark, ZWJ or variation selector belongs to the grapheme before it. */
function joinsPrevious(text: string, index: number): boolean {
  const c = text.codePointAt(index);
  return c !== undefined && (c === 0x200d || c >= 0xfe00 && c <= 0xfe0f || MARK.test(String.fromCodePoint(c)));
}

function lastVisible(text: string): number {
  let i = text.length - 1;
  while (i >= 0 && WHITESPACE.test(text[i]!)) i--;
  return i;
}

/** Whether `row`, a line without its line end (`withoutLineEnd`), is a GFM
 * table delimiter row: exactly the strings of
 * `/^ {0,3}\|?[ \t]*:?-+:?[ \t]*(\|[ \t]*:?-+:?[ \t]*)*\|?$/`, decided in one
 * forward pass. That expression, failing at the end of a row of many cells,
 * gave back its repeated group one cell at a time: linear, but over half the
 * 100 ms budget on a 120,000-unit row. */
export function isDelimiterRow(row: string): boolean {
  const n = row.length, blank = (c: string | undefined) => c === " " || c === "\t";
  let i = 0;
  while (i < n && blank(row[i])) i++;
  // An edge pipe may follow at most three spaces, never a tab.
  if (row[i] === "|") {
    if (i > 3 || row.slice(0, i).includes("\t")) return false;
    for (i++; i < n && blank(row[i]); i++);
  }
  for (;;) {
    if (row[i] === ":") i++;
    if (row[i] !== "-") return false;
    while (row[i] === "-") i++;
    if (row[i] === ":") i++;
    while (i < n && blank(row[i])) i++;
    if (i === n) return true;
    if (row[i] !== "|") return false;
    // The closing edge pipe ends the row; any other pipe opens a cell.
    if (++i === n) return true;
    while (i < n && blank(row[i])) i++;
  }
}

/** `line` without the `[ \t]*\r?` a GFM row may end with, removed by a loop
 * (a `/[ \t]*\r?$/` replace is quadratic on a long space run; `trimEnd` would
 * also drop non-breaking spaces). */
function withoutLineEnd(line: string): string {
  let end = line.length;
  if (line[end - 1] === "\r") end--;
  while (end > 0 && (line[end - 1] === " " || line[end - 1] === "\t")) end--;
  return line.slice(0, end);
}

function indexOrEnd(text: string, search: string, from: number): number {
  const index = text.indexOf(search, from);
  return index === -1 ? text.length : index;
}
