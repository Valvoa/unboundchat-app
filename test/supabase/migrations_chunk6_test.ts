// SPDX-License-Identifier: MIT
import { assert, assertEquals, AssertionError, assertRejects } from "@std/assert";
import {
  applyPGliteMigrationChain,
  createPGliteMigrationDatabase,
} from "../../supabase/functions/_shared/pglite_migration_test_helper.ts";

const platform = `
CREATE ROLE anon; CREATE ROLE authenticated; CREATE ROLE service_role;
CREATE ROLE authenticator; CREATE ROLE supabase_admin;
CREATE SCHEMA auth; CREATE SCHEMA IF NOT EXISTS extensions; CREATE SCHEMA storage; CREATE SCHEMA graphql_public;
CREATE TABLE auth.users(id uuid PRIMARY KEY,email text,raw_user_meta_data jsonb DEFAULT '{}',created_at timestamptz DEFAULT now());
CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS $$ SELECT nullif(current_setting('request.jwt.claim.sub',true),'')::uuid $$;
CREATE FUNCTION auth.role() RETURNS text LANGUAGE sql STABLE AS $$ SELECT nullif(current_setting('request.jwt.claim.role',true),'') $$;
CREATE FUNCTION auth.jwt() RETURNS jsonb LANGUAGE sql STABLE AS $$ SELECT coalesce(nullif(current_setting('request.jwt.claims',true),'')::jsonb,'{}') $$;
CREATE TABLE storage.objects(id uuid PRIMARY KEY DEFAULT gen_random_uuid(),bucket_id text,name text,owner uuid,created_at timestamptz DEFAULT now());
CREATE TABLE storage.buckets(id text PRIMARY KEY,name text);
CREATE FUNCTION storage.foldername(name text) RETURNS text[] LANGUAGE sql IMMUTABLE AS $$ SELECT string_to_array(name,'/') $$;
`;

const migrations = new URL("../../supabase/migrations/", import.meta.url);
const refund = "20261109120000_cloud_refund_observation.sql";
const ranking = "20261109120100_failure_snapshot_current_breaches.sql";
const retention = "20261109120200_cloud_outbox_retention.sql";
const account = "11111111-1111-4111-8111-111111111111";

async function sql(name: string) {
  return await Deno.readTextFile(new URL(name, migrations));
}

function originalFunction(source: string, name: string): string {
  const pattern = new RegExp(
    `CREATE (?:OR REPLACE )?FUNCTION public\\.${name}\\([\\s\\S]*?\\$\\$;`,
  );
  const match = source.match(pattern);
  assert(match, `missing original function ${name}`);
  return match[0].replace("CREATE FUNCTION", "CREATE OR REPLACE FUNCTION");
}

Deno.test("chunk 6: additive upgrade regressions with reverted-function controls", async (t) => {
  const db = await createPGliteMigrationDatabase(platform);
  try {
    const files = await applyPGliteMigrationChain(db);
    const chunkMigrations = [refund, ranking, retention];
    assertEquals(
      files.filter((file) => chunkMigrations.includes(file)),
      chunkMigrations,
    );
    const cloud = await sql("20261101000000_cloud_account_authority.sql");
    const legacy = await sql("20261031120000_failure_alert_legacy_uncoded.sql");
    // Emulate an already-deployed head. Historical files are never rewritten.
    await db.exec(originalFunction(cloud, "cloud_project_billing"));
    await db.exec(originalFunction(cloud, "cloud_account_maintenance"));
    await db.exec(originalFunction(legacy, "failure_snapshot"));
    await db.query("INSERT INTO auth.users(id) VALUES($1)", [account]);

    async function project(observed: number, event: number, paid: boolean) {
      await db.query(`SELECT public.cloud_project_billing(
        jsonb_populate_record(NULL::public.user_subscriptions,
          jsonb_build_object('user_id',$1::uuid,'billing_source','revenuecat',
            'revenuecat_environment','production','revenuecat_observed_at_ms',$2::bigint,
            'revenuecat_last_event_at_ms',$3::bigint,'is_pro',$4::boolean,
            'plan_id',CASE WHEN $4 THEN 'pro_yearly' ELSE 'free' END,
            'status',CASE WHEN $4 THEN 'active' ELSE 'none' END,
            'revenuecat_entitlement_id','UnboundChat Pro',
            'revenuecat_product_id','pro_subscription:yearly-plan',
            'subscription_expires_at',now()+interval '300 days')))`,
        [account, observed, event, paid]);
    }
    async function revokedAt() {
      return Number((await db.query<{ n: string }>(
        "SELECT revoked_at::text n FROM cloud_account_billing WHERE account_id=$1",
        [account],
      )).rows[0].n);
    }
    async function pendingCount() {
      return (await db.query<{ n: number }>(
        "SELECT count(*)::int n FROM cloud_update_outbox WHERE completed_at IS NULL",
      )).rows[0].n;
    }
    const observed = Math.floor(Date.now() / 1000) * 1000;
    const renewal = observed - 40 * 86400000;
    await t.step("irmkn: old renewal polls fail before upgrade; observation and sticky cutoff survive upgrade", async () => {
      await project(renewal, renewal, true);
      await db.exec("BEGIN");
      await project(observed, renewal, false);
      await assertRejects(async () => assertEquals(await revokedAt(), observed / 1000), AssertionError);
      await db.exec("ROLLBACK");
      await db.exec(await sql(refund));
      await project(observed, renewal, false);
      assertEquals(await revokedAt(), observed / 1000);
      await project(observed + 86400000, renewal, false);
      assertEquals(await revokedAt(), observed / 1000);
      // A new provider event can establish an earlier cutoff, bounded by observation.
      await project(observed + 2 * 86400000, observed, true);
      await project(observed + 3 * 86400000, observed + 1000, false);
      assertEquals(await revokedAt(), (observed + 1000) / 1000);
    });

    await t.step("h27cl: pending compaction and bounded retention upgrade existing rows", async () => {
      await db.exec("BEGIN");
      await project(observed + 4 * 86400000, observed + 1000, true);
      await assertRejects(async () => assertEquals(await pendingCount(), 1), AssertionError);
      await db.exec("ROLLBACK");
      await db.exec(await sql(retention));
      for (let i = 4; i < 44; i++) {
        await project(observed + i * 86400000, observed + 1000, true);
      }
      assertEquals(await pendingCount(), 1);
      assertEquals(await revokedAt(), 0);
      const latest = (await db.query<{ latest: boolean }>(`SELECT o.revision=b.revision latest
        FROM cloud_update_outbox o JOIN cloud_account_billing b USING(account_id)
        WHERE o.completed_at IS NULL`)).rows;
      assertEquals(latest, [{ latest: true }]);
      // Existing completed evidence: retain seven days, delete at most 1000/tick.
      await db.query(`INSERT INTO cloud_update_outbox(account_id,revision,completed_at)
        SELECT $1::uuid,-i,now()-interval '8 days' FROM generate_series(1,1005) i`, [account]);
      await db.query(`INSERT INTO cloud_update_outbox(account_id,revision,completed_at)
        VALUES($1,-1006,now()-interval '6 days')`, [account]);
      await db.exec("SELECT cloud_account_maintenance()");
      assertEquals((await db.query<{ n: number }>(`SELECT count(*)::int n FROM cloud_update_outbox
        WHERE completed_at<now()-interval '7 days'`)).rows[0].n, 5);
      assertEquals(await pendingCount(), 1);
      await db.exec("SELECT cloud_account_maintenance()");
      assertEquals((await db.query<{ n: number }>("SELECT count(*)::int n FROM cloud_update_outbox")).rows[0].n, 2);
      await db.exec("SELECT cloud_process_updates(100)");
      assertEquals(await pendingCount(), 0);
      // Retirement still removes billing and all remaining work, fencing replay.
      await db.query("SELECT cloud_retire_account($1)", [account]);
      await project(observed + 44 * 86400000, observed + 1000, true);
      assertEquals((await db.query<{ n: number }>("SELECT count(*)::int n FROM cloud_update_outbox")).rows[0].n, 0);
    });

    await t.step("6968y: a 57-device breach outranks ten historical proxy keys after upgrade", async () => {
      await db.exec(`UPDATE failure_alert_config SET max_keys=10;
        INSERT INTO app_logs(created_at,level,message,event,error_code,device_id,app_version)
        SELECT now()-interval '1 minute','error','api.provider.failed','api.provider.failed','provider_invalid_request',
          'fixture-'||i,'1.5.195' FROM generate_series(1,57) i;
        INSERT INTO failure_proxy_buckets(bucket_start,operation,reason,status_class,outcome,n)
        SELECT now()-interval '2 hours','chat','historical_'||i,5,'failure',1000
        FROM generate_series(1,10) i;`);
      async function clientFirst() {
        const value = (await db.query<{ snapshot: { source: string }[] }>(
          "SELECT failure_snapshot(now()) snapshot",
        )).rows[0].snapshot;
        assertEquals(value.length, 10);
        assertEquals(value[0].source, "client");
      }
      await assertRejects(clientFirst, AssertionError);
      await db.exec(await sql(ranking));
      await clientFirst();
      await db.exec("SELECT evaluate_failure_alerts(now())");
      assertEquals((await db.query<{ n: number }>(`SELECT count(*)::int n FROM failure_incidents
        WHERE source='client' AND recovered_at IS NULL`)).rows[0].n, 1);
    });

    await t.step("t1ze9: deployed evaluator aggregates confirmed failures and keeps timeouts distinct", async () => {
      await db.exec(`TRUNCATE app_logs,failure_proxy_buckets,failure_incidents,failure_alert_outbox;
        INSERT INTO failure_proxy_buckets(bucket_start,operation,reason,status_class,outcome,n) VALUES
        (now()-interval '1 minute','chat','upstream_http_error',5,'failure',4),
        (now()-interval '1 minute','chat','stream_incomplete',0,'failure',4),
        (now()-interval '1 minute','chat','upstream_timeout',0,'unknown',4);
        SELECT evaluate_failure_alerts(now());`);
      assertEquals((await db.query<{ event: string; n: number }>(`SELECT event,count(*)::int n
        FROM failure_incidents WHERE recovered_at IS NULL GROUP BY event ORDER BY event`)).rows,
        [{ event: "proxy.chat.failed", n: 2 }]);
      await db.exec(`UPDATE failure_proxy_buckets SET n=5 WHERE outcome='unknown';
        SELECT evaluate_failure_alerts(now());`);
      assertEquals((await db.query<{ n: number }>(`SELECT count(*)::int n FROM failure_incidents
        WHERE event='proxy.chat.timedOut' AND recovered_at IS NULL`)).rows[0].n, 1);
    });
  } finally {
    await db.close();
  }
});
