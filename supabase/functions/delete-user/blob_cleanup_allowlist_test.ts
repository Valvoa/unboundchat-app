// SPDX-License-Identifier: MIT
import { assert, assertEquals, assertRejects } from "@std/assert";
import {
  applyPGliteMigrationChain,
  createPGliteMigrationDatabase,
} from "../_shared/pglite_migration_test_helper.ts";

// Only hosted platform objects are supplied; every public table and routine
// comes from the full source migration chain. Concurrent/native and external
// provider qualification remains separate from this in-process regression.
const platform = `
  CREATE ROLE anon;
  CREATE ROLE authenticated;
  CREATE ROLE service_role;
  CREATE ROLE authenticator;
  CREATE ROLE supabase_admin;
  CREATE SCHEMA auth;
  CREATE SCHEMA IF NOT EXISTS extensions;
  CREATE SCHEMA storage;
  CREATE SCHEMA graphql_public;
  CREATE TABLE auth.users (
    id UUID PRIMARY KEY, email TEXT,
    raw_user_meta_data JSONB DEFAULT '{}'::JSONB,
    created_at TIMESTAMPTZ DEFAULT now()
  );
  CREATE TABLE auth.sessions (
    id UUID PRIMARY KEY, user_id UUID REFERENCES auth.users,
    created_at TIMESTAMPTZ DEFAULT now(), updated_at TIMESTAMPTZ DEFAULT now(),
    not_after TIMESTAMPTZ, user_agent TEXT
  );
  CREATE TABLE auth.refresh_tokens (
    session_id UUID REFERENCES auth.sessions ON DELETE CASCADE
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
    bucket_id TEXT, name TEXT, owner UUID,
    created_at TIMESTAMPTZ DEFAULT now()
  );
  CREATE TABLE storage.buckets (id TEXT PRIMARY KEY, name TEXT);
  CREATE FUNCTION storage.foldername(name TEXT) RETURNS TEXT[]
  LANGUAGE sql IMMUTABLE AS $$ SELECT string_to_array(name, '/') $$;
`;
const USER = "11111111-1111-4111-8111-111111111111";
const SESSION = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
const LEASE = "dddddddd-dddd-4ddd-8ddd-dddddddddddd";

Deno.test("actual deletion begin and leased relational purge preserve issued blob cleanup ownership", async () => {
  const db = await createPGliteMigrationDatabase(platform);
  try {
    await applyPGliteMigrationChain(db);
    await db.exec(`
      INSERT INTO auth.users(id) VALUES ('${USER}');
      INSERT INTO auth.sessions(id,user_id) VALUES ('${SESSION}','${USER}');
      INSERT INTO public.user_subscriptions(user_id,revenuecat_app_user_id,plan_id,is_pro,status,
        subscription_started_at,subscription_expires_at,auto_renew_enabled,current_store,billing_source,
        billing_verified_at,revenuecat_product_id,revenuecat_entitlement_id,revenuecat_environment,revenuecat_observed_at_ms)
        VALUES ('${USER}','${USER}','pro_monthly',true,'active',now()-interval '1 day',now()+interval '30 days',true,
          'play_store','revenuecat',now(),'pro_subscription:monthly-plan','UnboundChat Pro','production',1);
      SET request.jwt.claim.sub='${USER}';
      SET request.jwt.claim.role='authenticated';
      SET request.jwt.claims='{"sub":"${USER}","role":"authenticated","session_id":"${SESSION}"}';
      SET ROLE authenticated;
    `);
    await db.query(
      `SELECT * FROM public.initialize_own_sync_encryption_v3($1, 0, $2, $3, $4)`,
      [
        USER,
        "AAAAAAAAAAAAAAAAAAAAAA==",
        "AAAAAAAAAAAAAAAAAAAAAA==",
        "AAAAAAAAAAAAAAAA",
      ],
    );
    await db.query(
      `INSERT INTO public.sync_conversation_preferences
      (user_id,sync_id,encrypted_data,nonce) VALUES ($1,'preference','ciphertext','nonce')`,
      [USER],
    );
    const key = USER + "/fixture/v3/file.bin";
    await db.query(`SELECT public.reserve_own_sync_blob_upload($1,$1,NULL)`, [
      key,
    ]);
    await db.exec(
      `RESET ROLE; SET request.jwt.claim.role='service_role'; SET ROLE service_role;`,
    );
    const begun = await db.query<{ operation_id: string }>(
      `SELECT operation_id FROM public.begin_account_deletion(
      $1,repeat('a',64),'self',$1,'required','https://relay.fixture.test','fixture')`,
      [USER],
    );
    assertEquals(begun.rows.length, 1);
    const operation = begun.rows[0].operation_id;
    await db.query(
      `SELECT * FROM public.acquire_account_deletion_lease($1,$2)`,
      [operation, LEASE],
    );
    // SQL checkpoints use synthetic successful external-stage inputs. They do
    // not establish S3/RevenueCat/Hermes provider or terminal erasure proof.
    for (
      const [from, to] of [["quiescing", "external_storage"], [
        "external_storage",
        "revenuecat",
      ], ["revenuecat", "relational"]]
    ) {
      await db.query(
        `SELECT * FROM public.checkpoint_account_deletion($1,$2,$3,$4,'{}')`,
        [operation, LEASE, from, to],
      );
    }
    const purged = await db.query<{ result: { complete: boolean } }>(
      `SELECT public.delete_account_relational_data($1,$2) AS result`,
      [operation, LEASE],
    );
    assertEquals(purged.rows[0].result.complete, true);
    assertEquals(
      (purged.rows[0].result as unknown as { deleted: Record<string, number> })
        .deleted.sync_conversation_preferences,
      1,
    );
    const residual = await db.query<{ result: Record<string, number> }>(
      `SELECT public.account_deletion_relational_residuals($1) AS result`,
      [operation],
    );
    assertEquals(residual.rows[0].result.sync_conversation_preferences, 0);
    assertEquals(
      Object.values(residual.rows[0].result).every((count) => count === 0),
      true,
    );
    for (
      const table of ["sync_blob_upload_reservations", "sync_blob_cleanup_jobs"]
    ) {
      assertEquals(table in residual.rows[0].result, false);
      // Service callers can use only the bounded owning RPCs, not raw tables.
      const error = await assertRejects(() =>
        db.query(`SELECT * FROM public.${table}`)
      );
      assert(error instanceof Error);
      assertEquals(Reflect.get(error, "code"), "42501");
    }
    await db.exec("RESET ROLE");
    for (
      const table of ["sync_blob_upload_reservations", "sync_blob_cleanup_jobs"]
    ) {
      assertEquals(
        (await db.query(
          `SELECT count(*)::int AS count FROM public.${table} WHERE user_id=$1`,
          [USER],
        )).rows,
        [{ count: 1 }],
      );
    }
  } finally {
    await db.close();
  }
});

for (
  const [column, expectedCode] of [
    ["user_id uuid", "unallowlisted_user_table"],
    [
      "owner_uuid uuid REFERENCES auth.users(id)",
      "unallowlisted_auth_user_table",
    ],
  ]
) {
  Deno.test(`blob survivor classification still rejects an unrelated ${expectedCode}`, async () => {
    const db = await createPGliteMigrationDatabase(platform);
    try {
      await applyPGliteMigrationChain(db);
      await db.exec(
        `CREATE TABLE public.fixture_unknown_owned (${column}); SET request.jwt.claim.role='service_role';`,
      );
      const error = await assertRejects(() =>
        db.query("SELECT public.assert_account_deletion_catalog_allowlist()")
      );
      assert(error instanceof Error);
      assertEquals(error.message, expectedCode);
      assertEquals(Reflect.get(error, "code"), "P0001");
    } finally {
      await db.close();
    }
  });
}
