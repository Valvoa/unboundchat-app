// SPDX-License-Identifier: MIT
// Strip only blocks the app accepts. Keep malformed input available to readers.
export function stripMessageButtons(body: string): string {
  let fence: string | undefined;
  let fenceLength = 0;
  let start: number | undefined;
  let jsonStart = 0;
  let offset = 0;
  const contentEnd = body.trimEnd().length;
  for (const rawLine of body.split("\n")) {
    const line = rawLine.replace(/\r$/, "");
    if (fence === undefined) {
      const opening = /^(`{3,}|~{3,})(.*)$/.exec(line);
      if (opening) {
        fence = opening[1]![0]!;
        fenceLength = opening[1]!.length;
        if (/^(```|~~~)buttons[ \t]*$/.test(line)) {
          start = offset;
          jsonStart = offset + rawLine.length + 1;
        }
      }
    } else {
      const trimmed = line.trimEnd();
      if (trimmed.length >= fenceLength && [...trimmed].every(c => c === fence)) {
        if (start !== undefined && offset + rawLine.length >= contentEnd) {
          return validRows(body.slice(jsonStart, offset)) ? body.slice(0, start).trimEnd() : body;
        }
        fence = undefined;
        start = undefined;
      }
    }
    offset += rawLine.length + 1;
  }
  return start === undefined ? body : body.slice(0, start).trimEnd();
}
function validRows(source: string): boolean {
  let decoded: unknown;
  try { decoded = JSON.parse(source); }
  catch { return false; } // Invalid JSON remains visible, rather than disappearing.
  if (!Array.isArray(decoded) || decoded.length === 0) return false;
  const rows: unknown[] = isObject(decoded[0]) ? [decoded] : decoded;
  if (rows.length > 8) return false;
  let total = 0;
  for (const row of rows) {
    if (!Array.isArray(row) || row.length === 0 || row.length > 4) return false;
    total += row.length;
    if (total > 16) return false;
    for (const button of row) {
      if (!isObject(button) || typeof button.text !== "string" ||
        button.text.trim().length === 0 || [...button.text.trim()].length > 64 ||
        /[\r\n]/.test(button.text) || ("send" in button) === ("url" in button)) return false;
      if ("send" in button) {
        if (typeof button.send !== "string" || button.send.length === 0 || [...button.send].length > 1000) return false;
      } else {
        if (typeof button.url !== "string" || [...button.url].length > 2048 || /[\s\\]/.test(button.url) ||
          !/^https?:\/\/[^/]/i.test(button.url)) return false;
        try {
          const url = new URL(button.url);
          if (!url.hostname || !["http:", "https:"].includes(url.protocol)) return false;
        } catch { return false; } // Rejected URLs keep the original code visible.
      }
    }
  }
  return true;
}
function isObject(value: unknown): value is Record<string, unknown> {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}
