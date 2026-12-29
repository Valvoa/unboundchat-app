// SPDX-License-Identifier: MIT
import { expect, test } from "bun:test";
import { stripMessageButtons } from "../../../relay/src/message-buttons";
import { fitsOneEvent } from "../../src/core/long-text";
import { interruptedFinalText, projectFinalText } from "../../src/openclaw/terminal-text";

const buttons = '```buttons\r\n[{"text":"Send","send":"hello"}]\r\n```';

test("mid-answer controls stay visible across exact source cuts", () => {
  const prose = "a".repeat(10_000 - buttons.length - 2);
  const source = `${prose}\r\n${buttons}\r\n${buttons}\r\nMore prose\t \r\n`;
  const parts = projectFinalText(source)!;
  expect(parts.join("")).toBe(source);
  expect(parts.length).toBeGreaterThan(1);
  expect(parts.every(part => fitsOneEvent(part) && stripMessageButtons(part) === part)).toBe(true);
});

test("valid trailing controls stay whole and malformed controls stay visible", () => {
  const prose = "b".repeat(11_000) + "\r\n";
  const valid = `${prose}${buttons}\r\n  `;
  const invalid = `${prose}${buttons.replace('{"text":"Send","send":"hello"}', "false")}\r\n  `;
  const validParts = projectFinalText(valid)!;
  const invalidParts = projectFinalText(invalid)!;
  expect(validParts.join("")).toBe(valid);
  const last = validParts.at(-1)!;
  expect(last).toContain(buttons);
  expect(stripMessageButtons(last)).toBe(last.slice(0, last.indexOf(buttons)).trimEnd());
  expect(invalidParts.join("")).toBe(invalid);
  expect(invalidParts.every(part => stripMessageButtons(part) === part)).toBe(true);
});

test("large ordinary code blocks preserve the original delimiters and body", () => {
  const source = "```typescript\r\n" + "const value = 'é';\r\n".repeat(900) + "```\r\n";
  const parts = projectFinalText(source)!;
  expect(parts.join("")).toBe(source);
  expect(parts.length).toBeGreaterThan(1);
  expect(parts.every(fitsOneEvent)).toBe(true);
});

test("an interrupted preview does not turn a middle controls example into actions", () => {
  const prose = "c".repeat(9_000);
  const source = `\t ${prose}\r\n${buttons}\r\n${" ".repeat(120_000)}later prose`;
  expect(projectFinalText(source)).toBeUndefined();
  const kept = interruptedFinalText(source)!;
  expect(kept.trimEnd()).toBe(prose);
  expect(stripMessageButtons(kept)).toBe(kept);
});

test.each(["", "\u0085"])("a phone-literal buttons example after an indented closer cannot gain controls with suffix %j", suffix => {
  const outer = "````text\r\n" + "d".repeat(9_955) + "\r\n   ````\r\n";
  const source = outer + buttons + "\r\n" + suffix;
  // Markdown accepts the indented closer. The phone's controls parser stays
  // inside the four-backtick fence, including the three-backtick example.
  expect(source.length).toBeGreaterThan(10_000);
  expect(projectFinalText(source)).toBeUndefined();
  expect(interruptedFinalText(source)).toBeUndefined();
});
