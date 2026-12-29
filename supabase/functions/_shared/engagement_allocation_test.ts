// SPDX-License-Identifier: MIT
import { assertEquals, assertRejects } from "@std/assert";
import type { PGlite } from "@electric-sql/pglite";
import {
  applyPGliteMigrationChain,
  createPGliteMigrationDatabase,
} from "./pglite_migration_test_helper.ts";

const PLATFORM = `
  CREATE ROLE anon;
  CREATE ROLE authenticated;
  CREATE ROLE service_role;
  CREATE ROLE authenticator;
  CREATE ROLE supabase_admin;
  ALTER DEFAULT PRIVILEGES IN SCHEMA public
    GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO authenticated;
  CREATE SCHEMA auth;
  CREATE SCHEMA IF NOT EXISTS extensions;
  CREATE SCHEMA storage;
  CREATE SCHEMA graphql_public;
  GRANT USAGE ON SCHEMA auth TO authenticated;
  GRANT USAGE ON SCHEMA storage TO authenticated;
  CREATE TABLE auth.users (id UUID PRIMARY KEY, email TEXT,
    raw_user_meta_data JSONB DEFAULT '{}'::JSONB,
    created_at TIMESTAMPTZ DEFAULT now());
  CREATE TABLE auth.sessions (id UUID PRIMARY KEY,
    user_id UUID NOT NULL REFERENCES auth.users(id));
  CREATE FUNCTION auth.uid() RETURNS UUID LANGUAGE sql STABLE AS $$
    SELECT NULLIF(current_setting('request.jwt.claim.sub', TRUE), '')::UUID
  $$;
  CREATE FUNCTION auth.role() RETURNS TEXT LANGUAGE sql STABLE AS $$
    SELECT NULLIF(current_setting('request.jwt.claim.role', TRUE), '')
  $$;
  CREATE FUNCTION auth.jwt() RETURNS JSONB LANGUAGE sql STABLE AS $$
    SELECT COALESCE(NULLIF(current_setting('request.jwt.claims', TRUE), '')::JSONB,
      '{}'::JSONB)
  $$;
  CREATE TABLE storage.objects (id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    bucket_id TEXT, name TEXT, owner UUID,
    created_at TIMESTAMPTZ DEFAULT now());
  ALTER TABLE storage.objects ENABLE ROW LEVEL SECURITY;
  GRANT SELECT, DELETE ON storage.objects TO authenticated;
  CREATE TABLE storage.buckets (id TEXT PRIMARY KEY, name TEXT);
  CREATE FUNCTION storage.foldername(name TEXT) RETURNS TEXT[]
  LANGUAGE sql IMMUTABLE AS $$ SELECT string_to_array(name, '/') $$;
`;

async function database(): Promise<PGlite> {
  const db = await createPGliteMigrationDatabase(PLATFORM);
  await applyPGliteMigrationChain(db);
  return db;
}

Deno.test("anon rotating 20,001 identities shares a 20,000-row engagement allocation cap", async () => {
  const db = await database();
  try {
    await db.exec("SET TIME ZONE 'Pacific/Honolulu'; SET ROLE anon");
    // Model independent requests in bounded transactions, rather than retaining
    // 60,003 subtransactions and tuple versions in one synthetic transaction.
    for (let start = 1; start <= 20001; start += 250) {
      await db.exec(`
      DO $$ BEGIN
        FOR i IN ${start}..${Math.min(start + 249, 20001)} LOOP
          BEGIN
            PERFORM public.record_user_milestone('allocation-' || i, 'install');
          EXCEPTION WHEN SQLSTATE 'PT429' THEN NULL;
          END;
          BEGIN
            PERFORM public.upsert_daily_metric('allocation-' || i,
              '2000-01-01', 'session_count');
          EXCEPTION WHEN SQLSTATE 'PT429' THEN NULL;
          END;
          BEGIN
            PERFORM public.upsert_feature_usage('allocation-' || i,
              'hermes_message', '2000-01-01');
          EXCEPTION WHEN SQLSTATE 'PT429' THEN NULL;
          END;
        END LOOP;
      END $$;
      `);
    }
    await db.exec("RESET ROLE");
    const state = await db.query<
      { rows: number; scopes: number; spent: number }
    >(`
      SELECT
        ((SELECT count(*) FROM public.user_milestones) +
         (SELECT count(*) FROM public.daily_active_users) +
         (SELECT count(*) FROM public.feature_usage))::integer AS rows,
        (SELECT count(*)::integer FROM public.telemetry_ingest_counters) AS scopes,
        (SELECT count FROM public.telemetry_ingest_counters
         WHERE scope='engagement_allocations'
           AND day=(statement_timestamp() AT TIME ZONE 'UTC')::date) AS spent
    `);
    assertEquals(state.rows, [{ rows: 20000, scopes: 1, spent: 20000 }]);

    // All three updates survive exhaustion and do not spend another allowance.
    await db.exec(`
      SET ROLE anon;
      SELECT public.record_user_milestone('allocation-1', 'install', 'updated');
      SELECT public.upsert_daily_metric('allocation-1', '2000-01-01', 'session_count');
      SELECT public.upsert_feature_usage('allocation-1', 'hermes_message', '2000-01-01');
      RESET ROLE;
    `);
    const updates = await db.query(`
      SELECT
        (SELECT app_version FROM public.user_milestones WHERE device_id='allocation-1') AS version,
        (SELECT session_count FROM public.daily_active_users WHERE device_id='allocation-1'
          AND active_date=(statement_timestamp() AT TIME ZONE 'UTC')::date) AS sessions,
        (SELECT usage_count FROM public.feature_usage WHERE device_id='allocation-1'
          AND usage_date=(statement_timestamp() AT TIME ZONE 'UTC')::date) AS uses,
        (SELECT count FROM public.telemetry_ingest_counters
          WHERE scope='engagement_allocations') AS spent
    `);
    assertEquals(updates.rows, [{
      version: "updated",
      sessions: 2,
      uses: 2,
      spent: 20000,
    }]);
  } finally {
    await db.close();
  }
});

const calls = [
  "SELECT public.record_user_milestone('existing', 'install')",
  "SELECT public.upsert_daily_metric('existing', NULL, 'session_count')",
  "SELECT public.upsert_feature_usage('existing', 'hermes_message')",
];

async function rejected(
  db: PGlite,
  sql: string,
  code: string,
  message?: string,
) {
  const error = await assertRejects(() => db.exec(sql));
  assertEquals((error as { code: string }).code, code);
  if (message) assertEquals((error as Error).message, message);
}

Deno.test("engagement retention is service-only and missing/stale proof blocks only allocations", async () => {
  const db = await database();
  try {
    for (const role of ["anon", "authenticated"]) {
      await db.exec(`SET ROLE ${role}`);
      await rejected(db, "SELECT public.retain_engagement_metrics()", "42501");
      await rejected(
        db,
        "SELECT public.admit_engagement_allocation()",
        "42501",
      );
      // Hosted default grants may permit the statement while RLS exposes no
      // rows. Prove both forms of denial leave private state inaccessible.
      if (role === "anon") {
        await rejected(
          db,
          "UPDATE public.telemetry_runtime_state SET value='{}'",
          "42501",
        );
        await rejected(
          db,
          "DELETE FROM public.telemetry_ingest_counters",
          "42501",
        );
      } else {
        assertEquals(
          (await db.query(
            "UPDATE public.telemetry_runtime_state SET value='{}' RETURNING key",
          )).rows,
          [],
        );
        assertEquals(
          (await db.query(
            "DELETE FROM public.telemetry_ingest_counters RETURNING scope",
          )).rows,
          [],
        );
      }
      await rejected(
        db,
        "INSERT INTO public.telemetry_ingest_counters(scope,day,count) VALUES ('engagement_allocations',current_date,0)",
        "42501",
      );
      await rejected(
        db,
        "INSERT INTO public.user_milestones(device_id,milestone) VALUES ('bypass','install')",
        "42501",
      );
      for (const call of calls) await db.exec(call);
      await db.exec("RESET ROLE");
    }
    await db.exec("SET ROLE service_role");
    await rejected(db, "SELECT public.admit_engagement_allocation()", "42501");
    await db.exec("SELECT public.retain_engagement_metrics(); RESET ROLE");
    const job = await db.query(`SELECT schedule, command FROM cron.job
      WHERE jobname='unboundchat-engagement-retention-v1'`);
    assertEquals(job.rows, [{
      schedule: "*/15 * * * *",
      command: "SELECT public.retain_engagement_metrics();",
    }]);

    // Exercise the unchanged fail-closed contract during the recovery cooldown.
    await db.exec(
      "SELECT setval('public.engagement_retention_attempt_epoch', extract(epoch FROM clock_timestamp())::bigint, true)",
    );
    for (
      const sabotage of [
        "UPDATE public.telemetry_runtime_state SET updated_at=clock_timestamp()-interval '31 minutes' WHERE key='engagement_retention'",
        "DELETE FROM public.telemetry_runtime_state WHERE key='engagement_retention'",
        "UPDATE public.telemetry_runtime_state SET value='{}' WHERE key='engagement_retention'",
      ]
    ) {
      await db.exec(sabotage);
      await db.exec("SET ROLE anon");
      for (const call of calls) {
        await db.exec(call);
        await rejected(
          db,
          call.replace("existing", "new"),
          "PT503",
          "engagement_retention_overdue",
        );
      }
      await db.exec("RESET ROLE");
      const spent = await db.query(
        "SELECT count FROM public.telemetry_ingest_counters WHERE scope='engagement_allocations'",
      );
      assertEquals(spent.rows, [{ count: 3 }]);
      await db.exec(
        "SET ROLE service_role; SELECT public.retain_engagement_metrics(); RESET ROLE",
      );
    }
    await db.exec(`BEGIN; SET LOCAL ROLE anon;
      SELECT public.record_user_milestone('rolled-back', 'install'); ROLLBACK;`);
    assertEquals(
      (await db.query(
        "SELECT count FROM public.telemetry_ingest_counters WHERE scope='engagement_allocations'",
      )).rows,
      [{ count: 3 }],
    );
    await db.exec(
      `SET ROLE anon; SELECT public.record_user_milestone('after-recovery', 'install'); RESET ROLE;`,
    );
    assertEquals(
      (await db.query(
        "SELECT count FROM public.telemetry_ingest_counters WHERE scope='engagement_allocations'",
      )).rows,
      [{ count: 4 }],
    );
  } finally {
    await db.close();
  }
});

Deno.test("retention drains indexed 10,000-row batches per table and preserves the UTC cutoff", async () => {
  const db = await database();
  try {
    await db.exec(`
      SET TIME ZONE 'Pacific/Kiritimati';
      INSERT INTO public.user_milestones(device_id,milestone,reached_at)
        SELECT 'expired-' || i, 'install',
          (((statement_timestamp() AT TIME ZONE 'UTC')::date - 211)::timestamp AT TIME ZONE 'UTC')
        FROM generate_series(1,20001) i;
      INSERT INTO public.daily_active_users(device_id,active_date)
        SELECT 'expired-' || i, (statement_timestamp() AT TIME ZONE 'UTC')::date - 211
        FROM generate_series(1,20001) i;
      INSERT INTO public.feature_usage(device_id,feature_name,usage_date)
        SELECT 'expired-' || i, 'hermes_message', (statement_timestamp() AT TIME ZONE 'UTC')::date - 211
        FROM generate_series(1,20001) i;
      INSERT INTO public.user_milestones(device_id,milestone,reached_at)
        VALUES ('boundary', 'install',
          (((statement_timestamp() AT TIME ZONE 'UTC')::date - 210)::timestamp AT TIME ZONE 'UTC'));
      INSERT INTO public.daily_active_users(device_id,active_date)
        VALUES ('boundary', (statement_timestamp() AT TIME ZONE 'UTC')::date - 210);
      INSERT INTO public.feature_usage(device_id,feature_name,usage_date)
        VALUES ('boundary', 'hermes_message', (statement_timestamp() AT TIME ZONE 'UTC')::date - 210);
    `);
    const command =
      (await db.query<{ command: string }>(`SELECT command FROM cron.job
      WHERE jobname='unboundchat-engagement-retention-v1'`)).rows[0].command;
    await db.exec(
      "SELECT setval('public.engagement_retention_attempt_epoch', extract(epoch FROM clock_timestamp())::bigint, true)",
    );
    for (
      const [remaining, deleted, complete] of [
        [10002, 10000, false],
        [2, 10000, false],
        [1, 1, true],
        [1, 0, true],
      ] as const
    ) {
      await db.exec(`SET ROLE service_role; ${command} RESET ROLE;`);
      const result = await db.query(`SELECT
        (SELECT count(*)::integer FROM public.user_milestones) AS milestones,
        (SELECT count(*)::integer FROM public.daily_active_users) AS daily,
        (SELECT count(*)::integer FROM public.feature_usage) AS features,
        value -> 'complete' AS complete,
        value -> 'milestone_rows' AS milestone_rows,
        value -> 'daily_rows' AS daily_rows,
        value -> 'feature_rows' AS feature_rows
        FROM public.telemetry_runtime_state WHERE key='engagement_retention'`);
      assertEquals(result.rows, [{
        milestones: remaining,
        daily: remaining,
        features: remaining,
        complete,
        milestone_rows: deleted,
        daily_rows: deleted,
        feature_rows: deleted,
      }]);
      await db.exec("SET ROLE anon");
      if (!complete) {
        for (const call of calls) {
          await rejected(db, call, "PT503", "engagement_retention_overdue");
        }
      }
      await db.exec("RESET ROLE");
    }
    await db.exec(`SET ROLE anon; ${calls.join(";")}; RESET ROLE;`);
    assertEquals(
      (await db.query(
        "SELECT count FROM public.telemetry_ingest_counters WHERE scope='engagement_allocations'",
      )).rows,
      [{ count: 3 }],
    );
  } finally {
    await db.close();
  }
});

Deno.test("engagement keeps validation and saturation; old UTC counters do not spend today's allowance", async () => {
  const db = await database();
  try {
    await db.exec(`INSERT INTO public.telemetry_ingest_counters(scope,day,count)
      VALUES ('engagement_allocations', (statement_timestamp() AT TIME ZONE 'UTC')::date - 1, 20000);
      SET ROLE anon; ${calls.join(";")}; RESET ROLE;`);
    await db.exec(
      `UPDATE public.daily_active_users SET session_count=10000,messages_sent=1000000,total_duration_seconds=86400;
      UPDATE public.feature_usage SET usage_count=1000000;
      SET ROLE anon;
      ${calls.join(";")};
      SELECT public.upsert_daily_metric('existing', NULL, 'messages_sent', 1000);
      SELECT public.upsert_daily_metric('existing', NULL, 'total_duration_seconds', 86400);
    `,
    );
    for (
      const sql of [
        "SELECT public.record_user_milestone('bad', 'unknown')",
        "SELECT public.record_user_milestone('bad', 'install', p_extra_data => '{\"content\":\"forbidden\"}')",
        "SELECT public.upsert_daily_metric('bad', NULL, 'unknown')",
        "SELECT public.upsert_daily_metric('bad', NULL, 'session_count', 2)",
        "SELECT public.upsert_feature_usage('bad', 'unknown')",
        "SELECT public.upsert_feature_usage('bad', 'hermes_message', NULL, 1001)",
      ]
    ) await rejected(db, sql, "22023");
    await db.exec("RESET ROLE");
    assertEquals(
      (await db.query(
        `SELECT session_count, messages_sent, total_duration_seconds FROM public.daily_active_users`,
      )).rows,
      [{
        session_count: 10000,
        messages_sent: 1000000,
        total_duration_seconds: 86400,
      }],
    );
    assertEquals(
      (await db.query("SELECT usage_count FROM public.feature_usage")).rows,
      [{ usage_count: 1000000 }],
    );
    assertEquals(
      (await db.query(`SELECT count FROM public.telemetry_ingest_counters
      WHERE scope='engagement_allocations' ORDER BY day`)).rows,
      [{ count: 20000 }, { count: 3 }],
    );
  } finally {
    await db.close();
  }
});

Deno.test("recovery: stopped scheduler and 30,001 expired rows per table recover in one admission", async () => {
  const db = await database();
  try {
    await db.exec(`
      SET TIME ZONE 'Pacific/Kiritimati';
      UPDATE cron.job SET active=false WHERE jobname='unboundchat-engagement-retention-v1';
      INSERT INTO public.user_milestones(device_id,milestone,reached_at,app_version,platform,os_version,locale)
        SELECT md5('expired-'||i), 'install',
          (((statement_timestamp() AT TIME ZONE 'UTC')::date - 211)::timestamp AT TIME ZONE 'UTC'),
          '1.5.230','android','Android 16','en-US' FROM generate_series(1,30001) i;
      INSERT INTO public.daily_active_users(device_id,active_date,app_version,session_count,messages_sent,total_duration_seconds)
        SELECT md5('expired-'||i), (statement_timestamp() AT TIME ZONE 'UTC')::date - 211,
          '1.5.230',5,20,300 FROM generate_series(1,30001) i;
      INSERT INTO public.feature_usage(device_id,feature_name,usage_date,usage_count)
        SELECT md5('expired-'||i),'hermes_message', (statement_timestamp() AT TIME ZONE 'UTC')::date - 211,
          20 FROM generate_series(1,30001) i;
      ANALYZE public.user_milestones; ANALYZE public.daily_active_users; ANALYZE public.feature_usage;
      UPDATE public.telemetry_runtime_state SET updated_at=now()-interval '31 minutes' WHERE key='engagement_retention';
      SELECT setval('public.engagement_retention_attempt_epoch',0,true);
      SET ROLE anon;
    `);
    await db.exec(
      "SELECT public.record_user_milestone('recovered-backlog','install')",
    );
    await db.exec("RESET ROLE");
    assertEquals(
      (await db.query(`SELECT
      (SELECT count(*)::int FROM public.user_milestones) AS milestones,
      (SELECT count(*)::int FROM public.daily_active_users) AS daily,
      (SELECT count(*)::int FROM public.feature_usage) AS features,
      (SELECT device_id FROM public.user_milestones) AS admitted,
      (SELECT count FROM public.telemetry_ingest_counters WHERE scope='engagement_allocations') AS spent,
      value->'complete' AS complete, value->'milestone_rows' AS final_pass,
      updated_at>now()-interval '1 minute' AS fresh
      FROM public.telemetry_runtime_state WHERE key='engagement_retention'`))
        .rows,
      [{
        milestones: 1,
        daily: 0,
        features: 0,
        admitted: "recovered-backlog",
        spent: 1,
        complete: true,
        final_pass: 1,
        fresh: true,
      }],
    );
    assertEquals(
      (await db.query(`SELECT active FROM cron.job
      WHERE jobname='unboundchat-engagement-retention-v1'`)).rows,
      [{ active: false }],
    );
  } finally {
    await db.close();
  }
});

Deno.test("recovery: fresh and stale-complete proof admit; above-ceiling recovery is bounded and throttled across rollback", async () => {
  const db = await database();
  try {
    await db.exec(`${calls.join(";")};
      UPDATE public.telemetry_runtime_state SET updated_at=now()-interval '31 minutes' WHERE key='engagement_retention';`);
    await db.exec("SELECT public.record_user_milestone('recovered','install')");
    assertEquals(
      (await db.query(`SELECT value->'complete' AS complete,
      updated_at>now()-interval '1 minute' AS fresh FROM public.telemetry_runtime_state
      WHERE key='engagement_retention'`)).rows,
      [{ complete: true, fresh: true }],
    );
    await db.exec(
      "UPDATE cron.job SET active=false WHERE jobname='unboundchat-engagement-retention-v1'",
    );
    // 150,003 expired rows plus 60,000 current identities, exceeding five passes.
    await db.exec(`
      INSERT INTO public.user_milestones(device_id,milestone,reached_at)
        SELECT 'expired-'||i,'install',now()-interval '211 days' FROM generate_series(1,50001) i;
      INSERT INTO public.daily_active_users(device_id,active_date)
        SELECT 'expired-'||i,(statement_timestamp() AT TIME ZONE 'UTC')::date-211 FROM generate_series(1,50001) i;
      INSERT INTO public.feature_usage(device_id,feature_name,usage_date)
        SELECT 'expired-'||i,'hermes_message',(statement_timestamp() AT TIME ZONE 'UTC')::date-211 FROM generate_series(1,50001) i;
      INSERT INTO public.user_milestones(device_id,milestone)
        SELECT 'current-'||i,'install' FROM generate_series(1,20000) i;
      INSERT INTO public.daily_active_users(device_id,active_date)
        SELECT 'current-'||i,(statement_timestamp() AT TIME ZONE 'UTC')::date FROM generate_series(1,20000) i;
      INSERT INTO public.feature_usage(device_id,feature_name,usage_date)
        SELECT 'current-'||i,'hermes_message',(statement_timestamp() AT TIME ZONE 'UTC')::date FROM generate_series(1,20000) i;
      ANALYZE public.user_milestones; ANALYZE public.daily_active_users; ANALYZE public.feature_usage;
      CREATE SEQUENCE deleted_rows;
      CREATE FUNCTION count_deletion() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN
        PERFORM nextval('public.deleted_rows'); RETURN OLD; END $$;
      CREATE TRIGGER count_deletion BEFORE DELETE ON public.user_milestones FOR EACH ROW EXECUTE FUNCTION count_deletion();
      CREATE TRIGGER count_deletion BEFORE DELETE ON public.daily_active_users FOR EACH ROW EXECUTE FUNCTION count_deletion();
      CREATE TRIGGER count_deletion BEFORE DELETE ON public.feature_usage FOR EACH ROW EXECUTE FUNCTION count_deletion();
      UPDATE public.telemetry_runtime_state SET updated_at=now()-interval '31 minutes' WHERE key='engagement_retention';
      SELECT setval('public.engagement_retention_attempt_epoch',0,true);
    `);
    const started = performance.now();
    await rejected(
      db,
      "SELECT public.record_user_milestone('bounded','install')",
      "PT503",
      "engagement_retention_overdue",
    );
    console.log(
      `Bounded recovery elapsed: ${
        (performance.now() - started).toFixed(1)
      } ms; 210003+ rows, maximum 150000 deletes`,
    );
    assertEquals((await db.query("SELECT last_value FROM deleted_rows")).rows, [
      { last_value: 150000 },
    ]);
    // PT503 rolls back all deletes, the proof and allocation, but not sequences.
    assertEquals(
      (await db.query(`SELECT
      (SELECT count(*)::int FROM public.user_milestones WHERE device_id LIKE 'expired-%') AS milestones,
      (SELECT count(*)::int FROM public.daily_active_users WHERE device_id LIKE 'expired-%') AS daily,
      (SELECT count(*)::int FROM public.feature_usage WHERE device_id LIKE 'expired-%') AS features,
      (SELECT count(*)::int FROM public.user_milestones WHERE device_id='bounded') AS admitted,
      (SELECT count FROM public.telemetry_ingest_counters WHERE scope='engagement_allocations') AS spent,
      updated_at<now()-interval '30 minutes' AS stale
      FROM public.telemetry_runtime_state WHERE key='engagement_retention'`))
        .rows,
      [{
        milestones: 50001,
        daily: 50001,
        features: 50001,
        admitted: 0,
        spent: 4,
        stale: true,
      }],
    );
    const attempt = (await db.query(
      "SELECT last_value FROM public.engagement_retention_attempt_epoch",
    )).rows;
    for (let i = 0; i < 3; i++) {
      await rejected(
        db,
        calls[i].replace("existing", "bounded"),
        "PT503",
        "engagement_retention_overdue",
      );
    }
    assertEquals((await db.query("SELECT last_value FROM deleted_rows")).rows, [
      { last_value: 150000 },
    ]);
    assertEquals(
      (await db.query(
        "SELECT last_value FROM public.engagement_retention_attempt_epoch",
      )).rows,
      attempt,
    );
    // None of the existing-row updates call admission, even when it throws.
    await db.exec(
      `CREATE OR REPLACE FUNCTION public.admit_engagement_allocation()
      RETURNS void LANGUAGE plpgsql AS $$ BEGIN RAISE EXCEPTION 'admission_entered'; END $$;
      ${calls.join(";")};`,
    );
  } finally {
    await db.close();
  }
});

Deno.test("recovery: failed and cancelled retention keep PT503 and a durable cooldown", async () => {
  const db = await database();
  try {
    for (const code of ["XX000", "57014", "55P03"]) {
      await db.exec(
        `UPDATE public.telemetry_runtime_state SET updated_at=now()-interval '31 minutes' WHERE key='engagement_retention';
        SELECT setval('public.engagement_retention_attempt_epoch',0,true);
        CREATE OR REPLACE FUNCTION public.retain_engagement_metrics() RETURNS void LANGUAGE plpgsql AS $$
          BEGIN RAISE EXCEPTION USING ERRCODE='${code}', MESSAGE='CONTENT_SENTINEL'; END $$;`,
      );
      await rejected(
        db,
        "SELECT public.record_user_milestone('failed','install')",
        "PT503",
        "engagement_retention_overdue",
      );
      assertEquals(
        (await db.query(
          "SELECT last_value>0 AS attempted FROM public.engagement_retention_attempt_epoch",
        )).rows,
        [{ attempted: true }],
      );
    }
  } finally {
    await db.close();
  }
});

Deno.test("cron monitor: grace, missing, inactive, late, failed; independent claim opens and recovers incidents", async () => {
  const db = await database();
  try {
    assertEquals(
      (await db.query(
        "SELECT * FROM public.scheduled_job_failure_metrics(now())",
      )).rows,
      [],
    );
    await db.exec(
      `UPDATE public.scheduled_job_expectations SET installed_at=now()-interval '10 minutes';
      INSERT INTO cron.job_run_details(jobid,status,start_time,end_time)
        SELECT jobid,'succeeded',now()-interval '1 minute',now()-interval '1 minute' FROM cron.job;
      DELETE FROM cron.job WHERE jobname='unboundchat-app-logs-retention-v1';
      UPDATE cron.job SET active=false WHERE jobname='unboundchat-sync-notification-expiry-v1';
      UPDATE cron.job_run_details SET end_time=now()-interval '21 minutes'
        WHERE jobid=(SELECT jobid FROM cron.job WHERE jobname='unboundchat-engagement-retention-v1');
      INSERT INTO cron.job_run_details(jobid,status,start_time,end_time)
        SELECT jobid,'failed',now(),now() FROM cron.job WHERE jobname='unboundchat-account-deletion-v1';`,
    );
    const failures = await db.query(
      `SELECT m->>'error_code' AS code FROM jsonb_array_elements(public.failure_snapshot(now())) m
      WHERE m->>'source'='scheduled_job' AND (m->>'rows_hour')::int>0 ORDER BY code`,
    );
    assertEquals(failures.rows, [
      { code: "scheduled_job_failed" },
      { code: "scheduled_job_inactive" },
      { code: "scheduled_job_late" },
      { code: "scheduled_job_missing" },
    ]);
    assertEquals(
      (await db.query(`SELECT count(*)::int AS n FROM public.failure_registry
      WHERE kind='code' AND token IN ('scheduled_job_missing','scheduled_job_inactive',
        'scheduled_job_failed','scheduled_job_late')`)).rows,
      [{ n: 4 }],
    );
    // No cron evaluator invocation: the relay claim itself discovers failure.
    await db.exec("SELECT public.claim_failure_alert()");
    assertEquals(
      (await db.query(
        "SELECT count(*)::int AS n FROM public.failure_incidents WHERE source='scheduled_job' AND recovered_at IS NULL",
      )).rows,
      [{ n: 4 }],
    );
    // A disabled expectation also recovers with healthy metrics.
    await db.exec(`UPDATE public.scheduled_job_expectations SET enabled=false
      WHERE jobname='unboundchat-sync-notification-expiry-v1'`);
    await db.exec(`UPDATE cron.job SET active=true;
      SELECT cron.schedule('unboundchat-app-logs-retention-v1','17 3 * * *','SELECT 1');
      INSERT INTO cron.job_run_details(jobid,status,start_time,end_time)
        SELECT jobid,'succeeded',now(),now() FROM cron.job;
      UPDATE public.failure_incidents SET last_breach_at=now()-interval '61 minutes';
      SELECT public.evaluate_failure_alerts();`);
    assertEquals(
      (await db.query(
        "SELECT count(*)::int AS n FROM public.failure_incidents WHERE source='scheduled_job' AND recovered_at IS NULL",
      )).rows,
      [{ n: 0 }],
    );
    assertEquals(
      (await db.query(`SELECT
      count(*)::int AS n,
      bool_and((m->>'rows_hour')::int=0 AND (m->>'rows_day')::int=0) AS healthy
      FROM public.failure_alert_outbox o,
        jsonb_array_elements(o.payload->'keys') m
      WHERE o.kind='recovered' AND m->>'source'='scheduled_job'`)).rows,
      [{ n: 4, healthy: true }],
    );
    assertEquals(
      (await db.query(
        `SELECT bool_and((metrics->>'rows_hour')::int=0) AS healthy
      FROM public.failure_incidents WHERE source='scheduled_job'`,
      )).rows,
      [{ healthy: true }],
    );
  } finally {
    await db.close();
  }
});

Deno.test("recovery migration reapplies without resetting deployment grace or attempt clock", async () => {
  const db = await database();
  try {
    await db.exec(
      `SELECT setval('public.engagement_retention_attempt_epoch',12345,true);
      UPDATE public.scheduled_job_expectations SET installed_at='2026-01-01Z';`,
    );
    await db.exec(
      await Deno.readTextFile(
        new URL(
          "../../migrations/20261109120300_engagement_recovery_cron_health.sql",
          import.meta.url,
        ),
      ),
    );
    assertEquals(
      (await db.query(
        "SELECT last_value FROM public.engagement_retention_attempt_epoch",
      )).rows,
      [{ last_value: 12345 }],
    );
    assertEquals(
      (await db.query(
        "SELECT count(*)::int AS n FROM public.scheduled_job_expectations WHERE installed_at<='2026-01-01Z'",
      )).rows,
      [{ n: 11 }],
    );
    for (const role of ["anon", "authenticated", "service_role"]) {
      assertEquals(
        (await db.query(
          "SELECT has_sequence_privilege($1,'public.engagement_retention_attempt_epoch','USAGE,SELECT,UPDATE') AS access",
          [role],
        )).rows,
        [{ access: false }],
      );
    }
    await db.exec("SELECT public.configure_developer_contact_retention(true)");
    assertEquals(
      (await db.query(
        "SELECT enabled,installed_at>now()-interval '1 minute' AS fresh FROM public.scheduled_job_expectations WHERE jobname='unboundchat-developer-contact-retention-v1'",
      )).rows,
      [{ enabled: true, fresh: true }],
    );
    await db.exec("SELECT public.configure_developer_contact_retention(false)");
    assertEquals(
      (await db.query(
        "SELECT enabled FROM public.scheduled_job_expectations WHERE jobname='unboundchat-developer-contact-retention-v1'",
      )).rows,
      [{ enabled: false }],
    );
  } finally {
    await db.close();
  }
});

Deno.test("cron monitor: absent dormant Cloud job is not expected", async () => {
  const db = await database();
  try {
    // Full-chain fixtures install Cloud; model production's deliberately omitted
    // Cloud migrations before installing the new monitor.
    await db.exec(
      `DELETE FROM cron.job WHERE jobname='cloud-account-maintenance';
      DELETE FROM public.scheduled_job_expectations WHERE jobname='cloud-account-maintenance';`,
    );
    await db.exec(
      await Deno.readTextFile(
        new URL(
          "../../migrations/20261109120300_engagement_recovery_cron_health.sql",
          import.meta.url,
        ),
      ),
    );
    assertEquals(
      (await db.query(`SELECT enabled FROM public.scheduled_job_expectations
      WHERE jobname='cloud-account-maintenance'`)).rows,
      [{ enabled: false }],
    );
    await db.exec(
      "UPDATE public.scheduled_job_expectations SET installed_at=now()-interval '3 days'",
    );
    assertEquals(
      (await db.query(
        `SELECT m FROM public.scheduled_job_failure_metrics(now()) m
      WHERE m->>'event'='scheduled.cloud_account_maintenance.failed'`,
      )).rows,
      [],
    );
    await db.exec("SELECT public.evaluate_failure_alerts()");
    assertEquals(
      (await db.query(`SELECT id FROM public.failure_incidents
      WHERE event='scheduled.cloud_account_maintenance.failed'`)).rows,
      [],
    );
  } finally {
    await db.close();
  }
});

Deno.test("cron monitor: existing snapshot projection and ordering stay intact", async () => {
  const db = await database();
  try {
    const previous = await Deno.readTextFile(
      new URL(
        "../../migrations/20261109120100_failure_snapshot_current_breaches.sql",
        import.meta.url,
      ),
    );
    const definition = previous.slice(
      previous.indexOf("CREATE OR REPLACE FUNCTION"),
      previous.indexOf("\nCOMMIT;"),
    );
    await db.exec(
      definition.replace(
        "public.failure_snapshot(",
        "public.prior_failure_snapshot(",
      ),
    );
    await db.exec(`INSERT INTO public.app_logs
      (event,error_code,device_id,app_version,os_version,created_at,level,message)
      VALUES ('api.provider.failed','provider_rate_limited','fixture-device','1.5.230','Linux',now()-interval '5 minutes','error','');
      INSERT INTO public.failure_proxy_buckets
        (bucket_start,operation,reason,status_class,outcome,n)
      VALUES (date_trunc('minute',now())-interval '5 minutes','chat','upstream_http_error',5,'failure',10),
        (date_trunc('minute',now())-interval '5 minutes','chat','upstream_timeout',5,'unknown',3),
        (date_trunc('minute',now())-interval '5 minutes','chat','none',2,'success',20);
      UPDATE public.scheduled_job_expectations SET installed_at=now()-interval '10 minutes';
      INSERT INTO cron.job_run_details(jobid,status,start_time,end_time)
        SELECT jobid,'succeeded',now()-interval '1 minute',now()-interval '1 minute' FROM cron.job;`);
    const snapshots =
      (await db.query<{ old: unknown[]; current: { source: string }[] }>(
        "SELECT public.prior_failure_snapshot(now()) AS old, public.failure_snapshot(now()) AS current",
      )).rows[0];
    assertEquals(
      snapshots.current.filter((m) => m.source !== "scheduled_job"),
      snapshots.old,
    );
    assertEquals(snapshots.old.length, 3);
    // Saturate the prior limit; even unhealthy scheduled jobs cannot evict
    // pre-existing client or proxy candidates.
    await db.exec(`UPDATE public.failure_alert_config SET max_keys=10;
      INSERT INTO public.app_logs
        (event,error_code,device_id,app_version,os_version,created_at,level,message)
      SELECT 'api.fixture_'||i||'.failed','fixture_code','fixture-'||i,
        '1.5.230','Linux',now()-interval '5 minutes','error',''
      FROM generate_series(1,20) i;
      UPDATE cron.job SET active=false;`);
    const capped =
      (await db.query<{ old: unknown[]; current: { source: string }[] }>(
        "SELECT public.prior_failure_snapshot(now()) AS old, public.failure_snapshot(now()) AS current",
      )).rows[0];
    assertEquals(capped.old.length, 10);
    assertEquals(
      capped.current.filter((m) => m.source !== "scheduled_job"),
      capped.old,
    );
    assertEquals(
      capped.current.some((m) => m.source === "scheduled_job"),
      true,
    );
    // Mechanical comparison also protects every aggregation and ranking branch,
    // including branches not exercised by the small fixture above.
    const migration = await Deno.readTextFile(
      new URL(
        "../../migrations/20261109120300_engagement_recovery_cron_health.sql",
        import.meta.url,
      ),
    );
    const start = migration.indexOf(
      "CREATE OR REPLACE FUNCTION public.failure_snapshot(",
    );
    const end = migration.indexOf(
      "\nCREATE OR REPLACE FUNCTION public.evaluate_failure_alerts",
      start,
    );
    const restored = migration.slice(start, end).replace(
      "-- Preserve every previously selected client/proxy row and its relative order.\n" +
        "-- Operational metrics are additive; they never consume the legacy max_keys.\n" +
        "SELECT coalesce((SELECT jsonb_agg(metric ORDER BY metric->>'event')\n" +
        "  FROM public.scheduled_job_failure_metrics(p_now) metric), '[]'::jsonb) ||\n  ",
      "SELECT ",
    );
    assertEquals(restored.trim(), definition.trim());
  } finally {
    await db.close();
  }
});
