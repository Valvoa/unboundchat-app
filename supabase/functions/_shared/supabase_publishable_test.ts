// SPDX-License-Identifier: MIT
import { assertEquals, assertThrows } from "@std/assert";
import {
  createSupabaseUserClient,
  requireSupabasePublishableKey,
} from "./supabase_publishable.ts";
import {
  createSupabaseSecretClient,
  requireSupabaseSecretKey,
  supabaseSecretHeaders,
} from "./supabase_secret.ts";

Deno.test("public key selection and validation; no invalid map falls back", () => {
  const original = Deno.env.get;
  const originalError = console.error;
  const logs: string[] = [];
  console.error = (line: string) => {
    logs.push(line);
  };
  try {
    for (
      const [raw, expected] of [
        [undefined, "FAKE_ANON"],
        [
          JSON.stringify({ named: "sb_publishable_FAKE_NAMED" }),
          "sb_publishable_FAKE_NAMED",
        ],
        [
          JSON.stringify({
            default: "sb_publishable_FAKE_DEFAULT",
            other: "sb_publishable_FAKE_OTHER",
          }),
          "sb_publishable_FAKE_DEFAULT",
        ],
      ]
    ) {
      Deno.env.get = (name) =>
        name === "SUPABASE_PUBLISHABLE_KEYS" ? raw : "FAKE_ANON";
      assertEquals(
        requireSupabasePublishableKey({ allowLegacy: true }),
        expected,
      );
    }
    for (
      const raw of [
        "",
        "null",
        "[]",
        "42",
        '"sb_publishable_FAKE"',
        "{}",
        JSON.stringify({ default: "sb_secret_FAKE" }),
        JSON.stringify({ default: "sb_publishable_" }),
        JSON.stringify({ default: "sb_publishable_FAKE SPACE" }),
        JSON.stringify({ default: null, valid: "sb_publishable_FAKE" }),
      ]
    ) {
      Deno.env.get = (name) =>
        name === "SUPABASE_PUBLISHABLE_KEYS" ? raw : "FAKE_ANON";
      assertThrows(
        () => requireSupabasePublishableKey({ allowLegacy: true }),
        Error,
        "supabase_publishable_keys_invalid",
      );
      assertEquals(
        JSON.parse(logs.at(-1)!).errorCode,
        "supabase_publishable_keys_invalid",
      );
    }
    Deno.env.get = (name) =>
      name === "SUPABASE_SERVICE_ROLE_KEY" ? "FAKE_SERVICE_ROLE" : undefined;
    assertEquals(
      requireSupabaseSecretKey({ allowLegacy: true }),
      "FAKE_SERVICE_ROLE",
    );
    assertEquals(logs.some((line) => line.includes("FAKE")), false);
  } finally {
    Deno.env.get = original;
    console.error = originalError;
  }
});

Deno.test("both user clients preserve JWT and platform; legacy privileged bearer remains", async () => {
  for (const key of ["FAKE_ANON", "sb_publishable_FAKE_PUBLIC"]) {
    const requests: Request[] = [];
    const client = createSupabaseUserClient(
      "https://supabase.test",
      key,
      "Bearer FAKE_USER_JWT",
      { "x-unbound-platform": "ios" },
      (input, init) => {
        requests.push(new Request(input, init));
        return Promise.resolve(Response.json([]));
      },
    );
    await client.rpc("is_own_auth_session_live");
    await client.from("user_owned_table").select();
    for (const request of requests) {
      assertEquals(request.headers.get("apikey"), key);
      assertEquals(
        request.headers.get("Authorization"),
        "Bearer FAKE_USER_JWT",
      );
      assertEquals(request.headers.get("x-unbound-platform"), "ios");
    }
  }
  const key = "FAKE_SERVICE_ROLE";
  assertEquals(supabaseSecretHeaders(key), {
    apikey: key,
    Authorization: `Bearer ${key}`,
  });
  const client = createSupabaseSecretClient(
    "https://supabase.test",
    key,
    (input, init) => {
      assertEquals(
        new Request(input, init).headers.get("Authorization"),
        `Bearer ${key}`,
      );
      return Promise.resolve(Response.json([]));
    },
  );
  await client.from("privileged_table").select();
});
