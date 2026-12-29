// SPDX-License-Identifier: MIT
import { assert, assertEquals } from "@std/assert";
import { DeletionStepError } from "./cleanup.ts";
import type { DeletionOperation, SagaDependencies } from "./saga.ts";
import {
  createDeletionSchedulerHandler,
  DELETION_SCHEDULER_BATCH_SIZE,
  type SchedulerEvent,
} from "./scheduler.ts";

const secret = "synthetic-scheduler-credential-32-bytes-minimum";
const now = new Date("2026-11-01T12:30:00Z");
function operation(id: number): DeletionOperation {
  return {
    operation_id: String(id),
    user_id: `private-user-${id}`,
    capability_hash: "private-capability",
    caller_kind: "self",
    actor_user_id: `private-user-${id}`,
    status: "quiescing",
    quiesce_until: "2026-11-01T12:00:00Z",
    attempt_count: 0,
    hermes_policy: "required",
    hermes_target_origin: "https://relay.invalid",
    hermes_inventory_baseline_id: "baseline",
    hermes_verified: false,
    hermes_inventory_version: null,
    hermes_expected_token_count: null,
    hermes_expected_gateway_count: null,
    hermes_started_at_ms: null,
    hermes_verified_at_ms: null,
  };
}
function fixture(rows = [operation(1)], configuredSecret = secret) {
  const logs: SchedulerEvent[] = [];
  const failures = new Map<string, string>();
  const effects: string[] = [];
  let hermesReady = true;
  let failId = "";
  let listFails = false;
  let failureWriteFails = false;
  let listCalls = 0;
  let invalidId = "";
  let clock = now;
  let nowCalls = 0;
  let clockFailureAt = 0;
  let storageWait: Promise<void> | undefined;
  let onStorage: (() => void) | undefined;
  const saga: SagaDependencies = {
    now: () => {
      if (++nowCalls === clockFailureAt) {
        throw new Error("private clock detail");
      }
      return clock;
    },
    acquireLease(id, token) {
      const row = rows.find((row) => row.operation_id === id)!;
      if (row.status === "completed" || row.lease_token) {
        return Promise.resolve(null);
      }
      row.lease_token = token;
      row.attempt_count++;
      return Promise.resolve(row);
    },
    renewLease: (id, token) =>
      Promise.resolve(
        rows.some((r) => r.operation_id === id && r.lease_token === token),
      ),
    releaseLease(id) {
      rows.find((r) => r.operation_id === id)!.lease_token = null;
      return Promise.resolve();
    },
    checkpoint(id, _token, expected, next) {
      const row = rows.find((r) => r.operation_id === id)!;
      assertEquals(row.status, expected);
      if (next === "auth") assert(row.hermes_verified);
      row.status = next;
      if (next === "completed") row.lease_token = null;
      return Promise.resolve(row);
    },
    persistProgress(id) {
      return Promise.resolve(rows.find((r) => r.operation_id === id)!);
    },
    persistRevenueCatSnapshot(id, _token, ids) {
      const row = rows.find((r) => r.operation_id === id)!;
      row.revenuecat_customer_ids = ids;
      return Promise.resolve(row);
    },
    recordFailure(id, _token, code) {
      if (failureWriteFails) {
        return Promise.reject(new Error("private failure write"));
      }
      failures.set(id, code);
      rows.find((r) => r.operation_id === id)!.lease_token = null;
      return Promise.resolve();
    },
    async cleanupExternalStorage(row) {
      onStorage?.();
      if (storageWait) await storageWait;
      effects.push(`storage:${row.operation_id}`);
      if (row.operation_id === failId) {
        throw new DeletionStepError("BLOB_PARTIAL_DELETE");
      }
      return Promise.resolve({
        complete: true,
        s3Deleted: 0,
        legacyDeleted: 0,
        legacyTraversal: [],
      });
    },
    snapshotRevenueCatCustomers: (id) => Promise.resolve([id]),
    deleteAndVerifyRevenueCatCustomers: () => Promise.resolve(true),
    deleteRelationalData: () =>
      Promise.resolve({ complete: true, deleted: {} }),
    runHermesTerminalPurge(row, _token, _heartbeat, intent) {
      assertEquals(intent.retryHermesCleanup, false);
      effects.push(`hermes:${row.operation_id}`);
      if (!hermesReady) {
        return Promise.resolve({
          kind: "pending" as const,
          operation: row,
          pending: {
            accountId: row.user_id,
            operationId: row.operation_id,
            state: "PURGING" as const,
            verified: false as const,
            inventoryVersion: 2 as const,
            startedAt: 1000,
            reason: "cleanup_pending" as const,
            retryable: true,
            retryAfterSeconds: 5,
          },
        });
      }
      row.hermes_verified = true;
      row.status = "auth";
      return Promise.resolve({
        kind: "completed" as const,
        operation: row,
        proof: {
          accountId: row.user_id,
          operationId: row.operation_id,
          state: "COMPLETED" as const,
          verified: true as const,
          inventoryVersion: 2 as const,
          accountGeneration: null,
          expectedTokenCount: 0,
          expectedGatewayCount: 0,
          startedAt: 1000,
          verifiedAt: 2000,
          inventoryBaselineId: "baseline",
        },
      });
    },
    deleteAuthUser(row) {
      assert(row.hermes_verified);
      effects.push(`auth:${row.operation_id}`);
      return Promise.resolve();
    },
    verifyTerminalState: () =>
      Promise.resolve({
        relationalResiduals: {},
        s3Empty: true,
        legacyStorageEmpty: true,
        revenueCatAbsent: true,
        authAbsent: true,
      }),
  };
  const handler = createDeletionSchedulerHandler({
    secret: configuredSecret,
    saga,
    parseOperation(raw) {
      const row = rows.find((r) => r === raw);
      if (!row || row.operation_id === invalidId) {
        throw new DeletionStepError("INVALID_OPERATION_ROW");
      }
      return row;
    },
    listDue() {
      listCalls++;
      if (listFails) {
        return Promise.reject(new Error("private database detail"));
      }
      // Deliberately include future/completed/leased rows: the service must
      // defend its boundary even if the selector returns stale candidates.
      return Promise.resolve(rows);
    },
    log: (event) => logs.push(event),
  });
  return {
    rows,
    logs,
    failures,
    effects,
    setHermesReady: (value: boolean) => hermesReady = value,
    setFailId: (id: string) => failId = id,
    setListFails: () => listFails = true,
    setInvalidId: (id: string) => invalidId = id,
    setClock: (value: Date) => clock = value,
    setClockFailureAt: (call: number) => clockFailureAt = call,
    setStorageWait: (wait: Promise<void>, onEntry: () => void) => {
      storageWait = wait;
      onStorage = onEntry;
    },
    setFailureWriteFails: () => failureWriteFails = true,
    listCalls: () => listCalls,
    request: (authorization = `Bearer ${secret}`, method = "POST") =>
      handler(
        new Request(
          "https://edge.invalid/delete-user/advance-due",
          { method, headers: { authorization } },
        ),
      ),
  };
}

Deno.test("scheduler rejects user, anon, database and absent credentials before database access", async () => {
  for (
    const auth of [
      "",
      "Bearer user-jwt",
      "Bearer anon-key",
      "Bearer sb_secret_database",
      `Bearer ${secret}x`,
    ]
  ) {
    const f = fixture();
    assertEquals((await f.request(auth)).status, 401);
    assertEquals(f.listCalls(), 0);
    assertEquals(f.logs.at(-1)?.code, "scheduler_unauthorized");
  }
  for (const value of ["", "too-short"]) {
    const f = fixture(undefined, value);
    assertEquals((await f.request()).status, 503);
    assertEquals(f.logs.at(-1)?.code, "scheduler_unconfigured");
  }
});

Deno.test("scheduler advances only due unfinished receipts and respects leases", async () => {
  const rows = [operation(1), operation(2), operation(3), operation(4)];
  rows[1].quiesce_until = "2026-11-01T12:31:00Z";
  rows[2].lease_token = "another-worker";
  rows[3].status = "completed";
  const f = fixture(rows);
  const response = await f.request();
  assertEquals(response.status, 200);
  assertEquals(rows.map((r) => r.status), [
    "completed",
    "quiescing",
    "quiescing",
    "completed",
  ]);
  assertEquals(f.effects, ["storage:1", "hermes:1", "auth:1"]);
  assert(f.logs.some((e) => e.code === "lease_busy"));
});

Deno.test("scheduler never bypasses pending Hermes proof and can resume without the app", async () => {
  const f = fixture();
  f.setHermesReady(false);
  await f.request();
  assertEquals(f.rows[0].status, "hermes");
  assert(!f.effects.includes("auth:1"));
  f.setHermesReady(true);
  await f.request();
  assertEquals(f.rows[0].status, "completed");
  const before = [...f.effects];
  await f.request();
  assertEquals(f.effects, before);
});

Deno.test("scheduler bounds its batch and isolates retryable failures", async () => {
  const f = fixture(
    Array.from(
      { length: DELETION_SCHEDULER_BATCH_SIZE + 2 },
      (_, i) => operation(i + 1),
    ),
  );
  f.setFailId("1");
  await f.request();
  assertEquals(f.failures.get("1"), "BLOB_PARTIAL_DELETE");
  assertEquals(f.rows[0].status, "external_storage");
  assertEquals(f.rows[1].status, "completed");
  assertEquals(f.rows[DELETION_SCHEDULER_BATCH_SIZE].attempt_count, 0);
  assert(f.logs.some((e) => e.code === "BLOB_PARTIAL_DELETE"));
  f.setFailId("");
  await f.request();
  assertEquals(f.rows[0].status, "completed");
  assert(!JSON.stringify(f.logs).includes("private-"));
});

Deno.test("scheduler database and failure-persistence errors emit content-free diagnostics", async () => {
  const f = fixture();
  f.setListFails();
  assertEquals((await f.request()).status, 503);
  assertEquals(f.logs.at(-1)?.code, "scheduler_selection_failed");
  const g = fixture();
  g.setFailId("1");
  g.setFailureWriteFails();
  await g.request();
  assert(g.logs.some((e) => e.code === "scheduler_failure_record_failed"));
  assert(!JSON.stringify([...f.logs, ...g.logs]).includes("private"));
});

Deno.test("scheduler rejects other methods without selecting work", async () => {
  const f = fixture();
  assertEquals((await f.request(`Bearer ${secret}`, "GET")).status, 405);
  assertEquals(f.listCalls(), 0);
});

Deno.test("scheduler isolates an invalid persisted row instead of blocking the batch", async () => {
  const f = fixture([operation(1), operation(2)]);
  f.setInvalidId("1");
  await f.request();
  assertEquals(f.rows[0].attempt_count, 0);
  assertEquals(f.rows[1].status, "completed");
  assert(f.logs.some((e) => e.code === "INVALID_OPERATION_ROW"));
});

Deno.test("scheduler overlapping runs cannot duplicate leased side effects", async () => {
  const f = fixture();
  const entered = Promise.withResolvers<void>();
  const release = Promise.withResolvers<void>();
  f.setStorageWait(release.promise, entered.resolve);
  const first = f.request();
  try {
    await entered.promise;
    assertEquals((await f.request()).status, 200);
    assertEquals(f.rows[0].attempt_count, 1);
    assert(f.logs.some((e) => e.code === "lease_busy"));
  } finally {
    release.resolve();
  }
  assertEquals((await first).status, 200);
  assertEquals(f.effects.filter((e) => e === "auth:1").length, 1);
});

Deno.test("scheduler stops starting receipts after its run budget", async () => {
  const f = fixture([operation(1), operation(2)]);
  f.setStorageWait(
    Promise.resolve(),
    () => f.setClock(new Date(now.getTime() + 45_000)),
  );
  await f.request();
  assertEquals(f.rows[0].status, "completed");
  assertEquals(f.rows[1].attempt_count, 0);
});

Deno.test("scheduler diagnoses invalid deadlines and isolates unexpected saga exceptions", async () => {
  const f = fixture([operation(1), operation(2)]);
  f.rows[0].quiesce_until = "invalid-deadline";
  await f.request();
  assertEquals(f.rows[0].attempt_count, 0);
  assertEquals(f.rows[1].status, "completed");
  assert(f.logs.some((e) => e.code === "INVALID_QUIESCE_DEADLINE"));
  const g = fixture([operation(1), operation(2)]);
  g.setClockFailureAt(4);
  await g.request();
  assertEquals(g.rows[0].attempt_count, 0);
  assertEquals(g.rows[1].status, "completed");
  assert(g.logs.some((e) => e.code === "scheduler_receipt_failed"));
  assert(!JSON.stringify(g.logs).includes("private"));
});
