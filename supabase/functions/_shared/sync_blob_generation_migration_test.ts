// SPDX-License-Identifier: MIT
import { PGlite } from "@electric-sql/pglite";
import { pgcrypto } from "@electric-sql/pglite/contrib/pgcrypto";
import { assert, assertEquals, assertRejects } from "@std/assert";
import { createClient } from "@supabase/supabase-js";
import { createRequestAccessChecks } from "../sync-blob-storage/request_clients.ts";
import { createSyncBlobHandler } from "../sync-blob-storage/handler.ts";
import { liveSessionUser } from "./live_session.ts";
import {
  admitSyncResetBuild,
  applyPGliteMigrationChain,
  createPGliteMigrationDatabase,
} from "./pglite_migration_test_helper.ts";

const USER = "11111111-1111-4111-8111-111111111111";
const FOREIGN = "22222222-2222-4222-8222-222222222222";
const SESSION = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
const FRESH_SESSION = "dddddddd-dddd-4ddd-8ddd-dddddddddddd";
const NEXT_SESSION = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb";
const SALT = "AAAAAAAAAAAAAAAAAAAAAA==";
const CIPHER = "AAAAAAAAAAAAAAAAAAAAAA==";
const NONCE = "AAAAAAAAAAAAAAAA";
const physical = (generation: string) =>
  `${USER}/.sync-generation/${generation}/cccccccc-cccc-4ccc-8ccc-cccccccccccc/attachment/v2/file.bin`;

const SUPABASE_PLATFORM_SHIM = `
  CREATE ROLE anon;
  CREATE ROLE authenticated;
  CREATE ROLE service_role;
  CREATE ROLE authenticator;
  CREATE ROLE supabase_admin;

  -- Supabase grants table access by default; RLS remains the real write gate.
  ALTER DEFAULT PRIVILEGES IN SCHEMA public
    GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO authenticated;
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

  CREATE TABLE auth.sessions (
    id UUID PRIMARY KEY,
    user_id UUID NOT NULL REFERENCES auth.users(id)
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

async function session(db: PGlite, id = SESSION, user = USER) {
  await db.exec("RESET ROLE");
  await db.query(
    "INSERT INTO auth.sessions(id, user_id) VALUES ($1, $2) ON CONFLICT DO NOTHING",
    [id, user],
  );
  await db.query("SELECT set_config('request.jwt.claim.sub', $1, FALSE)", [
    user,
  ]);
  await db.query(
    "SELECT set_config('request.jwt.claim.role', 'authenticated', FALSE)",
  );
  await db.query("SELECT set_config('request.jwt.claims', $1, FALSE)", [
    JSON.stringify({ sub: user, role: "authenticated", session_id: id }),
  ]);
  await db.exec("SET ROLE authenticated");
}

async function setup(db: PGlite) {
  await db.query("INSERT INTO auth.users(id) VALUES ($1), ($2)", [
    USER,
    FOREIGN,
  ]);
  await db.query(
    `INSERT INTO public.user_subscriptions (
    user_id, revenuecat_app_user_id, plan_id, is_pro,
    subscription_started_at, subscription_expires_at, current_store, status,
    auto_renew_enabled, billing_source, billing_verified_at,
    revenuecat_product_id, revenuecat_entitlement_id, revenuecat_environment,
    revenuecat_observed_at_ms
  ) VALUES ($1::uuid, $1::text, 'pro_monthly', TRUE, now() - INTERVAL '1 day',
    now() + INTERVAL '30 days', 'play_store', 'active', TRUE,
    'revenuecat', now(), 'pro_subscription:monthly-plan', 'UnboundChat Pro',
    'production', 1)`,
    [USER],
  );
  await session(db);
  await db.query(
    "SELECT * FROM public.initialize_own_sync_encryption_v3($1, 0, $2, $3, $4)",
    [USER, SALT, CIPHER, NONCE],
  );
}

async function authorize(db: PGlite, generation: string) {
  return await db.query<{ generation: string }>(
    "SELECT public.authorize_own_sync_blob_upload($1::BIGINT) AS generation",
    [generation],
  );
}

async function reserve(db: PGlite, generation: string, finalize = true) {
  const key = physical(generation);
  await db.query(
    "SELECT public.reserve_own_sync_blob_upload($1, $2, $3::BIGINT)",
    [key, `${USER}/attachment/v2/file.bin`, generation],
  );
  if (finalize) {
    await db.query(
      "SELECT public.finalize_own_sync_blob_upload($1, $2::BIGINT)",
      [
        key,
        generation,
      ],
    );
  }
}

async function parents(db: PGlite) {
  await db.query(
    `INSERT INTO public.sync_conversations
    (user_id, sync_id, encrypted_data, nonce, base_revision)
    VALUES ($1, 'conversation', $2, $3, -1)`,
    [USER, CIPHER, NONCE],
  );
  await db.query(
    `INSERT INTO public.sync_messages
    (user_id, sync_id, conversation_sync_id, encrypted_data, nonce, base_revision)
    VALUES ($1, 'message', 'conversation', $2, $3, -1)`,
    [USER, CIPHER, NONCE],
  );
}
async function attachment(db: PGlite, id: string, path: string | null) {
  return await db.query(
    `INSERT INTO public.sync_attachments
    (user_id, sync_id, message_sync_id, encrypted_metadata, nonce, storage_path, base_revision)
    VALUES ($1, $2, 'message', $3, $4, $5, -1)`,
    [USER, id, CIPHER, NONCE, path],
  );
}
async function reset(db: PGlite) {
  const result = await db.query<
    { reset: { reset_nonce: string; reset_generation: number } }
  >(
    "SELECT public.wipe_own_sync_data() AS reset",
  );
  const reset = result.rows[0].reset;
  const stale = await assertRejects(() => authorize(db, "0"));
  assertEquals((stale as { code: string }).code, "PT409");
  await assertRejects(() => authorize(db, "1"));
  await session(db, NEXT_SESSION);
  // No live profile exists while the reset capability is pending.
  await assertRejects(() => authorize(db, "1"));
  await db.query(
    "SELECT * FROM public.initialize_own_sync_encryption_v3($1,$2,$3,$4,$5,$6,$2)",
    [USER, reset.reset_generation, SALT, CIPHER, NONCE, reset.reset_nonce],
  );
  return reset;
}

Deno.test("request-scoped Apple upload clients retain entitlement and every SQL guard", async () => {
  const db = await createPGliteMigrationDatabase(SUPABASE_PLATFORM_SHIM);
  try {
    await applyPGliteMigrationChain(db);
    const withBuildHeader = await admitSyncResetBuild(db);
    await setup(db);
    await db.exec("RESET ROLE");
    await db.query("DELETE FROM public.user_subscriptions WHERE user_id=$1", [
      USER,
    ]);
    await db.exec("SET ROLE authenticated");
    let signed = 0;
    let heads = 0;
    const sdkFetch: typeof fetch = async (input, init) => {
      // The real SDK transports exactly the headers supplied by the production
      // request-client module. This local PostgREST boundary executes the actual
      // cumulative SQL, with synthetic JWT/session GUCs from setup(). No network
      // service, production credential or object-storage operation is involved.
      const rpcRequest = new Request(input, init);
      const name = new URL(rpcRequest.url).pathname.split("/").at(-1)!;
      const args = await rpcRequest.json();
      await db.query("SELECT set_config('request.headers',$1,FALSE)", [
        JSON.stringify(withBuildHeader(Object.fromEntries(rpcRequest.headers))),
      ]);
      const generation = name === "authorize_own_sync_blob_upload";
      assert(
        [
          "authorize_own_sync_blob_upload",
          "reserve_own_sync_blob_upload_sized",
          "finalize_own_sync_blob_upload",
          "can_user_sync",
          "is_sync_profile_active",
          "is_sync_read_format_compatible",
          "is_current_sync_session_generation",
          "is_own_auth_session_live",
        ].includes(name),
        "unexpected RPC",
      );
      try {
        const result = name === "reserve_own_sync_blob_upload_sized"
          ? await db.query<{ value: unknown }>(
            "SELECT public.reserve_own_sync_blob_upload_sized($1,$2,$3::BIGINT,$4::BIGINT) AS value",
            [
              args.p_storage_key,
              args.p_logical_key,
              args.p_reset_generation,
              args.p_content_length,
            ],
          )
          : name === "finalize_own_sync_blob_upload"
          ? await db.query<{ value: unknown }>(
            "SELECT public.finalize_own_sync_blob_upload($1,$2::BIGINT) AS value",
            [args.p_storage_key, args.p_reset_generation],
          )
          : name === "is_own_auth_session_live"
          ? await db.query<{ value: unknown }>(
            "SELECT public.is_own_auth_session_live() AS value",
          )
          : await db.query<{ value: unknown }>(
            `SELECT public.${name}($1::${
              generation ? "BIGINT" : "UUID"
            }) AS value`,
            [generation ? args.p_reset_generation : args.check_user_id],
          );
        return new Response(JSON.stringify(result.rows[0].value), {
          headers: { "content-type": "application/json" },
        });
      } catch (error) {
        const code = (error as { code: string }).code;
        return new Response(
          JSON.stringify({ code, message: "fixture denied" }),
          {
            status: code === "PT409" ? 409 : 403,
            headers: { "content-type": "application/json" },
          },
        );
      }
    };
    const invoke = async (platform: string | undefined, body: unknown) => {
      const request = new Request("https://edge.example.test", {
        method: "POST",
        headers: {
          authorization: "Bearer synthetic-caller",
          "content-type": "application/json",
          ...(platform === undefined ? {} : { "x-unbound-platform": platform }),
        },
        body: JSON.stringify(body),
      });
      const clientForHeaders = (headers: Record<string, string>) =>
        createClient(
          "https://postgrest.example.test",
          "synthetic-anon-key",
          {
            global: { headers, fetch: sdkFetch },
            auth: {
              persistSession: false,
              autoRefreshToken: false,
              detectSessionInUrl: false,
            },
          },
        );
      const access = createRequestAccessChecks(request, clientForHeaders);
      return createSyncBlobHandler({
        ...access,
        authenticate: (authorization) => {
          const client = clientForHeaders({ Authorization: authorization });
          return liveSessionUser({
            // Only JWT signature/user lookup is synthetic. The same production
            // live-session helper performs its real cumulative-SQL RPC gate.
            auth: {
              getUser: () =>
                Promise.resolve({
                  data: { user: { id: USER } },
                  error: null,
                }),
            },
            rpc: (name) => client.rpc(name),
          });
        },
        signUpload: () => {
          signed++;
          return Promise.resolve({
            url: "https://storage.example.test/upload",
            headers: {},
            expiresIn: 60,
          });
        },
        headObject: () => {
          heads++;
          return Promise.resolve();
        },
        signDownload: () =>
          Promise.resolve({
            url: "https://storage.example.test/download",
            expiresIn: 60,
          }),
        deleteKeys: () => Promise.resolve(),
        listKeys: () => Promise.resolve({ keys: [], truncated: false }),
      })(request);
    };
    const upload = {
      action: "sign-upload",
      key: `${USER}/attachment/v2/file.bin`,
      contentType: "application/octet-stream",
      contentLength: 32,
      resetGeneration: "0",
    };
    const finalize = {
      action: "finalize-upload",
      storageKey: physical("0"),
      resetGeneration: "0",
    };
    for (const platform of ["ios", "macos"]) {
      const signedResponse = await invoke(platform, upload);
      assertEquals(signedResponse.status, 200, platform);
      const signedObject = await signedResponse.json();
      assertEquals(
        (await invoke(platform, {
          ...finalize,
          storageKey: signedObject.storageKey,
        })).status,
        200,
        platform,
      );
    }
    assertEquals(signed, 2);
    assertEquals(heads, 2);
    for (
      const platform of [
        "android",
        "windows",
        "linux",
        undefined,
        "IOS",
        "ios,macos",
      ]
    ) {
      assertEquals(
        (await invoke(platform, upload)).status,
        403,
        String(platform),
      );
      assertEquals(
        (await invoke(platform, finalize)).status,
        403,
        String(platform),
      );
    }
    assertEquals(
      (await invoke("ios", { ...upload, resetGeneration: "1" })).status,
      409,
    );
    assertEquals(
      (await invoke("ios", {
        ...finalize,
        storageKey: physical("1"),
        resetGeneration: "1",
      })).status,
      409,
    );

    await db.exec("RESET ROLE");
    await db.query("DELETE FROM auth.sessions WHERE id=$1", [SESSION]);
    await db.exec("SET ROLE authenticated");
    assertEquals((await invoke("ios", upload)).status, 401, "revoked session");
    assertEquals(
      (await invoke("ios", finalize)).status,
      401,
      "revoked session",
    );
    await session(db);
    const resetResult = await db.query<{
      reset: { reset_nonce: string; reset_generation: number };
    }>("SELECT public.wipe_own_sync_data() AS reset");
    const resetState = resetResult.rows[0].reset;
    assertEquals(
      (await db.query<{ pending: boolean }>(
        "SELECT public.is_own_sync_encryption_reset_pending() AS pending",
      )).rows[0].pending,
      true,
    );
    assertEquals(
      (await invoke("ios", { ...upload, resetGeneration: "1" })).status,
      403,
      "pending wipe",
    );
    assertEquals(
      (await invoke("ios", {
        ...finalize,
        storageKey: physical("1"),
        resetGeneration: "1",
      })).status,
      403,
      "pending wipe",
    );
    await db.exec("RESET ROLE");
    await db.query("DELETE FROM public.user_sync_profiles WHERE id=$1", [USER]);
    await db.exec("SET ROLE authenticated");
    assertEquals((await invoke("ios", upload)).status, 403, "deleted profile");
    assertEquals(
      (await invoke("ios", finalize)).status,
      403,
      "deleted profile",
    );
    // Recreate the valid baseline before enabling the deliberately irreversible
    // rollout. An incompatible writer must fail because of its format rather
    // than an earlier missing-profile or pending-reset guard.
    await session(db, NEXT_SESSION);
    await db.query(
      "SELECT * FROM public.initialize_own_sync_encryption_v3($1,$2,$3,$4,$5,$6,$2)",
      [
        USER,
        resetState.reset_generation,
        SALT,
        CIPHER,
        NONCE,
        resetState.reset_nonce,
      ],
    );
    const freshUpload = {
      ...upload,
      resetGeneration: String(resetState.reset_generation),
    };
    const freshFinalize = {
      ...finalize,
      storageKey: physical(String(resetState.reset_generation)),
      resetGeneration: String(resetState.reset_generation),
    };
    const freshSigned = await invoke("ios", freshUpload);
    assertEquals(freshSigned.status, 200);
    assertEquals(
      (await invoke("ios", {
        ...freshFinalize,
        storageKey: (await freshSigned.json()).storageKey,
      })).status,
      200,
    );
    await db.exec("RESET ROLE");
    await db.exec(
      "UPDATE public.sync_encryption_rollout_config SET argon2id_sync_writes_enabled=TRUE",
    );
    await db.exec("SET ROLE authenticated");
    assertEquals(
      (await invoke("ios", freshUpload)).status,
      403,
      "incompatible writer",
    );
    assertEquals(
      (await invoke("ios", freshFinalize)).status,
      403,
      "incompatible writer",
    );
    assertEquals(signed, 3, "no denied request reached signing");
    assertEquals(heads, 3, "no denied request reached storage HEAD");
  } finally {
    await db.close();
  }
});

Deno.test("generation migration exposes guarded RPC and attachment trigger", async () => {
  const db = await createPGliteMigrationDatabase(SUPABASE_PLATFORM_SHIM);
  try {
    await applyPGliteMigrationChain(db);
    const catalog = await db.query<{ present: boolean }>(
      "SELECT to_regprocedure('public.authorize_own_sync_blob_upload(bigint)') IS NOT NULL AS present",
    );
    assertEquals(catalog.rows[0].present, true);
    const triggers = await db.query<{ count: number }>(
      `SELECT count(*)::int AS count
      FROM pg_trigger WHERE tgrelid = 'public.sync_attachments'::regclass
      AND tgname = 'enforce_sync_blob_upload_generation'`,
    );
    assertEquals(triggers.rows[0].count, 1);
    await setup(db);
    await db.query("SELECT set_config('request.jwt.claim.sub', '', FALSE)");
    await assertRejects(() => authorize(db, "0"));
    await session(db);
    assertEquals((await authorize(db, "0")).rows, [{ generation: "0" }]);
    const stale = await assertRejects(() => authorize(db, "1"));
    assertEquals((stale as { code: string }).code, "PT409");
    await session(db, SESSION, FOREIGN);
    await assertRejects(() => authorize(db, "0"));
    await session(db);
    await db.exec("RESET ROLE");
    const grants = await db.query<{ role: string; allowed: boolean }>(`
      SELECT role, has_function_privilege(role,
        'public.authorize_own_sync_blob_upload(bigint)', 'EXECUTE') AS allowed
      FROM (VALUES ('anon'), ('authenticated'), ('service_role')) AS roles(role)
      ORDER BY role`);
    assertEquals(grants.rows, [
      { role: "anon", allowed: false },
      { role: "authenticated", allowed: true },
      { role: "service_role", allowed: false },
    ]);
    await db.exec("SET ROLE anon");
    await assertRejects(() => authorize(db, "0"));
    await session(db);
    await parents(db);
    await attachment(db, "legacy", `${USER}/attachment/v2/file.bin`);
    await reserve(db, "0");
    await attachment(db, "protected", physical("0"));
    for (
      const path of [
        physical("0").replace("/0/", "/00/"),
        physical("0").replace(USER, FOREIGN),
        `${USER}/.sync-generation/bad`,
        `${USER}/nested/.sync-generation/bad`,
        physical("0").replace("/attachment/", "/.sync-generation/"),
        physical("0").replace("/0/", "/9223372036854775808/"),
      ]
    ) await assertRejects(() => attachment(db, "invalid", path));
    await db.query(
      `UPDATE public.sync_attachments SET storage_path = $1,
      base_revision = revision, revision = revision + 1 WHERE sync_id = 'legacy'`,
      [`${USER}/other/v2/file.bin`],
    );
    await db.query(`UPDATE public.sync_attachments SET storage_path = NULL,
      base_revision = revision, revision = revision + 1 WHERE sync_id = 'legacy'`);
    await db.query(`UPDATE public.sync_attachments SET is_deleted = TRUE,
      storage_path = storage_path, base_revision = revision, revision = revision + 1
      WHERE sync_id = 'protected'`);
    await db.exec("RESET ROLE");
    await db.query(
      `UPDATE public.user_subscriptions SET status = 'expired',
      is_pro = FALSE, subscription_expires_at = now() - INTERVAL '30 days'
      WHERE user_id = $1`,
      [USER],
    );
    await session(db);
    await assertRejects(() => authorize(db, "0"));
    // Clearing a tombstone remains available after entitlement lapses.
    const cleared = await db.query<{ cleared: number }>(
      "SELECT public.finalize_own_attachment_blob_deletions($1::jsonb) AS cleared",
      [JSON.stringify([{
        sync_id: "protected",
        revision: 2,
        storage_path: physical("0"),
      }])],
    );
    assertEquals(cleared.rows[0].cleared, 1);
  } finally {
    await db.close();
  }
});

for (const phase of ["before finalize", "after finalize"]) {
  Deno.test(`reset ${phase} rejects old protected references at the real commit`, async () => {
    const db = await createPGliteMigrationDatabase(SUPABASE_PLATFORM_SHIM);
    try {
      await applyPGliteMigrationChain(db);
      await admitSyncResetBuild(db);
      await setup(db);
      assertEquals((await authorize(db, "0")).rows[0].generation, "0");
      await reserve(db, "0", phase === "after finalize");
      await reset(db);
      // A fresh session still cannot commit the old upload's physical key.
      await session(db, FRESH_SESSION);
      await assertRejects(() => authorize(db, "0"));
      assertEquals((await authorize(db, "1")).rows[0].generation, "1");
      await parents(db);
      await attachment(
        db,
        "legacy-after-reset",
        `${USER}/attachment/v2/file.bin`,
      );
      await db.query(
        "DELETE FROM public.sync_attachments WHERE sync_id = 'legacy-after-reset'",
      );
      const staleInsert = await assertRejects(() =>
        attachment(db, "late", physical("0"))
      );
      assertEquals((staleInsert as { code: string }).code, "PT409");
      await reserve(db, "1");
      await attachment(db, "current", physical("1"));
      await assertRejects(() =>
        db.query(
          `UPDATE public.sync_attachments
        SET storage_path = $1, base_revision = revision, revision = revision + 1
        WHERE sync_id = 'current'`,
          [physical("0")],
        )
      );
      const staleUpsert = await assertRejects(() =>
        db.query(
          `INSERT INTO public.sync_attachments
        (user_id, sync_id, message_sync_id, encrypted_metadata, nonce, storage_path, base_revision)
        VALUES ($1, 'current', 'message', $2, $3, $4, 1)
        ON CONFLICT (user_id, sync_id) DO UPDATE
        SET storage_path = EXCLUDED.storage_path, base_revision = 1, revision = 2`,
          [USER, CIPHER, NONCE, physical("0")],
        )
      );
      assertEquals((staleUpsert as { code: string }).code, "PT409");
      const rows = await db.query<{ sync_id: string; storage_path: string }>(
        "SELECT sync_id, storage_path FROM public.sync_attachments",
      );
      assertEquals(rows.rows, [{
        sync_id: "current",
        storage_path: physical("1"),
      }]);
      await db.query(`UPDATE public.sync_attachments SET is_deleted = TRUE,
        storage_path = storage_path, base_revision = revision, revision = revision + 1
        WHERE sync_id = 'current'`);
      await db.query(`UPDATE public.sync_attachments SET storage_path = NULL,
        base_revision = revision, revision = revision + 1 WHERE sync_id = 'current'`);
    } finally {
      await db.close();
    }
  });
}

Deno.test("ciphertext upgrade RPC cannot bypass the protected reference guard", async () => {
  const db = await createPGliteMigrationDatabase(SUPABASE_PLATFORM_SHIM);
  try {
    await applyPGliteMigrationChain(db);
    await admitSyncResetBuild(db);
    await setup(db);
    await reset(db);
    await parents(db);
    await attachment(db, "rewrap", `${USER}/attachment/file.bin`);
    await db.query(
      `INSERT INTO public.sync_workspace_files
      (user_id,sync_id,blob_path,encrypted_data,nonce,base_revision)
      VALUES ($1,'workspace-rewrap',$2,$3,$4,-1)`,
      [USER, `${USER}/workspace/workspace-rewrap/1/v1/file.bin`, CIPHER, NONCE],
    );
    // Model an already-enabled rollout whose quiescing window has elapsed.
    // The real capability, begin-migration and rewrite gates all still run.
    await db.exec("RESET ROLE");
    await db.exec(`UPDATE public.sync_encryption_rollout_config
      SET argon2id_sync_writes_enabled = TRUE;
      UPDATE public.sync_encryption_rollout_config
      SET argon2id_sync_writes_enabled_at = now() - INTERVAL '21 minutes'`);
    await session(db, NEXT_SESSION);
    const begun = await db.query<{ result: { status: string } }>(
      "SELECT public.begin_argon2id_sync_ciphertext_migration() AS result",
    );
    assertEquals(begun.rows[0].result.status, "migrate");
    const rewrite = (path: string) =>
      db.query<{ result: boolean }>(
        "SELECT public.rewrite_sync_ciphertext('sync_attachments', 'rewrap', 1, $1, $2, $3) AS result",
        [`v2:${CIPHER}`, NONCE, path],
      );
    const stale = await assertRejects(() => rewrite(physical("0")));
    assertEquals((stale as { code: string }).code, "PT409");
    await assertRejects(() => rewrite(`${USER}/.sync-generation/broken`));
    await reserve(db, "1");
    assertEquals((await rewrite(physical("1"))).rows[0].result, true);
    const row = await db.query<
      { revision: number; storage_path: string; encrypted_metadata: string }
    >(
      "SELECT revision, storage_path, encrypted_metadata FROM public.sync_attachments WHERE sync_id = 'rewrap'",
    );
    assertEquals(row.rows, [{
      revision: 1,
      storage_path: physical("1"),
      encrypted_metadata: `v2:${CIPHER}`,
    }]);
    const workspaceLogical = `${USER}/workspace/workspace-rewrap/1/v2/file.bin`;
    const workspacePhysical = physical("1").replace(
      "attachment",
      "workspace/workspace-rewrap/1",
    );
    await db.query("SELECT public.reserve_own_sync_blob_upload($1,$2,1)", [
      workspacePhysical,
      workspaceLogical,
    ]);
    await db.query("SELECT public.finalize_own_sync_blob_upload($1,1)", [
      workspacePhysical,
    ]);
    await db.query(
      "SELECT public.rewrite_sync_ciphertext('sync_workspace_files','workspace-rewrap',1,$1,$2,$3)",
      [`v2:${CIPHER}`, NONCE, workspacePhysical],
    );
    for (
      const [table, id] of [["sync_conversations", "conversation"], [
        "sync_messages",
        "message",
      ]]
    ) {
      await db.query(
        "SELECT public.rewrite_sync_ciphertext($1,$2,1,$3,$4,NULL)",
        [table, id, `v2:${CIPHER}`, NONCE],
      );
    }
    const profile = await db.query<{ updated_at: string }>(
      "SELECT updated_at::TEXT FROM public.user_sync_profiles WHERE id=$1",
      [USER],
    );
    const completed = await db.query<{ completed: boolean }>(
      `SELECT public.complete_argon2id_sync_ciphertext_migration(
        $1,$2,$3::TIMESTAMPTZ,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,0) AS completed`,
      [`v2:${CIPHER}`, NONCE, profile.rows[0].updated_at],
    );
    assertEquals(completed.rows[0].completed, true);
  } finally {
    await db.close();
  }
});

Deno.test("SQL parser has canonical BIGINT bounds and private helper grants", async () => {
  const db = await createPGliteMigrationDatabase(SUPABASE_PLATFORM_SHIM);
  try {
    await applyPGliteMigrationChain(db);
    for (const generation of ["0", "9007199254740993", "9223372036854775807"]) {
      const parsed = await db.query<{ generation: string }>(
        "SELECT public.sync_blob_path_generation($1,$2)::text AS generation",
        [physical(generation), USER],
      );
      assertEquals(parsed.rows[0].generation, generation);
    }
    for (
      const path of [
        physical("-1"),
        physical("+1"),
        physical("1.5"),
        physical("9223372036854775808"),
        physical("0") + "/./x",
        physical("0") + "/../x",
        physical("0") + "//x",
        physical("0") + "/%2e/x",
        physical("0") + "\n",
        physical("0") + "a".repeat(1024),
      ]
    ) {
      await assertRejects(() =>
        db.query("SELECT public.sync_blob_path_generation($1,$2)", [path, USER])
      );
    }
    const grants = await db.query<{ allowed: boolean }>(`
      SELECT has_function_privilege('authenticated',
        'public.sync_blob_path_generation(text,uuid)', 'EXECUTE') OR
        has_function_privilege('authenticated',
        'public.enforce_sync_blob_upload_generation()', 'EXECUTE') AS allowed`);
    assertEquals(grants.rows[0].allowed, false);
  } finally {
    await db.close();
  }
});

// PGlite is single-connection: two instances have separate databases, not
// competing sessions. This pins the live SQL lock order, not a concurrent race.
Deno.test("upload authorization admits owner before profile NOWAIT and guarded session binding", async () => {
  const db = await createPGliteMigrationDatabase(SUPABASE_PLATFORM_SHIM);
  try {
    await applyPGliteMigrationChain(db);
    const result = await db.query<{ body: string }>(
      "SELECT prosrc AS body FROM pg_proc WHERE oid = 'public.authorize_own_sync_blob_upload(bigint)'::regprocedure",
    );
    const body = result.rows[0].body.replace(/--[^\n]*/g, "");
    const ownerAdmission = body.indexOf(
      "private.try_sync_owner_admission(ARRAY[current_user_id])",
    );
    const profileLock = body.indexOf("FOR NO KEY UPDATE NOWAIT;");
    const sessionGate = body.indexOf("public.is_sync_profile_active(");
    assert(
      ownerAdmission >= 0,
      "owner admission must fail busy before taking the profile lock",
    );
    assertEquals(
      body.includes("LOCK TABLE public.sync_session_reset_generations"),
      false,
    );
    assert(
      profileLock > ownerAdmission,
      "owner admission must precede profile lock",
    );
    assert(
      sessionGate > profileLock,
      "write gates run with owner and profile held",
    );
    const guard = await db.query<{ enabled: boolean }>(`SELECT EXISTS(
      SELECT 1 FROM pg_trigger WHERE tgname='aa_sync_binding_owner_admission'
      AND tgrelid='public.sync_session_reset_generations'::regclass
      AND tgenabled='O' AND (tgtype & 2)=2 AND (tgtype & 28)=28
    ) AS enabled`);
    assertEquals(guard.rows[0].enabled, true);
    // NOWAIT emits 55P03 (busy). Do not catch it and continue to a write gate.
    assertEquals(/EXCEPTION\s+WHEN/i.test(body), false);
    await setup(db);
    assertEquals((await authorize(db, "0")).rows[0].generation, "0");
  } finally {
    await db.close();
  }
});

// The shared helper creates one in-memory connection (pglite_migration_test_helper.ts:86).
// PGlite 0.5.4's README, lines 120-126, documents single-user/connection mode.
// An outer transaction's locks are reentrant, so it cannot model another caller.
// PREPARE TRANSACTION instead transfers real locks to a different transaction
// (pg_locks.pid IS NULL). This tests contention, not two live sessions or races.
async function createLockTestDatabase(): Promise<PGlite> {
  const seed = await createPGliteMigrationDatabase(SUPABASE_PLATFORM_SHIM);
  let snapshot: Blob;
  try {
    snapshot = await seed.dumpDataDir();
  } finally {
    await seed.close();
  }
  // Restart the helper's platform fixture in memory with prepared transactions
  // enabled. Keep the shared loader, migration SQL and production config intact.
  return new PGlite({
    loadDataDir: snapshot,
    extensions: { pgcrypto },
    postgresqlconf: "max_prepared_transactions=2",
  });
}

for (const target of ["owner admission", "profile row"] as const) {
  Deno.test(`upload authorization fails busy immediately with a held ${target} lock`, async () => {
    const db = await createLockTestDatabase();
    let prepared = false;
    try {
      await applyPGliteMigrationChain(db);
      await setup(db);
      assertEquals((await authorize(db, "0")).rows[0].generation, "0");
      await db.exec("RESET ROLE");
      await db.exec("BEGIN");
      if (target === "owner admission") {
        await db.query(
          "SELECT private.try_sync_owner_admission(ARRAY[$1::UUID])",
          [USER],
        );
      } else {
        // A row lock, not a conflicting table lock: the profile SELECT must be
        // the statement that fails after owner admission has been acquired.
        await db.query(
          `SELECT id FROM public.user_sync_profiles
          WHERE id = $1 FOR NO KEY UPDATE`,
          [USER],
        );
      }
      await db.exec("PREPARE TRANSACTION 'held_upload_lock'");
      prepared = true;
      const held = target === "owner admission"
        ? await db.query<{ mode: string }>(`SELECT mode FROM pg_locks
          WHERE pid IS NULL AND granted AND locktype='advisory' ORDER BY mode`)
        : await db.query<{ mode: string }>(
          `SELECT mode FROM pg_locks WHERE pid IS NULL AND granted
          AND relation = $1::regclass ORDER BY mode`,
          [
            "public.user_sync_profiles",
          ],
        );
      assertEquals(held.rows, [{
        mode: target === "owner admission" ? "ExclusiveLock" : "RowShareLock",
      }]);
      await session(db);
      const started = performance.now();
      const busy = await assertRejects(() => authorize(db, "0"));
      const elapsed = performance.now() - started;
      // Check the real NOWAIT result and elapsed time. PGlite's single-process
      // runtime does not reliably interrupt lock waits with statement_timeout.
      assertEquals((busy as { code: string }).code, "55P03");
      assertEquals(
        (busy as Error).message,
        target === "owner admission"
          ? "sync_owner_busy"
          : 'could not obtain lock on row in relation "user_sync_profiles"',
      );
      assert(elapsed < 1500, `NOWAIT took ${elapsed}ms`);
      await db.exec("RESET ROLE");
      await db.exec("ROLLBACK PREPARED 'held_upload_lock'");
      prepared = false;
      await session(db);
      // Busy did not change the generation or poison the next retry.
      assertEquals((await authorize(db, "0")).rows[0].generation, "0");
    } finally {
      try {
        await db.exec("ROLLBACK; RESET ROLE");
        if (prepared) await db.exec("ROLLBACK PREPARED 'held_upload_lock'");
      } finally {
        await db.close();
      }
    }
  });
}

Deno.test("workspace publication, permanent cleanup claims and service leases share durable ownership", async () => {
  const db = await createPGliteMigrationDatabase(SUPABASE_PLATFORM_SHIM);
  const logical = `${USER}/workspace/kept/1/v3/file.bin`;
  const key = (n: number) =>
    `${USER}/.sync-generation/0/cccccccc-cccc-4ccc-8ccc-ccccccccccc${n}/workspace/kept/1/v3/file.bin`;
  try {
    await applyPGliteMigrationChain(db);
    await setup(db);
    for (const n of [1, 2]) {
      await db.query("SELECT public.reserve_own_sync_blob_upload($1,$2,0)", [
        key(n),
        logical,
      ]);
    }
    const publish = (path: string) =>
      db.query(
        `INSERT INTO public.sync_workspace_files
      (user_id,sync_id,blob_path,encrypted_data,nonce,base_revision)
      VALUES ($1,'kept',$2,$3,$4,-1)`,
        [USER, path, CIPHER, NONCE],
      );
    const notFinalized = await assertRejects(() => publish(key(1)));
    assertEquals((notFinalized as { code: string }).code, "PT409");
    await db.query("SELECT public.finalize_own_sync_blob_upload($1,0)", [
      key(1),
    ]);
    await publish(key(1));
    const claim = async () =>
      (await db.query<{ receipt: { keys: string[]; pending: number } }>(
        "SELECT public.claim_own_sync_blob_deletion($1::TEXT[]) AS receipt",
        [[key(1), key(2)]],
      )).rows[0].receipt;
    assertEquals(await claim(), { keys: [], pending: 1 });
    const status = async () =>
      (await db.query<{ result: { pending: number } }>(
        "SELECT public.get_own_sync_blob_cleanup_status() AS result",
      )).rows[0].result.pending;
    assertEquals(await status(), 1);
    await db.exec("RESET ROLE");
    await db.exec(
      `UPDATE public.sync_blob_upload_reservations SET put_horizon=now()-INTERVAL '1 second';
      UPDATE public.sync_blob_cleanup_jobs SET next_attempt=now()-INTERVAL '1 second'`,
    );
    await session(db);
    assertEquals(await claim(), { keys: [key(2)], pending: 1 });
    assertEquals(await status(), 1);
    await assertRejects(() =>
      db.query("SELECT public.finalize_own_sync_blob_upload($1,0)", [key(2)])
    );
    const retired = await assertRejects(() =>
      db.query(
        `UPDATE public.sync_workspace_files
      SET blob_path=$1,base_revision=revision,revision=revision+1 WHERE sync_id='kept'`,
        [key(2)],
      )
    );
    assertEquals((retired as { code: string }).code, "PT409");
    const denied = await assertRejects(() =>
      db.query("SELECT * FROM public.claim_sync_blob_cleanup_jobs(100)")
    );
    assertEquals((denied as { code: string }).code, "42501");
    await db.exec(
      "RESET ROLE; SELECT set_config('request.jwt.claim.role','service_role',FALSE); SET ROLE service_role",
    );
    const jobs = await db.query<
      { user_id: string; storage_key: string; lease: string }
    >(
      "SELECT * FROM public.claim_sync_blob_cleanup_jobs(100)",
    );
    assertEquals(jobs.rows.map((row) => row.storage_key), [key(2)]);
    const record = async (lease: string) =>
      (await db.query<{ accepted: boolean }>(
        "SELECT public.record_sync_blob_cleanup_attempt($1,$2,$3,TRUE) AS accepted",
        [USER, key(2), lease],
      )).rows[0].accepted;
    assertEquals(await record(FRESH_SESSION), false);
    assertEquals(await record(jobs.rows[0].lease), true);
    await db.exec("RESET ROLE");
    const retained = await db.query<{ attempt_count: number }>(
      "SELECT attempt_count FROM public.sync_blob_cleanup_jobs WHERE storage_key=$1",
      [key(2)],
    );
    assertEquals(retained.rows, [{ attempt_count: 1 }]);
    await db.query("DELETE FROM auth.sessions WHERE user_id=$1", [USER]);
    await db.query("DELETE FROM auth.users WHERE id=$1", [USER]);
    const ownership = await db.query<{ count: number }>(
      "SELECT count(*)::INT AS count FROM public.sync_blob_cleanup_jobs WHERE user_id=$1",
      [USER],
    );
    assertEquals(ownership.rows[0].count, 2);
  } finally {
    await db.close();
  }
});

Deno.test("unknown upload debt and scheduler request IDs preserve refusal and role fences", async () => {
  const db = await createPGliteMigrationDatabase(SUPABASE_PLATFORM_SHIM);
  try {
    await applyPGliteMigrationChain(db);
    await setup(db);
    await db.exec("RESET ROLE");
    await db.query(
      `INSERT INTO public.sync_blob_upload_reservations
      (user_id,storage_key,logical_key,signed_until,put_horizon)
      SELECT $1::UUID,$1||'/old/'||n,$1||'/old/'||n,now(),now()
      FROM generate_series(1,4096) n`,
      [USER],
    );
    await session(db);
    const capacity = await assertRejects(() => reserve(db, "0"));
    assertEquals((capacity as { code: string }).code, "PT429");
    await db.exec("RESET ROLE");
    const dispatch = async () =>
      (await db.query<{ status: string }>(
        "SELECT public.dispatch_sync_blob_cleanup() AS status",
      )).rows[0].status;
    assertEquals(await dispatch(), "unconfigured");
    await db.exec(
      "UPDATE private.sync_blob_cleanup_configuration SET worker_url='http://invalid'",
    );
    assertEquals(await dispatch(), "invalid_url");
    await db.exec(
      "UPDATE private.sync_blob_cleanup_configuration SET worker_url='https://synthetic.supabase.co/functions/v1/sync-blob-storage/maintenance'",
    );
    assertEquals(await dispatch(), "missing_authorization");
    const configuration = async () =>
      (await db.query<{
        request_id: string | null;
        dispatched_at: string | null;
        status: string;
      }>(
        `SELECT last_request_id::TEXT AS request_id,
        last_dispatch::TEXT AS dispatched_at,last_status AS status
        FROM private.sync_blob_cleanup_configuration WHERE id=1`,
      )).rows[0];
    assertEquals(await configuration(), {
      request_id: null,
      dispatched_at: null,
      status: "missing_authorization",
    });
    assertEquals(
      (await db.query(
        `SELECT data_type,is_nullable,column_default
        FROM information_schema.columns WHERE table_schema='private'
        AND table_name='sync_blob_cleanup_configuration'
        AND column_name='last_request_id'`,
      )).rows,
      [{ data_type: "bigint", is_nullable: "YES", column_default: null }],
    );

    // Only this cumulative fixture supplies synthetic Vault/net boundaries.
    // The real migrated dispatch function receives the actual returned BIGINT,
    // including IDs above JavaScript's exact-number range. No response or
    // completion is manufactured from this queued request identity.
    await db.exec(`
      CREATE SCHEMA vault;
      CREATE TABLE vault.decrypted_secrets(name TEXT,decrypted_secret TEXT);
      INSERT INTO vault.decrypted_secrets VALUES
        ('sync_blob_cleanup_service_authorization','');
      CREATE SEQUENCE net.synthetic_cleanup_request_ids
        START WITH 9007199254741001;
      CREATE TABLE net.synthetic_cleanup_posts(id BIGINT PRIMARY KEY);
      CREATE OR REPLACE FUNCTION net.http_post(
        url TEXT,body JSONB DEFAULT '{}'::JSONB,
        params JSONB DEFAULT '{}'::JSONB,
        headers JSONB DEFAULT '{"Content-Type":"application/json"}'::JSONB,
        timeout_milliseconds INTEGER DEFAULT 1000
      ) RETURNS BIGINT LANGUAGE plpgsql AS $$
      DECLARE request_id BIGINT;
      BEGIN
        IF url<>'https://synthetic.supabase.co/functions/v1/sync-blob-storage/maintenance'
          OR body<>'{}'::JSONB OR params<>'{}'::JSONB
          OR headers<>jsonb_build_object('Content-Type','application/json',
            'Authorization','Bearer synthetic-service-authorization')
          OR timeout_milliseconds<>3000 THEN
          RAISE EXCEPTION 'synthetic_dispatch_shape_refused';
        END IF;
        IF current_setting('synthetic.cleanup_net_refuse',TRUE)='1' THEN
          RAISE EXCEPTION 'synthetic_transport_refused';
        END IF;
        request_id:=nextval('net.synthetic_cleanup_request_ids');
        INSERT INTO net.synthetic_cleanup_posts(id) VALUES(request_id);
        RETURN request_id;
      END $$;
    `);
    assertEquals(await dispatch(), "missing_authorization");
    assertEquals((await configuration()).request_id, null);
    await db.exec(`UPDATE vault.decrypted_secrets
      SET decrypted_secret='Bearer synthetic-service-authorization'`);
    assertEquals(await dispatch(), "dispatched");
    const first = await configuration();
    assertEquals(first.request_id, "9007199254741001");
    assertEquals(first.status, "dispatched");
    assert(first.dispatched_at !== null);
    assertEquals(await dispatch(), "dispatched");
    const second = await configuration();
    assertEquals(second.request_id, "9007199254741002");
    assertEquals(second.status, "dispatched");
    assert(second.dispatched_at !== null);
    assertEquals(
      (await db.query<{ id: string }>(
        "SELECT id::TEXT AS id FROM net.synthetic_cleanup_posts ORDER BY id",
      )).rows,
      [{ id: first.request_id }, { id: second.request_id }],
    );

    await db.exec("SET synthetic.cleanup_net_refuse='1'");
    await assertRejects(dispatch, Error, "synthetic_transport_refused");
    assertEquals(await configuration(), second);
    await db.exec("RESET synthetic.cleanup_net_refuse");
    await db.exec(
      "UPDATE private.sync_blob_cleanup_configuration SET worker_url='http://invalid'",
    );
    assertEquals(await dispatch(), "invalid_url");
    assertEquals(await configuration(), { ...second, status: "invalid_url" });
    await db.exec(`
      UPDATE private.sync_blob_cleanup_configuration SET
        worker_url='https://synthetic.supabase.co/functions/v1/sync-blob-storage/maintenance';
      UPDATE vault.decrypted_secrets SET decrypted_secret='';
    `);
    assertEquals(await dispatch(), "missing_authorization");
    assertEquals(await configuration(), {
      ...second,
      status: "missing_authorization",
    });
    assertEquals(
      (await db.query(
        `SELECT r.rolname,
        has_table_privilege(r.oid,'private.sync_blob_cleanup_configuration','SELECT') AS config_select,
        has_function_privilege(r.oid,'public.dispatch_sync_blob_cleanup()','EXECUTE') AS dispatch_execute
        FROM pg_roles r WHERE r.rolname IN ('anon','authenticated','service_role')
        ORDER BY r.rolname`,
      )).rows,
      ["anon", "authenticated", "service_role"].map((rolname) => ({
        rolname,
        config_select: false,
        dispatch_execute: false,
      })),
    );
    for (const role of ["anon", "authenticated", "service_role"]) {
      await db.exec(`SET ROLE ${role}`);
      await assertRejects(() =>
        db.query(
          "SELECT last_request_id FROM private.sync_blob_cleanup_configuration",
        )
      );
      await assertRejects(() =>
        db.query("SELECT public.dispatch_sync_blob_cleanup()")
      );
      await db.exec("RESET ROLE");
    }
  } finally {
    await db.close();
  }
});

Deno.test("orphan drain preserves published history until an irreversible policy claim", async () => {
  const db = await createPGliteMigrationDatabase(SUPABASE_PLATFORM_SHIM);
  const logical = `${USER}/workspace/history/1/v3/file.bin`;
  const key = (n: number) =>
    `${USER}/.sync-generation/0/cccccccc-cccc-4ccc-8ccc-ccccccccccc${n}/workspace/history/1/v3/file.bin`;
  try {
    await applyPGliteMigrationChain(db);
    await setup(db);
    for (const n of [1, 2, 3]) {
      await db.query("SELECT public.reserve_own_sync_blob_upload($1,$2,0)", [
        key(n),
        logical,
      ]);
      await db.query("SELECT public.finalize_own_sync_blob_upload($1,0)", [
        key(n),
      ]);
    }
    await db.query(
      `INSERT INTO public.sync_workspace_files
      (user_id,sync_id,blob_path,encrypted_data,nonce,base_revision)
      VALUES ($1,'history',$2,$3,$4,-1)`,
      [USER, key(1), CIPHER, NONCE],
    );
    await db.query(
      `UPDATE public.sync_workspace_files SET blob_path=$1,
      base_revision=revision,revision=revision+1 WHERE sync_id='history'`,
      [key(3)],
    );
    await db.exec("RESET ROLE");
    const published = await db.query<{ published_at: string }>(
      "SELECT published_at::TEXT FROM public.sync_blob_upload_reservations WHERE storage_key=$1",
      [key(1)],
    );
    assert(typeof published.rows[0].published_at === "string");
    await db.exec(
      `UPDATE public.sync_blob_upload_reservations SET put_horizon=now()-INTERVAL '1 second';
      UPDATE public.sync_blob_cleanup_jobs SET next_attempt=now()-INTERVAL '1 second'`,
    );
    await session(db);
    const status = await db.query<{ result: { pending: number } }>(
      "SELECT public.get_own_sync_blob_cleanup_status() AS result",
    );
    assertEquals(status.rows[0].result.pending, 1);
    await db.exec(
      "RESET ROLE; SELECT set_config('request.jwt.claim.role','service_role',FALSE); SET ROLE service_role",
    );
    const candidates = await db.query<{ storage_key: string }>(
      "SELECT * FROM public.claim_sync_blob_cleanup_jobs(100)",
    );
    assertEquals(candidates.rows.map((row) => row.storage_key), [key(2)]);
    await session(db);
    const claimed = await db.query<
      { result: { keys: string[]; pending: number } }
    >(
      "SELECT public.claim_own_sync_blob_deletion($1::TEXT[]) AS result",
      [[key(1), key(3)]],
    );
    assertEquals(claimed.rows[0].result, { keys: [key(1)], pending: 1 });
    const stale = await assertRejects(() =>
      db.query(
        `UPDATE public.sync_workspace_files
      SET blob_path=$1,base_revision=revision,revision=revision+1 WHERE sync_id='history'`,
        [key(1)],
      )
    );
    assertEquals((stale as { code: string }).code, "PT409");
    await db.exec("RESET ROLE");
    const preserved = await db.query<
      { published_at: string; claimed: boolean }
    >(
      "SELECT published_at::TEXT,claimed_at IS NOT NULL AS claimed FROM public.sync_blob_upload_reservations WHERE storage_key=$1",
      [key(1)],
    );
    assertEquals(preserved.rows, [{
      published_at: published.rows[0].published_at,
      claimed: true,
    }]);
  } finally {
    await db.close();
  }
});
