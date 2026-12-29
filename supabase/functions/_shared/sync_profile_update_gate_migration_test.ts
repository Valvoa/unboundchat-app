// SPDX-License-Identifier: MIT
import { assert, assertEquals } from "@std/assert";

const migrationUrl = new URL(
  "../../migrations/20260724120000_fix_sync_profile_update_subscription_gate.sql",
  import.meta.url,
);

function normalizeSql(sql: string): string {
  return sql.replace(/\s+/g, " ").trim();
}

Deno.test("sync profile UPDATE policy requires subscription access", async () => {
  const sql = await Deno.readTextFile(migrationUrl);
  const policy = sql.match(
    /CREATE POLICY "Users can update own sync profile"[\s\S]+?;/,
  );

  assert(policy, "sync profile UPDATE policy is missing");
  assertEquals(
    normalizeSql(policy[0]),
    normalizeSql(`
      CREATE POLICY "Users can update own sync profile"
        ON public.user_sync_profiles FOR UPDATE TO authenticated
        USING (
          id = (SELECT auth.uid())
          AND public.is_current_sync_session_generation((SELECT auth.uid()))
          AND public.can_user_sync((SELECT auth.uid()))
        )
        WITH CHECK (
          id = (SELECT auth.uid())
          AND public.is_current_sync_session_generation((SELECT auth.uid()))
          AND public.can_user_sync((SELECT auth.uid()))
        );
    `),
  );
});

Deno.test("sync profile gate migration replaces only the UPDATE policy", async () => {
  const sql = await Deno.readTextFile(migrationUrl);

  assert(
    sql.includes(
      'DROP POLICY IF EXISTS "Users can update own sync profile"\n' +
        "  ON public.user_sync_profiles;",
    ),
  );
  for (
    const unchangedPolicy of [
      "Users can view own sync profile",
      "Users can insert own sync profile",
      "Users can delete own sync profile",
    ]
  ) {
    assert(
      !sql.includes(`CREATE POLICY "${unchangedPolicy}"`),
      `${unchangedPolicy} must not be recreated`,
    );
  }
});
