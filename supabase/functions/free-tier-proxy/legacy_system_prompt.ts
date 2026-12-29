// SPDX-License-Identifier: MIT
// 413ba573947 (1.5.168+553), ui_block_guidance.dart + ui_block_catalog.g.dart:
// the default v3 catalog exceeds today's entire system budget on its own.
// Recognize its exact bytes, never a client-supplied version or marker alone.
const CATALOG_PREFIX = 'Types:\n- "chart": ';
const CATALOG_CHARS = 24494;
const CATALOG_SHA256 =
  "38b33c8f0624b96148d211573fbe360bd7b2cc18a33f45643bdfa33b6b1ffd45";

/** Remove redundant examples from the frozen catalog, preserving every rule. */
export async function normalizeLegacySystemPrompt(
  text: string,
): Promise<string> {
  const prefix = text.indexOf(CATALOG_PREFIX);
  if (prefix < 0) return text;
  const start = prefix + "Types:\n".length;
  const end = start + CATALOG_CHARS;
  if (end > text.length) return text;
  const catalog = text.slice(start, end);
  const digest = await crypto.subtle.digest(
    "SHA-256",
    new TextEncoder().encode(catalog),
  );
  const hash = Array.from(
    new Uint8Array(digest),
    (byte) => byte.toString(16).padStart(2, "0"),
  ).join("");
  if (hash !== CATALOG_SHA256) return text;

  // Schemas, limits, descriptions and the fenced syntax example stay intact.
  // Only known catalog bytes disappear; surrounding user instructions remain
  // subject to the same pooled system and serialized input limits as before.
  const compact = catalog.split("\n").filter((line) =>
    !line.startsWith("  Example: ")
  ).join("\n");
  console.log(JSON.stringify({
    event: "proxy.messages.normalized",
    compatibility: "1_5_168_catalog",
    removed_chars: catalog.length - compact.length,
  }));
  return text.slice(0, start) + compact + text.slice(end);
}
