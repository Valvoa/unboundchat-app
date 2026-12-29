// SPDX-License-Identifier: MIT
import { PGlite } from "@electric-sql/pglite";
import { assert, assertEquals, assertRejects } from "@std/assert";

const operationId = "11111111-1111-4111-8111-111111111111";
const target = "a".repeat(64);
const plan = "b".repeat(64);
const user = (index: number) =>
  `22222222-2222-4222-8222-${String(index).padStart(12, "0")}`;
const rootMigration = new URL(
  "../../migrations/20260914002842_hermes_fleet_root_snapshot.sql",
  import.meta.url,
);

async function database() {
  const db = new PGlite();
  await db.waitReady;
  await db.exec(`
    CREATE ROLE anon;
    CREATE ROLE authenticated;
    CREATE ROLE service_role;
    CREATE SCHEMA auth;
    CREATE TABLE auth.users(id UUID PRIMARY KEY, email TEXT);
    CREATE TABLE public.account_deletion_receipts(
      user_id UUID PRIMARY KEY, operation_id UUID, status TEXT,
      updated_at TIMESTAMPTZ DEFAULT now(), hermes_policy TEXT,
      hermes_target_origin TEXT, hermes_inventory_baseline_id TEXT,
      hermes_verified BOOLEAN, hermes_inventory_version INTEGER,
      capability_hash TEXT, lease_token UUID, progress JSONB
    );
    CREATE TABLE public.account_deletion_tombstones(
      user_id UUID PRIMARY KEY, operation_id UUID,
      deleted_at TIMESTAMPTZ DEFAULT now(), hermes_policy TEXT,
      hermes_target_origin TEXT, hermes_inventory_baseline_id TEXT,
      hermes_verified BOOLEAN, hermes_inventory_version INTEGER,
      capability_hash TEXT
    );
    REVOKE ALL ON ALL TABLES IN SCHEMA public, auth FROM PUBLIC,
      anon, authenticated, service_role;
  `);
  await db.exec(
    await Deno.readTextFile(
      new URL(
        "../../migrations/20260913212543_hermes_fleet_operation_receipts.sql",
        import.meta.url,
      ),
    ),
  );
  const cipher = new Uint8Array(32);
  const digest = Array.from(
    new Uint8Array(await crypto.subtle.digest("SHA-256", cipher)),
    (byte) => byte.toString(16).padStart(2, "0"),
  ).join("");
  await db.query(
    `SELECT * FROM public.begin_hermes_fleet_operation(
      $1,$2,$3,'namespace_baseline',$4,$5,1,$6,$7,$8)`,
    [
      operationId,
      target,
      plan,
      "c".repeat(64),
      JSON.stringify({
        version: 1,
        outcome: "not_started",
        code: null,
        subjects: [],
        counts: { unresolved_work: 0 },
      }),
      "A".repeat(16),
      "A".repeat(43),
      digest,
    ],
  );
  await db.exec(await Deno.readTextFile(rootMigration));
  return db;
}

type Root = {
  account_id: string;
  auth_present: boolean;
  deletion_receipt: Record<string, unknown> | null;
  deletion_tombstone: Record<string, unknown> | null;
};
type Snapshot = {
  version: number;
  operation_revision: number;
  root_read_complete: boolean;
  inventory_qualified: boolean;
  roots: Root[];
};
async function read(
  db: PGlite,
  args: unknown[] = [operationId, target, plan, 1, 256],
) {
  return (await db.query<{ value: Snapshot }>(
    "SELECT public.read_hermes_fleet_root_snapshot($1,$2,$3,$4,$5) AS value",
    args,
  )).rows[0]!.value;
}

Deno.test("fleet roots union retains Auth, pending deletion and permanent tombstones", async () => {
  const db = await database();
  try {
    await db.query("INSERT INTO auth.users(id) VALUES ($1),($2)", [
      user(1),
      user(2),
    ]);
    await db.query(
      "INSERT INTO account_deletion_receipts(user_id,status) VALUES ($1,'hermes'),($2,'completed')",
      [user(2), user(3)],
    );
    await db.query(
      "INSERT INTO account_deletion_tombstones(user_id) VALUES ($1),($2)",
      [user(3), user(4)],
    );
    const snapshot = await read(db);
    assertEquals(
      snapshot.roots.map((row) => row.account_id),
      [1, 2, 3, 4].map(user),
    );
    assertEquals(snapshot.root_read_complete, true);
    assertEquals(snapshot.inventory_qualified, false);
    assertEquals(snapshot.roots.map((row) => row.auth_present), [
      true,
      true,
      false,
      false,
    ]);
    await db.query("DELETE FROM auth.users WHERE id=$1", [user(2)]);
    await db.query("DELETE FROM account_deletion_receipts WHERE user_id=$1", [
      user(3),
    ]);
    assertEquals(
      (await read(db)).roots.map((row) => row.account_id),
      [1, 2, 3, 4].map(user),
    );
  } finally {
    await db.close();
  }
});

Deno.test("fleet root snapshot is service-only and works in a read-only transaction", async () => {
  const db = await database();
  try {
    for (const role of ["anon", "authenticated"]) {
      await db.exec(`SET ROLE ${role}`);
      await assertRejects(() => read(db), Error, "permission denied");
      await db.exec("RESET ROLE");
    }
    await db.exec("SET ROLE service_role");
    await assertRejects(
      () => db.query("SELECT id FROM auth.users"),
      Error,
      "permission denied",
    );
    await db.exec("BEGIN READ ONLY");
    assertEquals((await read(db)).roots, []);
    await db.exec("COMMIT; RESET ROLE");
    const grants = (await db.query<{ public_access: boolean }>(`
      SELECT EXISTS (
        SELECT 1 FROM pg_proc AS p,
          LATERAL aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) AS acl
        WHERE p.proname='read_hermes_fleet_root_snapshot' AND acl.grantee=0
      ) AS public_access
    `)).rows[0]!;
    assertEquals(grants.public_access, false);
  } finally {
    await db.close();
  }
});

Deno.test("fleet root snapshot rejects wrong operation binding and limits without partial output", async () => {
  const db = await database();
  try {
    for (
      const args of [
        [user(99), target, plan, 1, 256],
        [operationId, "d".repeat(64), plan, 1, 256],
        [operationId, target, "d".repeat(64), 1, 256],
        [operationId, target, plan, 2, 256],
      ]
    ) {
      await assertRejects(
        () => read(db, args),
        Error,
        "fleet_root_binding_mismatch",
      );
    }
    for (const limit of [null, 0, -1, 257]) {
      await assertRejects(
        () => read(db, [operationId, target, plan, 1, limit]),
        Error,
        "fleet_root_input_invalid",
      );
    }
    await db.query("INSERT INTO auth.users(id) VALUES ($1),($2)", [
      user(1),
      user(2),
    ]);
    await assertRejects(
      () => read(db, [operationId, target, plan, 1, 1]),
      Error,
      "fleet_root_snapshot_limit",
    );
    assertEquals(
      (await read(db, [operationId, target, plan, 1, 2])).roots.length,
      2,
    );
  } finally {
    await db.close();
  }
});

Deno.test("fleet roots expose only explicit metadata and bound oversized retained fields", async () => {
  const db = await database();
  try {
    await db.query("INSERT INTO auth.users(id,email) VALUES ($1,$2)", [
      user(1),
      "private@example.invalid",
    ]);
    await db.query(
      `
      INSERT INTO account_deletion_receipts(
        user_id,status,capability_hash,lease_token,progress,hermes_policy
      ) VALUES ($1,'hermes',$2,$3,$4,'historical_unknown')`,
      [
        user(1),
        "private-capability-marker",
        user(98),
        JSON.stringify({ private: "private-progress-marker" }),
      ],
    );
    const value = await read(db);
    const encoded = JSON.stringify(value);
    for (
      const secret of [
        "private@example.invalid",
        "private-capability-marker",
        "private-progress-marker",
        user(98),
        "capability_hash",
        "lease_token",
        "progress",
      ]
    ) {
      assert(!encoded.includes(secret));
    }
    assertEquals(Object.keys(value.roots[0]!).sort(), [
      "account_id",
      "auth_present",
      "deletion_receipt",
      "deletion_tombstone",
    ]);
    assertEquals(
      value.roots[0]!.deletion_receipt?.hermes_policy,
      "historical_unknown",
    );
    await db.query(
      "UPDATE account_deletion_receipts SET hermes_inventory_baseline_id=''",
    );
    const rootBytes = (await db.query<{ bytes: number }>(
      "SELECT octet_length((public.read_hermes_fleet_root_snapshot($1,$2,$3,1,256)->'roots')::text) AS bytes",
      [operationId, target, plan],
    )).rows[0]!.bytes;
    await db.query(
      "UPDATE account_deletion_receipts SET hermes_inventory_baseline_id=$1",
      ["x".repeat(32700 - rootBytes)],
    );
    // Roots fit by themselves, but the bound operation/timestamp envelope does
    // not. The limit must cover the returned value, not only its largest field.
    await assertRejects(() => read(db), Error, "fleet_root_snapshot_limit");
    await db.query(
      "UPDATE account_deletion_receipts SET hermes_inventory_baseline_id=$1",
      ["x".repeat(33000)],
    );
    await assertRejects(() => read(db), Error, "fleet_root_snapshot_limit");
  } finally {
    await db.close();
  }
});
