// SPDX-License-Identifier: MIT
import { assertEquals } from "@std/assert";
import {
  createSupabaseSecretClient,
  requireSupabaseSecretKey,
  SupabaseConfigurationError,
  supabaseSecretHeaders,
} from "./supabase_secret.ts";

Deno.test("SDK PostgREST/Auth and raw Storage/Auth requests send the secret only as apikey", async () => {
  const key = "sb_secret_SYNTHETIC_SENTINEL";
  assertEquals(supabaseSecretHeaders(key), { apikey: key });
  const requests: Request[] = [];
  const client = createSupabaseSecretClient(
    "https://supabase.test",
    key,
    (input, init) => {
      const request = new Request(input, init);
      requests.push(request);
      if (request.url.includes("/auth/v1/")) {
        return Promise.resolve(
          Response.json({ users: [], aud: "authenticated" }),
        );
      }
      return Promise.resolve(Response.json([]));
    },
  );
  assertEquals((await client.from("synthetic_table").select()).error, null);
  assertEquals((await client.auth.admin.listUsers()).error, null);
  assertEquals(requests.length, 2);
  for (const request of requests) {
    assertEquals(request.headers.get("apikey"), key);
    assertEquals(request.headers.get("authorization"), null);
  }
});

Deno.test("privileged client preserves an explicit user JWT during Auth verification", async () => {
  const key = "sb_secret_SYNTHETIC_SENTINEL";
  const token = "synthetic.user.jwt";
  let calls = 0;
  const client = createSupabaseSecretClient(
    "https://supabase.test",
    key,
    (input, init) => {
      calls++;
      const request = new Request(input, init);
      assertEquals(request.headers.get("apikey"), key);
      assertEquals(request.headers.get("authorization"), `Bearer ${token}`);
      return Promise.resolve(Response.json({ id: "synthetic-user" }));
    },
  );
  assertEquals((await client.auth.getUser(token)).error, null);
  assertEquals(calls, 1);
});

Deno.test("platform key selection prefers default or the sole named entry and fails closed", async () => {
  const originalGet = Deno.env.get;
  const originalError = console.error;
  const key = "sb_secret_SYNTHETIC_SENTINEL";
  const cases: [string | undefined, string | null][] = [
    [
      JSON.stringify({ default: key, rotated: "sb_secret_OTHER_SENTINEL" }),
      key,
    ],
    [JSON.stringify({ named: key }), key],
    [undefined, "supabase_secret_key_missing"],
    ["", "supabase_secret_key_missing"],
    ["   ", "supabase_secret_key_missing"],
    ["RAW_JSON_SENTINEL", "supabase_secret_keys_invalid"],
    ["null", "supabase_secret_keys_invalid"],
    ["[]", "supabase_secret_keys_invalid"],
    ['"sb_secret_SENTINEL"', "supabase_secret_keys_invalid"],
    ["42", "supabase_secret_keys_invalid"],
    ["{}", "supabase_secret_keys_invalid"],
    [JSON.stringify({ a: key, b: key }), "supabase_secret_keys_invalid"],
    [
      JSON.stringify({ default: null, valid: key }),
      "supabase_secret_keys_invalid",
    ],
    [JSON.stringify({ default: 123 }), "supabase_secret_keys_invalid"],
    [
      JSON.stringify({ default: "legacy.jwt.SENTINEL" }),
      "supabase_secret_keys_invalid",
    ],
    [
      JSON.stringify({ default: "sb_publishable_SENTINEL" }),
      "supabase_secret_keys_invalid",
    ],
    [JSON.stringify({ default: "sb_secret_" }), "supabase_secret_keys_invalid"],
    [JSON.stringify({ default: ` ${key}` }), "supabase_secret_keys_invalid"],
  ];
  try {
    for (const [raw, expected] of cases) {
      const logs: string[] = [];
      Deno.env.get = (name) =>
        name === "SUPABASE_SECRET_KEYS" ? raw : undefined;
      console.error = (line: string) => {
        logs.push(line);
      };
      if (expected === key) {
        assertEquals(requireSupabaseSecretKey(), key);
        assertEquals(logs, []);
      } else {
        let failure: unknown;
        try {
          requireSupabaseSecretKey();
        } catch (error) {
          failure = error;
        }
        assertEquals(failure instanceof SupabaseConfigurationError, true);
        assertEquals((failure as SupabaseConfigurationError).code, expected);
        assertEquals((failure as Error).message, expected);
        assertEquals(logs, [JSON.stringify({
          code: "supabase.configuration.blocked",
          errorType: "SupabaseConfigurationError",
          errorCode: expected,
        })]);
      }
    }
  } finally {
    Deno.env.get = originalGet;
    console.error = originalError;
  }
});
