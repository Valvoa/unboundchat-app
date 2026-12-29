// SPDX-License-Identifier: MIT
/** Deterministic long answers. Non-ASCII text is built from code points so the
 * source stays ASCII. */
const smile = String.fromCodePoint(0x1f600);

function words(seed: number, count: number, letter: (n: number) => string): string {
  let out = "", state = seed;
  for (let w = 0; w < count; w++) {
    state = (state * 1103515245 + 12345) % 2147483648;
    const length = 3 + state % 7;
    let word = "";
    for (let i = 0; i < length; i++) word += letter((state >> (i * 3)) + i);
    out += (w ? (w % 11 === 0 ? ". " : " ") : "") + word;
  }
  return out + ".";
}

export const latin = (n: number) => String.fromCharCode(0x61 + n % 26);
export const cyrillic = (n: number) => String.fromCharCode(0x0430 + n % 32);

/** A paragraph of words with sentence ends. */
export function paragraph(seed: number, units: number, letter = latin): string {
  let text = words(seed, Math.ceil(units / 4), letter);
  while (text.length < units) text += " " + words(seed + text.length, 8, letter);
  return text.slice(0, units).replace(/\s+$/, "x");
}

/** Exactly `total` UTF-16 units: paragraphs, a code fence longer than one
 * part, emoji around the part budget, then `END-<total>` at the very end. */
export function longAnswer(total = 20070): string {
  const code = Array.from({ length: 90 }, (_, i) => `  const line${String(i).padStart(3, "0")} = compute(${i}); // step ${"x".repeat(30)}`).join("\n");
  const head = [paragraph(1, 1500), paragraph(2, 2400) + " " + smile + smile, "```ts\n" + code + "\n```", paragraph(3, 3000) + " " + smile].join("\n\n");
  const marker = `END-${total}`;
  let body = head + "\n\n";
  for (let seed = 4; body.length < total - marker.length - 1200; seed++) body += paragraph(seed, 900) + " " + smile + "\n\n";
  body += paragraph(99, total - marker.length - 1 - body.length) + " ";
  const text = body + marker;
  if (text.length !== total) throw Error(`fixture_length_${text.length}`);
  return text;
}

/** Russian-like prose: Cyrillic words, ASCII spaces and full stops. */
export function russian(total: number): string {
  let text = "";
  for (let seed = 1; text.length < total; seed++) text += (text ? "\n\n" : "") + paragraph(seed, 700, cyrillic);
  return text.slice(0, total - 1) + cyrillic(6);
}

/** CJK sentences ending with the ideographic full stop and no spaces. */
export function cjk(total: number): string {
  let text = "";
  for (let i = 0; text.length < total; i++) text += String.fromCharCode(0x4e00 + (i * 37) % 2000) + (i % 30 === 29 ? "。" : "");
  return text.slice(0, total);
}

/** One code fence with a 1,500-unit opener line (reopened in every part) and
 * `lines` body lines of 1,499 units: every part holds exactly one body line,
 * so 65 parts stay well under the 120,000-unit content cap. */
export function fencedLines(lines: number): string {
  return "```" + "x".repeat(1497) + "\n" + Array.from({ length: lines }, (_, i) => String(i).padStart(6, "0") + "y".repeat(1493)).join("\n") + "\n```";
}
