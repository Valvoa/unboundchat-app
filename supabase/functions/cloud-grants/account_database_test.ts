// SPDX-License-Identifier: MIT
import { assert, assertEquals, assertRejects } from "@std/assert";
import {
  applyPGliteMigrationChain,
  createPGliteMigrationDatabase,
} from "../_shared/pglite_migration_test_helper.ts";
import { createAccountGrantsHandler } from "./account_handler.ts";
import { b64, type Challenge, hash } from "./handler.ts";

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
const a = "11111111-1111-4111-8111-111111111111";
const b = "22222222-2222-4222-8222-222222222222";
const deleted = "33333333-3333-4333-8333-333333333333";
const tied = "44444444-4444-4444-8444-444444444444";

Deno.test("dormant account authority with the complete migration chain", async (t) => {
  const db = await createPGliteMigrationDatabase(platform);
  try {
    await applyPGliteMigrationChain(db);
    for (const id of [a, b, deleted, tied]) {
      await db.query<Record<string, string | number | boolean>>(
        "INSERT INTO auth.users(id) VALUES($1)",
        [id],
      );
    }
    const logs: string[] = [];
    let signingAvailable = true;
    const rpc = async (name: string, args: Record<string, unknown>) => {
      const entries = Object.entries(args);
      return (await db.query<{ result: unknown }>(
        `SELECT public.${name}(${
          entries.map(([key], n) => `${key} := $${n + 1}`).join(",")
        }) AS result`,
        entries.map(([, value]) => value),
      )).rows[0].result;
    };
    const handler = createAccountGrantsHandler({
      authenticate: (req) =>
        Promise.resolve(
          req.headers.get("authorization") === "Bearer account-a"
            ? a
            : req.headers.get("authorization") === "Bearer account-b"
            ? b
            : req.headers.get("authorization") === "Bearer deleted"
            ? deleted
            : null,
        ),
      rpc,
      sign: () =>
        signingAvailable
          ? Promise.resolve(new Uint8Array(64))
          : Promise.reject(new Error("cloud_signer_missing")),
      keyId: "test",
      log: (outcome, code) => logs.push(`${outcome}:${code}`),
    });
    const post = (route: string, body: unknown, token = "account-a") =>
      handler(
        new Request(`https://local.test/${route}`, {
          method: "POST",
          headers: { authorization: `Bearer ${token}` },
          body: JSON.stringify(body),
        }),
      );
    async function device() {
      const keys = await crypto.subtle.generateKey("Ed25519", true, [
        "sign",
        "verify",
      ]) as CryptoKeyPair;
      return {
        keys,
        key: b64(
          new Uint8Array(await crypto.subtle.exportKey("raw", keys.publicKey)),
        ),
      };
    }
    async function challenge(key: string, token = "account-a") {
      const response = await post("challenge", {
        action: "enroll",
        device_key: key,
        data: {},
      }, token);
      assertEquals(
        response.status,
        200,
        JSON.stringify(await response.clone().json()),
      );
      return await response.json() as Challenge;
    }
    async function proof(
      c: Challenge,
      keys: CryptoKeyPair,
      token = "account-a",
    ) {
      return post("prove", {
        challenge_id: c.challenge_id,
        signature: b64(
          new Uint8Array(
            await crypto.subtle.sign(
              "Ed25519",
              keys.privateKey,
              new TextEncoder().encode(c.message),
            ),
          ),
        ),
      }, token);
    }
    const first = await device();
    await t.step(
      "default off, JWT required, forged account IDs rejected",
      async () => {
        const input = { action: "enroll", device_key: first.key, data: {} };
        assertEquals(
          (await post("challenge", input, "forged-jwt")).status,
          401,
        );
        assertEquals(
          (await post("challenge", { ...input, account_id: b })).status,
          400,
        );
        assertEquals(
          (await post("challenge", { ...input, data: { account_id: b } }))
            .status,
          400,
        );
        assertEquals((await post("challenge", input)).status, 400);
        assert(logs.includes("failed:cloud_account_required"));
        assert(logs.includes("failed:cloud_cohort_disabled"));
        const controls =
          (await db.query<Record<string, string | number | boolean>>(
            "SELECT * FROM cloud_rollout_controls",
          )).rows[0];
        assertEquals(controls.account_grants_enabled, false);
        assertEquals(controls.retention_delete_enabled, false);
        await db.exec(
          "UPDATE cloud_rollout_controls SET account_grants_enabled=true",
        );
        // Global on alone cannot enroll an account outside the cohort.
        assertEquals((await post("challenge", input)).status, 400);
        await db.query<Record<string, string | number | boolean>>(
          "INSERT INTO cloud_account_cohorts(account_id,enabled) SELECT unnest($1::uuid[]),true",
          [[a, b, deleted, tied]],
        );
      },
    );
    await t.step(
      "wrong device, account switch, replay and same-account devices",
      async () => {
        const c = await challenge(first.key);
        const other = await device();
        assertEquals((await proof(c, other.keys)).status, 400);
        assert(logs.includes("failed:cloud_device_proof"));
        assertEquals((await proof(c, first.keys, "account-b")).status, 400);
        assert(logs.includes("failed:cloud_account_scope"));
        assertEquals((await proof(c, first.keys)).status, 200);
        assertEquals((await proof(c, first.keys)).status, 400);
        const next = await challenge(other.key);
        assertEquals((await proof(next, other.keys)).status, 200);
        assertEquals(
          (await db.query<Record<string, string | number | boolean>>(
            "SELECT count(DISTINCT member_id)::int AS n FROM cloud_devices",
          )).rows[0].n,
          1,
        );
        const stolen = await challenge(first.key, "account-b");
        assertEquals(
          (await proof(stolen, first.keys, "account-b")).status,
          400,
        );
        assert(logs.includes("failed:cloud_device_already_bound"));
      },
    );
    await t.step(
      "signing failure after enrollment commit retries without duplicate ownership",
      async () => {
        const c = await challenge(first.key);
        signingAvailable = false;
        try {
          assertEquals((await proof(c, first.keys)).status, 503);
        } finally {
          signingAvailable = true;
        }
        assert(logs.includes("failed:cloud_signer_missing"));
        assertEquals(
          (await proof(await challenge(first.key), first.keys)).status,
          200,
        );
        const state = await db.query<{ members: number; devices: number }>(
          "SELECT (SELECT count(*)::int FROM cloud_account_members WHERE account_id=$1) AS members,(SELECT count(*)::int FROM cloud_devices d JOIN cloud_account_members a ON a.member_id=d.member_id WHERE a.account_id=$1) AS devices",
          [a],
        );
        assertEquals(state.rows[0], { members: 1, devices: 2 });
      },
    );
    const now = Date.now();
    async function snapshot(
      account: string,
      id: string,
      observed: number,
      event: number,
      paid = true,
      expired = false,
    ) {
      return rpc("apply_revenuecat_subscription_snapshot", {
        p_user_id: account,
        p_revenuecat_app_user_id: account,
        p_plan_id: paid ? "pro_monthly" : "free",
        p_is_pro: paid,
        p_status: paid ? "active" : expired ? "expired" : "none",
        p_started_at: null,
        p_expires_at: paid
          ? new Date(now + 86400000).toISOString()
          : expired
          ? new Date(now - 1000).toISOString()
          : null,
        p_auto_renew: paid,
        p_store: paid || expired ? "play_store" : null,
        p_verified_at: new Date(observed).toISOString(),
        p_product_id: paid || expired ? "pro_subscription:monthly-plan" : null,
        p_entitlement_id: paid || expired ? "UnboundChat Pro" : null,
        p_environment: "production",
        p_app_id: "test-app",
        p_observed_at_ms: observed,
        p_event_id: id,
        p_event_timestamp_ms: event,
        p_event_type: "RENEWAL",
      });
    }
    await t.step(
      "duplicate and stale snapshots cannot add outbox work or regress billing",
      async () => {
        assertEquals(await snapshot(a, "paid-a", now, now), "applied");
        assertEquals(await snapshot(a, "paid-a", now, now), "duplicate");
        assertEquals(
          await snapshot(a, "stale-a", now - 1000, now - 1000, false),
          "stale",
        );
        assertEquals(
          (await db.query<Record<string, string | number | boolean>>(
            "SELECT count(*)::int AS n FROM cloud_update_outbox",
          ))
            .rows[0].n,
          1,
        );
        assertEquals(
          (await db.query<Record<string, string | number | boolean>>(
            "SELECT plan FROM cloud_account_billing WHERE account_id=$1",
            [a],
          )).rows[0].plan,
          "personal",
        );
        await rpc("cloud_process_updates", {});
        const pool = (await db.query<Record<string, string | number | boolean>>(
          "SELECT s.* FROM cloud_subscriptions s JOIN cloud_members m ON m.family_id=s.id JOIN cloud_account_members a ON a.member_id=m.id WHERE a.account_id=$1",
          [a],
        )).rows[0];
        assertEquals(pool.plan, "personal");
        const version = pool.grant_version;
        await rpc("cloud_process_updates", {});
        assertEquals(
          (await db.query<Record<string, string | number | boolean>>(
            "SELECT grant_version FROM cloud_subscriptions WHERE id=$1",
            [pool.id],
          )).rows[0].grant_version,
          version,
        );
      },
    );
    await t.step(
      "newer events at an equal observation reach the serving pool",
      async () => {
        assertEquals(await snapshot(tied, "tie-paid", now, now - 2), "applied");
        const c = await rpc("cloud_account_challenge", {
          p_account: tied,
          p_key: (await device()).key,
          p_action: "enroll",
          p_payload: "e30",
          p_nonce: "test-nonce",
        }) as Challenge;
        await rpc("cloud_account_consume", {
          p_account: tied,
          p_challenge: c.challenge_id,
        });
        assertEquals(
          await snapshot(tied, "tie-revoked", now, now - 1, false),
          "applied",
        );
        await rpc("cloud_process_updates", {});
        const state = await db.query<
          { billing_revoked: boolean; serving_revoked: boolean }
        >(
          "SELECT b.revoked_at>0 AS billing_revoked,s.revoked_at>0 AS serving_revoked FROM cloud_account_billing b JOIN cloud_account_members a USING(account_id) JOIN cloud_members m ON m.id=a.member_id JOIN cloud_subscriptions s ON s.id=m.family_id WHERE b.account_id=$1",
          [tied],
        );
        assertEquals(state.rows[0], {
          billing_revoked: true,
          serving_revoked: true,
        });
      },
    );
    await t.step(
      "transfer retries and competing stale destination snapshots preserve ordering",
      async () => {
        const event = await hash("transfer");
        assertEquals(
          await snapshot(a, `source-${event}`, now + 1, now + 1, false),
          "applied",
        );
        assertEquals(
          await snapshot(a, `source-${event}`, now + 1, now + 1, false),
          "duplicate",
        );
        assertEquals(
          await snapshot(b, `destination-${event}`, now + 2, now + 1),
          "applied",
        );
        assertEquals(
          await snapshot(b, "stale-destination", now, now - 1, false),
          "stale",
        );
        const c = await device();
        const sameKey = await challenge(c.key, "account-b");
        const competing = await challenge(c.key, "deleted");
        const results = await Promise.all([
          proof(sameKey, c.keys, "account-b"),
          proof(competing, c.keys, "deleted"),
        ]);
        assertEquals(results.filter((r) => r.status === 200).length, 1);
        assertEquals(
          (await db.query<Record<string, string | number | boolean>>(
            "SELECT count(*)::int AS n FROM cloud_devices WHERE device_key=$1",
            [c.key],
          )).rows[0].n,
          1,
        );
        assert(logs.includes("failed:cloud_device_already_bound"));
        assertEquals(
          (await db.query<Record<string, string | number | boolean>>(
            "SELECT revoked_at>0 AS revoked FROM cloud_account_billing WHERE account_id=$1",
            [a],
          )).rows[0].revoked,
          true,
        );
      },
    );
    await t.step(
      "revocation stays sticky across later expiry and skips new grace",
      async () => {
        const before = (await db.query<{ revoked_at: number }>(
          "SELECT revoked_at FROM cloud_account_billing WHERE account_id=$1",
          [a],
        )).rows[0].revoked_at;
        assert(before > 0);
        assertEquals(
          await snapshot(
            a,
            "expired-after-transfer",
            now + 10,
            now + 10,
            false,
            true,
          ),
          "applied",
        );
        assertEquals(
          (await db.query<{ revoked_at: number }>(
            "SELECT revoked_at FROM cloud_account_billing WHERE account_id=$1",
            [a],
          )).rows[0].revoked_at,
          before,
        );
      },
    );
    await t.step(
      "partial writer/consumer failures roll back and retry; reconciliation repairs gaps",
      async () => {
        await db.exec(
          "CREATE FUNCTION fail_cloud_outbox() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RAISE EXCEPTION 'injected_outbox_failure'; END $$; CREATE TRIGGER inject_cloud_outbox BEFORE INSERT ON cloud_update_outbox FOR EACH ROW EXECUTE FUNCTION fail_cloud_outbox()",
        );
        await assertRejects(() => snapshot(b, "atomic-b", now + 3, now + 3));
        assertEquals(
          (await db.query<Record<string, string | number | boolean>>(
            "SELECT count(*)::int AS n FROM revenuecat_webhook_events WHERE event_id='atomic-b'",
          )).rows[0].n,
          0,
        );
        await db.exec(
          "DROP TRIGGER inject_cloud_outbox ON cloud_update_outbox",
        );
        assertEquals(
          await snapshot(b, "atomic-b", now + 3, now + 3),
          "applied",
        );
        await db.exec("BEGIN");
        await rpc("cloud_process_updates", {});
        await db.exec("ROLLBACK");
        assert(
          (await db.query<Record<string, string | number | boolean>>(
            "SELECT count(*)::int AS n FROM cloud_update_outbox WHERE completed_at IS NULL",
          )).rows[0].n as number > 0,
        );
        await rpc("cloud_process_updates", {});
        await db.query<Record<string, string | number | boolean>>(
          "DELETE FROM cloud_account_billing WHERE account_id=$1",
          [b],
        );
        await db.query<Record<string, string | number | boolean>>(
          "DELETE FROM cloud_update_outbox WHERE account_id=$1",
          [
            b,
          ],
        );
        assertEquals(await rpc("cloud_reconcile_billing", {}), 1);
      },
    );
    await t.step(
      "deletion tombstones refuse pending proof, delayed billing and UUID resurrection",
      async () => {
        const d = await device();
        const pending = await challenge(d.key, "deleted");
        await db.query<Record<string, string | number | boolean>>(
          "INSERT INTO account_deletion_receipts(user_id,actor_user_id,capability_hash,caller_kind,status,quiesce_until,expires_at) VALUES($1,$1,$2,'self','quiescing',now()+interval '18 minutes',NULL)",
          [deleted, "a".repeat(64)],
        );
        assertEquals(
          (await db.query<Record<string, number>>(
            "SELECT count(*)::int AS n FROM cloud_account_members WHERE account_id=$1",
            [deleted],
          )).rows[0].n,
          0,
        );
        await db.query<Record<string, string | number | boolean>>(
          "DELETE FROM auth.users WHERE id=$1",
          [deleted],
        );
        assertEquals((await proof(pending, d.keys, "deleted")).status, 400);
        assertEquals(
          await snapshot(deleted, "late-deleted", now + 4, now + 4),
          "account_retired",
        );
        await db.query<Record<string, string | number | boolean>>(
          "INSERT INTO auth.users(id) VALUES($1)",
          [deleted],
        );
        assertEquals(
          (await post("challenge", {
            action: "enroll",
            device_key: d.key,
            data: {},
          }, "deleted")).status,
          400,
        );
        assert(logs.includes("failed:cloud_account_retired"));
        assertEquals(
          (await db.query<Record<string, string | number | boolean>>(
            "SELECT count(*)::int AS n FROM cloud_account_billing WHERE account_id=$1",
            [deleted],
          )).rows[0].n,
          0,
        );
      },
    );
    await t.step(
      "all operator ledgers deny direct access, including service_role",
      async () => {
        for (const role of ["anon", "authenticated", "service_role"]) {
          await db.exec(`SET ROLE ${role}`);
          await assertRejects(() =>
            db.query<Record<string, string | number | boolean>>(
              "SELECT * FROM cloud_account_billing",
            )
          );
          if (role !== "service_role") {
            await assertRejects(() =>
              db.query("SELECT * FROM cloud_subscriptions")
            );
          } else {
            await db.query("SELECT * FROM cloud_subscriptions");
          }
          await db.exec("RESET ROLE");
        }
      },
    );
  } finally {
    await db.close();
  }
});
