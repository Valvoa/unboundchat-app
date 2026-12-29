// SPDX-License-Identifier: MIT
import { stripMessageButtons } from "../../../relay/src/message-buttons";
import {
  fitsOneEvent, LONG_TEXT_MAX_PARTS, LONG_TEXT_MAX_UNITS, STOCK_EVENT_MAX_BYTES, STOCK_EVENT_MAX_UNITS,
} from "../core/long-text";

const graphemes = new Intl.Segmenter("und", { granularity: "grapheme" });
const fenceStart = /^ {0,3}(`{3,}|~{3,})/;
const loneSurrogate = /[\uD800-\uDFFF]/u;
const phoneFence = /^(`{3,}|~{3,})(.*)$/;
const phoneButtons = /^(```|~~~)buttons[ \t]*$/;
// Dart String.trimRight includes U+0085, which JavaScript trimEnd omits.
const phoneSpace = /[\s\u0085]/;

/** Use source slices. Stock Hermes can drop separators and synthesize fence
 * delimiters, which would change the OpenClaw transcript. Keep structured
 * blocks and nested fence examples intact so cuts cannot activate controls. */
function blockedCuts(source: string, complete: boolean): Uint8Array {
  const blocked = new Uint8Array(source.length + 1);
  let open: { offset: number; body: number; marker: string; info: string; nested: boolean } | undefined;
  let offset = 0;
  const finish = (block: NonNullable<typeof open>, close: number, end: number) => {
    const body = source.slice(block.body, close).trimStart();
    if (fitsOneEvent(source.slice(block.offset, end)) || block.info === "ui" || block.info === "buttons" ||
        block.nested || body.startsWith("{") || body.startsWith("[")) {
      blocked.fill(1, block.offset + 1, end);
    } else {
      // An oversized ordinary code block can use verbatim parts, with each
      // delimiter line kept whole.
      blocked.fill(1, block.offset + 1, block.body);
      blocked.fill(1, close + 1, end);
    }
    if (block.info === "buttons") {
      // Structural guard, independent of JSON or URL validation differences
      // between the phone and connector. Keep subsequent visible text in
      // the same row as a mid-answer controls example.
      let nextText = end;
      while (nextText < source.length && phoneSpace.test(source[nextText]!)) nextText++;
      if (!complete || nextText < source.length) blocked.fill(1, end, nextText + 1);
    }
  };
  for (const raw of source.split("\n")) {
    if (open) {
      const line = raw.trimEnd().replace(/^ {0,3}/, "");
      const character = open.marker[0];
      if (line.length >= open.marker.length && [...line].every(c => c === character)) {
        finish(open, offset, offset + raw.length);
        open = undefined;
      } else if (fenceStart.test(raw)) open.nested = true;
    } else {
      const match = fenceStart.exec(raw);
      if (match) {
        const info = raw.slice(match[0].length).trim().toLowerCase();
        open = { offset, body: offset + raw.length + 1, marker: match[1]!, info, nested: false };
      }
    }
    offset += raw.length + 1;
  }
  if (open) finish(open, source.length, source.length);
  blockPhoneControlCuts(source, complete, blocked);
  return blocked;
}

/** Phone controls have their own fence grammar. In particular an indented
 * Markdown closer can leave the phone inside an ordinary code example. */
function blockPhoneControlCuts(source: string, complete: boolean, blocked: Uint8Array) {
  let open: { offset: number; marker: string; controls: boolean; hasExample: boolean } | undefined;
  let offset = 0;
  for (const raw of source.split("\n")) {
    const line = raw.endsWith("\r") ? raw.slice(0, -1) : raw;
    if (!open) {
      const match = phoneFence.exec(line);
      if (match) open = { offset, marker: match[1]!, controls: phoneButtons.test(line), hasExample: false };
    } else {
      let endOfText = raw.length;
      while (endOfText > 0 && phoneSpace.test(raw[endOfText - 1]!)) endOfText--;
      const trimmed = raw.slice(0, endOfText), marker = open.marker[0];
      if (trimmed.length >= open.marker.length && [...trimmed].every(char => char === marker)) {
        const end = offset + raw.length;
        if (open.controls || open.hasExample) blocked.fill(1, open.offset + 1, end);
        if (open.controls) {
          let next = end;
          while (next < source.length && phoneSpace.test(source[next]!)) next++;
          if (!complete || next < source.length) blocked.fill(1, end, next + 1);
        }
        open = undefined;
      } else if (phoneButtons.test(line)) open.hasExample = true;
    }
    offset += raw.length + 1;
  }
  if (open && (open.controls || open.hasExample)) blocked.fill(1, open.offset + 1, complete && !open.controls ? source.length : source.length + 1);
}

function endOfRow(source: string, start: number, blocked: Uint8Array, visibleEnd: number, complete: boolean): number {
  let bytes = 0, last = start, lineEnd = start;
  // Bound segmentation to one row and a lookahead. A segment that reaches a
  // clipped end is beyond the row cap and cannot become a cut.
  const window = source.slice(start, start + STOCK_EVENT_MAX_UNITS + 2);
  for (const { index, segment } of graphemes.segment(window)) {
    const end = start + index + segment.length;
    bytes += Buffer.byteLength(segment);
    if (end - start > STOCK_EVENT_MAX_UNITS || bytes > STOCK_EVENT_MAX_BYTES || loneSurrogate.test(segment)) break;
    if (blocked[end] || end < source.length && fenceStart.test(source.slice(end, end + 7)) && source[end - 1] !== "\n") continue;
    last = end;
    if (segment.endsWith("\n") && end - start >= STOCK_EVENT_MAX_UNITS / 2) lineEnd = end;
  }
  for (const end of [last === source.length ? last : lineEnd, last]) {
    if (end <= start) continue;
    const row = source.slice(start, end), visible = stripMessageButtons(row);
    if (visible === row || complete && end === source.length && visible === source.slice(start, visibleEnd)) return end;
  }
  return start;
}

export function projectFinalText(source: string): string[] | undefined {
  if (source.length > LONG_TEXT_MAX_UNITS || !source.trim() || loneSurrogate.test(source)) return;
  const blocked = blockedCuts(source, true), visibleEnd = stripMessageButtons(source).length;
  const parts: string[] = [];
  for (let start = 0; start < source.length;) {
    const end = endOfRow(source, start, blocked, visibleEnd, true);
    if (end === start || parts.length === LONG_TEXT_MAX_PARTS) return;
    parts.push(source.slice(start, end));
    start = end;
  }
  return parts;
}

/** When a complete answer cannot fit and there is no visible draft, keep
 * the first row of visible text with the existing interruption marker. */
export function interruptedFinalText(source: string): string | undefined {
  const window = source.trimStart().slice(0, STOCK_EVENT_MAX_UNITS + 2);
  const end = endOfRow(window, 0, blockedCuts(window, false), 0, false);
  const prefix = window.slice(0, end);
  return prefix.trim() && fitsOneEvent(prefix) ? prefix : undefined;
}
