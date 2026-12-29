// SPDX-License-Identifier: MIT
import { assert, assertEquals, assertRejects } from "@std/assert";
import type { PGlite } from "@electric-sql/pglite";
import {
  admitSyncResetBuild,
  applyPGliteMigrationChain,
  createPGliteMigrationDatabase,
} from "./pglite_migration_test_helper.ts";

// Only hosted platform interfaces are shimmed; all app SQL is the real chain.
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
const USER = "11111111-1111-4111-8111-111111111111";
const SESSION = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
const STALE = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb";
const migration = new URL(
  "../../migrations/20261011010000_settle_sync_blob_cleanup_jobs.sql",
  import.meta.url,
);
const key = (name: string) =>
  `${USER}/.sync-generation/0/cccccccc-cccc-4ccc-8ccc-cccccccccccc/workspace/${name}/1.blob`;

async function role(db: PGlite, name: "authenticated" | "service_role") {
  await db.exec(
    `RESET ROLE; SET request.jwt.claim.role='${name}'; SET ROLE ${name}`,
  );
}
async function seed(db: PGlite, name: string, claimed = true) {
  await db.exec("RESET ROLE");
  await db.query(
    `INSERT INTO public.sync_blob_upload_reservations
    (user_id,storage_key,logical_key,reset_generation,signed_until,put_horizon,finalized_at,claimed_at)
    VALUES ($1,$2,$3,0,now()-INTERVAL '2 days',now()-INTERVAL '2 days',now(),
      CASE WHEN $4 THEN now()-INTERVAL '1 hour' ELSE NULL END)`,
    [USER, key(name), `${USER}/workspace/${name}/1.blob`, claimed],
  );
  await db.query(
    `INSERT INTO public.sync_blob_cleanup_jobs(user_id,storage_key,next_attempt)
    VALUES ($1,$2,now()-INTERVAL '1 hour')`,
    [USER, key(name)],
  );
}
async function claim(db: PGlite) {
  await role(db, "service_role");
  return (await db.query<
    { user_id: string; storage_key: string; lease: string }
  >(
    "SELECT * FROM public.claim_sync_blob_cleanup_jobs(100)",
  )).rows;
}
async function record(
  db: PGlite,
  name: string,
  lease: string,
  succeeded = true,
) {
  await role(db, "service_role");
  return (await db.query<{ accepted: boolean }>(
    "SELECT public.record_sync_blob_cleanup_attempt($1,$2,$3,$4) AS accepted",
    [USER, key(name), lease, succeeded],
  )).rows[0].accepted;
}
async function jobs(db: PGlite) {
  await db.exec("RESET ROLE");
  return (await db.query<Record<string, unknown>>(
    "SELECT * FROM public.sync_blob_cleanup_jobs ORDER BY storage_key",
  )).rows;
}
async function pending(db: PGlite) {
  await role(db, "authenticated");
  return (await db.query<{ status: { pending: number } }>(
    "SELECT public.get_own_sync_blob_cleanup_status() AS status",
  )).rows[0].status.pending;
}
async function publish(db: PGlite, name: string) {
  await role(db, "authenticated");
  await db.query(
    `INSERT INTO public.sync_workspace_files
    (user_id,sync_id,blob_path,encrypted_data,nonce,base_revision)
    VALUES ($1,$2,$3,'AAAAAAAAAAAAAAAAAAAAAA==','AAAAAAAAAAAAAAAA',-1)`,
    [USER, name, key(name)],
  );
}

Deno.test("cleanup settlement uses the delete lease and keeps permanent key tombstones", async (t) => {
  const db = await createPGliteMigrationDatabase(PLATFORM);
  try {
    await applyPGliteMigrationChain(db);
    await admitSyncResetBuild(db);
    await db.exec(`INSERT INTO auth.users(id) VALUES ('${USER}');
      INSERT INTO auth.sessions(id,user_id) VALUES ('${SESSION}','${USER}');
      INSERT INTO public.user_subscriptions(user_id,revenuecat_app_user_id,plan_id,is_pro,status,
        subscription_started_at,subscription_expires_at,auto_renew_enabled,current_store,billing_source,
        billing_verified_at,revenuecat_product_id,revenuecat_entitlement_id,revenuecat_environment,revenuecat_observed_at_ms)
      VALUES ('${USER}','${USER}','pro_monthly',true,'active',now()-INTERVAL '1 day',now()+INTERVAL '30 days',true,
        'play_store','revenuecat',now(),'pro_subscription:monthly-plan','UnboundChat Pro','production',1);
      SET request.jwt.claim.sub='${USER}';
      SET request.jwt.claims='{"sub":"${USER}","role":"authenticated","session_id":"${SESSION}"}';`);
    await role(db, "authenticated");
    await db.exec(
      `SELECT * FROM public.initialize_own_sync_encryption_v3('${USER}',0,'AAAAAAAAAAAAAAAAAAAAAA==','AAAAAAAAAAAAAAAAAAAAAA==','AAAAAAAAAAAAAAAA')`,
    );

    async function step(name: string, run: () => Promise<void>) {
      await t.step(name, async () => {
        await db.exec("RESET ROLE; BEGIN");
        try {
          await run();
        } finally {
          await db.exec("ROLLBACK; RESET ROLE");
        }
      });
    }
    await step(
      "4,096 live attachment reservations leave capacity for new keys",
      async () => {
        await db.exec(`INSERT INTO public.sync_blob_upload_reservations
          (user_id,storage_key,logical_key,reset_generation,signed_until,put_horizon,finalized_at)
          SELECT '${USER}', replace('${key("kept-SEQ")}', 'SEQ', i::text),
            '${USER}/kept-'||i||'/1.blob',0,now(),now(),now()
          FROM generate_series(1,4096) AS i`);
        await role(db, "authenticated");
        await db.exec(`INSERT INTO public.sync_conversations
          (user_id,sync_id,encrypted_data,nonce,base_revision)
          VALUES ('${USER}','conversation','opaque','opaque',-1);
          INSERT INTO public.sync_messages
          (user_id,sync_id,conversation_sync_id,encrypted_data,nonce,base_revision)
          VALUES ('${USER}','message','conversation','opaque','opaque',-1);
          INSERT INTO public.sync_attachments
          (user_id,sync_id,message_sync_id,storage_path,encrypted_metadata,nonce,base_revision)
          SELECT '${USER}','kept-'||i,'message',
            replace('${key("kept-SEQ")}', 'SEQ', i::text),'opaque','opaque',-1
          FROM generate_series(1,4096) AS i`);
        assertEquals(
          (await db.query(
            "SELECT public.reserve_own_sync_blob_upload($1,$2,0) AS result",
            [key("fresh"), `${USER}/workspace/fresh/1.blob`],
          )).rows,
          [{ result: { storageKey: key("fresh"), resetGeneration: "0" } }],
        );
        assertEquals(
          (await db.query(
            "SELECT public.claim_own_sync_blob_deletion($1::TEXT[]) AS result",
            [[key("cleanup")]],
          )).rows,
          [{ result: { keys: [key("cleanup")], pending: 1 } }],
        );
        // A deleted attachment no longer protects its key: it is cleanup debt.
        await db.exec(
          "RESET ROLE; SET session_replication_role=replica; UPDATE public.sync_attachments SET is_deleted=TRUE; SET session_replication_role=origin",
        );
        await role(db, "authenticated");
        await db.exec("SAVEPOINT deleted_references");
        const denied = await assertRejects(() =>
          db.query("SELECT public.reserve_own_sync_blob_upload($1,$2,0)", [
            key("over"),
            `${USER}/workspace/over/1.blob`,
          ])
        );
        assertEquals((denied as { code: string }).code, "PT429");
        assertEquals((denied as Error).message, "sync_blob_cleanup_capacity");
        await db.exec("ROLLBACK TO SAVEPOINT deleted_references");
      },
    );
    await step(
      "4,096 retired reservations free capacity only after proven deletes",
      async () => {
        await db.exec(`INSERT INTO public.sync_blob_upload_reservations
        (user_id,storage_key,logical_key,reset_generation,signed_until,put_horizon,claimed_at)
        SELECT '${USER}', '${USER}/workspace/retired-'||i||'/1.blob',
          '${USER}/workspace/retired-'||i||'/1.blob',0,
          now()-INTERVAL '2 days',now()-INTERVAL '2 days',now()
        FROM generate_series(1,4096) AS i`);
        assertEquals(await pending(db), 0);
        await db.exec("SAVEPOINT capacity");
        const error = await assertRejects(() =>
          db.query(
            "SELECT public.reserve_own_sync_blob_upload($1,$2,0)",
            [key("fresh"), `${USER}/workspace/fresh/1.blob`],
          )
        );
        assertEquals((error as { code: string }).code, "PT429");
        assertEquals((error as Error).message, "sync_blob_cleanup_capacity");
        await db.exec("ROLLBACK TO SAVEPOINT capacity");
        // Job absence is not success proof. Requeue every old key and obtain real
        // receipts through the unchanged worker interface before freeing capacity.
        for (let start = 1; start <= 4096; start += 1000) {
          await role(db, "authenticated");
          await db.exec(`SELECT public.claim_own_sync_blob_deletion(ARRAY(
          SELECT '${USER}/workspace/retired-'||i||'/1.blob'
          FROM generate_series(${start},${
            Math.min(start + 999, 4096)
          }) AS i))`);
        }
        for (let left = 4096; left > 0; left -= 100) {
          const batch = await claim(db);
          assertEquals(batch.length, Math.min(left, 100));
          assertEquals(
            (await db.query<{ recorded: number }>(
              "SELECT public.record_sync_blob_cleanup_attempts($1::JSONB,TRUE) AS recorded",
              [JSON.stringify(batch)],
            )).rows,
            [{ recorded: batch.length }],
          );
        }
        assertEquals(await pending(db), 0);
        await db.query("SELECT public.reserve_own_sync_blob_upload($1,$2,0)", [
          key("fresh"),
          `${USER}/workspace/fresh/1.blob`,
        ]);
        await db.exec("RESET ROLE");
        assertEquals(
          (await db.query(`SELECT count(*)::int AS retired
        FROM public.sync_blob_upload_reservations WHERE claimed_at IS NOT NULL`))
            .rows,
          [{ retired: 4096 }],
        );
        await role(db, "authenticated");
        assertEquals(
          (await db.query<{ result: { keys: string[]; pending: number } }>(
            "SELECT public.claim_own_sync_blob_deletion($1::TEXT[]) AS result",
            [[`${USER}/workspace/new-cleanup/1.blob`]],
          )).rows[0].result.keys,
          [`${USER}/workspace/new-cleanup/1.blob`],
        );
        await db.exec("RESET ROLE");
        await db.exec(`INSERT INTO public.sync_blob_upload_reservations
          (user_id,storage_key,logical_key,signed_until,put_horizon)
          SELECT '${USER}','${USER}/workspace/outstanding-'||i||'/1.blob',
            '${USER}/workspace/outstanding-'||i||'/1.blob',now(),now()
          FROM generate_series(1,4094) AS i`);
        await role(db, "authenticated");
        for (
          const sql of [
            `SELECT public.reserve_own_sync_blob_upload('${
              key("over")
            }', '${USER}/workspace/over/1.blob',0)`,
            `SELECT public.claim_own_sync_blob_deletion(ARRAY['${USER}/workspace/over/1.blob'])`,
          ]
        ) {
          await db.exec("SAVEPOINT outstanding_cap");
          const denied = await assertRejects(() => db.exec(sql));
          assertEquals((denied as { code: string }).code, "PT429");
          await db.exec("ROLLBACK TO SAVEPOINT outstanding_cap");
        }
      },
    );
    await step(
      "settled workspace history cannot exhaust cleanup inventory",
      async () => {
        await db.exec(`INSERT INTO public.sync_blob_upload_reservations
        (user_id,storage_key,logical_key,signed_until,put_horizon,claimed_at,settled_at)
        SELECT '${USER}','${USER}/workspace/history/'||i||'.blob',
          '${USER}/workspace/history/'||i||'.blob',now(),now(),now(),now()
        FROM generate_series(1,10001) AS i;
        INSERT INTO public.sync_blob_upload_reservations
        (user_id,storage_key,logical_key,signed_until,put_horizon,claimed_at)
        VALUES ('${USER}','${USER}/workspace/history/unknown.blob',
          '${USER}/workspace/history/unknown.blob',now(),now(),now())`);
        await role(db, "authenticated");
        assertEquals(
          (await db.query(
            "SELECT cardinality(public.list_own_workspace_blob_candidates('history')) AS count",
          )).rows,
          [{ count: 1 }],
        );
        assertEquals(
          (await db.query(
            "SELECT public.list_own_workspace_blob_candidates('history') AS keys",
          )).rows,
          [{ keys: [`${USER}/workspace/history/unknown.blob`] }],
        );
      },
    );
    await step(
      "success settles, status clears, and reuse/finalize/publication stay denied",
      async () => {
        await seed(db, "settled", false);
        assertEquals(await pending(db), 1);
        const [job] = await claim(db);
        assertEquals(await record(db, "settled", job.lease), true);
        assertEquals(await jobs(db), []);
        assertEquals(await pending(db), 0);
        await db.exec("RESET ROLE");
        assertEquals(
          (await db.query(`SELECT claimed_at IS NOT NULL AS claimed,
        published_at IS NULL AS unpublished, settled_at IS NOT NULL AS settled FROM public.sync_blob_upload_reservations`))
            .rows,
          [{ claimed: true, unpublished: true, settled: true }],
        );
        // Repeated deletion and a wipe must not recreate settled cleanup debt.
        await role(db, "authenticated");
        assertEquals(
          (await db.query<{ result: { keys: string[]; pending: number } }>(
            "SELECT public.claim_own_sync_blob_deletion($1::TEXT[]) AS result",
            [[key("settled")]],
          )).rows,
          [{ result: { keys: [], pending: 0 } }],
        );
        await db.exec(
          "SAVEPOINT wipe; SELECT public.wipe_own_sync_data()",
        );
        assertEquals(await jobs(db), []);
        // Roll back the wipe before checking publication refusals for generation 0.
        await db.exec("ROLLBACK TO SAVEPOINT wipe");
        // Each refusal aborts its statement; savepoints keep the fixture usable.
        await role(db, "authenticated");
        for (
          const sql of [
            `SELECT public.reserve_own_sync_blob_upload('${
              key("settled")
            }','${USER}/workspace/settled/1.blob',0)`,
            `SELECT public.finalize_own_sync_blob_upload('${
              key("settled")
            }',0)`,
            `INSERT INTO public.sync_workspace_files(user_id,sync_id,blob_path,encrypted_data,nonce)
          VALUES ('${USER}','settled','${key("settled")}','opaque','opaque')`,
          ]
        ) {
          await db.exec("SAVEPOINT refusal");
          const error = await assertRejects(() => db.exec(sql));
          assertEquals((error as { code: string }).code, "PT409");
          await db.exec("ROLLBACK TO SAVEPOINT refusal");
        }
      },
    );
    for (const cutoff of ["put_horizon", "signed_until"]) {
      for (const seconds of [1, 0, -1]) {
        await step(
          `${cutoff} plus one day relative to lease start (offset: ${seconds}s)`,
          async () => {
            await seed(db, "early");
            await db.exec(
              `UPDATE public.sync_blob_upload_reservations SET ${cutoff}=now()-INTERVAL '1 day'+INTERVAL '${seconds} seconds'`,
            );
            const [job] = await claim(db);
            assertEquals(await record(db, "early", job.lease), true);
            if (seconds < 0) {
              assertEquals(await jobs(db), []);
              return;
            }
            await db.exec("RESET ROLE");
            assertEquals(
              (await db.query(
                `SELECT attempt_count,last_error,lease,lease_until,
            next_attempt=now()+INTERVAL '15 minutes' AS rescheduled FROM public.sync_blob_cleanup_jobs`,
              )).rows,
              [{
                attempt_count: 1,
                last_error: null,
                lease: null,
                lease_until: null,
                rescheduled: true,
              }],
            );
          },
        );
      }
    }
    await step(
      "success with lease one hour after horizon keeps the job and reschedules",
      async () => {
        await seed(db, "in-flight");
        await db.exec(
          `UPDATE public.sync_blob_upload_reservations
          SET put_horizon=now()-INTERVAL '1 hour',signed_until=now()-INTERVAL '1 hour'`,
        );
        const [job] = await claim(db);
        assertEquals(await record(db, "in-flight", job.lease), true);
        await db.exec("RESET ROLE");
        assertEquals(
          (await db.query(
            `SELECT attempt_count,last_error,lease,lease_until,
            next_attempt=now()+INTERVAL '15 minutes' AS rescheduled FROM public.sync_blob_cleanup_jobs`,
          )).rows,
          [{
            attempt_count: 1,
            last_error: null,
            lease: null,
            lease_until: null,
            rescheduled: true,
          }],
        );
      },
    );
    await step(
      "receipt after horizon plus one day cannot settle a lease begun before it",
      async () => {
        await seed(db, "crossed");
        await db.exec(
          `UPDATE public.sync_blob_upload_reservations SET put_horizon=now()-INTERVAL '1 day'-INTERVAL '30 seconds';
        UPDATE public.sync_blob_cleanup_jobs SET lease='${STALE}',lease_until=now()+INTERVAL '1 minute'`,
        );
        assertEquals(await record(db, "crossed", STALE), true);
        assertEquals((await jobs(db)).length, 1);
      },
    );
    await step(
      "failed delete retains debt and records the failure",
      async () => {
        await seed(db, "failed");
        const [job] = await claim(db);
        assertEquals(await record(db, "failed", job.lease, false), true);
        const [row] = await jobs(db);
        assertEquals(row.last_error, "storage_delete_failed");
        assertEquals(row.attempt_count, 1);
        assertEquals(await pending(db), 1);
      },
    );
    await step("mismatched and expired leases change nothing", async () => {
      await seed(db, "stale");
      const [job] = await claim(db);
      const before = await jobs(db);
      assertEquals(await record(db, "stale", STALE), false);
      assertEquals(await jobs(db), before);
      await db.exec(
        "UPDATE public.sync_blob_cleanup_jobs SET lease_until=now()-INTERVAL '1 second'",
      );
      const expired = await jobs(db);
      assertEquals(await record(db, "stale", job.lease), false);
      assertEquals(await jobs(db), expired);
    });
    await step(
      "published live reference is never claimed or settled",
      async () => {
        await seed(db, "live", false);
        await publish(db, "live");
        assertEquals(await claim(db), []);
        assertEquals(await record(db, "live", STALE), false);
        assertEquals((await jobs(db)).length, 1);
        assertEquals(
          (await db.query(
            `SELECT claimed_at FROM public.sync_blob_upload_reservations`,
          )).rows,
          [{ claimed_at: null }],
        );
      },
    );
    await step(
      "unclaimed reservation cannot settle even with a matching fixture lease",
      async () => {
        await seed(db, "unclaimed", false);
        await db.exec(
          `UPDATE public.sync_blob_cleanup_jobs SET lease='${STALE}',lease_until=now()+INTERVAL '2 minutes'`,
        );
        assertEquals(await record(db, "unclaimed", STALE), true);
        assertEquals((await jobs(db)).length, 1);
      },
    );
    await step(
      "batch receipt counts settlement once and rejects a replay",
      async () => {
        await seed(db, "batch");
        const claimed = await claim(db);
        const batch = () =>
          db.query<{ recorded: number }>(
            "SELECT public.record_sync_blob_cleanup_attempts($1::JSONB,TRUE) AS recorded",
            [JSON.stringify(claimed)],
          );
        assertEquals((await batch()).rows, [{ recorded: 1 }]);
        assertEquals((await batch()).rows, [{ recorded: 0 }]);
        assertEquals(await jobs(db), []);
      },
    );
    await step(
      "service-only function permissions and role guard remain intact",
      async () => {
        for (const name of ["anon", "authenticated", "service_role"]) {
          assertEquals(
            (await db.query<{ allowed: boolean }>(
              "SELECT has_function_privilege($1,'public.record_sync_blob_cleanup_attempt(uuid,text,uuid,boolean)','EXECUTE') AS allowed",
              [name],
            )).rows,
            [{ allowed: name === "service_role" }],
          );
        }
        // As owner, bypass the ACL to exercise the in-function role check too.
        await db.exec(
          "SET request.jwt.claim.role='authenticated'; SAVEPOINT denied",
        );
        const error = await assertRejects(() =>
          db.query(
            "SELECT public.record_sync_blob_cleanup_attempt($1,$2,$3,TRUE)",
            [USER, key("denied"), STALE],
          )
        );
        assertEquals((error as { code: string }).code, "42501");
        await db.exec("ROLLBACK TO SAVEPOINT denied");
      },
    );
  } finally {
    await db.close();
  }
});

Deno.test("backlog settlement deletes only proven successes and is safe to repeat", async () => {
  const db = await createPGliteMigrationDatabase(PLATFORM);
  try {
    await applyPGliteMigrationChain(db);
    // Synthetic historical rows include inconsistent claimed+live metadata.
    // Triggers are bypassed only while creating that defensive-check fixture.
    await db.exec(`INSERT INTO auth.users(id) VALUES ('${USER}');`);
    const names = [
      "qualifies",
      "published-claimed",
      "near",
      "equal",
      "past",
      "signed-near",
      "signed-equal",
      "signed-past",
      "failed",
      "never",
      "live",
      "attachment-live",
      "held",
      "future",
      "signed",
      "missing-time",
    ];
    for (const name of names) await seed(db, name, name !== "held");
    await db.exec(
      `UPDATE public.sync_blob_cleanup_jobs SET attempt_count=1,last_attempt=now();
      UPDATE public.sync_blob_cleanup_jobs SET last_error='storage_delete_failed' WHERE storage_key='${
        key("failed")
      }';
      UPDATE public.sync_blob_cleanup_jobs SET attempt_count=0 WHERE storage_key='${
        key("never")
      }';
      UPDATE public.sync_blob_cleanup_jobs SET last_attempt=NULL WHERE storage_key='${
        key("missing-time")
      }';
      UPDATE public.sync_blob_upload_reservations SET put_horizon=now()+INTERVAL '1 hour' WHERE storage_key='${
        key("future")
      }';
      UPDATE public.sync_blob_upload_reservations SET signed_until=now()+INTERVAL '1 hour' WHERE storage_key='${
        key("signed")
      }';
      UPDATE public.sync_blob_upload_reservations SET published_at=now() WHERE storage_key IN ('${
        key("held")
      }','${key("published-claimed")}');
      SET session_replication_role=replica;
      INSERT INTO public.sync_workspace_files(user_id,sync_id,blob_path,encrypted_data,nonce,change_seq)
        VALUES ('${USER}','live','${key("live")}','opaque','opaque',1);
      INSERT INTO public.sync_attachments(user_id,sync_id,message_sync_id,storage_path,encrypted_metadata,nonce)
        VALUES ('${USER}','attachment-live','message','${
        key("attachment-live")
      }','opaque','opaque');
      SET session_replication_role=origin;`,
    );
    for (const cutoff of ["put_horizon", "signed_until"]) {
      for (
        const [suffix, seconds] of [["near", -1], ["equal", 0], [
          "past",
          1,
        ]] as const
      ) {
        const name = cutoff === "signed_until" ? `signed-${suffix}` : suffix;
        await db.query(
          `UPDATE public.sync_blob_upload_reservations
          SET ${cutoff}=now()-INTERVAL '1 day'-INTERVAL '1 hour'
          WHERE storage_key=$1`,
          [key(name)],
        );
        await db.query(
          `UPDATE public.sync_blob_cleanup_jobs
          SET last_attempt=(SELECT ${cutoff}+INTERVAL '1 day'+INTERVAL '2 minutes'
            +INTERVAL '${seconds} seconds' FROM public.sync_blob_upload_reservations
            WHERE storage_key=$1) WHERE storage_key=$1`,
          [key(name)],
        );
      }
    }
    const reservations = (await db.query(
      "SELECT * FROM public.sync_blob_upload_reservations ORDER BY storage_key",
    )).rows;
    const references =
      (await db.query("SELECT * FROM public.sync_workspace_files")).rows;
    const survivors = (await jobs(db)).filter((row) =>
      ![
        key("qualifies"),
        key("published-claimed"),
        key("past"),
        key("signed-past"),
      ].includes(
        String(row.storage_key),
      )
    );
    // Absence is intentional for the red run: assert behavior, not file presence.
    let sql: string | undefined;
    try {
      sql = await Deno.readTextFile(migration);
    } catch (error) {
      if (!(error instanceof Deno.errors.NotFound)) throw error;
    }
    if (sql !== undefined) await db.exec(sql);
    assertEquals(await jobs(db), survivors);
    if (sql !== undefined) await db.exec(sql);
    assertEquals(await jobs(db), survivors);
    assertEquals(
      (await db.query(
        "SELECT * FROM public.sync_blob_upload_reservations ORDER BY storage_key",
      )).rows,
      reservations,
    );
    assertEquals(
      (await db.query("SELECT * FROM public.sync_workspace_files")).rows,
      references,
    );
    assert(reservations.length === names.length);
  } finally {
    await db.close();
  }
});

Deno.test("bounded recovery preserves unknown debt and settles only historical proof", async () => {
  const db = await createPGliteMigrationDatabase(PLATFORM);
  try {
    await applyPGliteMigrationChain(db);
    await db.exec(`INSERT INTO auth.users(id) VALUES ('${USER}');
      INSERT INTO public.sync_blob_upload_reservations
        (user_id,storage_key,logical_key,signed_until,put_horizon,claimed_at)
      SELECT '${USER}','${USER}/workspace/'||kind||i||'/1.blob',
        '${USER}/workspace/'||kind||i||'/1.blob',
        now()-INTERVAL '2 days',now()-INTERVAL '2 days',now()
      FROM generate_series(1,1001) AS i CROSS JOIN (VALUES ('proven'),('unknown')) kinds(kind);
      INSERT INTO public.sync_blob_cleanup_jobs
        (user_id,storage_key,next_attempt,attempt_count,last_attempt)
      SELECT user_id,storage_key,now(),1,now() FROM public.sync_blob_upload_reservations
      WHERE storage_key LIKE '%/proven%';`);
    for (
      const name of ["failed", "early", "equal", "active", "live", "unclaimed"]
    ) {
      await seed(db, name, name !== "unclaimed");
    }
    await db.exec(
      `UPDATE public.sync_blob_cleanup_jobs SET attempt_count=1,last_attempt=now()
      WHERE storage_key NOT LIKE '%/proven%';
      UPDATE public.sync_blob_cleanup_jobs SET last_error='storage_delete_failed'
        WHERE storage_key='${key("failed")}';
      UPDATE public.sync_blob_cleanup_jobs SET lease='${STALE}',lease_until=now()+INTERVAL '1 minute'
        WHERE storage_key='${key("active")}';
      UPDATE public.sync_blob_upload_reservations
        SET signed_until=now()-INTERVAL '1 day' WHERE storage_key='${
        key("early")
      }';
      UPDATE public.sync_blob_cleanup_jobs SET last_attempt=(SELECT put_horizon+INTERVAL '1 day'+INTERVAL '2 minutes'
        FROM public.sync_blob_upload_reservations WHERE storage_key='${
        key("equal")
      }')
        WHERE storage_key='${key("equal")}';
      SET session_replication_role=replica;
      INSERT INTO public.sync_workspace_files(user_id,sync_id,blob_path,encrypted_data,nonce,change_seq)
        VALUES ('${USER}','live','${key("live")}','opaque','opaque',1);
      SET session_replication_role=origin;`,
    );
    // Owner-only dispatch uses its existing schedule and works without a URL.
    await db.exec("BEGIN");
    for (const expected of [1000, 1001, 1001]) {
      assertEquals(
        (await db.query("SELECT public.dispatch_sync_blob_cleanup() AS status"))
          .rows,
        [{ status: "unconfigured" }],
      );
      assertEquals(
        (await db.query(`SELECT count(*)::int AS settled
        FROM public.sync_blob_upload_reservations WHERE settled_at IS NOT NULL`))
          .rows,
        [{ settled: expected }],
      );
      assertEquals(
        (await db.query(`SELECT count(*)::int AS requeued
        FROM public.sync_blob_cleanup_jobs WHERE storage_key LIKE '%/unknown%'`))
          .rows,
        [{ requeued: expected }],
      );
    }
    assertEquals(
      (await db.query(`SELECT count(*)::int AS outstanding
      FROM public.sync_blob_upload_reservations WHERE settled_at IS NULL`))
        .rows,
      [{ outstanding: 1007 }],
    );
    await db.exec("SAVEPOINT constraint_check");
    const error = await assertRejects(() =>
      db.exec(`UPDATE public.sync_blob_upload_reservations
      SET claimed_at=NULL WHERE settled_at IS NOT NULL`)
    );
    assertEquals((error as { code: string }).code, "23514");
    await db.exec("ROLLBACK TO SAVEPOINT constraint_check; COMMIT");
    for (const name of ["anon", "authenticated", "service_role"]) {
      assertEquals(
        (await db.query(
          "SELECT has_function_privilege($1,'private.reconcile_sync_blob_settlements()','EXECUTE') AS allowed",
          [name],
        )).rows,
        [{ allowed: false }],
      );
    }
  } finally {
    await db.close();
  }
});
