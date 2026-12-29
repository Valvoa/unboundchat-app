// SPDX-License-Identifier: MIT
import { PGlite } from "@electric-sql/pglite";
import { assert, assertEquals, assertRejects } from "@std/assert";
const migration = new URL(
  "../../migrations/20260913212543_hermes_fleet_operation_receipts.sql",
  import.meta.url,
);
const id = "11111111-1111-4111-8111-111111111111",
  target = "a".repeat(64),
  plan = "b".repeat(64),
  operator = "c".repeat(64),
  lease = "d".repeat(64);
const initial = {
  version: 1,
  outcome: "not_started",
  code: null,
  subjects: [],
  counts: { unresolved_work: 0 },
};
const success = { ...initial, outcome: "confirmed" },
  progress = { ...initial, outcome: "in_progress" };
const unknown = {
  ...initial,
  outcome: "unknown",
  code: "provider_outcome_unknown",
  counts: { unresolved_work: 1 },
};
const failed = { ...success, code: "provider_rejected" };
const b64 = (bytes: Uint8Array) =>
  btoa(String.fromCharCode(...bytes)).replaceAll("+", "-").replaceAll("/", "_")
    .replace(/=+$/, "");
const nonce = b64(new Uint8Array(12).fill(255)),
  cipher = b64(new Uint8Array(32).fill(251));
const digest = async (value: Uint8Array) =>
  Array.from(
    new Uint8Array(await crypto.subtle.digest("SHA-256", new Uint8Array(value))),
    (b) => b.toString(16).padStart(2, "0"),
  ).join("");
const hash = await digest(new Uint8Array(32).fill(251));
const seal = [1, nonce, cipher, hash];
type Row = {
  revision: number;
  stage: string;
  status: string;
  lease_hash: string | null;
  lease_expires_at: string | null;
  public_checkpoint: Record<string, unknown>;
  begin_intent_hash: string;
  last_error_code: string | null;
  completed_at: string | null;
};
async function database() {
  const db = new PGlite();
  await db.waitReady;
  await db.exec(
    "CREATE ROLE anon;CREATE ROLE authenticated;CREATE ROLE service_role;",
  );
  await db.exec(await Deno.readTextFile(migration));
  return db;
}
async function begin(db: PGlite, checkpoint: unknown = initial, s = seal) {
  return (await db.query<Row>(
    "SELECT * FROM public.begin_hermes_fleet_operation($1,$2,$3,$4,$5,$6,$7,$8,$9,$10)",
    [
      id,
      target,
      plan,
      "fcm_credential_cutover",
      operator,
      JSON.stringify(checkpoint),
      ...s,
    ],
  )).rows[0];
}
async function act(
  db: PGlite,
  action: string,
  row: Row,
  extra: unknown[] = [],
  hash = lease,
) {
  const args = [id, target, plan, hash, row.revision, row.stage, ...extra];
  return (await db.query<Row>(
    `SELECT * FROM public.${action}_hermes_fleet_operation${
      ["acquire", "renew", "release"].includes(action) ? "_lease" : ""
    }(${args.map((_, i) => "$" + (i + 1)).join(",")})`,
    args,
  )).rows[0];
}
const checkpoint = (
  stage: string,
  value: unknown = success,
  s = seal,
) => [stage, JSON.stringify(value), ...s];
const blocked = (value: unknown = unknown) => [JSON.stringify(value), ...seal];
async function read(db: PGlite) {
  return (await db.query<Row>(
    "SELECT * FROM public.read_hermes_fleet_operation($1,$2,$3)",
    [id, target, plan],
  )).rows[0];
}
async function unchanged(db: PGlite, callback: () => Promise<unknown>) {
  const before = await read(db);
  await assertRejects(callback);
  assertEquals(await read(db), before);
}
Deno.test("fleet: only nine private definer RPC grants; immutable table identity and status constraints", async () => {
  const db = await database();
  try {
    for (const role of ["anon", "authenticated", "service_role"]) {
      assertEquals(
        (await db.query<{ allowed: boolean }>(
          "SELECT has_table_privilege($1,'public.hermes_fleet_operation_receipts','SELECT,INSERT,UPDATE,DELETE') allowed",
          [role],
        )).rows[0].allowed,
        false,
      );
    }
    const functions = await db.query<
      {
        service: boolean;
        anonymous: boolean;
        authenticated: boolean;
        definer: boolean;
        config: string[];
      }
    >(`SELECT has_function_privilege('service_role',p.oid,'EXECUTE') service,has_function_privilege('anon',p.oid,'EXECUTE') anonymous,has_function_privilege('authenticated',p.oid,'EXECUTE') authenticated,p.prosecdef definer,p.proconfig config FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace WHERE n.nspname='public' AND p.proname LIKE '%hermes_fleet%'`);
    assertEquals(functions.rows.filter((r) => r.service).length, 9);
    for (const r of functions.rows) {
      assertEquals(r.anonymous, false);
      assertEquals(r.authenticated, false);
      assertEquals(r.config, ["search_path=pg_catalog"]);
      if (r.service) assert(r.definer);
    }
    await begin(db);
    for (
      const [field, value] of [
        ["operation_id", "'22222222-2222-4222-8222-222222222222'"],
        ["kind", "'relay_recovery'"],
        ["target_binding_hash", "repeat('f',64)"],
        ["plan_hash", "repeat('f',64)"],
        ["operator_ref_hash", "repeat('f',64)"],
        ["begin_intent_hash", "repeat('f',64)"],
        ["created_at", "clock_timestamp()+interval '1 day'"],
      ]
    ) {
      await unchanged(db, () =>
        db.exec(
          `UPDATE public.hermes_fleet_operation_receipts SET ${field}=${value}`,
        ));
    }
    await unchanged(
      db,
      () =>
        db.query(
          "UPDATE public.hermes_fleet_operation_receipts SET public_checkpoint=$1,last_error_code='provider_rejected'",
          [JSON.stringify(failed)],
        ),
    );
  } finally {
    await db.close();
  }
});
Deno.test("fleet: SQL intent matches canonical TypeScript vectors, begin remains immutable after progress", async () => {
  const db = await database();
  try {
    for (
      const value of [initial, {
        ...success,
        subjects: ["gateway:" + target],
        counts: { unresolved_work: 0, a: 1, z: 9007199254740991 },
      }, failed]
    ) {
      const tuple = [
        "unbound-hermes-fleet-begin-intent:v1",
        1,
        value.outcome,
        value.code,
        value.subjects,
        Object.entries(value.counts).sort(([a], [b]) => a < b ? -1 : 1),
        ...seal,
      ];
      const expected = await digest(
        new TextEncoder().encode(JSON.stringify(tuple)),
      );
      assertEquals(
        (await db.query<{ hash: string }>(
          "SELECT public.hermes_fleet_begin_intent($1,$2,$3,$4,$5) hash",
          [JSON.stringify(value), ...seal],
        )).rows[0].hash,
        expected,
      );
    }
    let row = await begin(db);
    assertEquals(row.revision, 1);
    assertEquals(await begin(db), row);
    row = await act(db, "acquire", row);
    row = await act(db, "checkpoint", row, checkpoint("planned", progress));
    assertEquals(await begin(db), row);
    await unchanged(
      db,
      () => begin(db, initial, [1, b64(new Uint8Array(12)), cipher, hash]),
    );
    await unchanged(db, () => begin(db, success));
    const normalized = JSON.stringify(initial).replace(
      '"version":1',
      '"version":1.0',
    ).replace('"unresolved_work":0', '"unresolved_work":0.0');
    assertEquals(
      (await db.query<{ hash: string }>(
        "SELECT public.hermes_fleet_begin_intent($1,$2,$3,$4,$5) hash",
        [normalized, ...seal],
      )).rows[0].hash,
      row.begin_intent_hash,
    );
  } finally {
    await db.close();
  }
});
Deno.test("fleet: unknown cannot resume until same-stage reconciliation; completion ordered and sticky", async () => {
  const db = await database();
  try {
    let row = await act(db, "acquire", await begin(db));
    await unchanged(db, () => act(db, "checkpoint", row, checkpoint("paused")));
    row = await act(db, "checkpoint", row, checkpoint("planned", progress));
    await unchanged(db, () => act(db, "checkpoint", row, checkpoint("paused")));
    row = await act(db, "block", row, blocked());
    assertEquals(row.status, "blocked");
    assertEquals(row.lease_hash, null);
    row = await act(db, "acquire", row);
    await unchanged(db, () => act(db, "resume", row));
    await unchanged(db, () => act(db, "checkpoint", row, checkpoint("paused")));
    row = await act(db, "checkpoint", row, checkpoint("planned", success));
    assertEquals(row.status, "blocked");
    row = await act(db, "resume", row);
    assertEquals(row.status, "active");
    for (
      const stage of [
        "paused",
        "drained",
        "inventoried",
        "applied",
        "qualified",
      ]
    ) row = await act(db, "checkpoint", row, checkpoint(stage));
    row = await act(db, "complete", row);
    assertEquals(row.status, "completed");
    assert(row.completed_at !== null);
    assertEquals(row.lease_hash, null);
    for (const action of ["acquire", "resume", "complete", "release"]) {
      await unchanged(db, () => act(db, action, row));
    }
    assertEquals(await begin(db), row);
  } finally {
    await db.close();
  }
});
Deno.test("fleet: known failure stays settled/blocked; only equivalent resealing allowed", async () => {
  const db = await database();
  try {
    let row = await act(db, "acquire", await begin(db));
    await unchanged(
      db,
      () => act(db, "checkpoint", row, checkpoint("planned", failed)),
    );
    row = await act(db, "checkpoint", row, checkpoint("planned", progress));
    row = await act(db, "block", row, blocked(failed));
    assertEquals(row.public_checkpoint, failed);
    row = await act(db, "acquire", row);
    for (const action of ["resume", "complete"]) {
      await unchanged(db, () => act(db, action, row));
    }
    await unchanged(db, () => act(db, "block", row, blocked()));
    await unchanged(
      db,
      () => act(db, "checkpoint", row, checkpoint("planned", success)),
    );
    const old = row;
    row = await act(
      db,
      "checkpoint",
      row,
      checkpoint("planned", failed, [2, nonce, cipher, hash]),
    );
    assertEquals(row.public_checkpoint, old.public_checkpoint);
    assertEquals(row.status, "blocked");
  } finally {
    await db.close();
  }
});
Deno.test("fleet: same-owner reacquire, expired UNKNOWN exception and successor fencing", async () => {
  const db = await database();
  try {
    let row = await act(db, "acquire", await begin(db)), original = row;
    row = await act(db, "acquire", row);
    assertEquals(row.revision, original.revision + 1);
    await unchanged(db, () => act(db, "acquire", row, [], "e".repeat(64)));
    row = await act(db, "renew", row);
    row = await act(db, "checkpoint", row, checkpoint("planned", progress));
    await db.exec(
      "UPDATE public.hermes_fleet_operation_receipts SET lease_expires_at=clock_timestamp()-interval '1 second'",
    );
    row = await read(db);
    await unchanged(db, () => act(db, "renew", row));
    await unchanged(db, () => act(db, "block", row, blocked(failed)));
    row = await act(db, "block", row, blocked());
    assertEquals(row.lease_hash, null);
    original = row;
    row = await act(db, "acquire", row, [], "e".repeat(64));
    await unchanged(db, () => act(db, "block", original, blocked()));
    await unchanged(db, () => act(db, "release", original));
    row = await act(db, "release", row, [], "e".repeat(64));
    assertEquals(row.public_checkpoint, unknown);
    assertEquals(row.status, "blocked");
    await db.exec(
      "UPDATE public.hermes_fleet_operation_receipts SET revision=9007199254740991",
    );
    row = await read(db);
    await unchanged(db, () => act(db, "acquire", row));
  } finally {
    await db.close();
  }
});
Deno.test("fleet: bounded checkpoint/seal grammar rejects corruption and accurate outcome pairs", async () => {
  const db = await database();
  try {
    for (
      const value of [
        null,
        {},
        { ...initial, extra: true },
        { ...initial, version: 2 },
        { ...initial, counts: { unresolved_work: true } },
        { ...initial, counts: { unresolved_work: 0.1 } },
        { ...initial, counts: { unresolved_work: 9007199254740992 } },
        { ...initial, counts: { unresolved_work: 0, constructor: 1 } },
        { ...success, subjects: ["gateway:" + target, "gateway:" + target] },
        { ...unknown, counts: { unresolved_work: 0 } },
        { ...unknown, code: "provider_rejected" },
        { ...failed, code: "provider_outcome_unknown" },
        { ...progress, code: "provider_request_failed" },
      ]
    ) {
      assertEquals(
        (await db.query<{ valid: boolean }>(
          "SELECT public.hermes_fleet_checkpoint_valid($1) valid",
          [JSON.stringify(value)],
        )).rows[0].valid,
        false,
      );
    }
    for (
      const s of [
        [0, nonce, cipher, hash],
        [1, nonce + "=", cipher, hash],
        [1, nonce, cipher + "=", hash],
        [1, nonce, cipher, "f".repeat(64)],
        [1, nonce, b64(new Uint8Array(16)), hash],
      ]
    ) {
      assertEquals(
        (await db.query<{ valid: boolean }>(
          "SELECT public.hermes_fleet_seal_valid($1,$2,$3,$4) valid",
          s,
        )).rows[0].valid,
        false,
      );
    }
    let row = await act(db, "acquire", await begin(db));
    row = await act(db, "checkpoint", row, checkpoint("planned", unknown));
    assertEquals(row.status, "blocked");
    assertEquals(row.last_error_code, "provider_outcome_unknown");
    await unchanged(
      db,
      () =>
        db.query("SELECT * FROM public.read_hermes_fleet_operation($1,$2,$3)", [
          id,
          "e".repeat(64),
          plan,
        ]),
    );
  } finally {
    await db.close();
  }
});
