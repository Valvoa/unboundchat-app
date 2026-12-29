// SPDX-License-Identifier: MIT
import { expect, spyOn, test } from "bun:test";
import { mkdirSync, mkdtempSync, rmSync } from "node:fs";
import { runCli } from "../../src/cli/main";

const manual = await Bun.file(new URL("../../../protocol/vectors/manual-pairing-v1.json", import.meta.url)).json();
test("manual CLI exports numeric peer skew and clock correction guidance without capability content", async () => {
  mkdirSync(new URL("../../../build/", import.meta.url), { recursive: true });
  const home = mkdtempSync(new URL("../../../build/clock-skew-cli-", import.meta.url).pathname);
  const lines: string[] = [];
  const clock = spyOn(Date, "now").mockReturnValue(manual.value.expires - 600000 - 61000);
  try {
    expect(await runCli(["pair", "--code", manual.code], {
      home, stdout: line => lines.push(line), stderr: line => lines.push(line),
      request: async () => { throw Error("must_reject_before_network"); },
      execute: async () => { throw Error("must_reject_before_install"); },
    })).toBe(1);
    expect(lines.filter(line => line.startsWith("{")).map(line => JSON.parse(line))).toContainEqual({
      code: "manual_pairing_failed", errorCode: "clock_skew", errorRuntimeType: "Error",
    });
    expect(lines.filter(line => line.startsWith("{")).map(line => JSON.parse(line))).toContainEqual({
      code: "clock_skew_ms", count: 61000,
    });
    expect(lines).toContain("Your server's clock and your phone's clock differ by about 1 minutes. Fix the clock, then run the command again.");
    expect(lines.join()).not.toContain('Tap "Pair this device" again');
    for (const secret of [manual.code, manual.value.secret, manual.value.candidateToken]) expect(lines.join()).not.toContain(secret);
  } finally { clock.mockRestore(); rmSync(home, { recursive: true, force: true }); }
});
