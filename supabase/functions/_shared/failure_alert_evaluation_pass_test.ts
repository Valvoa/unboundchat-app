// SPDX-License-Identifier: MIT
import { assertEquals } from "@std/assert";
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
  CREATE SCHEMA auth;
  CREATE SCHEMA IF NOT EXISTS extensions;
  CREATE SCHEMA storage;
  CREATE SCHEMA graphql_public;
  CREATE TABLE auth.users (id UUID PRIMARY KEY, email TEXT,
    raw_user_meta_data JSONB DEFAULT '{}'::JSONB,
    created_at TIMESTAMPTZ DEFAULT now());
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
  CREATE TABLE storage.buckets (id TEXT PRIMARY KEY, name TEXT);
  CREATE FUNCTION storage.foldername(name TEXT) RETURNS TEXT[]
  LANGUAGE sql IMMUTABLE AS $$ SELECT string_to_array(name, '/') $$;
`;

// The evaluator stops at 4 seconds; each injected delay outlasts it.
const OVER_BUDGET = "4.1";

async function database(): Promise<{ db: PGlite; t1: Date }> {
  const db = await createPGliteMigrationDatabase(PLATFORM);
  try {
    await applyPGliteMigrationChain(db);
    // Cron-monitor rows have their own ordering tests; keep the snapshot to
    // the client keys each scenario seeds.
    await db.exec(
      "UPDATE public.scheduled_job_expectations SET enabled=false",
    );
    const t1 = (await db.query<{ t: Date }>("SELECT now() AS t")).rows[0].t;
    await db.query(
      "UPDATE public.failure_alert_config SET last_evaluated_at=$1::timestamptz-interval '10 minutes'",
      [t1.toISOString()],
    );
    return { db, t1 };
  } catch (error) {
    await db.close();
    throw error;
  }
}

function later(t: Date, minutes: number): Date {
  return new Date(t.getTime() + minutes * 60_000);
}

async function evaluate(db: PGlite, at: Date) {
  await db.query("SELECT public.evaluate_failure_alerts($1::timestamptz)", [
    at.toISOString(),
  ]);
}

async function seed(
  db: PGlite,
  code: string,
  devices: number,
  at: Date,
) {
  await db.query(
    `INSERT INTO public.app_logs
      (event,error_code,device_id,app_version,os_version,created_at,level,message)
    SELECT 'api.provider.failed',$1,'pass-device-'||$1||'-'||d,'1.5.230','Linux',
      $3::timestamptz,'error',''
    FROM generate_series(1,$2::int) d`,
    [code, devices, at.toISOString()],
  );
}

// Read on its own, before any pass column, so a reverted evaluator fails here.
async function health(db: PGlite) {
  return (await db.query<{ health: Date | null }>(
    "SELECT last_evaluated_at AS health FROM public.failure_alert_config WHERE singleton",
  )).rows[0].health;
}

async function evaluator(db: PGlite) {
  return (await db.query<{
    health: Date | null;
    pass_at: Date | null;
    next_metric: number | null;
    pass_metrics: number | null;
    deferred: number | null;
  }>(`SELECT last_evaluated_at AS health, pass_snapshot_at AS pass_at,
      pass_next_metric AS next_metric,
      jsonb_array_length(pass_snapshot) AS pass_metrics,
      pass_deferred_calls AS deferred
    FROM public.failure_alert_config WHERE singleton`)).rows[0];
}

async function incidents(db: PGlite) {
  return (await db.query<{
    error_code: string;
    opened_at: Date;
    last_breach_at: Date;
    recovered_at: Date | null;
  }>(`SELECT error_code,opened_at,last_breach_at,recovered_at
    FROM public.failure_incidents ORDER BY error_code`)).rows;
}

async function outbox(db: PGlite, kind: string) {
  return (await db.query<{ keys: number }>(
    `SELECT jsonb_array_length(payload->'keys') AS keys
    FROM public.failure_alert_outbox WHERE kind=$1 ORDER BY id`,
    [kind],
  )).rows.map((row) => row.keys);
}

Deno.test("failure evaluator: an exhausted snapshot pass keeps old health and resumes the same snapshot", async () => {
  const { db, t1 } = await database();
  try {
    const oldHealth = later(t1, -10);
    await seed(db, "provider_rate_limited", 57, later(t1, -5));
    // The audit's reproduction: snapshot work alone outlasts the budget.
    await db.exec(`
      CREATE SEQUENCE public.snapshot_calls;
      ALTER FUNCTION public.failure_snapshot(timestamptz)
        RENAME TO measured_failure_snapshot;
      CREATE FUNCTION public.failure_snapshot(p_now timestamptz)
      RETURNS jsonb LANGUAGE plpgsql AS $$
      BEGIN
        PERFORM nextval('public.snapshot_calls');
        PERFORM pg_sleep(${OVER_BUDGET});
        RETURN public.measured_failure_snapshot(p_now);
      END $$;`);

    await evaluate(db, t1);
    assertEquals(await health(db), oldHealth);
    assertEquals(await evaluator(db), {
      health: oldHealth,
      pass_at: t1,
      next_metric: 0,
      pass_metrics: 1,
      deferred: 1,
    });
    assertEquals(await incidents(db), []);

    // A recomputed snapshot at t1 would now include this key; the stored one
    // must not, and must not pay for the slow snapshot again.
    await seed(db, "provider_api_error", 6, later(t1, -1));
    await evaluate(db, later(t1, 1));
    assertEquals(await evaluator(db), {
      health: t1,
      pass_at: null,
      next_metric: null,
      pass_metrics: null,
      deferred: null,
    });
    assertEquals(
      (await db.query("SELECT last_value FROM public.snapshot_calls")).rows,
      [{ last_value: 1 }],
    );
    assertEquals(await incidents(db), [{
      error_code: "provider_rate_limited",
      opened_at: t1,
      last_breach_at: t1,
      recovered_at: null,
    }]);
    assertEquals(
      (await db.query(
        "SELECT error_code,last_seen FROM public.failure_keys ORDER BY error_code",
      )).rows,
      [{ error_code: "provider_rate_limited", last_seen: t1 }],
    );
    assertEquals(await outbox(db, "opened"), [1]);

    // A pass that fits its budget behaves as before: one call, its own time.
    await db.exec(`
      DROP FUNCTION public.failure_snapshot(timestamptz);
      ALTER FUNCTION public.measured_failure_snapshot(timestamptz)
        RENAME TO failure_snapshot;`);
    const t3 = later(t1, 2);
    await evaluate(db, t3);
    assertEquals(await evaluator(db), {
      health: t3,
      pass_at: null,
      next_metric: null,
      pass_metrics: null,
      deferred: null,
    });
    assertEquals(await incidents(db), [{
      error_code: "provider_api_error",
      opened_at: t3,
      last_breach_at: t3,
      recovered_at: null,
    }, {
      error_code: "provider_rate_limited",
      opened_at: t1,
      last_breach_at: t3,
      recovered_at: null,
    }]);
    assertEquals(await outbox(db, "opened"), [1, 1]);
  } finally {
    await db.close();
  }
});

Deno.test("failure evaluator: metric and recovery work resumes at its cursor and completes once", async () => {
  const { db, t1 } = await database();
  try {
    const oldHealth = later(t1, -10);
    for (
      const code of [
        "provider_api_error",
        "provider_authentication_failed",
        "provider_rate_limited",
      ]
    ) {
      await seed(db, code, 6, later(t1, -5));
    }
    // Quiet for two hours, so both are due for client recovery.
    await db.query(
      `INSERT INTO public.failure_incidents
        (source,event,error_code,opened_at,last_breach_at,metrics)
      SELECT 'client','api.provider.failed',code,
        $1::timestamptz-interval '3 hours',$1::timestamptz-interval '2 hours',
        jsonb_build_object('source','client','event','api.provider.failed',
          'error_code',code,'rows_hour',0,'devices_hour',0)
      FROM unnest(ARRAY['provider_cancelled','provider_context_length_exceeded']) code`,
      [t1.toISOString()],
    );
    // Every metric attempt is logged, so a restarted pass would log twice.
    // Only the first metric and the first recovery outlast the budget.
    await db.exec(`
      CREATE TABLE public.metric_attempts(error_code text NOT NULL);
      CREATE FUNCTION public.slow_first_metric() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        IF NOT EXISTS (SELECT 1 FROM public.metric_attempts) THEN
          PERFORM pg_sleep(${OVER_BUDGET});
        END IF;
        INSERT INTO public.metric_attempts VALUES (NEW.error_code);
        RETURN NEW;
      END $$;
      CREATE TRIGGER slow_first_metric BEFORE INSERT ON public.failure_keys
        FOR EACH ROW EXECUTE FUNCTION public.slow_first_metric();
      CREATE SEQUENCE public.recoveries;
      CREATE FUNCTION public.slow_first_recovery() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        IF OLD.recovered_at IS NULL AND NEW.recovered_at IS NOT NULL
            AND nextval('public.recoveries')=1 THEN
          PERFORM pg_sleep(${OVER_BUDGET});
        END IF;
        RETURN NEW;
      END $$;
      CREATE TRIGGER slow_first_recovery BEFORE UPDATE ON public.failure_incidents
        FOR EACH ROW EXECUTE FUNCTION public.slow_first_recovery();`);
    const attempts = async () =>
      (await db.query<{ error_code: string; n: number }>(
        `SELECT error_code,count(*)::int AS n FROM public.metric_attempts
        GROUP BY error_code ORDER BY error_code`,
      )).rows;
    const recovered = async () =>
      (await incidents(db)).filter((i) => i.recovered_at !== null)
        .map((i) => ({ error_code: i.error_code, at: i.recovered_at }));

    await evaluate(db, t1);
    assertEquals(await health(db), oldHealth);
    assertEquals(await evaluator(db), {
      health: oldHealth,
      pass_at: t1,
      next_metric: 1,
      pass_metrics: 3,
      deferred: 1,
    });
    assertEquals((await attempts()).length, 1);
    // What an exhausted call found is announced without waiting for health.
    assertEquals(await outbox(db, "opened"), [1]);
    assertEquals(await recovered(), []);
    assertEquals(await outbox(db, "digest"), []);

    await evaluate(db, later(t1, 1));
    assertEquals(await health(db), oldHealth);
    assertEquals(await evaluator(db), {
      health: oldHealth,
      pass_at: t1,
      next_metric: 3,
      pass_metrics: 3,
      deferred: 2,
    });
    assertEquals(await attempts(), [
      { error_code: "provider_api_error", n: 1 },
      { error_code: "provider_authentication_failed", n: 1 },
      { error_code: "provider_rate_limited", n: 1 },
    ]);
    assertEquals(
      (await db.query(
        "SELECT bool_and(last_seen=$1::timestamptz) AS fixed FROM public.failure_keys",
        [t1.toISOString()],
      )).rows,
      [{ fixed: true }],
    );
    assertEquals(await outbox(db, "opened"), [1, 2]);
    assertEquals((await recovered()).length, 1);
    assertEquals(await outbox(db, "digest"), []);

    await evaluate(db, later(t1, 2));
    assertEquals(await evaluator(db), {
      health: t1,
      pass_at: null,
      next_metric: null,
      pass_metrics: null,
      deferred: null,
    });
    assertEquals((await attempts()).length, 3);
    assertEquals(await recovered(), [
      { error_code: "provider_cancelled", at: t1 },
      { error_code: "provider_context_length_exceeded", at: t1 },
    ]);
    assertEquals(await outbox(db, "recovered"), [1, 1]);
    assertEquals(
      (await db.query(
        "SELECT count(*)::int AS n FROM public.failure_incidents WHERE recovered_at IS NULL AND opened_at=$1::timestamptz",
        [t1.toISOString()],
      )).rows,
      [{ n: 3 }],
    );
  } finally {
    await db.close();
  }
});
