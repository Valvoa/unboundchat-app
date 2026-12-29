// SPDX-License-Identifier: MIT
import { PGlite } from "@electric-sql/pglite";
import { assertEquals, assertRejects, assertStringIncludes } from "@std/assert";

const migrationUrl = new URL(
  "../../migrations/20261101120000_account_deletion_scheduler.sql",
  import.meta.url,
);

Deno.test("scheduler production route reuses the saga and restricted due selector", async () => {
  const source = await Deno.readTextFile(
    new URL("./index.ts", import.meta.url),
  );
  assertStringIncludes(source, "createDeletionSchedulerHandler({");
  assertStringIncludes(source, '"list_due_account_deletions"');
  assertStringIncludes(source, '"ACCOUNT_DELETION_SCHEDULER_SECRET"');
  assertStringIncludes(source, '"/delete-user/advance-due"');
  assertStringIncludes(source, "saga: sagaDependencies");
});

Deno.test("scheduler SQL bounds due receipts, isolates credentials and records async delivery", async () => {
  const db = new PGlite();
  try {
    await db.exec(`
      CREATE ROLE anon; CREATE ROLE authenticated; CREATE ROLE service_role;
      CREATE TABLE public.account_deletion_receipts (
        operation_id uuid PRIMARY KEY, status text, quiesce_until timestamptz,
        lease_token uuid, lease_expires_at timestamptz, updated_at timestamptz
      );
      CREATE FUNCTION public.require_account_deletion_service_role() RETURNS void
        LANGUAGE plpgsql AS $$ BEGIN
        IF current_setting('request.jwt.claim.role', true) IS DISTINCT FROM 'service_role'
        THEN RAISE EXCEPTION 'service_role_required'; END IF; END $$;
      CREATE SCHEMA cron;
      CREATE TABLE cron.job (jobname text UNIQUE, schedule text, command text);
      CREATE FUNCTION cron.unschedule(text) RETURNS boolean LANGUAGE sql AS $$
        DELETE FROM cron.job WHERE jobname=$1 RETURNING true $$;
      CREATE FUNCTION cron.schedule(text,text,text) RETURNS bigint LANGUAGE plpgsql AS $$
        BEGIN INSERT INTO cron.job VALUES ($1,$2,$3); RETURN 1; END $$;
      CREATE SCHEMA net;
      CREATE TABLE net.posts (id bigserial, url text, headers jsonb, body jsonb, timeout integer);
      CREATE FUNCTION net.http_post(url text, headers jsonb, body jsonb, timeout_milliseconds integer)
        RETURNS bigint LANGUAGE sql AS $$
        INSERT INTO net.posts(url,headers,body,timeout) VALUES ($1,$2,$3,$4) RETURNING id $$;
    `);
    const sql = (await Deno.readTextFile(migrationUrl))
      .replace("CREATE EXTENSION IF NOT EXISTS pg_cron;", "")
      .replace("CREATE EXTENSION IF NOT EXISTS pg_net;", "");
    await db.exec(sql);
    await db.exec(sql);
    assertEquals(
      (await db.query("SELECT jobname,schedule FROM cron.job")).rows,
      [{ jobname: "unboundchat-account-deletion-v1", schedule: "*/5 * * * *" }],
    );
    for (const role of ["anon", "authenticated", "service_role"]) {
      for (
        const object of [
          "public.dispatch_account_deletion_scheduler()",
          "public.list_due_account_deletions()",
        ]
      ) {
        const result = await db.query<{ allowed: boolean }>(
          "SELECT has_function_privilege($1,$2,'EXECUTE') AS allowed",
          [role, object],
        );
        assertEquals(
          result.rows[0].allowed,
          role === "service_role" && object.includes("list_due"),
        );
      }
      assertEquals(
        (await db.query<{ allowed: boolean }>(
          "SELECT has_table_privilege($1,'private.account_deletion_scheduler_configuration','SELECT') AS allowed",
          [role],
        )).rows[0].allowed,
        false,
      );
    }
    await db.exec(`
      INSERT INTO public.account_deletion_receipts
      SELECT ('00000000-0000-4000-8000-'||lpad(n::text,12,'0'))::uuid,
        CASE WHEN n=9 THEN 'completed' ELSE 'quiescing' END,
        now()+CASE WHEN n=10 THEN interval '1 hour' ELSE interval '-1 hour' END,
        CASE WHEN n IN (7,8) THEN '11111111-1111-4111-8111-111111111111'::uuid END,
        CASE WHEN n=7 THEN now()+interval '1 hour' WHEN n=8 THEN now()-interval '1 second' END,
        now()-interval '1 minute' * (11-n)
      FROM generate_series(1,10) n;
    `);
    await assertRejects(() =>
      db.query("SELECT * FROM public.list_due_account_deletions()")
    );
    await db.exec("SET request.jwt.claim.role='service_role'");
    const due = () =>
      db.query<{ operation_id: string }>(
        "SELECT operation_id FROM public.list_due_account_deletions()",
      );
    assertEquals((await due()).rows.map((r) => r.operation_id.slice(-2)), [
      "01",
      "02",
      "03",
      "04",
      "05",
    ]);
    await db.exec(
      "UPDATE public.account_deletion_receipts SET updated_at=now() WHERE operation_id::text LIKE '%01'",
    );
    assertEquals((await due()).rows.map((r) => r.operation_id.slice(-2)), [
      "02",
      "03",
      "04",
      "05",
      "06",
    ]);
    await db.exec(
      "UPDATE public.account_deletion_receipts SET status='completed' WHERE operation_id::text NOT LIKE '%08' AND operation_id::text NOT LIKE '%07' AND operation_id::text NOT LIKE '%10'",
    );
    assertEquals((await due()).rows.map((r) => r.operation_id.slice(-2)), [
      "08",
    ]);

    const dispatch = async () =>
      (await db.query<{ code: string }>(
        "SELECT public.dispatch_account_deletion_scheduler() AS code",
      )).rows[0].code;
    assertEquals(await dispatch(), "unconfigured");
    await db.exec(
      "UPDATE private.account_deletion_scheduler_configuration SET worker_url='https://project.invalid/functions/v1/delete-user/advance-due'",
    );
    assertEquals(await dispatch(), "missing_authorization");
    await db.exec(
      `CREATE SCHEMA vault; CREATE TABLE vault.decrypted_secrets(name text,decrypted_secret text)`,
    );
    assertEquals(await dispatch(), "missing_authorization");
    await db.query(
      "INSERT INTO vault.decrypted_secrets VALUES ('account_deletion_scheduler_secret',$1)",
      ["synthetic-scheduler-secret-at-least-32-bytes"],
    );
    assertEquals(await dispatch(), "dispatched");
    const posts = await db.query<
      { body: unknown; timeout: number; authorized: boolean }
    >(
      `SELECT body,timeout,headers->>'Authorization'=$1 AS authorized FROM net.posts`,
      ["Bearer synthetic-scheduler-secret-at-least-32-bytes"],
    );
    assertEquals(posts.rows, [{ body: {}, timeout: 120000, authorized: true }]);
    assertEquals(
      (await db.query(
        "SELECT last_request_id::text AS id,last_status FROM private.account_deletion_scheduler_configuration",
      )).rows,
      [{ id: "1", last_status: "dispatched" }],
    );
    await db.exec(
      "UPDATE private.account_deletion_scheduler_configuration SET worker_url='http://project.invalid/functions/v1/delete-user/advance-due'",
    );
    assertEquals(await dispatch(), "invalid_url");
    await db.exec(
      "UPDATE private.account_deletion_scheduler_configuration SET worker_url='https://project.invalid/functions/v1/delete-user/advance-due'; UPDATE vault.decrypted_secrets SET decrypted_secret='short'",
    );
    assertEquals(await dispatch(), "missing_authorization");
    await db.exec(
      "UPDATE vault.decrypted_secrets SET decrypted_secret=repeat('x',40); DROP FUNCTION net.http_post(text,jsonb,jsonb,integer)",
    );
    assertEquals(await dispatch(), "enqueue_failed");
    assertEquals(
      (await db.query(
        "SELECT last_status FROM private.account_deletion_scheduler_configuration",
      )).rows,
      [{ last_status: "enqueue_failed" }],
    );
  } finally {
    await db.close();
  }
});
