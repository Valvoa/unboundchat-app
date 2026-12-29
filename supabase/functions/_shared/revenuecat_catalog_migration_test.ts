// SPDX-License-Identifier: MIT
import { PGlite } from "@electric-sql/pglite";
import { assertEquals, assertRejects } from "@std/assert";

const migrationUrl = new URL(
  "../../migrations/20260719185000_revenuecat_product_catalog_alignment.sql",
  import.meta.url,
);

async function migratedDatabase(): Promise<PGlite> {
  const db = new PGlite();
  await db.waitReady;
  await db.exec(`
    CREATE ROLE anon;
    CREATE ROLE authenticated;
    CREATE ROLE service_role BYPASSRLS;

    CREATE TABLE public.user_subscriptions (
      id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
      user_id UUID NOT NULL UNIQUE,
      revenuecat_app_user_id TEXT,
      plan_id TEXT NOT NULL DEFAULT 'free',
      is_pro BOOLEAN NOT NULL DEFAULT FALSE,
      status TEXT NOT NULL DEFAULT 'none',
      subscription_started_at TIMESTAMPTZ,
      subscription_expires_at TIMESTAMPTZ,
      auto_renew_enabled BOOLEAN NOT NULL DEFAULT FALSE,
      original_purchase_platform TEXT,
      current_store TEXT,
      billing_source TEXT,
      billing_verified_at TIMESTAMPTZ,
      revenuecat_product_id TEXT,
      revenuecat_entitlement_id TEXT,
      revenuecat_environment TEXT,
      revenuecat_app_id TEXT,
      revenuecat_observed_at_ms BIGINT,
      revenuecat_last_event_id TEXT,
      revenuecat_last_event_at_ms BIGINT,
      updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
    );
    CREATE TABLE public.revenuecat_webhook_events (
      event_id TEXT PRIMARY KEY,
      event_timestamp_ms BIGINT NOT NULL,
      user_id UUID NOT NULL,
      app_id TEXT NOT NULL,
      event_type TEXT NOT NULL,
      outcome TEXT NOT NULL DEFAULT 'received',
      processed_at TIMESTAMPTZ NOT NULL DEFAULT now()
    );
    GRANT USAGE ON SCHEMA public TO anon, authenticated, service_role;
    GRANT ALL ON public.user_subscriptions TO service_role;
    GRANT ALL ON public.revenuecat_webhook_events TO service_role;
  `);
  await db.exec(await Deno.readTextFile(migrationUrl));
  return db;
}

function snapshotSql({
  userId,
  planId,
  productId,
  store,
}: {
  userId: string;
  planId: "pro_monthly" | "pro_yearly";
  productId: string;
  store: string;
}): string {
  return `SELECT public.apply_revenuecat_subscription_snapshot(
    '${userId}',
    '$RCAnonymousID:test',
    '${planId}',
    TRUE,
    'active',
    TIMESTAMPTZ '2026-07-01T00:00:00Z',
    TIMESTAMPTZ '2099-08-01T00:00:00Z',
    TRUE,
    '${store}',
    TIMESTAMPTZ '2026-07-22T00:00:00Z',
    '${productId}',
    'UnboundChat Pro',
    'production',
    NULL,
    1784678400000,
    NULL,
    NULL,
    NULL
  ) AS result`;
}

async function asService<T>(db: PGlite, sql: string): Promise<T> {
  await db.exec("SET ROLE service_role");
  try {
    const result = await db.query<{ result: T }>(sql);
    return result.rows[0].result;
  } finally {
    await db.exec("RESET ROLE");
  }
}

Deno.test("catalog migration accepts every exact live Pro product", async () => {
  const db = await migratedDatabase();
  try {
    const fixtures = [
      {
        userId: "11111111-1111-4111-8111-111111111111",
        planId: "pro_monthly" as const,
        productId: "pro_subscription:monthly-plan",
        store: "play_store",
      },
      {
        userId: "22222222-2222-4222-8222-222222222222",
        planId: "pro_yearly" as const,
        productId: "pro_subscription:yearly-plan",
        store: "play_store",
      },
      {
        userId: "33333333-3333-4333-8333-333333333333",
        planId: "pro_yearly" as const,
        productId: "pro_yearly_web",
        store: "rc_billing",
      },
    ];
    for (const fixture of fixtures) {
      assertEquals(await asService(db, snapshotSql(fixture)), "applied");
    }

    const rows = await db.query<{
      plan_id: string;
      revenuecat_product_id: string;
      current_store: string;
    }>(`
      SELECT plan_id, revenuecat_product_id, current_store
      FROM public.user_subscriptions ORDER BY user_id
    `);
    assertEquals(
      rows.rows,
      fixtures.map((fixture) => ({
        plan_id: fixture.planId,
        revenuecat_product_id: fixture.productId,
        current_store: fixture.store,
      })),
    );
  } finally {
    await db.close();
  }
});

Deno.test("catalog migration rejects stale, mismatched, and unknown products", async () => {
  const db = await migratedDatabase();
  try {
    const rejected = [
      {
        planId: "pro_monthly" as const,
        productId: "unboundchat_pro_monthly",
        store: "play_store",
      },
      {
        planId: "pro_monthly" as const,
        productId: "pro_subscription:monthly-plan",
        store: "rc_billing",
      },
      {
        planId: "pro_monthly" as const,
        productId: "pro_subscription:yearly-plan",
        store: "play_store",
      },
      {
        planId: "pro_yearly" as const,
        productId: "monthly",
        store: "test_store",
      },
    ];
    for (let index = 0; index < rejected.length; index++) {
      await assertRejects(() =>
        asService(
          db,
          snapshotSql({
            userId: `44444444-4444-4444-8444-44444444444${index}`,
            ...rejected[index],
          }),
        )
      );
    }
    const rows = await db.query<{ count: number }>(
      "SELECT count(*)::INTEGER AS count FROM public.user_subscriptions",
    );
    assertEquals(rows.rows[0].count, 0);
  } finally {
    await db.close();
  }
});

Deno.test("public roles cannot invoke the RevenueCat writer", async () => {
  const db = await migratedDatabase();
  try {
    const sql = snapshotSql({
      userId: "55555555-5555-4555-8555-555555555555",
      planId: "pro_monthly",
      productId: "pro_subscription:monthly-plan",
      store: "play_store",
    });
    for (const role of ["anon", "authenticated"]) {
      await db.exec(`SET ROLE ${role}`);
      try {
        await assertRejects(() => db.exec(sql));
      } finally {
        await db.exec("RESET ROLE");
      }
    }
  } finally {
    await db.close();
  }
});
