// SPDX-License-Identifier: MIT
import { PGlite } from "@electric-sql/pglite";
import { assert, assertEquals, assertMatch } from "@std/assert";
import {
  applyPGliteMigrationChain,
  createPGliteMigrationDatabase,
} from "./pglite_migration_test_helper.ts";

const migrationUrl = new URL(
  "../../migrations/20260731000000_telemetry_v2_expand.sql",
  import.meta.url,
);
const sessionMigrationUrl = new URL(
  "../../migrations/20260802120000_telemetry_session_id.sql",
  import.meta.url,
);
const trailFieldMigrationUrl = new URL(
  "../../migrations/20260802140000_telemetry_trail_field.sql",
  import.meta.url,
);

const PLATFORM_SHIM = `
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

const V2_BASE_SCHEMA = `
  CREATE ROLE anon;
  CREATE ROLE authenticated;
  CREATE ROLE service_role BYPASSRLS;

  GRANT USAGE ON SCHEMA public TO anon, authenticated, service_role;

  CREATE TABLE public.app_logs (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    created_at TIMESTAMPTZ DEFAULT now(),
    level TEXT NOT NULL,
    message TEXT NOT NULL,
    error TEXT,
    stack_trace TEXT,
    device_id TEXT,
    device_model TEXT,
    os_version TEXT,
    app_version TEXT,
    extra_data JSONB
  );
  ALTER TABLE public.app_logs ENABLE ROW LEVEL SECURITY;

  CREATE SCHEMA cron;
  CREATE TABLE cron.job (
    jobid BIGSERIAL PRIMARY KEY,
    schedule TEXT,
    command TEXT,
    jobname TEXT UNIQUE
  );
  CREATE FUNCTION cron.schedule(job_name TEXT, schedule TEXT, command TEXT)
  RETURNS BIGINT LANGUAGE sql AS $$
    INSERT INTO cron.job (schedule, command, jobname)
    VALUES (schedule, command, job_name)
    ON CONFLICT (jobname) DO UPDATE
      SET schedule = EXCLUDED.schedule, command = EXCLUDED.command
    RETURNING jobid
  $$;
  CREATE FUNCTION cron.unschedule(job_name TEXT)
  RETURNS BOOLEAN LANGUAGE sql AS $$
    DELETE FROM cron.job WHERE jobname = job_name RETURNING TRUE
  $$;

  SELECT cron.schedule(
    'unboundchat-app-logs-retention-v1',
    '17 3 * * *',
    'DELETE FROM public.app_logs WHERE created_at < now() - interval ''30 days'''
  );
`;

interface V2Call {
  event?: string;
  level?: string;
  errorCode?: string | null;
  fields?: unknown;
  fieldsSql?: string;
  stackDigest?: string | null;
  deviceId?: string | null;
  clientRowId?: string | null;
  sessionId?: string | null;
}

function sqlLiteral(value: string): string {
  return `'${value.replaceAll("'", "''")}'`;
}

function v2Call(options: V2Call = {}): string {
  const event = options.event ?? "app.startup.ready";
  const level = options.level ?? "info";
  const errorCode = options.errorCode === undefined
    ? "startup_failed"
    : options.errorCode;
  const stackDigest = options.stackDigest === undefined
    ? "abcdef0123456789"
    : options.stackDigest;
  const fieldsSql = options.fieldsSql ??
    (options.fields === null ? "NULL" : `${
      sqlLiteral(JSON.stringify(
        options.fields ?? {
          provider: "openrouter",
          attempt: 2,
          retry: true,
        },
      ))
    }::JSONB`);
  const clientRowId = options.clientRowId === undefined ||
      options.clientRowId === null
    ? "NULL"
    : `${sqlLiteral(options.clientRowId)}::UUID`;

  return `
    SELECT public.record_app_log_v2(
      p_event => ${sqlLiteral(event)},
      p_level => ${sqlLiteral(level)},
      p_error_code => ${errorCode === null ? "NULL" : sqlLiteral(errorCode)},
      p_fields => ${fieldsSql},
      p_stack_digest => ${
    stackDigest === null ? "NULL" : sqlLiteral(stackDigest)
  },
      p_device_id => ${
    options.deviceId === null
      ? "NULL"
      : sqlLiteral(options.deviceId ?? "test-device")
  },
      p_device_model => 'test model',
      p_os_version => 'test os',
      p_app_version => '1.5.90+475',
      p_client_row_id => ${clientRowId},
      p_session_id => ${
    options.sessionId === undefined || options.sessionId === null
      ? "NULL"
      : sqlLiteral(options.sessionId)
  }
    ) AS result
  `;
}

async function migrationSql(): Promise<string> {
  return await Deno.readTextFile(migrationUrl);
}

async function sessionMigrationSql(): Promise<string> {
  return await Deno.readTextFile(sessionMigrationUrl);
}

async function trailFieldMigrationSql(): Promise<string> {
  return await Deno.readTextFile(trailFieldMigrationUrl);
}

async function fullChainDatabase(): Promise<PGlite> {
  const db = await createPGliteMigrationDatabase(PLATFORM_SHIM);
  await applyPGliteMigrationChain(db);
  return db;
}

async function v2Database(): Promise<PGlite> {
  const db = new PGlite();
  await db.waitReady;
  await db.exec(V2_BASE_SCHEMA);
  await db.exec(await migrationSql());
  await db.exec(await sessionMigrationSql());
  await db.exec(await trailFieldMigrationSql());
  return db;
}

async function execAsRole(
  db: PGlite,
  role: "anon" | "authenticated" | "service_role",
  sql: string,
): Promise<void> {
  await db.exec(`SET ROLE ${role}`);
  try {
    await db.exec(sql);
  } finally {
    await db.exec("RESET ROLE");
  }
}

async function callV2(db: PGlite, options: V2Call = {}): Promise<string> {
  const result = await db.query<{ result: string }>(v2Call(options));
  return result.rows[0].result;
}

async function assertSqlState22023(action: () => Promise<unknown>) {
  let caught: unknown;
  try {
    await action();
  } catch (error) {
    caught = error;
  }
  assert(caught, "expected the database to reject invalid input");
  const postgresError = caught as {
    code?: string;
    fields?: { code?: string };
  };
  assertEquals(
    postgresError.code ?? postgresError.fields?.code,
    "22023",
    caught instanceof Error ? caught.message : String(caught),
  );
}

Deno.test("v1 anon client remains compatible after the complete v2 migration chain", async () => {
  const db = await fullChainDatabase();
  try {
    await execAsRole(
      db,
      "anon",
      `SELECT public.record_app_log(
        'warning',
        'app_log_warning',
        'StateError',
        'legacy-device',
        'legacy model',
        'legacy os',
        '1.5.50+435',
        '{"category":"sync"}'::JSONB
      )`,
    );

    const inserted = await db.query<{
      level: string;
      message: string;
      error: string;
      device_id: string;
      device_model: string;
      os_version: string;
      app_version: string;
      metadata_matches: boolean;
      server_timestamp: boolean;
      v2_columns_are_null: boolean;
    }>(`
      SELECT
        level,
        message,
        error,
        device_id,
        device_model,
        os_version,
        app_version,
        extra_data = '{"category":"sync"}'::JSONB AS metadata_matches,
        created_at IS NOT NULL
          AND created_at <= pg_catalog.statement_timestamp()
          AND created_at > pg_catalog.statement_timestamp() - INTERVAL '1 minute'
          AS server_timestamp,
        event IS NULL
          AND error_code IS NULL
          AND fields IS NULL
          AND stack_digest IS NULL
          AND client_row_id IS NULL AS v2_columns_are_null
      FROM public.app_logs
      WHERE device_id = 'legacy-device'
    `);
    assertEquals(inserted.rows, [{
      level: "warning",
      message: "app_log_warning",
      error: "StateError",
      device_id: "legacy-device",
      device_model: "legacy model",
      os_version: "legacy os",
      app_version: "1.5.50+435",
      metadata_matches: true,
      server_timestamp: true,
      v2_columns_are_null: true,
    }]);

    await assertSqlState22023(() =>
      execAsRole(
        db,
        "anon",
        "SELECT public.record_app_log('info', 'attacker_controlled')",
      )
    );

    const shape = await db.query<{
      anon_v1: boolean;
      authenticated_v1: boolean;
      service_v1: boolean;
      v2_exists: boolean;
      old_v2_absent: boolean;
    }>(`
      SELECT
        pg_catalog.has_function_privilege(
          'anon',
          'public.record_app_log(text,text,text,text,text,text,text,jsonb)',
          'EXECUTE'
        ) AS anon_v1,
        pg_catalog.has_function_privilege(
          'authenticated',
          'public.record_app_log(text,text,text,text,text,text,text,jsonb)',
          'EXECUTE'
        ) AS authenticated_v1,
        pg_catalog.has_function_privilege(
          'service_role',
          'public.record_app_log(text,text,text,text,text,text,text,jsonb)',
          'EXECUTE'
        ) AS service_v1,
        pg_catalog.to_regprocedure(
          'public.record_app_log_v2(text,text,text,jsonb,text,text,text,text,text,uuid,text)'
        ) IS NOT NULL AS v2_exists,
        pg_catalog.to_regprocedure(
          'public.record_app_log_v2(text,text,text,jsonb,text,text,text,text,text,uuid)'
        ) IS NULL AS old_v2_absent
    `);
    assertEquals(shape.rows, [{
      anon_v1: true,
      authenticated_v1: true,
      service_v1: true,
      v2_exists: true,
      old_v2_absent: true,
    }]);
  } finally {
    await db.close();
  }
});

Deno.test("v2 records bounded structured fields and rejects its validation matrix", async () => {
  const db = await v2Database();
  try {
    assertEquals(await callV2(db), "recorded");
    const row = await db.query<{
      event: string;
      error_code: string;
      stack_digest: string;
      message_matches: boolean;
      fields_match: boolean;
      legacy_payload_is_null: boolean;
    }>(`
      SELECT
        event,
        error_code,
        stack_digest,
        message = event AS message_matches,
        fields = '{"provider":"openrouter","attempt":2,"retry":true}'::JSONB
          AS fields_match,
        error IS NULL AND stack_trace IS NULL AND extra_data IS NULL
          AS legacy_payload_is_null
      FROM public.app_logs
    `);
    assertEquals(row.rows, [{
      event: "app.startup.ready",
      error_code: "startup_failed",
      stack_digest: "abcdef0123456789",
      message_matches: true,
      fields_match: true,
      legacy_payload_is_null: true,
    }]);

    const tooManyFields = Object.fromEntries(
      Array.from({ length: 17 }, (_, index) => [`key${index}`, index]),
    );
    const oversizedNumber = "1".repeat(2050);
    const tooLongCode = `a${"b".repeat(64)}`;
    const tooLongValue = "a".repeat(81);
    const invalidCalls = [
      v2Call({ event: "App.startup.ready" }),
      v2Call({ level: "warn" }),
      v2Call({ errorCode: "Startup_failed" }),
      v2Call({ errorCode: tooLongCode }),
      v2Call({ errorCode: "1startup_failed" }),
      v2Call({ stackDigest: "ABCDEF0123456789" }),
      v2Call({ fields: tooManyFields }),
      v2Call({
        fieldsSql: `'{"payload":${oversizedNumber}}'::JSONB`,
      }),
      v2Call({ fields: { BadKey: "value" } }),
      v2Call({ fields: { event: "value" } }),
      v2Call({ fields: { context: { nested: "value" } } }),
      v2Call({ fields: { context: tooLongValue } }),
    ];

    for (const invalidCall of invalidCalls) {
      await assertSqlState22023(() => db.exec(invalidCall));
      const count = await db.query<{ count: number }>(
        "SELECT count(*)::INTEGER AS count FROM public.app_logs",
      );
      assertEquals(count.rows[0].count, 1);
    }
  } finally {
    await db.close();
  }
});

Deno.test("latest v2 signature accepts the client shape and rejects a null device id", async () => {
  const db = await v2Database();
  try {
    const clientRowId = "00000000-0000-4000-8000-000000000201";
    assertEquals(
      await callV2(db, {
        event: "analytics.buffer_replay.observed",
        level: "warning",
        errorCode: "telemetry_replay_failed",
        fields: {
          attempt: 1,
          replay: true,
        },
        stackDigest: "abcdef0123456789",
        deviceId: "client-device",
        clientRowId,
        sessionId: "mclient123",
      }),
      "recorded",
    );

    const inserted = await db.query<{
      client_row_id: string;
      device_id: string;
      session_id: string;
    }>(`
      SELECT client_row_id::TEXT, device_id, session_id
      FROM public.app_logs
      WHERE client_row_id = '${clientRowId}'::UUID
    `);
    assertEquals(inserted.rows, [{
      client_row_id: clientRowId,
      device_id: "client-device",
      session_id: "mclient123",
    }]);

    await assertSqlState22023(() =>
      callV2(db, {
        event: "analytics.buffer_replay.observed",
        deviceId: null,
        clientRowId: "00000000-0000-4000-8000-000000000202",
      })
    );
    const count = await db.query<{ count: number }>(
      "SELECT count(*)::INTEGER AS count FROM public.app_logs",
    );
    assertEquals(count.rows[0].count, 1);
  } finally {
    await db.close();
  }
});

Deno.test("v2 client row id makes retries idempotent while null ids remain free", async () => {
  const db = await v2Database();
  try {
    const firstId = "00000000-0000-4000-8000-000000000001";
    const secondId = "00000000-0000-4000-8000-000000000002";
    const thirdId = "00000000-0000-4000-8000-000000000003";

    assertEquals(await callV2(db, { clientRowId: firstId }), "recorded");
    assertEquals(await callV2(db, { clientRowId: firstId }), "duplicate");
    assertEquals(await callV2(db, { clientRowId: secondId }), "recorded");
    assertEquals(await callV2(db, { clientRowId: thirdId }), "recorded");
    assertEquals(await callV2(db, { clientRowId: null }), "recorded");
    assertEquals(await callV2(db, { clientRowId: null }), "recorded");

    const rows = await db.query<{
      row_count: number;
      distinct_non_null_ids: number;
      global_count: number;
    }>(`
      SELECT
        (SELECT count(*)::INTEGER FROM public.app_logs) AS row_count,
        (
          SELECT count(DISTINCT client_row_id)::INTEGER
          FROM public.app_logs
        ) AS distinct_non_null_ids,
        (
          SELECT count
          FROM public.telemetry_ingest_counters
          WHERE scope = 'global'
        ) AS global_count
    `);
    assertEquals(rows.rows, [{
      row_count: 5,
      distinct_non_null_ids: 3,
      global_count: 5,
    }]);
  } finally {
    await db.close();
  }
});

Deno.test("v2 stores a bounded session id and keeps it optional", async () => {
  const db = await v2Database();
  try {
    assertEquals(
      await callV2(db, {
        clientRowId: "00000000-0000-4000-8000-000000000101",
      }),
      "recorded",
    );
    assertEquals(
      await callV2(db, {
        clientRowId: "00000000-0000-4000-8000-000000000102",
        sessionId: "mabc123",
      }),
      "recorded",
    );
    assertEquals(
      await callV2(db, {
        clientRowId: "00000000-0000-4000-8000-000000000103",
        sessionId: null,
      }),
      "recorded",
    );

    const rows = await db.query<{ session_id: string | null }>(`
      SELECT session_id
      FROM public.app_logs
      ORDER BY client_row_id
    `);
    assertEquals(rows.rows, [
      { session_id: null },
      { session_id: "mabc123" },
      { session_id: null },
    ]);

    for (const sessionId of ["", "ABC", "contains-dash", "a".repeat(33)]) {
      await assertSqlState22023(() => db.exec(v2Call({ sessionId })));
    }
  } finally {
    await db.close();
  }
});

Deno.test("v2 quota atomically admits cap minus one then rejects at the global cap", async () => {
  const db = await v2Database();
  try {
    await db.exec(`
      INSERT INTO public.telemetry_ingest_counters(scope, day, count)
      VALUES (
        'global',
        (pg_catalog.statement_timestamp() AT TIME ZONE 'UTC')::DATE,
        19999
      )
      ON CONFLICT (scope, day) DO UPDATE SET count = EXCLUDED.count
    `);

    assertEquals(
      await callV2(db, {
        deviceId: "quota-device",
        clientRowId: "00000000-0000-4000-8000-000000000010",
      }),
      "recorded",
    );
    assertEquals(
      await callV2(db, {
        deviceId: "quota-device",
        clientRowId: "00000000-0000-4000-8000-000000000011",
      }),
      "quota_exceeded",
    );

    const state = await db.query<{
      rows: number;
      global_count: number;
      device_count: number;
    }>(`
      SELECT
        (SELECT count(*)::INTEGER FROM public.app_logs) AS rows,
        (
          SELECT count
          FROM public.telemetry_ingest_counters
          WHERE scope = 'global'
        ) AS global_count,
        (
          SELECT count
          FROM public.telemetry_ingest_counters
          WHERE scope = 'device:quota-device'
        ) AS device_count
    `);
    assertEquals(state.rows, [{
      rows: 1,
      global_count: 20000,
      device_count: 1,
    }]);
  } finally {
    await db.close();
  }
});

Deno.test("v2 capacity admission uses only present app_logs measurements", async () => {
  const db = await v2Database();
  try {
    await db.exec(`
      UPDATE public.telemetry_runtime_state
      SET value = '{"app_logs_bytes":157286401}'::JSONB
      WHERE key = 'measured'
    `);
    assertEquals(
      await callV2(db, {
        deviceId: "over-budget",
        clientRowId: "00000000-0000-4000-8000-000000000020",
      }),
      "capacity_guard",
    );

    await db.exec(`
      UPDATE public.telemetry_runtime_state
      SET value = '{"app_logs_bytes":157286400}'::JSONB
      WHERE key = 'measured'
    `);
    assertEquals(
      await callV2(db, {
        deviceId: "under-budget",
        clientRowId: "00000000-0000-4000-8000-000000000021",
      }),
      "recorded",
    );

    await db.exec(
      "DELETE FROM public.telemetry_runtime_state WHERE key = 'measured'",
    );
    assertEquals(
      await callV2(db, {
        deviceId: "measurement-absent",
        clientRowId: "00000000-0000-4000-8000-000000000022",
      }),
      "recorded",
    );

    const state = await db.query<{ rows: number; global_count: number }>(`
      SELECT
        (SELECT count(*)::INTEGER FROM public.app_logs) AS rows,
        (
          SELECT count
          FROM public.telemetry_ingest_counters
          WHERE scope = 'global'
        ) AS global_count
    `);
    assertEquals(state.rows, [{ rows: 2, global_count: 2 }]);
  } finally {
    await db.close();
  }
});

Deno.test("v2 reschedules the stable retention job with cleanup and measurement", async () => {
  const db = await v2Database();
  try {
    const jobs = await db.query<{
      jobname: string;
      schedule: string;
      command: string;
    }>(`
      SELECT jobname, schedule, command
      FROM cron.job
      WHERE jobname = 'unboundchat-app-logs-retention-v1'
    `);
    assertEquals(jobs.rows.length, 1);
    assertEquals(jobs.rows[0].jobname, "unboundchat-app-logs-retention-v1");
    assertEquals(jobs.rows[0].schedule, "17 3 * * *");

    const command = jobs.rows[0].command;
    assertMatch(
      command,
      /created_at < pg_catalog\.now\(\) - INTERVAL '30 days'/,
    );
    assertMatch(
      command,
      /pg_catalog\.pg_total_relation_size\('public\.app_logs'\) > budget_bytes/,
    );
    assertMatch(
      command,
      /created_at < pg_catalog\.now\(\) - INTERVAL '7 days'/,
    );
    assertMatch(
      command,
      /DELETE FROM public\.telemetry_ingest_counters[\s\S]+WHERE day </,
    );
    assertMatch(
      command,
      /UPDATE public\.telemetry_runtime_state[\s\S]+'db_bytes'[\s\S]+'app_logs_bytes'[\s\S]+'measured_at'/,
    );
    assertMatch(command, /WHERE key = 'measured'/);
  } finally {
    await db.close();
  }
});

Deno.test("v2 migration transaction contains grants and schema notification", async () => {
  const sql = await migrationSql();
  const begin = sql.indexOf("BEGIN;");
  const revoke = sql.indexOf(
    "REVOKE ALL ON FUNCTION public.record_app_log_v2(",
  );
  const grant = sql.indexOf(
    "GRANT EXECUTE ON FUNCTION public.record_app_log_v2(",
  );
  const notify = sql.indexOf("NOTIFY pgrst, 'reload schema';");
  const commit = sql.lastIndexOf("COMMIT;");

  assert(begin >= 0);
  assert(revoke > begin);
  assert(grant > revoke);
  assert(notify > grant);
  assert(commit > notify);
  assertEquals(sql.trimEnd().endsWith("COMMIT;"), true);
  assertEquals(sql.slice(begin, commit).includes("FROM PUBLIC;"), true);
  assertEquals(
    sql.slice(begin, commit).includes(
      "TO anon, authenticated, service_role;",
    ),
    true,
  );
});

Deno.test("session migration replaces the old overload and restores grants", async () => {
  const sql = await sessionMigrationSql();
  const begin = sql.indexOf("BEGIN;");
  const drop = sql.indexOf(
    "DROP FUNCTION IF EXISTS public.record_app_log_v2(",
  );
  const create = sql.indexOf(
    "CREATE OR REPLACE FUNCTION public.record_app_log_v2(",
  );
  const revoke = sql.indexOf(
    "REVOKE ALL ON FUNCTION public.record_app_log_v2(",
  );
  const grant = sql.indexOf(
    "GRANT EXECUTE ON FUNCTION public.record_app_log_v2(",
  );
  const notify = sql.indexOf("NOTIFY pgrst, 'reload schema';");
  const commit = sql.lastIndexOf("COMMIT;");

  assert(begin >= 0);
  assert(drop > begin);
  assert(create > drop);
  assert(revoke > create);
  assert(grant > revoke);
  assert(notify > grant);
  assert(commit > notify);
  assertEquals(sql.trimEnd().endsWith("COMMIT;"), true);
  assertEquals(sql.slice(begin, commit).includes("FROM PUBLIC;"), true);
  assertEquals(
    sql.slice(begin, commit).includes(
      "TO anon, authenticated, service_role;",
    ),
    true,
  );
});
