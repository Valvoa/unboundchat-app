// SPDX-License-Identifier: MIT
import { assert, assertEquals } from "@std/assert";
import { collectFirstStorageObjectKeys } from "./cleanup.ts";

Deno.test("m7zwl: slow successful traversal returns its cursor before the execution limit", async () => {
  let elapsed = 0;
  const listed: string[] = [];
  const options = {
    maxListCalls: 32,
    now: () => elapsed,
    maxDurationMs: 30_000,
  };
  const list = (path: string) => {
    elapsed += 14_000;
    listed.push(path);
    return Promise.resolve([{ name: "nested", id: null, metadata: null }]);
  };
  const first = await collectFirstStorageObjectKeys("user", list, options);
  assert(
    elapsed <= 44_000,
    `cleanup ran for ${elapsed}ms without saving progress`,
  );
  assertEquals(first.listingComplete, false);
  assertEquals(first.keys, []);
  assertEquals(first.resumePaths.at(-1), `${listed.at(-1)}/nested`);
  const previousCalls = listed.length;
  const second = await collectFirstStorageObjectKeys("user", list, {
    ...options,
    resumePaths: first.resumePaths,
  });
  assertEquals(listed[previousCalls], first.resumePaths.at(-1));
  assertEquals(second.listingComplete, false);
  assertEquals(new Set(listed).size, listed.length);
});
