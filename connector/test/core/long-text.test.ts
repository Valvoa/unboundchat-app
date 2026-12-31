// SPDX-License-Identifier: MIT
import { expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { stripMessageButtons } from "../../../relay/src/message-buttons";
import { fitsOneEvent, isDelimiterRow, planStockSplit, splitStockText, type StockSplit } from "../../src/core/long-text";
import { cjk, longAnswer, paragraph, russian } from "./long-text-fixtures";

const S = 4096, H = 10000;
const smile = String.fromCodePoint(0x1f600), flag = String.fromCodePoint(0x1f1f7, 0x1f1fa);
const family = [0x1f468, 0x200d, 0x1f469, 0x200d, 0x1f467].map(c => String.fromCodePoint(c)).join("");
const combining = "e" + String.fromCharCode(0x301);

/** Removes the synthetic fence lines and rejoins with the dropped separators. */
function rejoin(plan: StockSplit): string {
  return plan.parts.map((part, k) => {
    let body = part;
    if (k > 0) body = body.slice(plan.joins[k - 1]!.opener.length);
    if (k < plan.joins.length) body = body.slice(0, body.length - plan.joins[k]!.closer.length);
    return body + (k < plan.joins.length ? plan.joins[k]!.separator : "");
  }).join("");
}
function graphemeBoundaries(text: string): Set<number> {
  return new Set([...new Intl.Segmenter("und", { granularity: "grapheme" }).segment(text)].map(s => s.index).concat(text.length));
}
/** The §2.7 invariants, for any input that needs splitting. */
function invariants(text: string): StockSplit {
  const plan = planStockSplit(text)!;
  expect(plan).not.toBeNull();
  // Whitespace after the last visible character renders as nothing and is dropped.
  expect(rejoin(plan)).toBe(text.trimEnd());
  expect(planStockSplit(text)).toEqual(plan);
  const boundaries = graphemeBoundaries(text);
  let offset = 0;
  for (const [k, part] of plan.parts.entries()) {
    expect(part.trim()).not.toBe("");
    // Only the last part may end with live buttons.
    if (k < plan.parts.length - 1) expect(stripMessageButtons(part)).toBe(part);
    expect(part.length).toBeLessThanOrEqual(H);
    expect(fitsOneEvent(part)).toBe(true);
    expect(/[\uD800-\uDBFF](?![\uDC00-\uDFFF])|(?<![\uD800-\uDBFF])[\uDC00-\uDFFF]/.test(part)).toBe(false);
    // (hermes-actions also validates every part as a DurableEvent before it commits.)
    // Each cut sits on a grapheme boundary of the original text.
    const join = plan.joins[k];
    if (join) {
      offset += part.length - (k > 0 ? plan.joins[k - 1]!.opener.length : 0) - join.closer.length;
      expect(boundaries.has(offset)).toBe(true);
      offset += join.separator.length;
      expect(boundaries.has(offset)).toBe(true);
    }
  }
  return plan;
}

test("text that fits one event is never split", () => {
  expect(fitsOneEvent("a".repeat(10000))).toBe(true);
  expect(fitsOneEvent(cjk(10000))).toBe(true);
  expect(Buffer.byteLength(cjk(10000))).toBe(30000);
  expect(fitsOneEvent(smile.repeat(5000))).toBe(true);
  expect(fitsOneEvent("a".repeat(10001))).toBe(false);
  expect(fitsOneEvent(cjk(10001))).toBe(false);
});

test("boundaries are taken best first: blank line, line, sentence, word, grapheme", () => {
  const para = invariants(paragraph(1, 3000) + "\n\n" + paragraph(2, 3000) + "\n" + paragraph(3, 3000) + "\n\n" + paragraph(4, 3000));
  expect(para.joins.map(j => j.separator)).toEqual(["\n\n", "\n", "\n\n"]);
  const lines = invariants(Array.from({ length: 300 }, (_, i) => `line ${i} ${"z".repeat(30)}`).join("\n"));
  expect(lines.joins.every(j => j.separator === "\n")).toBe(true);
  expect(lines.parts.every(p => p.length >= S / 2 && p.length <= S || p === lines.parts.at(-1))).toBe(true);
  const sentences = invariants(("Sentence number one is here. " + "word ".repeat(10)).repeat(400));
  expect(sentences.parts.slice(0, -1).every(p => p.endsWith("."))).toBe(true);
  const ideographic = invariants(cjk(12000));
  expect(ideographic.parts.slice(0, -1).every(p => p.endsWith(String.fromCharCode(0x3002)))).toBe(true);
  const spaced = invariants("word ".repeat(3000));
  expect(spaced.joins.every(j => j.separator === " ")).toBe(true);
  // An unbroken run keeps its own part up to one event, then is cut at a grapheme.
  const unbroken = invariants("intro line\n" + "x".repeat(9000) + "\n" + (smile + combining + flag + family).repeat(3000));
  expect(unbroken.parts[0]).toBe("intro line");
  expect(unbroken.parts[1]).toBe("x".repeat(9000));
});

test("code fences are kept whole when they fit and closed and reopened when they do not", () => {
  const code = (n: number) => Array.from({ length: n }, (_, i) => `    call(${i}); // ${"c".repeat(40)}`).join("\n");
  for (const opener of ["```python title=x.py", "~~~~", "  ```ts", "````md"]) {
    const marker = opener.trim().match(/^(`+|~+)/)![1]!;
    const plan = invariants(paragraph(1, 2000) + "\n\n" + opener + "\n" + code(300) + "\n" + marker + "\n\n" + paragraph(2, 2000));
    const inside = plan.joins.filter(j => j.opener);
    expect(inside.length).toBeGreaterThan(1);
    for (const j of inside) { expect(j.opener).toBe(opener + "\n"); expect(j.closer).toBe("\n" + marker); expect(j.separator).toBe("\n"); }
    // Code indentation is never stripped.
    expect(plan.parts.filter(p => p.startsWith(opener)).every(p => p.split("\n")[1]!.startsWith("    call("))).toBe(true);
  }
  // CRLF text: the opener line ends in `\r` and is still a fence.
  const crlf = invariants((paragraph(1, 2000) + "\n\n```py\n" + code(300) + "\n```\n\n" + paragraph(2, 2000)).replaceAll("\n", "\r\n"));
  expect(crlf.joins.filter(j => j.opener).length).toBeGreaterThan(1);
  expect(crlf.joins.filter(j => j.opener).every(j => j.opener === "```py\r\n" && j.closer === "\n```")).toBe(true);
  // A fence that fits one part is one unit, even across the budget.
  const small = "```\n" + code(50) + "\n```";
  const fits = invariants(paragraph(3, 2500) + "\n\n" + small + "\n\n" + paragraph(4, 4000) + "\n\n" + paragraph(5, 4000));
  expect(fits.parts.some(p => p.includes(small))).toBe(true);
  // An unclosed fence runs to the end and stays unclosed in the last part.
  const open = invariants("```js\n" + code(400));
  expect(open.parts.at(-1)!.endsWith("```")).toBe(false);
  expect(open.parts.slice(0, -1).every(p => p.endsWith("\n```"))).toBe(true);
});

test("structured blocks stay whole and buttons stay at the end of the last part", () => {
  const ui = "```ui\n" + JSON.stringify({ type: "table", rows: Array.from({ length: 120 }, (_, i) => ({ k: i, v: "v".repeat(30) })) }, null, 1) + "\n```";
  expect(ui.length).toBeGreaterThan(S);
  const buttons = "```buttons\n" + JSON.stringify([[{ text: "Yes", send: "yes" }, { text: "No", send: "no" }]]) + "\n```";
  const plan = invariants(paragraph(1, 3000) + "\n\n" + ui + "\n\n" + paragraph(2, 6000) + "\n\n" + buttons);
  expect(plan.parts.some(p => p.includes(ui))).toBe(true);
  expect(plan.parts.at(-1)!.endsWith(buttons)).toBe(true);
  expect(stripMessageButtons(plan.parts.at(-1)!)).not.toContain("```buttons");
  // A mid-message buttons fence is never left at the end of a part, where it would turn into live buttons.
  const midButtons = "```buttons\n" + JSON.stringify([[{ text: "Example", send: "x" }]]) + "\n```";
  const mid = invariants(paragraph(3, 3000) + "\n\n" + midButtons + "\n\n" + paragraph(4, 9000));
  for (const part of mid.parts.slice(0, -1)) expect(stripMessageButtons(part)).toBe(part);
});

test("a mid-message buttons fence never ends a part, with CRLF lines or a closer with trailing spaces", () => {
  const rows = JSON.stringify([[{ text: "Example", send: "x" }]]);
  const shapes = {
    crlf: (paragraph(3, 3000) + "\n\n```buttons\n" + rows + "\n```\n\n" + paragraph(4, 9000)).replaceAll("\n", "\r\n"),
    trailingSpaces: paragraph(3, 3000) + "\n\n```buttons\n" + rows + "\n```   \n\n" + paragraph(4, 9000),
    trailingTab: paragraph(3, 3000) + "\n\n```buttons\n" + rows + "\n```\t \n" + paragraph(4, 9000),
  };
  for (const [shape, text] of Object.entries(shapes)) {
    // The app's recognizer accepts each shape as live buttons at a message's end.
    const head = text.slice(0, text.indexOf("\n", text.indexOf("```", text.indexOf("```buttons") + 10)));
    expect({ shape, live: stripMessageButtons(head) !== head }).toEqual({ shape, live: true });
    const plan = invariants(text);
    for (const part of plan.parts.slice(0, -1)) expect({ shape, part: stripMessageButtons(part) === part }).toEqual({ shape, part: true });
  }
});

/** Processor milliseconds of the best of five runs, so that a busy machine does not decide. */
function cost(work: () => unknown): number {
  let best = Infinity;
  for (let run = 0; run < 5; run++) {
    const started = process.cpuUsage();
    work();
    const used = process.cpuUsage(started);
    best = Math.min(best, (used.user + used.system) / 1000);
  }
  return best;
}

/** Twice the input costs about twice the time, a quadratic scan four times.
 * Below 60 ms nobody waits and the ratio would only measure noise. */
function growth(work: (input: string) => unknown, full: string, half: string): string {
  const ms = cost(() => work(full));
  if (ms >= 1000) return `${Math.round(ms)} ms`;
  const ratio = ms < 60 ? 0 : ms / cost(() => work(half));
  return ratio < 3 ? "linear" : `${ratio.toFixed(1)} times for twice the input`;
}

test("the split stays linear on whitespace runs, math blocks, many buttons fences and long marker or table lines", () => {
  const buttons = "```buttons\n[]\n```\na b c d e f g h i j\n";
  const backticks = (n: number) => "```" + "`".repeat(n - 10) + "\rx";
  const cases: [string, (n: number) => string, (plan: StockSplit | null) => void][] = [
    // Too long to be an opener, so it is prose with no boundary: grapheme cuts.
    ["a backtick line with a lone CR before its end", backticks, plan => expect(plan!.parts.join("")).toBe(backticks(120_000))],
    ["a table delimiter row with a long space run", n => "|\n|-" + " ".repeat(n - 10) + "x", plan => expect(plan!.parts).toEqual(["|\n|-", "x"])],
    // A whitespace run longer than one event with no cut before it has no representable part.
    ["spaces then a letter", n => " ".repeat(n - 10) + "x", plan => expect(plan).toBeNull()],
    ["spaces then a line end", n => " ".repeat(n - 10) + "\n", plan => expect(plan).toBeNull()],
    ["$$ pairs up to the cap", n => "$$\n$$\n".repeat(n / 6), plan => expect(plan!.parts.length).toBeGreaterThanOrEqual(12)],
    ["buttons fences up to the cap", n => buttons.repeat(Math.floor((n - 1000) / buttons.length)) + "end", plan => expect(plan!.parts.length).toBeGreaterThanOrEqual(12)],
    ["one word per space", n => "a ".repeat(n / 2), plan => expect(plan!.parts.length).toBeGreaterThanOrEqual(12)],
  ];
  for (const [name, text, check] of cases) {
    expect({ name, growth: growth(planStockSplit, text(120_000), text(60_000)) }).toEqual({ name, growth: "linear" });
    check(planStockSplit(text(120_000)));
  }
}, 120000);

/** Regex literals (and `RegExp` calls) in TypeScript source. Comments and
 * strings are skipped; a `/` opens a literal after an operator, an opening
 * bracket, a separator or a keyword such as `return`, and divides otherwise.
 * Blind spots: string patterns passed to `.match`/`.matchAll`/`.search`, a
 * regex literal right after `)` or `else` (read as division) and regexes in
 * other modules are not seen. The timing table proves only the inputs written
 * in it. */
function regexCount(source: string): number {
  let count = 0, previous = "";
  for (let i = 0; i < source.length;) {
    const c = source[i]!;
    if (source.startsWith("//", i)) { const end = source.indexOf("\n", i); i = end === -1 ? source.length : end; continue; }
    if (source.startsWith("/*", i)) { const end = source.indexOf("*/", i + 2); i = end === -1 ? source.length : end + 2; continue; }
    if (c === "`") throw new Error("a template literal: teach regexCount to skip its ${} parts");
    if (c === '"' || c === "'") {
      for (i++; i < source.length && source[i] !== c; i += source[i] === "\\" ? 2 : 1);
      i++; previous = c; continue;
    }
    if (/[\w$]/.test(c)) {
      let end = i;
      while (end < source.length && /[\w$]/.test(source[end]!)) end++;
      previous = source.slice(i, end);
      if (previous === "RegExp") count++;
      i = end; continue;
    }
    if (c === "/" && !/^([\w$"')\]]|.*[\w$])$/.test(previous) || c === "/" && ["return", "typeof", "case", "of", "in", "throw", "await", "yield"].includes(previous)) {
      let inClass = false;
      for (i++; i < source.length && (inClass || source[i] !== "/"); i++) {
        if (source[i] === "\\") i++;
        else if (source[i] === "[") inClass = true;
        else if (source[i] === "]") inClass = false;
      }
      for (i++; /[a-z]/.test(source[i] ?? ""); i++);
      count++; previous = "regex"; continue;
    }
    if (!/\s/.test(c)) previous = c;
    i++;
  }
  return count;
}

test("every regex of the splitter stays linear on its worst input at the content cap", () => {
  const source = readFileSync(new URL("../../src/core/long-text.ts", import.meta.url), "utf8");
  const declared = new Map([...source.matchAll(/^const ([A-Z_]+) = \/(.+)\/([a-z]*);$/gm)].map((m): [string, RegExp] => [m[1]!, new RegExp(m[2]!, m[3]!)]));
  // Each row: the regex, its worst inputs as the code hands them over (at
  // 120,000 units, the content cap), and why it is linear.
  const rows: Record<string, string[]> = {
    // The lookahead takes the whole marker run once; only `(.*)` backtracks.
    OPENER: ["```" + "`".repeat(119_990) + "\rx", "~~~" + "~".repeat(119_990) + "\rx", "```" + "a".repeat(119_990) + "\rx"],
    // The marker, `[ \t]*` and `\r?` match disjoint characters.
    CLOSER: ["```" + "`".repeat(119_990) + "x", "```" + " ".repeat(119_990) + "\rx", "~~~" + "~".repeat(60_000) + "\t".repeat(59_990) + "x"],
    // One quantifier, then `\r?`, which matches neither a space nor a tab.
    BUTTONS_OPENER: ["```buttons" + " ".repeat(119_990) + "\rx"],
    // DELIMITER_ROW is now the isDelimiterRow scan, timed on its own inputs below.
    // Anchored, one code point.
    MARK: ["́".repeat(120_000), "x" + "́".repeat(119_999)],
    // One character, no quantifier.
    WHITESPACE: ["x".repeat(120_000), String.fromCharCode(0xa0).repeat(120_000)],
    // A match starts only at punctuation, so a run is scanned from one start.
    SENTENCE_END: ["." + " ".repeat(119_998) + "\n", ". ".repeat(60_000), ".".repeat(120_000), ("." + " ".repeat(99) + "\n").repeat(1200)],
    // One character and a one-character lookahead.
    IDEOGRAPHIC_END: [String.fromCharCode(0x3002).repeat(120_000), (String.fromCharCode(0x3002) + " ").repeat(60_000)],
  };
  // A regex written inline, or added without a row here, fails this test.
  expect(regexCount(source)).toBe(declared.size);
  expect([...declared.keys()].sort()).toEqual(Object.keys(rows).sort());
  for (const [name, inputs] of Object.entries(rows)) {
    const regex = declared.get(name)!;
    for (const [k, input] of inputs.entries()) {
      expect(input.length).toBeGreaterThanOrEqual(119_990);
      // Half of the filler; the start and the last characters decide the match.
      const half = input.slice(0, 60_000) + input.slice(-10);
      const work = (text: string) => void (regex.global ? [...text.matchAll(regex)] : regex.exec(text));
      expect({ name, k, growth: growth(work, input, half) }).toEqual({ name, k, growth: "linear" });
    }
  }
}, 120000);

test("the regex counter sees inline literals and RegExp calls, not division or comments", () => {
  expect(regexCount("const A = /a/;\nconst x = y / 2 / z; // a /comment/\n/* /b/ */ f(/c/g, \"/d/\");\nif (x) return /[/]e/.test(x);\nnew RegExp(\"f\");")).toBe(4);
});

/** The expression isDelimiterRow replaced (#2835): its acceptance must stay exactly this. */
const DELIMITER_ROW = /^ {0,3}\|?[ \t]*:?-+:?[ \t]*(\|[ \t]*:?-+:?[ \t]*)*\|?$/;
const DELIMITER_ROWS = ["|---|---|", "---|---", "| :-- | --: |", "|:--|:-:|--:|", "  :--  |  --:  ", ":-:", "-", "-|", "|-", "|-|",
  "   |-|", "  \t -|-", "    -|-", "| - | - |", "|\t:-\t|\t-:\t"];
const NOT_DELIMITER_ROWS = ["", "|", "||", "|:|", ":", "|-||-|", "    |-|", "\t|-|", " \t|-|", "|-|-x", "|-- -|", "- -", "|::-|", "|-::|",
  "|-:-|", "|-| ", "|---|---|\r", "|---|-x-|", "x|-|", "|-|\r-|"];

/** One line break before the table: only a recognised table keeps the cut
 * there; otherwise the best cut in the window falls between its rows. */
function tableKeptWhole(delimiter: string): boolean {
  const rows = Array.from({ length: 60 }, (_, i) => `| ${i} | ${"t".repeat(20)} |`).join("\n");
  const table = "| a | b |\n" + delimiter + "\n" + rows;
  return invariants(paragraph(1, 3000) + "\n" + table + "\n\n" + paragraph(2, 5000)).parts.some(p => p.includes(table));
}

test("the delimiter row scan stays fast on the replaced expression's worst inputs at the content cap", () => {
  // The rows the expression was timed on; the third gave back 60,000 cells one at a time.
  const inputs = ["|-" + " ".repeat(119_990) + "x", "|-" + " ".repeat(119_990) + "\rx", "|" + "-|".repeat(59_995) + " x",
    "|" + "-".repeat(119_990) + " x", "   " + " ".repeat(119_990) + "x", "| :-: " + "| :-: ".repeat(19_998) + "x"];
  for (const [k, input] of inputs.entries()) {
    expect(input.length).toBeGreaterThanOrEqual(119_990);
    const half = input.slice(0, 60_000) + input.slice(-10);
    expect({ k, growth: growth(isDelimiterRow, input, half) }).toEqual({ k, growth: "linear" });
    expect({ k, accepted: isDelimiterRow(input) }).toEqual({ k, accepted: DELIMITER_ROW.test(input) });
  }
  // Rows at the cap that are accepted, with and without edge pipes.
  for (const row of ["|" + "-|".repeat(59_995), "| :-: ".repeat(20_000), ":" + "-".repeat(119_998) + ":"])
    expect({ length: row.length, accepted: isDelimiterRow(row) }).toEqual({ length: row.length, accepted: true });
}, 120000);

test("the delimiter row scan accepts exactly the rows the replaced expression accepted", () => {
  for (const row of DELIMITER_ROWS) expect({ row, scan: isDelimiterRow(row), regex: DELIMITER_ROW.test(row) }).toEqual({ row, scan: true, regex: true });
  for (const row of NOT_DELIMITER_ROWS) expect({ row, scan: isDelimiterRow(row), regex: DELIMITER_ROW.test(row) }).toEqual({ row, scan: false, regex: false });
  // Every row of up to six characters from the grammar's alphabet and one stray letter.
  const alphabet = [" ", "\t", "|", "-", ":", "\r", "x"], differ: string[] = [];
  let rows = [""], checked = 0;
  for (let length = 0; length <= 6; length++) {
    for (const row of rows) { checked++; if (isDelimiterRow(row) !== DELIMITER_ROW.test(row)) differ.push(JSON.stringify(row)); }
    rows = rows.flatMap(row => alphabet.map(c => row + c));
  }
  expect(checked).toBe((7 ** 7 - 1) / 6);
  expect(differ).toEqual([]);
});

test("tables are kept whole exactly when the replaced expression recognised their delimiter row", () => {
  for (const delimiter of [...DELIMITER_ROWS, ...NOT_DELIMITER_ROWS].filter(row => row.includes("|"))) {
    const expected = DELIMITER_ROW.test(delimiter.replace(/\r$/, "").replace(/[ \t]+$/, ""));
    expect({ delimiter, whole: tableKeptWhole(delimiter) }).toEqual({ delimiter, whole: expected });
  }
});

test("a delimiter row may end with spaces or tabs and then one CR, as before", () => {
  for (const delimiter of ["|---|---|", "|---|---|  \t", "|---|---| \r", "| :-- | --: |\t\r"]) expect({ delimiter, whole: tableKeptWhole(delimiter) }).toEqual({ delimiter, whole: true });
  for (const delimiter of ["|---|---|\r ", "|---|---|\r\r", "|---|-x-|"]) expect({ delimiter, whole: tableKeptWhole(delimiter) }).toEqual({ delimiter, whole: false });
});

test("a cut never leaves an indented first line, an empty reopened fence or a refusal for trailing whitespace", () => {
  // A list nested four spaces deep: a part starting with its indentation
  // would render as an indented code block.
  const nested = invariants("Intro.\n" + Array.from({ length: 400 }, (_, i) => `    - item ${i} ${"w".repeat(30)}`).join("\n"));
  for (const part of nested.parts.slice(1)) expect(part.startsWith(" ") || part.startsWith("\t")).toBe(false);
  // Blank body lines before a closer never become a reopened fence of only whitespace.
  const code = Array.from({ length: 100 }, (_, i) => `x${i} = compute(${i})  # ${"c".repeat(20)}`).join("\n");
  const blank = invariants("```py\n" + code + "\n" + "   \n".repeat(1500) + "```\n\n" + paragraph(5, 3000));
  for (const part of blank.parts.filter(p => p.startsWith("```py\n")))
    expect(part.slice("```py\n".length).replace(/\n```$/, "").trim()).not.toBe("");
  // A space run over one event between words is one dropped separator; a run
  // no line or word cut can drop (non-breaking spaces) has no representable part.
  expect(invariants("abc" + " ".repeat(20_000) + "x").parts).toEqual(["abc", "x"]);
  expect(planStockSplit("abc " + String.fromCharCode(0xa0).repeat(20_000) + " x")).toBeNull();
  // Whitespace over one event after the last cut is dropped, not refused.
  for (const tail of [" ".repeat(12_000), " \n".repeat(6000)]) {
    const plan = invariants("word ".repeat(2500) + "end" + tail);
    expect(plan.parts.at(-1)!.endsWith("end")).toBe(true);
  }
});

test("tables are cut before or after them, not between rows, when that fits", () => {
  const table = "| a | b |\n|---|---|\n" + Array.from({ length: 60 }, (_, i) => `| ${i} | ${"t".repeat(20)} |`).join("\n");
  const plan = invariants(paragraph(1, 2500) + "\n\n" + table + "\n\n" + paragraph(2, 5000));
  expect(plan.parts.some(p => p.includes(table))).toBe(true);
});

test("graphemes are never cut, at every offset around the cut points", () => {
  for (const cluster of [smile, family, flag, combining]) {
    for (let shift = -6; shift <= 6; shift++) {
      for (const at of [S / 2, S, H]) {
        const pad = "y".repeat(Math.max(0, at + shift - 3));
        invariants(pad + " " + cluster.repeat(40) + " " + "z".repeat(12000));
      }
    }
  }
  invariants(smile.repeat(6000));
  invariants((combining + family).repeat(2000));
});

test("a seeded corpus keeps the split invariants and determinism", () => {
  let state = 7;
  const random = (n: number) => (state = (state * 48271) % 2147483647) % n;
  const pieces = [() => paragraph(random(1000), 200 + random(3000)), () => russian(500 + random(4000)), () => cjk(300 + random(3000)),
    () => "```" + ["", "py", "ui"][random(3)] + "\n" + "x = 1\n".repeat(random(900)) + "```", () => smile.repeat(random(500)) + family + flag,
    () => "\n".repeat(1 + random(4)), () => " ".repeat(1 + random(5)), () => "`inline code " + "c".repeat(random(80)) + "`",
    () => "crlf line\r\n".repeat(1 + random(60)), () => "\n" + "    indented " + "i".repeat(random(60)), () => "\n```buttons\r\n[[{\"text\":\"A\",\"send\":\"a\"}]]\r\n```  \r\n"];
  for (let round = 0; round < 40; round++) {
    let text = "";
    while (text.length < 10001 + random(60000)) text += pieces[random(pieces.length)]!();
    if (text.trim() !== "" && !fitsOneEvent(text)) invariants(text);
  }
});

test("the long answer fixture splits into parts that rejoin exactly", () => {
  const plan = invariants(longAnswer(20070));
  expect(plan.parts.at(-1)!.endsWith("END-20070")).toBe(true);
  expect(splitStockText(longAnswer(20070))).toEqual(plan.parts);
});
