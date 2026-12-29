// SPDX-License-Identifier: MIT
import { PGlite } from "@electric-sql/pglite";
import { assertEquals, assertRejects } from "@std/assert";
import {
  applyPGliteMigrationChain,
  createPGliteMigrationDatabase,
} from "./pglite_migration_test_helper.ts";

const USER_ID = "11111111-1111-4111-8111-111111111111";
const SESSION_ID = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
const SALT = "AAAAAAAAAAAAAAAAAAAAAA==";
const VERIFIER_CIPHERTEXT = "verifier-ciphertext";
const VERIFIER_NONCE = "verifier-nonce";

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
  GRANT USAGE ON SCHEMA auth TO authenticated;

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

async function migratedDatabase(): Promise<PGlite> {
  const db = await createPGliteMigrationDatabase(SUPABASE_PLATFORM_SHIM);
  await applyPGliteMigrationChain(db);
  await db.query("INSERT INTO auth.users(id) VALUES ($1)", [USER_ID]);
  await db.query("INSERT INTO auth.sessions(id,user_id) VALUES ($1,$2)", [
    SESSION_ID,
    USER_ID,
  ]);
  await db.query(
    "SELECT set_config('request.jwt.claim.sub', $1, FALSE)",
    [USER_ID],
  );
  await db.query(
    "SELECT set_config('request.jwt.claim.role', 'authenticated', FALSE)",
  );
  await db.query(
    "SELECT set_config('request.jwt.claims', $1, FALSE)",
    [JSON.stringify({
      sub: USER_ID,
      role: "authenticated",
      session_id: SESSION_ID,
    })],
  );
  await db.exec("SET ROLE authenticated");
  return db;
}

async function initializeIdentity(
  db: PGlite,
  salt = SALT,
): Promise<void> {
  await db.query(
    `SELECT * FROM public.initialize_own_sync_encryption_v3(
       $1, 0, $2, $3, $4
     )`,
    [USER_ID, salt, VERIFIER_CIPHERTEXT, VERIFIER_NONCE],
  );
}

async function profileCount(db: PGlite): Promise<number> {
  const result = await db.query<{ count: number }>(
    "SELECT count(*)::INTEGER AS count FROM public.user_sync_profiles",
  );
  return result.rows[0].count;
}

Deno.test(
  "sync profile creation requires entitlement but exact retries survive lapse",
  async () => {
    const db = await migratedDatabase();
    try {
      const denied = await assertRejects(() => initializeIdentity(db));
      assertEquals((denied as { code?: string }).code, "42501");
      assertEquals(
        (denied as Error).message.includes(
          "Sync profile creation requires an active subscription",
        ),
        true,
      );
      await db.exec("RESET ROLE");
      assertEquals(await profileCount(db), 0);
      await db.query(
        `INSERT INTO public.user_subscriptions (
           user_id,
           revenuecat_app_user_id,
           plan_id,
           is_pro,
           subscription_started_at,
           subscription_expires_at,
           current_store,
           status,
           auto_renew_enabled,
           billing_source,
           billing_verified_at,
           revenuecat_product_id,
           revenuecat_entitlement_id,
           revenuecat_environment,
           revenuecat_observed_at_ms
         ) VALUES (
           $1,
           $2,
           'pro_monthly',
           TRUE,
           pg_catalog.now() - INTERVAL '1 day',
           pg_catalog.now() + INTERVAL '30 days',
           'play_store',
           'active',
           TRUE,
           'revenuecat',
           pg_catalog.now(),
           'pro_subscription:monthly-plan',
           'UnboundChat Pro',
           'production',
           1
         )`,
        [USER_ID, USER_ID],
      );
      await db.exec("SET ROLE authenticated");
      const entitlement = await db.query<{ allowed: boolean }>(
        "SELECT public.can_user_sync($1) AS allowed",
        [USER_ID],
      );
      assertEquals(entitlement.rows[0].allowed, true);

      await initializeIdentity(db);
      await db.exec("RESET ROLE");
      assertEquals(await profileCount(db), 1);

      await db.query(
        `UPDATE public.user_sync_profiles
         SET failed_decryption_attempts = 3
         WHERE id = $1`,
        [USER_ID],
      );
      await db.query(
        "DELETE FROM public.user_subscriptions WHERE user_id = $1",
        [
          USER_ID,
        ],
      );
      await db.exec("SET ROLE authenticated");
      const lapsedEntitlement = await db.query<{ allowed: boolean }>(
        "SELECT public.can_user_sync($1) AS allowed",
        [USER_ID],
      );
      assertEquals(lapsedEntitlement.rows[0].allowed, false);

      await initializeIdentity(db);
      await db.exec("RESET ROLE");
      const retried = await db.query<{
        encryption_salt: string;
        verifier_ciphertext: string;
        verifier_nonce: string;
        failed_decryption_attempts: number;
      }>(
        `SELECT
           encryption_salt,
           verifier_ciphertext,
           verifier_nonce,
           failed_decryption_attempts
         FROM public.user_sync_profiles
         WHERE id = $1`,
        [USER_ID],
      );
      assertEquals(retried.rows, [{
        encryption_salt: SALT,
        verifier_ciphertext: VERIFIER_CIPHERTEXT,
        verifier_nonce: VERIFIER_NONCE,
        failed_decryption_attempts: 0,
      }]);
    } finally {
      await db.close();
    }
  },
);
