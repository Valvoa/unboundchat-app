// SPDX-License-Identifier: MIT
import { assertEquals } from "@std/assert";

const functionsRoot = new URL("../", import.meta.url);
const configSource = await Deno.readTextFile(
  new URL("../../config.toml", import.meta.url),
);
const denoConfig = JSON.parse(
  await Deno.readTextFile(new URL("../deno.json", import.meta.url)),
);

function functionSections(source: string): Map<string, Record<string, string>> {
  const result = new Map<string, Record<string, string>>();
  let current: Record<string, string> | null = null;
  for (const rawLine of source.split("\n")) {
    const line = rawLine.replace(/\s+#.*$/, "").trim();
    const section = /^\[functions\.([^\]]+)\]$/.exec(line);
    if (section !== null) {
      current = {};
      result.set(section[1], current);
      continue;
    }
    const setting = /^(\w+)\s*=\s*(.+)$/.exec(line);
    if (current !== null && setting !== null) current[setting[1]] = setting[2];
  }
  return result;
}

Deno.test("every deployed function has an explicit reviewed gateway policy", async () => {
  const expected = new Map<string, boolean>([
    ["delete-user", false],
    ["sync-blob-storage", true],
    ["sync-subscription", true],
    ["revenuecat-webhook", false],
    ["free-tier-proxy", false],
    // Device challenges and the authenticated webhook own admission here.
    ["cloud-grants", false],
    // The relay's dispatch secret is checked in constant time by the handler.
    ["failure-alert-dispatch", false],
  ]);
  const deployed: string[] = [];
  for await (const entry of Deno.readDir(functionsRoot)) {
    if (entry.isDirectory && !entry.name.startsWith("_")) {
      deployed.push(entry.name);
    }
  }
  assertEquals(deployed.sort(), [...expected.keys()].sort());

  const configured = functionSections(configSource);
  assertEquals([...configured.keys()].sort(), [...expected.keys()].sort());
  for (const [name, verifyJwt] of expected) {
    assertEquals(configured.get(name)?.verify_jwt, String(verifyJwt), name);
    assertEquals(
      configured.get(name)?.import_map,
      '"./functions/deno.json"',
      name,
    );
  }
});

Deno.test("the shared import map pins every dependency and freezes its lock", () => {
  assertEquals(denoConfig.lock, { path: "./deno.lock", frozen: true });
  assertEquals(denoConfig.imports, {
    "@std/assert": "jsr:@std/assert@1.0.14",
    "@supabase/supabase-js": "npm:@supabase/supabase-js@2.110.7",
    "@aws-sdk/client-s3": "npm:@aws-sdk/client-s3@3.1127.0",
    "@aws-sdk/s3-request-presigner":
      "npm:@aws-sdk/s3-request-presigner@3.1127.0",
    "@electric-sql/pglite": "npm:@electric-sql/pglite@0.5.4",
    "@db/postgres": "jsr:@db/postgres@0.19.5",
  });
});

Deno.test("entrypoints use shared factories for scoped authority", async () => {
  for (const name of ["free-tier-proxy", "sync-subscription", "delete-user"]) {
    const source = await Deno.readTextFile(
      new URL(`${name}/index.ts`, functionsRoot),
    );
    // Free tier excludes the optional legacy privileged key from public admission.
    if (name !== "free-tier-proxy") {
      assertEquals(source.includes("SUPABASE_SERVICE_ROLE_KEY"), false, name);
    }
    assertEquals(source.includes("UNBOUND_SUPABASE_SECRET_KEY"), false, name);
    assertEquals(
      source.includes(
        "const SUPABASE_SECRET_KEY = requireSupabaseSecretKey({ allowLegacy: true })",
      ),
      true,
      name,
    );
    assertEquals(
      source.includes("createSupabaseSecretClient("),
      true,
      name,
    );
  }
  // Cloud and billing retain the bounded operator transport around the shared
  // key/header helper; neither runtime may select its own credential source.
  for (
    const path of ["cloud-grants/index.ts", "revenuecat-webhook/runtime.ts"]
  ) {
    const source = await Deno.readTextFile(new URL(path, functionsRoot));
    assertEquals(source.includes("SUPABASE_SERVICE_ROLE_KEY"), false, path);
    assertEquals(source.includes("UNBOUND_SUPABASE_SECRET_KEY"), false, path);
    assertEquals(source.includes("requireSupabaseSecretKey()"), true, path);
    assertEquals(source.includes("createOperatorClient("), true, path);
  }
  const operator = await Deno.readTextFile(
    new URL("_shared/operator_client.ts", functionsRoot),
  );
  assertEquals(operator.includes("createSupabaseSecretClient("), true);
  const blob = await Deno.readTextFile(
    new URL("sync-blob-storage/index.ts", functionsRoot),
  );
  assertEquals(blob.includes("SUPABASE_SERVICE_ROLE_KEY"), false);
  assertEquals(
    blob.includes("createSupabaseUserClient("),
    true,
  );
});

Deno.test("TypeScript sources use centrally owned dependency aliases", async () => {
  const pending = [functionsRoot];
  while (pending.length > 0) {
    const directory = pending.pop()!;
    for await (const entry of Deno.readDir(directory)) {
      const url = new URL(entry.name, directory);
      if (entry.isDirectory) {
        pending.push(new URL(`${entry.name}/`, directory));
      } else if (entry.isFile && entry.name.endsWith(".ts")) {
        const source = await Deno.readTextFile(url);
        assertEquals(
          /from\s+["'](?:https:|jsr:|npm:)/.test(source),
          false,
          url.pathname,
        );
      }
    }
  }
});
