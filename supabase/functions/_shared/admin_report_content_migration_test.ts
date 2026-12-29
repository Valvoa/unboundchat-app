// SPDX-License-Identifier: MIT
import { assert, assertEquals, assertRejects } from "@std/assert";
import { createAdminFixture, adminMigrations, rpc } from "./admin_console_fixture.ts";

const id = (n: number) => `00000000-0000-4000-8000-${String(n).padStart(12, "0")}`;

Deno.test("report reveal audits once and expiry removes only content", async () => {
  const db = await createAdminFixture();
  try {
    // The shared fixture mirrors columns, so install the existing production
    // constraints before testing the migration that extends them.
    await db.exec(`
      ALTER TABLE public.admin_operation_events
        ADD CONSTRAINT admin_operation_events_action_check
          CHECK (action IN ('promo.grant', 'promo.revoke', 'user.delete')),
        ADD CONSTRAINT admin_operation_events_target_shape CHECK (
          (action IN ('promo.grant', 'promo.revoke') AND target_user_id IS NULL
            AND target_ref IS NOT NULL AND target_ref ~ '^[0-9a-f]{64}$')
          OR (action = 'user.delete' AND target_user_id IS NOT NULL AND target_ref IS NULL));
      INSERT INTO auth.users(id,email) VALUES ('${id(1)}','admin@example.com');
    `);
    const migration = await Deno.readTextFile(
      new URL("20260924111100_admin_report_content_retention.sql", adminMigrations),
    );
    assert(migration.includes("SELECT cron.schedule("));
    await db.exec(migration.replace(
      /-- The repository already schedules daily maintenance with pg_cron\.[\s\S]*?\nCOMMIT;/,
      "COMMIT;",
    ));
    await db.exec(`
      INSERT INTO public.ai_content_reports
        (id,created_at,reason,content_excerpt,user_note,image_url,metadata)
      VALUES
        ('${id(2)}',now() - interval '91 days','bad','old','note','https://example.com/old', '{"keep":true}'),
        ('${id(3)}',now() - interval '10 days','bad','fresh','note','https://example.com/new', '{"keep":true}');
    `);
    const revealed = await rpc<Record<string, unknown>>(db,
      "SELECT public.admin_reveal_report_content($1,$2) AS value",
      [id(3), "admin@example.com"]);
    assertEquals(revealed.content_excerpt, "fresh");
    assertEquals(revealed.user_note, "note");
    assertEquals(revealed.image_url, "https://example.com/new");
    assertEquals(revealed.content_removed, false);
    const old = await rpc<Record<string, unknown>>(db,
      "SELECT public.admin_reveal_report_content($1,$2) AS value",
      [id(2), "admin@example.com"]);
    assertEquals(old.content_removed, true);
    assertEquals(old.content_excerpt, null);
    const audits = await db.query<{ action: string; target_ref: string; actor_user_id: string; actor_email: string }>(
      "SELECT action,target_ref,actor_user_id,metadata->>'actor_email' AS actor_email FROM public.admin_operation_events ORDER BY created_at",
    );
    assertEquals(audits.rows.length, 2);
    assertEquals(audits.rows.map((r) => r.target_ref).sort(), [id(2), id(3)]);
    assertEquals(audits.rows[0].actor_user_id, id(1));
    assertEquals(audits.rows[0].actor_email, "admin@example.com");
    assertEquals(await rpc<number>(db,
      "SELECT public.purge_ai_report_content() AS value"), 1);
    assertEquals(await rpc<number>(db,
      "SELECT public.purge_ai_report_content() AS value"), 0);
    const reports = await db.query<{ id: string; reason: string; content_excerpt: string | null; user_note: string | null; image_url: string | null; metadata: unknown; content_purged_at: string | null }>(
      "SELECT id,reason,content_excerpt,user_note,image_url,metadata,content_purged_at FROM public.ai_content_reports ORDER BY id",
    );
    assertEquals(reports.rows[0].content_excerpt, null);
    assertEquals(reports.rows[0].user_note, null);
    assertEquals(reports.rows[0].image_url, null);
    assert(reports.rows[0].content_purged_at !== null);
    assertEquals(reports.rows[0].reason, "bad");
    assertEquals(reports.rows[0].metadata, { keep: true });
    assertEquals(reports.rows[1].content_excerpt, "fresh");
    const grants = await db.query<{ grantee: string; privilege_type: string }>(`
      SELECT grantee, privilege_type FROM information_schema.role_routine_grants
      WHERE routine_name IN ('admin_reveal_report_content','purge_ai_report_content')
        AND grantee IN ('anon','authenticated','service_role')
      ORDER BY grantee
    `);
    assertEquals(grants.rows.every((row) =>
      row.grantee === "service_role" && row.privilege_type === "EXECUTE"), true);
    assertEquals(grants.rows.length, 2);
    await assertRejects(() => db.query(
      "SELECT public.purge_ai_report_content(interval '1 day')"));
  } finally {
    await db.close();
  }
});
