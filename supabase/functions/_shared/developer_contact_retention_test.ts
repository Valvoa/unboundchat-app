// SPDX-License-Identifier: MIT
import { assert, assertEquals, assertRejects } from "@std/assert";
import type { PGlite } from "@electric-sql/pglite";
import {
  applyPGliteMigrationChain,
  createPGliteMigrationDatabase,
} from "./pglite_migration_test_helper.ts";

async function database(): Promise<PGlite> {
  // Share only the hosted-platform shim. All owning tables and routines come
  // from the actual complete migration chain, including the retention source.
  const source = await Deno.readTextFile(
    new URL("./audit_cloud_admission_test.ts", import.meta.url),
  );
  const platform = source.match(/const PLATFORM = `([\s\S]*?)`;/)?.[1];
  if (!platform) throw new Error("platform shim missing");
  const db = await createPGliteMigrationDatabase(platform);
  try {
    await applyPGliteMigrationChain(db);
    return db;
  } catch (error) {
    await db.close();
    throw error;
  }
}

async function service(db: PGlite, sql: string) {
  await db.exec("SET ROLE service_role");
  try {
    return await db.query(sql);
  } finally {
    await db.exec("RESET ROLE");
  }
}

const seed = `INSERT INTO public.developer_contacts
  (created_at,device_id,user_id,session_id,app_version,platform,os_version,
   locale,reason,user_note,provider,model_id,conversation_local_id,
   message_local_id,message_role,message_status,content_excerpt,image_url,logs,metadata)
  SELECT now()-interval '366 days','device','11111111-1111-4111-8111-111111111111',
    'session','version','platform','os','locale','private reason','private note',
    'provider','model',1,2,'user','complete','private excerpt','private URL',
    'private logs','{"private":"metadata"}' FROM generate_series(1,501)`;

Deno.test("full-chain contact expiry redacts every personal field in bounded idempotent batches", async () => {
  const db = await database();
  try {
    await db.exec(seed);
    assertEquals(
      (await service(
        db,
        "SELECT public.purge_developer_contact_content() AS count",
      )).rows,
      [{ count: 500 }],
    );
    assertEquals(
      (await db.query(
        `SELECT count(*)::int AS count FROM public.developer_contacts
      WHERE content_purged_at IS NOT NULL AND reason='expired' AND
      device_id IS NULL AND user_id IS NULL AND session_id IS NULL AND
      app_version IS NULL AND platform IS NULL AND os_version IS NULL AND locale IS NULL AND
      user_note IS NULL AND provider IS NULL AND model_id IS NULL AND
      conversation_local_id IS NULL AND message_local_id IS NULL AND
      message_role IS NULL AND message_status IS NULL AND content_excerpt IS NULL AND
      image_url IS NULL AND logs IS NULL AND metadata IS NULL AND
      created_at <= now()-interval '365 days'`,
      )).rows,
      [{ count: 500 }],
    );
    assertEquals(
      (await service(
        db,
        "SELECT public.purge_developer_contact_content() AS count",
      )).rows,
      [{ count: 1 }],
    );
    assertEquals(
      (await service(
        db,
        "SELECT public.purge_developer_contact_content() AS count",
      )).rows,
      [{ count: 0 }],
    );
  } finally {
    await db.close();
  }
});

Deno.test("contact closure and purpose holds have fixed expiry without resetting original retention", async () => {
  const db = await database();
  try {
    await db.exec(
      `INSERT INTO public.developer_contacts(id,created_at,reason,user_note)
      VALUES ('11111111-1111-4111-8111-111111111111',now()-interval '366 days','bug','held'),
      ('22222222-2222-4222-8222-222222222222',now()-interval '60 days','bug','closed'),
      ('33333333-3333-4333-8333-333333333333',now()-interval '364 days','bug','fresh');
      UPDATE public.developer_contacts SET closed_at=now()-interval '31 days'
        WHERE id='22222222-2222-4222-8222-222222222222';`,
    );
    await service(
      db,
      `SELECT public.set_developer_contact_hold('11111111-1111-4111-8111-111111111111','support',now()+interval '90 days')`,
    );
    assertEquals(
      (await service(
        db,
        "SELECT public.purge_developer_contact_content() AS count",
      )).rows,
      [{ count: 1 }],
    );
    assertEquals(
      (await db.query(
        `SELECT user_note FROM public.developer_contacts WHERE id='11111111-1111-4111-8111-111111111111'`,
      )).rows,
      [{ user_note: "held" }],
    );
    for (
      const [purpose, until] of [["other", "now()+interval '1 day'"], [
        "legal",
        "now()+interval '91 days'",
      ], ["security", "now()-interval '1 second'"]]
    ) {
      const error = await assertRejects(() =>
        service(
          db,
          `SELECT public.set_developer_contact_hold('11111111-1111-4111-8111-111111111111','${purpose}',${until})`,
        )
      );
      assert(error instanceof Error);
      assertEquals(Reflect.get(error, "code"), "22023");
    }
    await service(
      db,
      `SELECT public.set_developer_contact_hold('11111111-1111-4111-8111-111111111111',NULL,NULL)`,
    );
    assertEquals(
      (await service(
        db,
        "SELECT public.purge_developer_contact_content() AS count",
      )).rows,
      [{ count: 1 }],
    );
    const expired = await assertRejects(() =>
      service(
        db,
        `SELECT public.set_developer_contact_hold('11111111-1111-4111-8111-111111111111','legal',now()+interval '1 day')`,
      )
    );
    assert(expired instanceof Error);
    assertEquals(Reflect.get(expired, "code"), "55000");
    await service(
      db,
      `SELECT public.close_developer_contact('33333333-3333-4333-8333-333333333333')`,
    );
    const first = (await db.query(
      `SELECT closed_at FROM public.developer_contacts WHERE id='33333333-3333-4333-8333-333333333333'`,
    )).rows;
    await service(
      db,
      `SELECT public.close_developer_contact('33333333-3333-4333-8333-333333333333')`,
    );
    assertEquals(
      (await db.query(
        `SELECT closed_at FROM public.developer_contacts WHERE id='33333333-3333-4333-8333-333333333333'`,
      )).rows,
      first,
    );
  } finally {
    await db.close();
  }
});

Deno.test("contact retention denies clients and starts with no scheduled job", async () => {
  const db = await database();
  try {
    const signatures = [
      "public.purge_developer_contact_content(integer)",
      "public.close_developer_contact(uuid)",
      "public.set_developer_contact_hold(uuid,text,timestamp with time zone)",
      "public.configure_developer_contact_retention(boolean)",
    ];
    for (const signature of signatures) {
      for (const role of ["anon", "authenticated", "service_role"]) {
        assertEquals(
          (await db.query(
            "SELECT has_function_privilege($1,$2,'EXECUTE') AS allowed",
            [role, signature],
          )).rows,
          [{ allowed: role === "service_role" }],
        );
      }
    }
    for (const limit of [0, 501]) {
      const error = await assertRejects(() =>
        service(db, `SELECT public.purge_developer_contact_content(${limit})`)
      );
      assert(error instanceof Error);
      assertEquals(Reflect.get(error, "code"), "22023");
    }
    assertEquals(
      (await db.query(
        "SELECT count(*)::int AS count FROM cron.job WHERE jobname='unboundchat-developer-contact-retention-v1'",
      )).rows,
      [{ count: 0 }],
    );
    assertEquals(
      (await service(
        db,
        "SELECT public.configure_developer_contact_retention(FALSE) AS enabled",
      )).rows,
      [{ enabled: false }],
    );
    await service(
      db,
      "SELECT public.configure_developer_contact_retention(TRUE)",
    );
    assertEquals(
      (await db.query(
        "SELECT schedule,command FROM cron.job WHERE jobname='unboundchat-developer-contact-retention-v1'",
      )).rows,
      [{
        schedule: "0 * * * *",
        command: "SELECT public.purge_developer_contact_content(500);",
      }],
    );
    await service(
      db,
      "SELECT public.configure_developer_contact_retention(FALSE)",
    );
    assertEquals(
      (await db.query(
        "SELECT count(*)::int AS count FROM cron.job WHERE jobname='unboundchat-developer-contact-retention-v1'",
      )).rows,
      [{ count: 0 }],
    );
    for (const role of ["anon", "authenticated"]) {
      await db.exec(`SET ROLE ${role}`);
      try {
        for (
          const sql of [
            "SELECT public.purge_developer_contact_content()",
            "SELECT public.configure_developer_contact_retention(TRUE)",
            "UPDATE public.developer_contacts SET hold_until=now()+interval '100 years'",
            "SELECT * FROM public.developer_contacts",
          ]
        ) {
          const error = await assertRejects(() => db.exec(sql));
          assert(error instanceof Error);
          assertEquals(Reflect.get(error, "code"), "42501");
        }
      } finally {
        await db.exec("RESET ROLE");
      }
    }
    // Existing anonymous bounded ingestion remains available after expansion.
    await db.exec("SET ROLE anon");
    assertEquals(
      (await db.query(
        "SELECT public.record_developer_contact('bug','note') AS result",
      )).rows,
      [{ result: "recorded" }],
    );
    await db.exec("RESET ROLE");
  } finally {
    await db.close();
  }
});

Deno.test("contact hold shape rejects partial and unbounded purpose metadata", async () => {
  const db = await database();
  try {
    await db.exec(
      "INSERT INTO public.developer_contacts(reason,user_note) VALUES ('bug','note')",
    );
    for (
      const fields of [
        "hold_set_at=now(),hold_until=now()+interval '1 day'",
        "hold_purpose='support',hold_set_at=now()",
        "hold_purpose='support',hold_set_at=now(),hold_until=now()+interval '91 days'",
        "hold_purpose='unbounded',hold_set_at=now(),hold_until=now()+interval '1 day'",
        "hold_purpose='support',hold_set_at=now(),hold_until=now()+interval '1 day',content_purged_at=now()",
      ]
    ) {
      const error = await assertRejects(() =>
        db.exec(`UPDATE public.developer_contacts SET ${fields}`)
      );
      assert(error instanceof Error);
      assertEquals(Reflect.get(error, "code"), "23514");
    }
    const created =
      (await db.query("SELECT created_at FROM public.developer_contacts")).rows;
    const id = (await db.query<{ id: string }>(
      "SELECT id FROM public.developer_contacts",
    )).rows[0].id;
    for (const purpose of ["support", "security", "legal"]) {
      await service(
        db,
        `SELECT public.set_developer_contact_hold('${id}','${purpose}',now()+interval '90 days')`,
      );
      assertEquals(
        (await db.query("SELECT created_at FROM public.developer_contacts"))
          .rows,
        created,
      );
    }
  } finally {
    await db.close();
  }
});
