// SPDX-License-Identifier: MIT
/**
 * Direct INSERTs into public.app_logs used to spend no ingest quota: the
 * 500/device/day cap lived only inside record_app_log and record_app_log_v2,
 * while a database can still have the table INSERT grant of anon/authenticated
 * for apps that predate the RPC. A device already at its cap could
 * therefore keep writing rows through the table.
 *
 * These tests build the whole migration chain on PGlite, restore that
 * grant (the repository chain revoked it in
 * 20260722130000_telemetry_direct_write_cutover.sql), and
 * pin the trigger's contract: charged under the cap, silently dropped at the
 * cap, and never charged twice for one RPC call. Refusal counters use the
 * fixed reason scopes introduced by audit_cloud_admission; untrusted device
 * IDs must not create one dropped-counter row per installation.
 */

import { PGlite } from "@electric-sql/pglite";
import { assertEquals } from "@std/assert";
import {
  applyPGliteMigrationChain,
  createPGliteMigrationDatabase,
} from "./pglite_migration_test_helper.ts";

const DEVICE_CAP = 500;

const SUPABASE_PLATFORM_SHIM = `
  CREATE ROLE anon;
  CREATE ROLE authenticated;
  CREATE ROLE service_role;
  CREATE ROLE authenticator;
  CREATE ROLE supabase_admin;

  CREATE SCHEMA IF NOT EXISTS auth;
  CREATE SCHEMA IF NOT EXISTS extensions;
  CREATE SCHEMA IF NOT EXISTS storage;
  CREATE SCHEMA IF NOT EXISTS graphql_public;

  CREATE TABLE auth.users (
    id UUID PRIMARY KEY,
    email TEXT,
    raw_user_meta_data JSONB DEFAULT '{}'::JSONB,
    created_at TIMESTAMPTZ DEFAULT now()
  );

  CREATE FUNCTION auth.uid() RETURNS UUID LANGUAGE sql STABLE AS $$
    SELECT NULLIF(current_setting('request.jwt.claim.sub', TRUE), '')::UUID
  $$;
  CREATE FUNCTION auth.role() RETURNS TEXT LANGUAGE sql STABLE AS $$
    SELECT NULLIF(current_setting('request.jwt.claim.role', TRUE), '')
  $$;
  CREATE FUNCTION auth.jwt() RETURNS JSONB LANGUAGE sql STABLE AS $$
    SELECT COALESCE(
      NULLIF(current_setting('request.jwt.claims', TRUE), '')::JSONB,
      '{}'::JSONB
    )
  $$;

  CREATE TABLE storage.objects (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    bucket_id TEXT,
    name TEXT,
    owner UUID,
    created_at TIMESTAMPTZ DEFAULT now()
  );
  CREATE TABLE storage.buckets (
    id TEXT PRIMARY KEY,
    name TEXT
  );

  CREATE FUNCTION storage.foldername(name TEXT) RETURNS TEXT[]
  LANGUAGE sql IMMUTABLE AS $$
    SELECT string_to_array(name, '/')
  $$;
`;

/**
 * The repository chain removed the legacy table grant, and the regression only
 * reproduces with it present. Restoring it here is the fixture, not the fix.
 */
const LEGACY_DIRECT_INSERT_GRANT = `
  GRANT INSERT ON public.app_logs TO anon, authenticated;
  CREATE POLICY "Allow anonymous inserts" ON public.app_logs
    FOR INSERT TO anon WITH CHECK (true);
  CREATE POLICY "Allow authenticated inserts" ON public.app_logs
    FOR INSERT TO authenticated WITH CHECK (true);
`;

/**
 * A rebuilt chain leaves service_role without INSERT on app_logs; production
 * has both the blanket service_role grant and BYPASSRLS. Restoring them keeps
 * the maintenance-exemption test about the trigger, not about privileges.
 */
const SERVICE_ROLE_MAINTENANCE_GRANT = `
  ALTER ROLE service_role BYPASSRLS;
  GRANT INSERT ON public.app_logs TO service_role;
`;

async function migratedDatabase(): Promise<PGlite> {
  const db = await createPGliteMigrationDatabase(SUPABASE_PLATFORM_SHIM);
  await applyPGliteMigrationChain(db);
  await db.exec(
    `INSERT INTO auth.users(id) VALUES ('11111111-1111-4111-8111-111111111111');
    INSERT INTO auth.sessions(id,user_id) VALUES ('22222222-2222-4222-8222-222222222222','11111111-1111-4111-8111-111111111111');`,
  );
  await db.exec(LEGACY_DIRECT_INSERT_GRANT);
  await db.exec(SERVICE_ROLE_MAINTENANCE_GRANT);
  return db;
}

async function asRole(
  db: PGlite,
  role: "anon" | "authenticated" | "service_role",
  sql: string,
): Promise<void> {
  await db.query("SELECT set_config('request.jwt.claims', $1, false)", [
    JSON.stringify({
      sub: "11111111-1111-4111-8111-111111111111",
      role,
      session_id: "22222222-2222-4222-8222-222222222222",
    }),
  ]);
  await db.query("SELECT set_config('request.jwt.claim.sub', $1, false)", [
    "11111111-1111-4111-8111-111111111111",
  ]);
  await db.query("SELECT set_config('request.jwt.claim.role', $1, false)", [
    role,
  ]);
  await db.exec(`SET ROLE ${role}`);
  try {
    await db.exec(sql);
  } finally {
    await db.exec("RESET ROLE");
  }
}

function directInsert(deviceId: string): string {
  return `
    INSERT INTO public.app_logs(level, message, device_id)
    VALUES ('info', 'app_started', '${deviceId}')
  `;
}

function rpcCall(deviceId: string, clientRowId: string): string {
  return `
    SELECT public.record_app_log_v2(
      p_event => 'app.startup.ready',
      p_level => 'info',
      p_device_id => '${deviceId}',
      p_client_row_id => '${clientRowId}'::UUID
    )
  `;
}

/** Puts a device at the daily cap without writing 500 rows. */
async function saturateDevice(db: PGlite, deviceId: string): Promise<void> {
  await db.query(
    `INSERT INTO public.telemetry_ingest_counters(scope, day, count)
     VALUES (
       $1,
       (pg_catalog.statement_timestamp() AT TIME ZONE 'UTC')::DATE,
       $2
     )
     ON CONFLICT (scope, day) DO UPDATE SET count = EXCLUDED.count`,
    [`device:${deviceId}`, DEVICE_CAP],
  );
}

async function deviceCounter(db: PGlite, deviceId: string): Promise<number> {
  const result = await db.query<{ count: number }>(
    `SELECT COALESCE(
       (SELECT count FROM public.telemetry_ingest_counters WHERE scope = $1),
       0
     )::INTEGER AS count`,
    [`device:${deviceId}`],
  );
  return result.rows[0].count;
}

async function rowCount(db: PGlite, deviceId: string): Promise<number> {
  const result = await db.query<{ count: number }>(
    "SELECT count(*)::INTEGER AS count FROM public.app_logs WHERE device_id = $1",
    [deviceId],
  );
  return result.rows[0].count;
}

async function dropCount(
  db: PGlite,
  reason = "quota_exceeded",
): Promise<number> {
  const result = await db.query<{ count: number }>(
    `SELECT COALESCE(
       (
         SELECT count FROM public.telemetry_ingest_counters WHERE scope = $1
       ),
       0
     )::INTEGER AS count`,
    [`dropped:${reason}`],
  );
  return result.rows[0].count;
}

async function legacyDropScopeCount(db: PGlite): Promise<number> {
  const result = await db.query<{ count: number }>(
    "SELECT count(*)::INTEGER AS count FROM public.telemetry_ingest_counters WHERE scope LIKE 'dropped:device:%'",
  );
  return result.rows[0].count;
}

async function globalCounter(db: PGlite): Promise<number> {
  const result = await db.query<{ count: number }>(
    "SELECT COALESCE((SELECT count FROM public.telemetry_ingest_counters WHERE scope = 'global'), 0)::INTEGER AS count",
  );
  return result.rows[0].count;
}

Deno.test("a direct insert under the cap is stored and charged", async () => {
  const db = await migratedDatabase();
  try {
    await asRole(db, "anon", directInsert("direct-under-cap"));
    await asRole(db, "authenticated", directInsert("direct-under-cap"));

    assertEquals(await rowCount(db, "direct-under-cap"), 2);
    assertEquals(await deviceCounter(db, "direct-under-cap"), 2);
    assertEquals(await dropCount(db), 0);
  } finally {
    await db.close();
  }
});

Deno.test("a direct insert at the cap is dropped without an error", async () => {
  const db = await migratedDatabase();
  try {
    await saturateDevice(db, "direct-at-cap");

    // No assertRejects: raising would surface in pre-cutover clients and make
    // them retry the write.
    await asRole(db, "anon", directInsert("direct-at-cap"));
    await asRole(db, "authenticated", directInsert("direct-at-cap"));

    assertEquals(await rowCount(db, "direct-at-cap"), 0);
    assertEquals(await deviceCounter(db, "direct-at-cap"), DEVICE_CAP);
    assertEquals(await dropCount(db), 2);
    assertEquals(await legacyDropScopeCount(db), 0);
    assertEquals(await globalCounter(db), 0);
  } finally {
    await db.close();
  }
});

Deno.test("refused device IDs share one reason counter without consuming quota", async () => {
  const db = await migratedDatabase();
  try {
    for (const deviceId of ["first-refused-device", "second-refused-device"]) {
      await saturateDevice(db, deviceId);
      await asRole(db, "anon", directInsert(deviceId));
      assertEquals(await rowCount(db, deviceId), 0);
      assertEquals(await deviceCounter(db, deviceId), DEVICE_CAP);
    }
    assertEquals(await dropCount(db), 2);
    assertEquals(await legacyDropScopeCount(db), 0);
    assertEquals(await globalCounter(db), 0);
    const scopes = await db.query<{ scope: string }>(
      "SELECT scope FROM public.telemetry_ingest_counters WHERE scope LIKE 'dropped:%' ORDER BY scope",
    );
    assertEquals(scopes.rows.map((row) => row.scope), [
      "dropped:quota_exceeded",
    ]);
  } finally {
    await db.close();
  }
});

Deno.test("the RPC path is charged exactly once per recorded row", async () => {
  const db = await migratedDatabase();
  try {
    await asRole(
      db,
      "anon",
      rpcCall("rpc-device", "00000000-0000-4000-8000-000000000001"),
    );
    await asRole(
      db,
      "authenticated",
      rpcCall("rpc-device", "00000000-0000-4000-8000-000000000002"),
    );

    assertEquals(await rowCount(db, "rpc-device"), 2);
    assertEquals(await deviceCounter(db, "rpc-device"), 2);
    assertEquals(await dropCount(db), 0);
  } finally {
    await db.close();
  }
});

Deno.test("an RPC admission cannot pay for a later direct insert", async () => {
  const db = await migratedDatabase();
  try {
    await db.exec("BEGIN");
    await db.exec("SET LOCAL ROLE anon");
    await db.exec(
      rpcCall("mixed-device", "00000000-0000-4000-8000-000000000003"),
    );
    await db.exec(directInsert("mixed-device"));
    await db.exec("COMMIT");

    assertEquals(await rowCount(db, "mixed-device"), 2);
    assertEquals(await deviceCounter(db, "mixed-device"), 2);
  } finally {
    await db.close();
  }
});

Deno.test("an unspent admission expires with its statement", async () => {
  const db = await migratedDatabase();
  try {
    await saturateDevice(db, "stale-credit");
    await db.exec(
      `UPDATE public.telemetry_ingest_counters SET count = ${DEVICE_CAP - 1}
       WHERE scope = 'device:stale-credit'`,
    );

    await db.exec("BEGIN");
    // Admits the last slot without inserting, leaving an unspent credit in the
    // transaction. A later direct insert must not ride on it.
    await db.exec("SELECT public.admit_app_log('stale-credit')");
    await db.exec("SET LOCAL ROLE anon");
    await db.exec(directInsert("stale-credit"));
    await db.exec("COMMIT");

    assertEquals(await rowCount(db, "stale-credit"), 0);
    assertEquals(await deviceCounter(db, "stale-credit"), DEVICE_CAP);
    assertEquals(await dropCount(db), 1);
    assertEquals(await legacyDropScopeCount(db), 0);
    assertEquals(await globalCounter(db), 1);
  } finally {
    await db.close();
  }
});

Deno.test("operational writes stay outside the client ingest budget", async () => {
  const db = await migratedDatabase();
  try {
    await saturateDevice(db, "maintenance-device");

    await asRole(db, "service_role", directInsert("maintenance-device"));
    // No SET ROLE at all: cron jobs and psql sessions run this way.
    await db.exec(directInsert("maintenance-device"));

    assertEquals(await rowCount(db, "maintenance-device"), 2);
    assertEquals(await deviceCounter(db, "maintenance-device"), DEVICE_CAP);
    assertEquals(await dropCount(db), 0);
  } finally {
    await db.close();
  }
});
