// SPDX-License-Identifier: MIT
import { assertEquals, assertRejects } from "@std/assert";
import { applyPGliteMigrationChain, createPGliteMigrationDatabase }
  from "../functions/_shared/pglite_migration_test_helper.ts";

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

Deno.test("tool faults use v2 admission, counts, idempotency and private daily view", async () => {
  const db = await createPGliteMigrationDatabase(PLATFORM_SHIM);
  try {
    await applyPGliteMigrationChain(db);
    const fields = JSON.stringify({
      tool: "read_file", stage: "timeout", model: "~deepseek/deepseek-flash-latest",
      count: "3", recoveredCount: "2", unknownEffectCount: "1",
      firstAt: "1792411200000", lastAt: "1792411740000", durationMs: "300",
      droppedByQuota: "5",
    });
    const call = `SELECT public.record_app_log_v2(
      p_event => 'agent.tool_fault.failed', p_level => 'error',
      p_error_code => 'timeout', p_fields => '${fields}'::jsonb,
      p_device_id => 'anonymous-installation', p_app_version => '1.5.170',
      p_client_row_id => '11111111-1111-4111-8111-111111111111') AS result`;
    await db.exec("SET ROLE anon");
    assertEquals((await db.query<{result: string}>(call)).rows[0].result, "recorded");
    assertEquals((await db.query<{result: string}>(call)).rows[0].result, "duplicate");
    await assertRejects(() => db.query("SELECT * FROM public.agent_tool_fault_daily"));
    await db.exec("RESET ROLE");
    const rows = await db.query("SELECT app_version, tool, code, stage, model, faults::int, devices::int, recovered::int FROM public.agent_tool_fault_daily");
    assertEquals(rows.rows, [{
      app_version: "1.5.170", tool: "read_file", code: "timeout", stage: "timeout",
      model: "~deepseek/deepseek-flash-latest", faults: 3, devices: 1, recovered: 2,
    }]);
    await db.exec("SET ROLE service_role");
    assertEquals((await db.query("SELECT * FROM public.agent_tool_fault_daily")).rows.length, 1);
    await assertRejects(() => db.exec("DELETE FROM public.agent_tool_fault_daily"));
    await db.exec("RESET ROLE");
    await db.exec("UPDATE public.telemetry_ingest_counters SET count = 500 WHERE scope = 'device:anonymous-installation'");
    const quotaCall = call.replaceAll("11111111-1111-4111-8111-111111111111", "22222222-2222-4222-8222-222222222222");
    assertEquals((await db.query<{result: string}>(quotaCall)).rows[0].result, "quota_exceeded");
    assertEquals((await db.query("SELECT * FROM public.agent_tool_fault_daily")).rows.length, 1);
  } finally {
    await db.close();
  }
});
