// SPDX-License-Identifier: MIT
import { PGlite } from "@electric-sql/pglite";
import { assert, assertEquals, assertMatch } from "@std/assert";

const migrationUrl = new URL(
  "../../migrations/20260722160000_app_logs_retention.sql",
  import.meta.url,
);

async function migrationSql(): Promise<string> {
  return await Deno.readTextFile(migrationUrl);
}

function retentionCommand(sql: string): string {
  const match = sql.match(/\$retention\$([\s\S]+?)\$retention\$/);
  if (!match) throw new Error("retention command is missing");
  return match[1];
}

Deno.test("app log retention installs one stable nightly pg_cron job", async () => {
  const sql = await migrationSql();

  assert(sql.includes("CREATE EXTENSION IF NOT EXISTS pg_cron"));
  assertMatch(
    sql,
    /cron\.schedule\(\s*'unboundchat-app-logs-retention-v1',\s*'17 3 \* \* \*'/,
  );
  assert(sql.includes("CREATE INDEX IF NOT EXISTS idx_app_logs_created_at"));
});

Deno.test("app log retention deletes only rows strictly older than 30 days", async () => {
  const db = new PGlite();
  await db.waitReady;
  try {
    await db.exec(`
      CREATE TABLE public.app_logs (
        id INTEGER GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
        created_at TIMESTAMPTZ NOT NULL
      );
      INSERT INTO public.app_logs(created_at) VALUES
        (pg_catalog.now() - INTERVAL '31 days'),
        (pg_catalog.now() - INTERVAL '29 days');
    `);

    const command = retentionCommand(await migrationSql());
    await db.exec(command);
    await db.exec(command);

    const result = await db.query<{ age_days: number }>(`
      SELECT EXTRACT(DAY FROM pg_catalog.now() - created_at)::INTEGER AS age_days
      FROM public.app_logs
      ORDER BY created_at
    `);
    assertEquals(result.rows, [{ age_days: 29 }]);
  } finally {
    await db.close();
  }
});
