// SPDX-License-Identifier: MIT
// Entry for the compiled-executable smoke test in packaging.test.ts. Text with
// no boundary within one event is cut by Intl.Segmenter (ICU), so this runs the
// splitter inside the runtime that `bun build --compile` ships.
import { splitStockText } from "../../src/core/long-text";

// 10,400 UTF-16 units each, no whitespace: graphemes of 8 (ZWJ family), 4 (flag)
// and 2 (e + combining acute) units, so a code-unit cut would show as a part
// length that is not a multiple of the grapheme size.
const cases = {
  family: "👨‍👩‍👧".repeat(1300),
  flag: "🇷🇺".repeat(2600),
  accent: "é".repeat(5200),
};
console.log(JSON.stringify(Object.fromEntries(Object.entries(cases).map(([name, text]) => {
  const parts = splitStockText(text) ?? [];
  return [name, { lengths: parts.map(part => part.length), whole: parts.join("") === text }];
}))));
