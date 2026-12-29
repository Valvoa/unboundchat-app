// SPDX-License-Identifier: MIT
import { assert, assertEquals } from "@std/assert";

Deno.test("Cloud and billing runtimes require the platform secret and never use legacy credentials", async () => {
  const originalGet = Deno.env.get;
  const originalServe = Deno.serve;
  const originalFetch = globalThis.fetch;
  const originalError = console.error;
  const originalLog = console.log;
  const key = "sb_secret_PLATFORM_SENTINEL";
  const values: Record<string, string> = {
    SUPABASE_URL: "https://local.test",
    SUPABASE_SECRET_KEYS: JSON.stringify({ default: key }),
    SUPABASE_SERVICE_ROLE_KEY: "LEGACY_SENTINEL",
    UNBOUND_SUPABASE_SECRET_KEY: "sb_secret_IGNORED_SENTINEL",
  };
  const logs: unknown[][] = [];
  const requests: Request[] = [];
  let serves = 0;
  const registered = new Error("server_registered");
  Deno.env.get = (name) => values[name];
  console.error = (...args) => logs.push(args);
  console.log = (...args) => logs.push(args);
  Deno.serve = () => {
    serves++;
    throw registered;
  };
  globalThis.fetch = (input, init) => {
    const request = new Request(input, init);
    requests.push(request);
    assertEquals(
      new URL(request.url).pathname,
      "/rest/v1/rpc/cloud_rollout_state",
    );
    assertEquals(request.headers.get("apikey"), key);
    assertEquals(request.headers.get("authorization"), null);
    assertEquals(request.redirect, "manual");
    return Promise.resolve(Response.json({
      account_grants_enabled: false,
      retention_delete_enabled: false,
    }));
  };
  try {
    // Load the shared billing runtime with a valid key first: failed static
    // dependencies are cached independently of the entrypoint's query string.
    let failure: unknown;
    try {
      await import(
        new URL(`./index.ts?test=${crypto.randomUUID()}`, import.meta.url).href
      );
    } catch (error) {
      failure = error;
    }
    assertEquals(failure, registered);
    assertEquals(serves, 1);
    assertEquals(requests.length, 1);
    assert(
      logs.flat().some((line) =>
        String(line).includes('"account_grants_enabled":false')
      ),
    );
    for (const path of ["./index.ts", "../revenuecat-webhook/runtime.ts"]) {
      for (const missing of [undefined, "", " ", "{}", "invalid_json"]) {
        if (missing === undefined) delete values.SUPABASE_SECRET_KEYS;
        else values.SUPABASE_SECRET_KEYS = missing;
        let blocked: unknown;
        try {
          await import(
            new URL(`${path}?test=${crypto.randomUUID()}`, import.meta.url).href
          );
        } catch (error) {
          blocked = error;
        }
        assert(blocked instanceof Error);
        assertEquals(blocked.name, "SupabaseConfigurationError");
        assertEquals(
          blocked.message,
          !missing?.trim()
            ? "supabase_secret_key_missing"
            : "supabase_secret_keys_invalid",
        );
        assertEquals(serves, 1);
        assertEquals(requests.length, 1);
      }
    }
    const exported = JSON.stringify(logs);
    for (
      const sentinel of [
        key,
        "LEGACY_SENTINEL",
        "IGNORED_SENTINEL",
        "invalid_json",
      ]
    ) {
      assertEquals(exported.includes(sentinel), false);
    }
    assertEquals(
      logs.filter((entry) =>
        String(entry[0]).includes("supabase.configuration.blocked")
      ).length,
      10,
    );
  } finally {
    Deno.env.get = originalGet;
    Deno.serve = originalServe;
    globalThis.fetch = originalFetch;
    console.error = originalError;
    console.log = originalLog;
  }
});
