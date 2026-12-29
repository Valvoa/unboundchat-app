// SPDX-License-Identifier: MIT
import { assertEquals, assertRejects, assertThrows } from "@std/assert";
import { createOperatorClient } from "./operator_client.ts";
import { requireSupabaseSecretKey } from "./supabase_secret.ts";
import { requireSupabasePublishableKey } from "./supabase_publishable.ts";
import { createDispatchDatabase } from "../failure-alert-dispatch/database.ts";

// Inventory every production importer so a new consumer needs a policy review.
const consumers = [
  ["_shared/operator_client.ts", false],
  ["_shared/supabase_publishable.ts", false],
  ["cloud-grants/index.ts", false],
  ["delete-user/index.ts", true],
  ["failure-alert-dispatch/database.ts", false],
  ["failure-alert-dispatch/index.ts", false],
  ["free-tier-proxy/index.ts", true],
  ["revenuecat-webhook/runtime.ts", false],
  ["sync-blob-storage/index.ts", true],
  ["sync-blob-storage/maintenance.ts", true],
  ["sync-subscription/index.ts", true],
] as const;
const root = new URL("../", import.meta.url);

Deno.test("resolver importer inventory keeps legacy opt-in confined to four functions", async () => {
  const discovered: string[] = [];
  async function visit(directory: URL, prefix = ""): Promise<void> {
    for await (const entry of Deno.readDir(directory)) {
      const path = prefix + entry.name;
      if (entry.isDirectory) {
        await visit(new URL(entry.name + "/", directory), path + "/");
      } else if (
        entry.name.endsWith(".ts") && !entry.name.endsWith("_test.ts")
      ) {
        const source = await Deno.readTextFile(new URL(entry.name, directory));
        if (
          /from ["'].*\/supabase_(?:secret|publishable)\.ts["']/.test(source)
        ) {
          discovered.push(path);
        }
      }
    }
  }
  await visit(root);
  assertEquals(discovered.sort(), consumers.map(([path]) => path).sort());
  for (const [path, allowLegacy] of consumers) {
    const source = await Deno.readTextFile(new URL(path, root));
    assertEquals(source.includes("allowLegacy: true"), allowLegacy, path);
  }
});

Deno.test("both resolvers refuse legacy by default, including explicit opt-out", () => {
  const originalGet = Deno.env.get;
  const originalError = console.error;
  const events: string[] = [];
  Deno.env.get = (name) =>
    ({
      SUPABASE_ANON_KEY: "FAKE_ANON_SENTINEL",
      SUPABASE_SERVICE_ROLE_KEY: "FAKE_ROLE_SENTINEL",
    } as Record<string, string>)[name];
  console.error = (line: string) => events.push(line);
  try {
    for (
      const [resolve, code] of [
        [requireSupabaseSecretKey, "supabase_secret_key_missing"],
        [requireSupabasePublishableKey, "supabase_publishable_key_missing"],
      ] as const
    ) {
      for (const options of [undefined, {}, { allowLegacy: false }]) {
        assertThrows(() => resolve(options), Error, code);
        assertEquals(JSON.parse(events.at(-1)!), {
          code: "supabase.configuration.blocked",
          errorType: "SupabaseConfigurationError",
          errorCode: code,
        });
      }
    }
    assertEquals(events.some((event) => event.includes("SENTINEL")), false);
  } finally {
    Deno.env.get = originalGet;
    console.error = originalError;
  }
});

for (const [path, optedIn] of consumers) {
  if (optedIn || path.startsWith("_shared/") || path.endsWith("/database.ts")) {
    continue;
  }
  Deno.test(`${path} refuses legacy configuration before serving or I/O`, async () => {
    const originalGet = Deno.env.get;
    const originalServe = Deno.serve;
    const originalFetch = globalThis.fetch;
    const originalError = console.error;
    const events: string[] = [];
    let calls = 0;
    Deno.env.get = (name) =>
      ({
        SUPABASE_URL: "https://supabase.test",
        SUPABASE_SERVICE_ROLE_KEY: "FAKE_ROLE_SENTINEL",
        SUPABASE_ANON_KEY: "FAKE_ANON_SENTINEL",
      } as Record<string, string>)[name];
    Deno.serve = (() => {
      calls++;
      throw new Error("unexpected_serve");
    }) as typeof Deno.serve;
    globalThis.fetch = () => {
      calls++;
      throw new Error("unexpected_fetch");
    };
    console.error = (line: string) => events.push(line);
    try {
      await assertRejects(
        () => import(new URL(`${path}?test=${crypto.randomUUID()}`, root).href),
        Error,
        "supabase_secret_key_missing",
      );
      assertEquals(calls, 0);
      assertEquals(events.length, 1);
      assertEquals(JSON.parse(events[0]), {
        code: "supabase.configuration.blocked",
        errorType: "SupabaseConfigurationError",
        errorCode: "supabase_secret_key_missing",
      });
    } finally {
      Deno.env.get = originalGet;
      Deno.serve = originalServe;
      globalThis.fetch = originalFetch;
      console.error = originalError;
    }
  });
}

Deno.test("operator wrapper and dispatch database reject legacy credentials directly", () => {
  let rejected = 0;
  let requests = 0;
  const transport: typeof fetch = () => {
    requests++;
    throw new Error("unexpected_fetch");
  };
  assertEquals(
    createOperatorClient("https://supabase.test", "FAKE_LEGACY_ROLE", () => {
      rejected++;
    }, transport),
    null,
  );
  assertEquals(
    createDispatchDatabase(
      "https://supabase.test",
      "FAKE_LEGACY_ROLE",
      transport,
    ),
    null,
  );
  assertEquals(rejected, 1);
  assertEquals(requests, 0);
});
