// SPDX-License-Identifier: MIT
import { assertEquals, assertRejects } from "@std/assert";
import {
  createUploadAuthorizer,
  generationStorageKey,
  hasGenerationNamespace,
  parseGenerationKey,
  parseResetGeneration,
} from "./sync_blob_generation.ts";

const USER = "11111111-1111-4111-8111-111111111111";
const ID = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
const KEY = `${USER}/.sync-generation/7/${ID}/attachment/v3/file.bin`;

Deno.test("generation decimal parsing preserves every BIGINT digit", () => {
  for (const value of ["0", "7", "9007199254740993", "9223372036854775807"]) {
    assertEquals(parseResetGeneration(value), value);
  }
  for (
    const value of [
      undefined,
      null,
      0,
      7,
      "",
      "-1",
      "01",
      "+1",
      "1.0",
      "1e1",
      " 1",
      "1\n",
      "9223372036854775808",
      "99999999999999999999",
    ]
  ) {
    assertEquals(parseResetGeneration(value), null);
  }
});

Deno.test("protected keys have one canonical owner, generation, UUID and suffix", () => {
  assertEquals(
    generationStorageKey(`${USER}/attachment/v3/file.bin`, USER, "7", ID),
    KEY,
  );
  assertEquals(parseGenerationKey(KEY, USER), {
    storageKey: KEY,
    resetGeneration: "7",
  });
  for (
    const key of [
      KEY.replace("/7/", "/07/"),
      KEY.replace("/7/", "/9223372036854775808/"),
      KEY.replace(ID, "invalid"),
      KEY + "/",
      KEY + "/../x",
      KEY + "/./x",
      KEY + "//x",
      KEY + "/.sync-generation/x",
      KEY + "/%2e/x",
      KEY + "\n",
      KEY.replace(USER, ID),
      `${USER}/.sync-generation`,
      `${USER}/.sync-generation/nope`,
    ]
  ) assertEquals(parseGenerationKey(key, USER), null);
  assertEquals(
    hasGenerationNamespace(`${USER}/nested/.sync-generation/x`),
    true,
  );
  assertEquals(generationStorageKey(KEY, USER, "7", ID), null);
  assertEquals(
    generationStorageKey(`${USER}/${"a".repeat(950)}`, USER, "7", ID),
    null,
  );
  assertEquals(
    generationStorageKey(`${USER}/attachment/v2/file.bin`, USER, "7", ID)
      ?.endsWith("/v2/file.bin"),
    true,
  );
});

Deno.test("RPC adapter forwards caller auth and exact decimal without a user argument", async () => {
  const calls: unknown[] = [];
  const authorize = createUploadAuthorizer((auth) => {
    calls.push(auth);
    return {
      rpc: (name, args) => {
        calls.push([name, args]);
        return Promise.resolve({ data: "9223372036854775807", error: null });
      },
    };
  });
  assertEquals(await authorize("Bearer caller", "9223372036854775807"), {
    status: "ok",
    resetGeneration: "9223372036854775807",
  });
  assertEquals(calls, ["Bearer caller", [
    "authorize_own_sync_blob_upload",
    { p_reset_generation: "9223372036854775807" },
  ]]);
});

Deno.test("RPC adapter fails closed on missing, malformed, rounded and error results", async () => {
  for (
    const data of [null, undefined, 7, 9223372036854775807, {}, [], "07", "-1"]
  ) {
    const authorize = createUploadAuthorizer(() => ({
      rpc: () => Promise.resolve({ data, error: null }),
    }));
    await assertRejects(() => authorize("Bearer caller", "7"));
  }
  for (const code of ["PGRST202", "XX000"]) {
    const authorize = createUploadAuthorizer(() => ({
      rpc: () => Promise.resolve({ data: "7", error: { code } }),
    }));
    await assertRejects(() => authorize("Bearer caller", "7"));
  }
  for (
    const [code, status] of [["PT409", "stale"], ["42501", "denied"]] as const
  ) {
    const authorize = createUploadAuthorizer(() => ({
      rpc: () => Promise.resolve({ data: null, error: { code } }),
    }));
    assertEquals(await authorize("Bearer caller", "7"), { status });
  }
  const changed = createUploadAuthorizer(() => ({
    rpc: () => Promise.resolve({ data: "8", error: null }),
  }));
  assertEquals(await changed("Bearer caller", "7"), { status: "stale" });
});
