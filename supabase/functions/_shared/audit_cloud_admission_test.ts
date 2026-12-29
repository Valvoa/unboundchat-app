// SPDX-License-Identifier: MIT
import { assert, assertEquals, assertRejects } from "@std/assert";
import type { PGlite } from "@electric-sql/pglite";
import {
  applyPGliteMigrationChain,
  createPGliteMigrationDatabase,
} from "./pglite_migration_test_helper.ts";
import {
  type AcceptedWebhookEvent,
  isRevenueCatSnapshotWriteOutcome,
  type RevenueCatSubscriptionSnapshot,
} from "./revenuecat_billing.ts";
import { createRevenueCatWebhookHandler } from "../revenuecat-webhook/handler.ts";

const USER = "11111111-1111-4111-8111-111111111111";
const ERASED = "22222222-2222-4222-8222-222222222222";
const SESSION = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
// Only hosted platform contracts are supplied; every public table and routine
// must come from the complete production migration chain.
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

async function withDatabase(run: (db: PGlite) => Promise<void>) {
  const db = await createPGliteMigrationDatabase(PLATFORM);
  try {
    await applyPGliteMigrationChain(db);
    await run(db);
  } finally {
    await db.close();
  }
}

Deno.test("full-chain refused v1/v2/direct telemetry has bounded counter cardinality", async (t) => {
  // These offsets span more than a day, so at least one local date differs
  // from the UTC admission day regardless of when the test runs.
  for (const timezone of ["Pacific/Kiritimati", "Etc/GMT+12"]) {
    await t.step(timezone, async () => {
      await withDatabase(async (db) => {
        await db.query("SELECT set_config('TimeZone', $1, false)", [timezone]);
        await db.exec(
          `INSERT INTO public.telemetry_ingest_counters(scope,day,count)
      VALUES ('global', (pg_catalog.statement_timestamp() AT TIME ZONE 'UTC')::DATE, 20000);
      DO $$ BEGIN FOR i IN 1..1000 LOOP
        PERFORM public.record_app_log(p_level=>'warning',p_message=>'app_log_warning',p_device_id=>'legacy-'||i);
        PERFORM public.record_app_log_v2(p_event=>'sync.push.failed',p_level=>'warning',p_device_id=>'v2-'||i);
      END LOOP; END $$;
      -- Retained legacy INSERT privilege: the over-cap trigger must discard
      -- the row before the post-cutover RLS policy is checked.
      GRANT INSERT ON public.app_logs TO anon;
      SET ROLE anon;
      DO $$ BEGIN FOR i IN 1..1000 LOOP
        INSERT INTO public.app_logs(level,message,device_id)
          VALUES ('warning','app_log_warning','direct-'||i);
      END LOOP; END $$;
      RESET ROLE;`,
        );
        const counters = await db.query(
          `SELECT scope,count FROM public.telemetry_ingest_counters ORDER BY scope`,
        );
        assertEquals(counters.rows, [
          { scope: "dropped:quota_exceeded", count: 1000 },
          { scope: "global", count: 20000 },
        ]);
        assertEquals(
          (await db.query(`SELECT count(*)::int AS total FROM public.app_logs`))
            .rows,
          [{ total: 0 }],
        );
      });
    });
  }
});

Deno.test("full-chain SSH deletion fence rejects late updates and preserves privileged purge", async () => {
  await withDatabase(async (db) => {
    await db.exec(`INSERT INTO auth.users(id) VALUES ('${USER}');
      INSERT INTO auth.sessions(id,user_id) VALUES ('${SESSION}','${USER}');
      SET request.jwt.claim.sub='${USER}';
      SET request.jwt.claim.role='authenticated';
      SET request.jwt.claims='{"sub":"${USER}","role":"authenticated","session_id":"${SESSION}"}';
      SET ROLE authenticated;
      INSERT INTO public.user_ssh_authority(user_id,reset_generation,ciphertext,nonce)
        VALUES ('${USER}',0,'opaque','nonce');
      RESET ROLE;
      INSERT INTO public.account_deletion_tombstones(user_id,operation_id,capability_hash,caller_kind,actor_user_id)
        VALUES ('${USER}','99999999-9999-4999-8999-999999999999',repeat('a',64),'self','${USER}');
      SET ROLE authenticated;`);
    const error = await assertRejects(() =>
      db.exec(
        `UPDATE public.user_ssh_authority SET revision=2,ciphertext='late' WHERE user_id='${USER}'`,
      )
    );
    assert(error instanceof Error);
    assert(error !== null && typeof error === "object");
    assertEquals(Reflect.get(error, "code"), "55000");
    await db.exec("RESET ROLE");
    assertEquals(
      (await db.query(`SELECT revision::int FROM public.user_ssh_authority`))
        .rows,
      [{ revision: 1 }],
    );
    await db.exec(
      `DELETE FROM public.user_ssh_authority WHERE user_id='${USER}'`,
    );
    assertEquals(
      (await db.query(
        `SELECT count(*)::int AS total FROM public.user_ssh_authority`,
      )).rows,
      [{ total: 0 }],
    );
  });
});

function snapshot(userId: string): RevenueCatSubscriptionSnapshot {
  const now = new Date();
  return {
    user_id: userId,
    revenuecat_app_user_id: userId,
    plan_id: "pro_monthly",
    is_pro: true,
    status: "active",
    subscription_started_at: new Date(now.getTime() - 86400000).toISOString(),
    subscription_expires_at: new Date(now.getTime() + 30 * 86400000)
      .toISOString(),
    auto_renew_enabled: true,
    original_purchase_platform: "play_store",
    current_store: "play_store",
    billing_source: "revenuecat",
    billing_verified_at: now.toISOString(),
    revenuecat_product_id: "pro_subscription:monthly-plan",
    revenuecat_entitlement_id: "UnboundChat Pro",
    revenuecat_environment: "production",
    revenuecat_observed_at_ms: now.getTime(),
    updated_at: now.toISOString(),
  };
}

function transferHandler(db: PGlite, eventOverride?: AcceptedWebhookEvent) {
  const event: AcceptedWebhookEvent = eventOverride ?? {
    eventId: "fixture-transfer",
    eventTimestampMs: Date.now(),
    eventType: "TRANSFER",
    appId: "fixture-app",
    userId: USER,
    affectedUserIds: [ERASED, USER],
    transferAccounts: { sourceUserIds: [ERASED], destinationUserIds: [USER] },
  };
  return createRevenueCatWebhookHandler({
    configured: true,
    authorize: () => true,
    verifySignature: () => Promise.resolve(true),
    validateEvent: () => ({ accepted: true, event }),
    fetchCustomerInfo: () => Promise.resolve({}),
    parseCustomerInfo: (userId) => snapshot(userId),
    applySnapshot: async (s, e) => {
      const result = await db.query<{ outcome: unknown }>(
        `SELECT public.apply_revenuecat_subscription_snapshot(
        $1::uuid,$2::text,$3::text,$4::boolean,$5::text,$6::timestamptz,$7::timestamptz,$8::boolean,
        $9::text,$10::timestamptz,$11::text,$12::text,$13::text,$14::text,$15::bigint,$16::text,$17::bigint,$18::text) AS outcome`,
        [
          s.user_id,
          s.revenuecat_app_user_id,
          s.plan_id,
          s.is_pro,
          s.status,
          s.subscription_started_at,
          s.subscription_expires_at,
          s.auto_renew_enabled,
          s.current_store,
          s.billing_verified_at,
          s.revenuecat_product_id,
          s.revenuecat_entitlement_id,
          s.revenuecat_environment,
          e.appId,
          s.revenuecat_observed_at_ms,
          e.eventId,
          e.eventTimestampMs,
          e.eventType,
        ],
      );
      const outcome = result.rows[0].outcome;
      if (!isRevenueCatSnapshotWriteOutcome(outcome)) {
        throw new Error("unexpected fixture SQL outcome");
      }
      return outcome;
    },
  });
}

const webhookRequest = () =>
  new Request("https://edge.test/revenuecat-webhook", {
    method: "POST",
    body: "{}",
  });

Deno.test("full-chain erased transfer source cannot block a live paid destination or duplicate grant", async () => {
  await withDatabase(async (db) => {
    await db.exec(`INSERT INTO auth.users(id) VALUES ('${USER}')`);
    const handle = transferHandler(db);
    const response = await handle(webhookRequest());
    assertEquals(response.status, 200);
    assertEquals(await response.json(), { success: true, outcome: "applied" });
    assertEquals(
      (await db.query(
        `SELECT user_id,is_pro,plan_id FROM public.user_subscriptions`,
      )).rows,
      [{ user_id: USER, is_pro: true, plan_id: "pro_monthly" }],
    );
    const retry = await handle(webhookRequest());
    assertEquals(await retry.json(), { success: true, outcome: "duplicate" });
    assertEquals(
      (await db.query(
        `SELECT count(*)::int AS total FROM public.revenuecat_webhook_events`,
      )).rows,
      [{ total: 1 }],
    );
  });
});

Deno.test("full-chain genuine billing DB failure stays retryable after retired source", async () => {
  await withDatabase(async (db) => {
    await db.exec(`INSERT INTO auth.users(id) VALUES ('${USER}');
      CREATE FUNCTION public.fixture_billing_failure() RETURNS trigger LANGUAGE plpgsql AS $$
        BEGIN RAISE EXCEPTION 'synthetic write failure' USING ERRCODE='XX000'; END $$;
      CREATE TRIGGER fixture_billing_failure BEFORE INSERT ON public.user_subscriptions
        FOR EACH ROW EXECUTE FUNCTION public.fixture_billing_failure();`);
    const handle = transferHandler(db);
    const response = await handle(webhookRequest());
    assertEquals(response.status, 500);
    assertEquals(await response.json(), {
      error: "subscription_update_failed",
    });
    assertEquals(
      (await db.query(
        `SELECT count(*)::int AS total FROM public.revenuecat_webhook_events`,
      )).rows,
      [{ total: 0 }],
    );
    await db.exec(
      `DROP TRIGGER fixture_billing_failure ON public.user_subscriptions`,
    );
    assertEquals(await (await handle(webhookRequest())).json(), {
      success: true,
      outcome: "applied",
    });
  });
});

Deno.test("full-chain delayed single-account tombstone webhook is terminal without recreating data", async () => {
  await withDatabase(async (db) => {
    await db.exec(`INSERT INTO auth.users(id) VALUES ('${ERASED}');
      INSERT INTO public.account_deletion_tombstones(
        user_id,operation_id,capability_hash,caller_kind,actor_user_id)
      VALUES ('${ERASED}','99999999-9999-4999-8999-999999999999',repeat('b',64),'self','${ERASED}');
      DELETE FROM auth.users WHERE id='${ERASED}';`);
    const handler = transferHandler(db, {
      eventId: "fixture-delayed-retired-renewal",
      eventTimestampMs: Date.now(),
      eventType: "RENEWAL",
      appId: "fixture-app",
      userId: ERASED,
      affectedUserIds: [ERASED],
      transferAccounts: null,
    });
    for (let attempt = 0; attempt < 2; attempt++) {
      const response = await handler(webhookRequest());
      assertEquals(response.status, 200);
      assertEquals(await response.json(), {
        success: true,
        outcome: "account_retired",
      });
    }
    assertEquals(
      (await db.query(`
      SELECT
        (SELECT count(*)::int FROM auth.users WHERE id='${ERASED}') AS users,
        (SELECT count(*)::int FROM public.user_subscriptions WHERE user_id='${ERASED}') AS subscriptions,
        (SELECT count(*)::int FROM public.revenuecat_webhook_events WHERE user_id='${ERASED}') AS events,
        (SELECT count(*)::int FROM public.account_deletion_tombstones WHERE user_id='${ERASED}') AS tombstones
    `)).rows,
      [{ users: 0, subscriptions: 0, events: 0, tombstones: 1 }],
    );
  });
});

Deno.test("full-chain SSH receipt blocks owner and service mutations including another still-live device", async () => {
  await withDatabase(async (db) => {
    const secondSession = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb";
    // Supabase service_role bypasses RLS; its application triggers still run.
    await db.exec(`ALTER ROLE service_role BYPASSRLS;
      GRANT SELECT, INSERT, UPDATE, DELETE ON public.user_ssh_authority TO service_role;
      INSERT INTO auth.users(id) VALUES ('${USER}');
      INSERT INTO auth.sessions(id,user_id) VALUES ('${SESSION}','${USER}'),('${secondSession}','${USER}');
      INSERT INTO public.user_ssh_authority(user_id,reset_generation,ciphertext,nonce)
        VALUES ('${USER}',0,'original-opaque','original-nonce');
      SET request.jwt.claim.sub='${USER}';
      SET request.jwt.claim.role='service_role';
      SELECT * FROM public.begin_account_deletion(
        '${USER}',repeat('c',64),'self','${USER}',
        'required','https://relay.fixture.test','fixture');`);
    assertEquals(
      (await db.query(
        `SELECT status FROM public.account_deletion_receipts WHERE user_id='${USER}'`,
      )).rows,
      [{ status: "quiescing" }],
    );
    for (const role of ["authenticated", "service_role"]) {
      await db.exec(`SET request.jwt.claim.role='${role}';
        SET request.jwt.claims='{"sub":"${USER}","role":"${role}","session_id":"${SESSION}"}';
        SET ROLE ${role};`);
      for (
        const write of [
          `INSERT INTO public.user_ssh_authority(user_id,reset_generation,ciphertext,nonce) VALUES ('${USER}',0,'late','late')`,
          `UPDATE public.user_ssh_authority SET revision=2,ciphertext='late',nonce='late' WHERE user_id='${USER}'`,
        ]
      ) {
        const error = await assertRejects(() => db.exec(write));
        assert(error !== null && typeof error === "object");
        assertEquals(Reflect.get(error, "code"), "55000");
      }
      await db.exec("RESET ROLE");
    }
    assertEquals(
      (await db.query(
        `SELECT revision::int,ciphertext,nonce FROM public.user_ssh_authority WHERE user_id='${USER}'`,
      )).rows,
      [{ revision: 1, ciphertext: "original-opaque", nonce: "original-nonce" }],
    );
    await db.exec(
      `DELETE FROM public.user_ssh_authority WHERE user_id='${USER}';
      SET request.jwt.claim.role='authenticated';
      SET request.jwt.claims='{"sub":"${USER}","role":"authenticated","session_id":"${secondSession}"}';
      SET ROLE authenticated;`,
    );
    const lateDevice = await assertRejects(() =>
      db.exec(
        `INSERT INTO public.user_ssh_authority(user_id,reset_generation,ciphertext,nonce) VALUES ('${USER}',0,'recreated','recreated')`,
      )
    );
    assert(lateDevice !== null && typeof lateDevice === "object");
    assertEquals(Reflect.get(lateDevice, "code"), "55000");
    await db.exec("RESET ROLE");
    assertEquals(
      (await db.query(`SELECT
      (SELECT count(*)::int FROM public.user_ssh_authority WHERE user_id='${USER}') AS authority,
      (SELECT count(*)::int FROM auth.users WHERE id='${USER}') AS users,
      (SELECT count(*)::int FROM auth.sessions WHERE user_id='${USER}') AS sessions`))
        .rows,
      [{ authority: 0, users: 1, sessions: 2 }],
    );
    const triggers = await db.query<{ name: string }>(
      `SELECT tgname AS name FROM pg_trigger
      WHERE tgrelid='public.user_ssh_authority'::regclass AND NOT tgisinternal ORDER BY tgname`,
    );
    assert(
      triggers.rows.some((row) =>
        row.name === "reject_account_deletion_writes"
      ),
    );
    assert(
      triggers.rows.some((row) =>
        row.name === "aa_lock_account_deletion_authority"
      ),
    );
  });
});

Deno.test("full-chain actual receipt purge retains the SSH tombstone fence", async () => {
  await withDatabase(async (db) => {
    // A historical completed receipt is an explicitly supported production
    // input. Exercise the actual purge routine, retaining its exact binding.
    const operation = "99999999-9999-4999-8999-999999999999";
    await db.exec(`INSERT INTO auth.users(id) VALUES ('${USER}');
      INSERT INTO auth.sessions(id,user_id) VALUES ('${SESSION}','${USER}');
      INSERT INTO public.account_deletion_receipts(
        user_id,operation_id,capability_hash,caller_kind,actor_user_id,
        status,quiesce_until,completed_at,expires_at)
      VALUES ('${USER}','${operation}',repeat('d',64),'self','${USER}',
        'completed',now()-interval '2 days',now()-interval '1 day',now()-interval '1 second');
      INSERT INTO public.account_deletion_tombstones(
        user_id,operation_id,capability_hash,caller_kind,actor_user_id)
      VALUES ('${USER}','${operation}',repeat('d',64),'self','${USER}');
      SET request.jwt.claim.role='service_role';`);
    assertEquals(
      (await db.query(
        `SELECT public.purge_expired_account_deletion_receipts()::int AS purged`,
      )).rows,
      [{ purged: 1 }],
    );
    assertEquals(
      (await db.query(
        `SELECT count(*)::int AS receipts FROM public.account_deletion_receipts WHERE user_id='${USER}'`,
      )).rows,
      [{ receipts: 0 }],
    );
    await db.exec(`SET request.jwt.claim.sub='${USER}';
      SET request.jwt.claim.role='authenticated';
      SET request.jwt.claims='{"sub":"${USER}","role":"authenticated","session_id":"${SESSION}"}';
      SET ROLE authenticated;`);
    const error = await assertRejects(() =>
      db.exec(`INSERT INTO public.user_ssh_authority(
      user_id,reset_generation,ciphertext,nonce) VALUES ('${USER}',0,'late-after-purge','nonce')`)
    );
    assert(error !== null && typeof error === "object");
    assertEquals(Reflect.get(error, "code"), "55000");
    await db.exec("RESET ROLE");
    assertEquals(
      (await db.query(`SELECT operation_id::text,capability_hash
      FROM public.account_deletion_tombstones WHERE user_id='${USER}'`)).rows,
      [{ operation_id: operation, capability_hash: "d".repeat(64) }],
    );
    assertEquals(
      (await db.query(
        `SELECT count(*)::int AS authority FROM public.user_ssh_authority WHERE user_id='${USER}'`,
      )).rows,
      [{ authority: 0 }],
    );
  });
});
