// SPDX-License-Identifier: MIT
import { PGlite } from "@electric-sql/pglite";
import { assert, assertEquals, assertRejects } from "@std/assert";

const expansionUrl = new URL(
  "../../migrations/20260722120000_telemetry_rpc_expansion.sql",
  import.meta.url,
);
const cutoverUrl = new URL(
  "../../migrations/20260722130000_telemetry_direct_write_cutover.sql",
  import.meta.url,
);
const analyticsServiceUrl = new URL(
  "../../../lib/services/analytics/analytics_service.dart",
  import.meta.url,
);
// Shared RPC sender for app logs and agent tool faults.
const telemetryRpcUrl = new URL(
  "../../../lib/services/analytics/agent_tool_fault_reporting.dart",
  import.meta.url,
);
const engagementServiceUrl = new URL(
  "../../../lib/services/analytics/engagement_analytics_service.dart",
  import.meta.url,
);

async function baseDatabase(): Promise<PGlite> {
  const db = new PGlite();
  await db.waitReady;
  await db.exec(`
    CREATE ROLE anon;
    CREATE ROLE authenticated;
    CREATE ROLE service_role BYPASSRLS;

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
    CREATE TABLE public.user_milestones (
      id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
      device_id TEXT NOT NULL,
      milestone TEXT NOT NULL,
      reached_at TIMESTAMPTZ NOT NULL DEFAULT now(),
      app_version TEXT,
      platform TEXT,
      os_version TEXT,
      locale TEXT,
      extra_data JSONB,
      UNIQUE (device_id, milestone)
    );
    CREATE TABLE public.daily_active_users (
      id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
      device_id TEXT NOT NULL,
      active_date DATE NOT NULL DEFAULT current_date,
      session_count INTEGER NOT NULL DEFAULT 1,
      total_duration_seconds INTEGER NOT NULL DEFAULT 0,
      messages_sent INTEGER NOT NULL DEFAULT 0,
      app_version TEXT,
      created_at TIMESTAMPTZ DEFAULT now(),
      updated_at TIMESTAMPTZ DEFAULT now(),
      UNIQUE (device_id, active_date)
    );
    CREATE TABLE public.feature_usage (
      id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
      device_id TEXT NOT NULL,
      feature_name TEXT NOT NULL,
      usage_date DATE NOT NULL DEFAULT current_date,
      usage_count INTEGER NOT NULL DEFAULT 1,
      created_at TIMESTAMPTZ DEFAULT now(),
      UNIQUE (device_id, feature_name, usage_date)
    );
    CREATE TABLE public.ai_content_reports (
      id UUID PRIMARY KEY DEFAULT gen_random_uuid()
    );
    CREATE TABLE public.developer_contacts (
      id UUID PRIMARY KEY DEFAULT gen_random_uuid()
    );

    ALTER TABLE public.app_logs ENABLE ROW LEVEL SECURITY;
    ALTER TABLE public.user_milestones ENABLE ROW LEVEL SECURITY;
    ALTER TABLE public.daily_active_users ENABLE ROW LEVEL SECURITY;
    ALTER TABLE public.feature_usage ENABLE ROW LEVEL SECURITY;
    ALTER TABLE public.ai_content_reports ENABLE ROW LEVEL SECURITY;
    ALTER TABLE public.developer_contacts ENABLE ROW LEVEL SECURITY;

    CREATE POLICY "Allow anonymous inserts" ON public.app_logs
      FOR INSERT TO anon WITH CHECK (true);
    CREATE POLICY "Allow authenticated inserts" ON public.app_logs
      FOR INSERT TO authenticated WITH CHECK (true);
    CREATE POLICY "anon_insert_milestones" ON public.user_milestones
      FOR INSERT TO anon WITH CHECK (true);
    CREATE POLICY "auth_insert_milestones" ON public.user_milestones
      FOR INSERT TO authenticated WITH CHECK (true);
    CREATE POLICY "anon_insert_ai_content_reports"
      ON public.ai_content_reports FOR INSERT TO anon WITH CHECK (true);
    CREATE POLICY "auth_insert_ai_content_reports"
      ON public.ai_content_reports FOR INSERT TO authenticated WITH CHECK (true);
    CREATE POLICY "anon_insert_developer_contacts"
      ON public.developer_contacts FOR INSERT TO anon WITH CHECK (true);
    CREATE POLICY "auth_insert_developer_contacts"
      ON public.developer_contacts FOR INSERT TO authenticated WITH CHECK (true);

    GRANT USAGE ON SCHEMA public TO anon, authenticated, service_role;
    GRANT INSERT, UPDATE ON ALL TABLES IN SCHEMA public TO anon, authenticated;
    GRANT ALL ON ALL TABLES IN SCHEMA public TO service_role;
  `);
  await db.exec(await Deno.readTextFile(expansionUrl));
  return db;
}

async function asRole(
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

Deno.test("telemetry expansion preserves legacy writes but revokes obsolete reports", async () => {
  const db = await baseDatabase();
  try {
    await asRole(
      db,
      "anon",
      `INSERT INTO public.app_logs(level, message)
       VALUES ('info', 'app_started')`,
    );
    await asRole(
      db,
      "authenticated",
      `INSERT INTO public.user_milestones(device_id, milestone)
       VALUES ('legacy-auth', 'install')`,
    );
    await assertRejects(() =>
      asRole(
        db,
        "anon",
        "INSERT INTO public.ai_content_reports DEFAULT VALUES",
      )
    );
    await assertRejects(() =>
      asRole(
        db,
        "authenticated",
        "INSERT INTO public.developer_contacts DEFAULT VALUES",
      )
    );
  } finally {
    await db.close();
  }
});

Deno.test("anon and authenticated roles can use only bounded telemetry inputs", async () => {
  const db = await baseDatabase();
  try {
    for (const role of ["anon", "authenticated"] as const) {
      await asRole(
        db,
        role,
        `SELECT public.record_app_log(
          'warning',
          'app_log_warning',
          'StateError',
          '${role}-device',
          'test device',
          'test os',
          '1.5.50+435',
          '{"category":"sync"}'::JSONB
        )`,
      );
      await asRole(
        db,
        role,
        `SELECT public.record_user_milestone(
          '${role}-device',
          'api_key_added',
          '1.5.50+435',
          'linux',
          'test os',
          NULL,
          '{"provider":"openRouter"}'::JSONB
        )`,
      );
    }

    await assertRejects(() =>
      asRole(
        db,
        "anon",
        "SELECT public.record_app_log('info', 'attacker_controlled')",
      )
    );
    await assertRejects(() =>
      asRole(
        db,
        "anon",
        `SELECT public.record_app_log(
          'info', 'api_call', NULL, NULL, NULL, NULL, NULL,
          '{"private":"content"}'::JSONB
        )`,
      )
    );
    await assertRejects(() =>
      asRole(
        db,
        "authenticated",
        `SELECT public.record_user_milestone(
          'device', 'install', NULL, NULL, NULL, NULL,
          '{"provider":"openRouter"}'::JSONB
        )`,
      )
    );
  } finally {
    await db.close();
  }
});

Deno.test("aggregate RPCs force UTC dates and saturate counters", async () => {
  const db = await baseDatabase();
  try {
    await db.exec("SET TIME ZONE 'Pacific/Honolulu'");
    await asRole(
      db,
      "anon",
      `SELECT public.upsert_daily_metric(
        p_device_id => 'daily-device',
        p_active_date => DATE '2000-01-01',
        p_field => 'total_duration_seconds',
        p_increment => 86400,
        p_app_version => '1.5.50+435'
      )`,
    );
    await asRole(
      db,
      "anon",
      `SELECT public.upsert_daily_metric(
        p_device_id => 'daily-device',
        p_field => 'total_duration_seconds',
        p_increment => 1
      )`,
    );
    await asRole(
      db,
      "authenticated",
      `SELECT public.upsert_feature_usage(
        p_device_id => 'feature-device',
        p_feature_name => 'web_search',
        p_usage_date => DATE '2000-01-01',
        p_increment => 1000
      )`,
    );

    const daily = await db.query<{
      active_date: string;
      utc_date: string;
      total_duration_seconds: number;
    }>(`
      SELECT active_date::TEXT,
        (statement_timestamp() AT TIME ZONE 'UTC')::DATE::TEXT AS utc_date,
        total_duration_seconds
      FROM public.daily_active_users
      WHERE device_id = 'daily-device'
    `);
    assertEquals(daily.rows[0].active_date, daily.rows[0].utc_date);
    assertEquals(daily.rows[0].total_duration_seconds, 86400);

    const feature = await db.query<{
      usage_date: string;
      utc_date: string;
      usage_count: number;
    }>(`
      SELECT usage_date::TEXT,
        (statement_timestamp() AT TIME ZONE 'UTC')::DATE::TEXT AS utc_date,
        usage_count
      FROM public.feature_usage
      WHERE device_id = 'feature-device'
    `);
    assertEquals(feature.rows[0].usage_date, feature.rows[0].utc_date);
    assertEquals(feature.rows[0].usage_count, 1000);

    await assertRejects(() =>
      asRole(
        db,
        "anon",
        `SELECT public.upsert_daily_metric(
          p_device_id => 'daily-device',
          p_field => 'session_count',
          p_increment => 2
        )`,
      )
    );
    await assertRejects(() =>
      asRole(
        db,
        "anon",
        `SELECT public.upsert_feature_usage(
          p_device_id => 'feature-device',
          p_feature_name => 'arbitrary_feature'
        )`,
      )
    );
  } finally {
    await db.close();
  }
});

Deno.test("cutover removes direct writes without removing RPC access", async () => {
  const db = await baseDatabase();
  try {
    await db.exec(await Deno.readTextFile(cutoverUrl));
    for (const role of ["anon", "authenticated"] as const) {
      await assertRejects(() =>
        asRole(
          db,
          role,
          `INSERT INTO public.app_logs(level, message)
           VALUES ('info', 'app_started')`,
        )
      );
      await assertRejects(() =>
        asRole(
          db,
          role,
          `INSERT INTO public.user_milestones(device_id, milestone)
           VALUES ('direct-${role}', 'install')`,
        )
      );
      await asRole(
        db,
        role,
        `SELECT public.record_app_log('info', 'app_started',
          p_device_id => 'rpc-${role}')`,
      );
    }

    await asRole(
      db,
      "service_role",
      `SELECT public.record_app_log('info', 'app_started',
        p_device_id => 'rpc-service')`,
    );
    await asRole(
      db,
      "service_role",
      `INSERT INTO public.app_logs(level, message)
       VALUES ('info', 'service-maintenance')`,
    );
    const count = await db.query<{ count: number }>(
      "SELECT count(*)::INTEGER AS count FROM public.app_logs",
    );
    assertEquals(count.rows[0].count, 4);
  } finally {
    await db.close();
  }
});

Deno.test("Flutter telemetry uses RPCs and omits caller-owned aggregate dates", async () => {
  const analytics = await Deno.readTextFile(analyticsServiceUrl);
  const telemetryRpc = await Deno.readTextFile(telemetryRpcUrl);
  const engagement = await Deno.readTextFile(engagementServiceUrl);

  assert(telemetryRpc.includes("'record_app_log_v2'"));
  assert(!analytics.includes(".from(SupabaseConfig.logsTable)"));
  assert(!telemetryRpc.includes(".from(SupabaseConfig.logsTable)"));
  assert(engagement.includes("'record_user_milestone'"));
  assert(!engagement.includes(".from(SupabaseConfig.milestonesTable)"));
  assert(!engagement.includes("'p_active_date'"));
  assert(!engagement.includes("'p_usage_date'"));
});
