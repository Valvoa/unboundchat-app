// SPDX-License-Identifier: MIT
import { PGlite } from "@electric-sql/pglite";
import { assertEquals } from "@std/assert";

const user = "11111111-1111-4111-8111-111111111111";
async function migration(name: string): Promise<string> {
  return await Deno.readTextFile(
    new URL(`../../migrations/${name}`, import.meta.url),
  );
}
function table(source: string, name: string): string {
  const start = source.indexOf(`CREATE TABLE IF NOT EXISTS ${name} (`);
  if (start < 0) throw new Error("Missing fixture table");
  return source.slice(start, source.indexOf("\n);", start) + 3);
}
async function database(): Promise<PGlite> {
  const db = new PGlite();
  await db.waitReady;
  await db.exec(
    `CREATE ROLE anon; CREATE ROLE authenticated; CREATE ROLE service_role;
    CREATE SCHEMA auth; CREATE TABLE auth.users(id UUID PRIMARY KEY);
    INSERT INTO auth.users VALUES ('${user}');`,
  );
  return db;
}
async function scalar<T>(db: PGlite, query: string): Promise<T> {
  return (await db.query<{ value: T }>(query)).rows[0].value;
}

// Actual two-session ordering proof lives in test/postgres/audit_integrity_test.py.
// PGlite can keep the writer's sequential contract in the ordinary Deno gate.
Deno.test("billing migration keeps observation order and per-event deduplication", async () => {
  const db = await database();
  try {
    await db.exec(
      table(
        await migration("20250110_user_subscriptions.sql"),
        "public.user_subscriptions",
      ),
    );
    const hardening = await migration(
      "20260719184200_revenuecat_writer_hardening.sql",
    );
    const start = hardening.indexOf("ALTER TABLE public.user_subscriptions");
    await db.exec(hardening.slice(start, hardening.indexOf(";", start) + 1));
    await db.exec(table(hardening, "public.revenuecat_webhook_events"));
    await db.exec(
      await migration("20260908094100_billing_snapshot_account_lock.sql"),
    );
    const snapshot = (
      observed: number,
      event: string | null = null,
      eventAt: number | null = null,
    ) =>
      db.query<{ value: string }>(
        `SELECT public.apply_revenuecat_subscription_snapshot(
        $1,'customer','free',false,'none',NULL,NULL,false,NULL,now(),NULL,NULL,
        'production',CASE WHEN $3::text IS NULL THEN NULL ELSE 'app' END,$2,$3,$4,CASE WHEN $3::text IS NULL THEN NULL ELSE 'RENEWAL' END) AS value`,
        [user, observed, event, eventAt],
      );
    assertEquals((await snapshot(200)).rows[0].value, "applied");
    assertEquals((await snapshot(100)).rows[0].value, "stale");
    assertEquals(
      (await snapshot(300, "event-1", 300)).rows[0].value,
      "applied",
    );
    assertEquals(
      (await snapshot(300, "event-1", 300)).rows[0].value,
      "duplicate",
    );
    assertEquals((await snapshot(400, "event-2", 299)).rows[0].value, "stale");
    assertEquals(
      await scalar(
        db,
        "SELECT revenuecat_observed_at_ms::int AS value FROM public.user_subscriptions",
      ),
      300,
    );
  } finally {
    await db.close();
  }
});

Deno.test("legacy and current telemetry share device, global and duplicate budgets", async () => {
  const db = await database();
  try {
    await db.exec(
      table(
        await migration("20250101000000_genesis_dashboard_sync_schema.sql"),
        "public.app_logs",
      ),
    );
    const expand = await migration("20260731000000_telemetry_v2_expand.sql");
    await db.exec(
      expand.slice(
        expand.indexOf("ALTER TABLE public.app_logs"),
        expand.indexOf("CREATE OR REPLACE FUNCTION"),
      ),
    );
    await db.exec("ALTER TABLE public.app_logs ADD COLUMN session_id TEXT;");
    await db.exec(
      await migration("20260908094200_shared_telemetry_admission.sql"),
    );
    await db.exec(
      `SELECT public.record_app_log('warning','app_log_warning',p_device_id=>'device-a') FROM generate_series(1,250);
      SELECT public.record_app_log_v2('test.audit.degraded','warning',p_device_id=>'device-a') FROM generate_series(1,251);`,
    );
    assertEquals(
      await scalar(db, "SELECT count(*)::int AS value FROM public.app_logs"),
      500,
    );
    assertEquals(
      await scalar(
        db,
        "SELECT count AS value FROM public.telemetry_ingest_counters WHERE scope='global'",
      ),
      500,
    );
    await db.exec(
      `UPDATE public.telemetry_ingest_counters SET count=19999 WHERE scope='global';
      SELECT public.record_app_log('warning','app_log_warning',p_device_id=>'new-'||i) FROM generate_series(1,2) i;`,
    );
    assertEquals(
      await scalar(db, "SELECT count(*)::int AS value FROM public.app_logs"),
      501,
    );
    await db.exec(
      "TRUNCATE public.app_logs, public.telemetry_ingest_counters;",
    );
    const duplicate =
      "SELECT public.record_app_log_v2('test.audit.degraded','warning',p_device_id=>'device-a',p_client_row_id=>'22222222-2222-4222-8222-222222222222') AS value";
    assertEquals(await scalar(db, duplicate), "recorded");
    assertEquals(await scalar(db, duplicate), "duplicate");
    assertEquals(
      await scalar(
        db,
        "SELECT count AS value FROM public.telemetry_ingest_counters WHERE scope='global'",
      ),
      1,
    );
    assertEquals(
      await scalar(
        db,
        "SELECT has_function_privilege('anon','public.admit_app_log(text)','EXECUTE') AS value",
      ),
      false,
    );
  } finally {
    await db.close();
  }
});
