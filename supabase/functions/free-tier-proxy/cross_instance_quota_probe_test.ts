// SPDX-License-Identifier: MIT
import { PGlite } from "@electric-sql/pglite";
import { assertEquals } from "@std/assert";

const DEVICE = "11111111-1111-4111-8111-111111111111";
const CLIENT = "a".repeat(64);

const migrationNames = [
  "20260722140000_free_tier_atomic_accounting.sql",
  "20260724150000_free_tier_configurable_global_ceilings.sql",
  "20260727122000_free_tier_request_cap.sql",
  "20260727130000_free_tier_naming_requests.sql",
  "20260908095500_preserve_uncertain_proxy_charges.sql",
];
async function database(instant: string): Promise<PGlite> {
  const db = new PGlite();
  await db.waitReady;
  // Inject only the clock in this disposable SQL fixture. Accounting function
  // bodies and migration bytes remain unchanged. No wall clock controls quotas.
  await db.query("SELECT set_config('probe.fixed_instant', $1, false)", [
    instant,
  ]);
  await db.exec(`
    CREATE OR REPLACE FUNCTION pg_catalog.statement_timestamp()
    RETURNS timestamptz LANGUAGE sql STABLE AS
    $$ SELECT current_setting('probe.fixed_instant')::timestamptz $$;
    CREATE OR REPLACE FUNCTION pg_catalog.now()
    RETURNS timestamptz LANGUAGE sql STABLE AS
    $$ SELECT current_setting('probe.fixed_instant')::timestamptz $$;
  `);
  await db.exec(
    await Deno.readTextFile(
      new URL(
        "../../../test/postgres/free_tier_fixture.sql",
        import.meta.url,
      ),
    ),
  );
  for (const name of migrationNames) {
    await db.exec(
      await Deno.readTextFile(
        new URL("../../migrations/" + name, import.meta.url),
      ),
    );
  }
  return db;
}

// Synthetic identities; real migrations. Promise.all on ONE PGlite connection
// serializes SQL and does not test multi-host PostgreSQL lock contention.
import { CooldownTracker } from "./cooldown.ts";
const requests = [
  "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
  "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb",
];
// Each boundary is tested one second on either side of UTC midnight.
for (const instant of ["2026-09-19T23:59:59Z", "2026-09-20T00:00:01Z"]) {
  for (const parallel of [false, true]) {
    for (
      const boundary of [
        "global count",
        "device count",
        "global cost",
        "device cost",
      ]
    ) {
      Deno.test(`Q08 ${boundary}, parallel=${parallel}, at=${instant}: two isolates share one final allowance`, async () => {
        const trackers = [
          new CooldownTracker(5000, 100),
          new CooldownTracker(5000, 100),
        ];
        for (const tracker of trackers) {
          assertEquals(tracker.tryAcquire(DEVICE, 10000), true);
          assertEquals(tracker.tryAcquire(DEVICE, 10000), false);
        }
        const db = await database(instant);
        try {
          assertEquals(
            (await db.query<{ day: string }>(
              "SELECT to_char(statement_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD') AS day",
            )).rows[0].day,
            instant.slice(0, 10),
          );
          const globalCount = boundary === "global count" ? 1999 : 0;
          const globalCost = boundary === "global cost" ? 9.95 : 0;
          const deviceCount = boundary === "device count" ? 9 : 0;
          const deviceCost = boundary === "device cost" ? 0.45 : 0;
          await db.exec(`
          INSERT INTO free_tier_global_usage(usage_day, request_count, estimated_cost_usd)
          VALUES ((statement_timestamp() AT TIME ZONE 'UTC')::DATE, ${globalCount}, ${globalCost});
          INSERT INTO free_tier_usage(device_id, messages_used, total_cost_usd)
          VALUES ('${DEVICE}', ${deviceCount}, ${deviceCost});
          SET ROLE service_role;
        `);
          const reserve = async (id: string) =>
            (await db.query<{ result: { granted: boolean; code: string } }>(
              "SELECT reserve_free_tier_request($1::uuid,$2::text,$3::text) AS result",
              [id, DEVICE, CLIENT],
            )).rows[0].result;
          const attempts = parallel
            ? await Promise.all(requests.map(reserve))
            : [await reserve(requests[0]), await reserve(requests[1])];
          assertEquals(attempts.filter((v) => v.granted).length, 1);
          const snapshot = async () => {
            const global = (await db.query(`SELECT request_count,
            estimated_cost_usd::float8 AS spent, reserved_cost_usd::float8 AS held
            FROM free_tier_global_usage`)).rows;
            const device = (await db.query(`SELECT messages_used,
            total_cost_usd::float8 AS spent, reserved_cost_usd::float8 AS held
            FROM free_tier_usage`)).rows;
            const client = (await db.query(`SELECT messages_used,
            total_cost_usd::float8 AS spent, reserved_cost_usd::float8 AS held
            FROM free_tier_client_usage`)).rows;
            const holds = (await db.query(`SELECT state,
            reserved_cost_usd::float8 AS held FROM free_tier_request_reservations`))
              .rows;
            return { global, device, client, holds };
          };
          const before = await snapshot();
          assertEquals(before, {
            global: [{
              request_count: globalCount + 1,
              spent: globalCost,
              held: 0.05,
            }],
            device: [{
              messages_used: deviceCount + 1,
              spent: deviceCost,
              held: 0.05,
            }],
            client: [{ messages_used: 1, spent: 0, held: 0.05 }],
            holds: [{ state: "reserved", held: 0.05 }],
          });
          const winner = requests[attempts.findIndex((v) => v.granted)];
          assertEquals((await reserve(winner)).code, "idempotent_reserved");
          const loser = requests[attempts.findIndex((v) => !v.granted)];
          assertEquals((await reserve(loser)).granted, false);
          assertEquals(await snapshot(), before);
        } finally {
          await db.close();
        }
      });
    }
  }
}
