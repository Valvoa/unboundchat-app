// SPDX-License-Identifier: MIT
import { expect, test } from "bun:test";
import { dirname } from "node:path";
import { tmpdir } from "node:os";
import { runtimeFixture } from "./update-runtime-fixture";

test("runtime update fixtures stay under the OS temporary directory", async () => {
  const fixture = await runtimeFixture({ hosted: true, dollarPath: true });
  try { expect(dirname(fixture.root)).toBe(tmpdir()); }
  finally { await fixture.close(); }
});
