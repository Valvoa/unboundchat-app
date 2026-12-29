// SPDX-License-Identifier: MIT
/** Python's `json.dumps(value)` with its defaults, as stock Hermes writes every
 * relay frame (gateway/relay/ws_transport.py `_send`): `ensure_ascii=True`
 * escapes each UTF-16 unit outside printable ASCII as `\uXXXX`, and the
 * separators are `", "` and `": "`. A frame built with JSON.stringify is up to
 * six times smaller for non-ASCII text, so it would miss the frame limit. */
export function stockJsonDumps(value: unknown): string {
  if (value === null || value === undefined) return "null";
  if (typeof value === "boolean") return value ? "true" : "false";
  if (typeof value === "number") return JSON.stringify(value);
  if (typeof value === "string") return '"' + value.replace(/[^\x20\x21\x23-\x5b\x5d-\x7e]/g, escape) + '"';
  if (Array.isArray(value)) return "[" + value.map(stockJsonDumps).join(", ") + "]";
  return "{" + Object.entries(value as Record<string, unknown>).map(([k, v]) => stockJsonDumps(k) + ": " + stockJsonDumps(v)).join(", ") + "}";
}
const short: Record<string, string> = { '"': '\\"', "\\": "\\\\", "\n": "\\n", "\r": "\\r", "\t": "\\t", "\b": "\\b", "\f": "\\f" };
function escape(c: string): string {
  return short[c] ?? "\\u" + c.charCodeAt(0).toString(16).padStart(4, "0");
}
/** One stock outbound `send` frame, newline-terminated like ws_transport.py. */
export function stockSendFrame(requestId: string, chatId: string, content: string, metadata: Record<string, unknown> = {}): string {
  return stockJsonDumps({ type: "outbound", requestId, action: { op: "send", chat_id: chatId, content, reply_to: null, metadata } }) + "\n";
}
