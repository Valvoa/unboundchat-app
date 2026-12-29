// SPDX-License-Identifier: MIT
import { PGlite } from "@electric-sql/pglite";
import { assertEquals, assertRejects } from "@std/assert";

const migrationUrl = new URL(
  "../../migrations/20260919181708_developer_contact_anon_rpc.sql",
  import.meta.url,
);
const signature = "public.record_developer_contact(" +
  Array(12).fill("text").join(",") + ")";

async function database(): Promise<PGlite> {
  const db = new PGlite();
  await db.waitReady;
  await db.exec(`
    CREATE ROLE anon;
    CREATE ROLE authenticated;
    CREATE ROLE service_role BYPASSRLS;
    CREATE TABLE public.developer_contacts (
      id UUID DEFAULT gen_random_uuid() PRIMARY KEY,
      created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
      device_id TEXT, user_id UUID, app_version TEXT, platform TEXT,
      os_version TEXT, locale TEXT, reason TEXT NOT NULL, user_note TEXT,
      provider TEXT, model_id TEXT, conversation_local_id BIGINT,
      message_local_id BIGINT, message_role TEXT, message_status TEXT,
      content_excerpt TEXT, image_url TEXT, logs TEXT, metadata JSONB,
      session_id TEXT
    );
    CREATE TABLE public.telemetry_ingest_counters (
      scope TEXT, day DATE, count INTEGER, PRIMARY KEY (scope, day)
    );
    ALTER TABLE public.developer_contacts ENABLE ROW LEVEL SECURITY;
  `);
  // Close even when a missing/broken migration makes setup fail.
  try {
    await db.exec(await Deno.readTextFile(migrationUrl));
    return db;
  } catch (error) {
    await db.close();
    throw error;
  }
}

async function asRole(db: PGlite, role: string, sql: string) {
  await db.exec(`SET ROLE ${role}`);
  try {
    return await db.query(sql);
  } finally {
    await db.exec("RESET ROLE");
  }
}

async function record(db: PGlite, args = "'bug', 'note'") {
  return (await asRole(
    db,
    "anon",
    `SELECT public.record_developer_contact(${args}) AS result`,
  )).rows;
}

Deno.test("anon records exactly the bounded contact columns", async () => {
  const db = await database();
  try {
    assertEquals(
      await record(
        db,
        "'bug', 'note', 'device', 'session', '1.2.3', 'android', '15', 'hr', " +
          "'openrouter', 'model', 'assistant', 'complete'",
      ),
      [{ result: "recorded" }],
    );
    const result = await db.query(`
      SELECT reason, user_note, device_id, session_id, app_version, platform,
        os_version, locale, provider, model_id, message_role, message_status,
        user_id, conversation_local_id, message_local_id, content_excerpt,
        image_url, logs, metadata, created_at IS NOT NULL AS has_timestamp
      FROM public.developer_contacts
    `);
    assertEquals(result.rows, [{
      reason: "bug",
      user_note: "note",
      device_id: "device",
      session_id: "session",
      app_version: "1.2.3",
      platform: "android",
      os_version: "15",
      locale: "hr",
      provider: "openrouter",
      model_id: "model",
      message_role: "assistant",
      message_status: "complete",
      user_id: null,
      conversation_local_id: null,
      message_local_id: null,
      content_excerpt: null,
      image_url: null,
      logs: null,
      metadata: null,
      has_timestamp: true,
    }]);
  } finally {
    await db.close();
  }
});

Deno.test("anon and authenticated have no direct contact table access", async () => {
  const db = await database();
  try {
    for (const role of ["anon", "authenticated"]) {
      for (
        const sql of [
          "INSERT INTO public.developer_contacts DEFAULT VALUES",
          "UPDATE public.developer_contacts SET user_note = 'changed'",
          "DELETE FROM public.developer_contacts",
          "SELECT * FROM public.developer_contacts",
        ]
      ) {
        await assertRejects(() => asRole(db, role, sql));
      }
    }
  } finally {
    await db.close();
  }
});

Deno.test("contact bounds reject invalid arguments with 22023", async () => {
  const db = await database();
  try {
    for (
      const args of [
        "NULL, 'note'",
        "repeat('r', 65), 'note'",
        "'bug', NULL",
        "'bug', ''",
        "'bug', repeat('n', 30001)",
        "'bug', 'note', p_device_id => repeat('d', 129)",
        "'bug', 'note', p_locale => repeat('l', 33)",
      ]
    ) {
      const error = await assertRejects(() => record(db, args));
      assertEquals((error as Error & { code: string }).code, "22023");
    }
    // Pin every optional bound, including empty strings and inclusive maxima.
    for (
      const [key, max] of Object.entries({
        device_id: 128,
        session_id: 128,
        app_version: 64,
        platform: 64,
        os_version: 200,
        locale: 32,
        provider: 120,
        model_id: 200,
        message_role: 32,
        message_status: 32,
      })
    ) {
      for (const length of [0, max + 1]) {
        const error = await assertRejects(() =>
          record(db, `'bug', 'note', p_${key} => repeat('x', ${length})`)
        );
        assertEquals((error as Error & { code: string }).code, "22023");
      }
      assertEquals(
        await record(db, `'bug', 'note', p_${key} => repeat('x', ${max})`),
        [{ result: "recorded" }],
      );
    }
    assertEquals(await record(db, "repeat('r', 64), repeat('n', 30000)"), [{
      result: "recorded",
    }]);
  } finally {
    await db.close();
  }
});

Deno.test("only the three API roles can execute the contact RPC", async () => {
  const db = await database();
  try {
    for (const role of ["public", "anon", "authenticated", "service_role"]) {
      const result = await db.query<{ allowed: boolean }>(
        "SELECT has_function_privilege($1, $2, 'EXECUTE') AS allowed",
        [role, signature],
      );
      assertEquals(result.rows[0].allowed, role !== "public");
    }
  } finally {
    await db.close();
  }
});

Deno.test("global daily cap rejects without consuming either budget", async () => {
  const db = await database();
  try {
    await db.exec(`
      INSERT INTO public.telemetry_ingest_counters VALUES
        ('developer_contacts:global',
         (statement_timestamp() AT TIME ZONE 'UTC')::DATE, 4999);
    `);
    assertEquals(await record(db), [{ result: "recorded" }]);
    assertEquals(await record(db, "'bug', 'note', 'blocked'"), [{
      result: "quota_exceeded",
    }]);
    assertEquals(await record(db), [{ result: "quota_exceeded" }]);
    const counts = await db.query(`
      SELECT scope, count FROM public.telemetry_ingest_counters WHERE count > 0
    `);
    assertEquals(counts.rows, [{
      scope: "developer_contacts:global",
      count: 5000,
    }]);
    assertEquals(
      (await db.query(
        "SELECT count(*)::int AS n FROM public.developer_contacts",
      )).rows,
      [{ n: 1 }],
    );
  } finally {
    await db.close();
  }
});

Deno.test("device daily cap rejects without spending global quota", async () => {
  const db = await database();
  try {
    await db.exec(`
      INSERT INTO public.telemetry_ingest_counters VALUES
        ('developer_contacts:device:full',
         (statement_timestamp() AT TIME ZONE 'UTC')::DATE, 49);
    `);
    assertEquals(await record(db, "'bug', 'note', 'full'"), [{
      result: "recorded",
    }]);
    assertEquals(await record(db, "'bug', 'note', 'full'"), [{
      result: "quota_exceeded",
    }]);
    assertEquals(await record(db, "'bug', 'note', 'other'"), [{
      result: "recorded",
    }]);
    assertEquals(
      (await db.query(`
      SELECT scope, count FROM public.telemetry_ingest_counters ORDER BY scope
    `)).rows,
      [
        { scope: "developer_contacts:device:full", count: 50 },
        { scope: "developer_contacts:device:other", count: 1 },
        { scope: "developer_contacts:global", count: 2 },
      ],
    );
    assertEquals(
      (await db.query(
        "SELECT count(*)::int AS n FROM public.developer_contacts",
      )).rows,
      [{ n: 2 }],
    );
  } finally {
    await db.close();
  }
});
