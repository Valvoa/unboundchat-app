// SPDX-License-Identifier: MIT
import { env, runInDurableObject } from "cloudflare:test";
import { describe, expect, it, vi } from "vitest";
import { RelayAccount } from "../src/relay-account";
import type { OperationIdentity } from "../src/operation-control";

async function issueAccount(accountId = crypto.randomUUID()) {
  const account = env.RELAY_ACCOUNT.getByName(accountId);
  const tokenId = env.ENROLLMENT_TOKEN.newUniqueId();
  const reservation = await account.reserveEnrollment({
    accountId,
    tokenDoId: tokenId.toString(),
    tokenGeneration: crypto.randomUUID(),
    expiresInSeconds: 300,
    observedLifecycle: await account.getIssuanceLifecycle(accountId),
  });
  if (!reservation.ok) throw new Error("test_reservation_failed");
  const identity: Extract<OperationIdentity, { kind: "account" }> = {
    kind: "account",
    accountId,
    accountGeneration: reservation.accountGeneration,
  };
  return { account, accountId, identity, reservation };
}

function isolatedEnv(noChild: ReturnType<typeof vi.fn>): Env {
  const namespace = env.RELAY_ACCOUNT;
  return {
    ...env,
    RELAY_OPERATIONS_MODE: "quarantine",
    RELAY_ACCOUNT: {
      idFromName: namespace.idFromName.bind(namespace),
      getByName: noChild,
      get: noChild,
    },
    GATEWAY_RELAY: { getByName: noChild, get: noChild },
    GATEWAY_DIRECTORY: { getByName: noChild, get: noChild },
    ENROLLMENT_TOKEN: { getByName: noChild, get: noChild },
    ABUSE_GUARD: { getByName: noChild, get: noChild },
  } as unknown as Env;
}

async function observe(
  fixture: Awaited<ReturnType<typeof issueAccount>>,
  requested: OperationIdentity = fixture.identity,
) {
  return runInDurableObject(fixture.account, async (_instance, state) => {
    const noChild = vi.fn(() => {
      throw new Error("unexpected_child_call");
    });
    const observer = new RelayAccount(state, isolatedEnv(noChild));
    const beforeChanges = state.storage.sql.exec<{ n: number }>(
      "SELECT total_changes() AS n",
    ).one().n;
    const beforeKv = structuredClone([...state.storage.kv.list({ limit: 512 })]);
    const beforeAlarm = await state.storage.getAlarm();
    const setAlarm = vi.spyOn(state.storage, "setAlarm");
    const deleteAlarm = vi.spyOn(state.storage, "deleteAlarm");
    const result = observer.inspectOperationHealth(requested);
    expect(state.storage.sql.exec<{ n: number }>("SELECT total_changes() AS n")
      .one().n).toBe(beforeChanges);
    expect([...state.storage.kv.list({ limit: 512 })]).toEqual(beforeKv);
    expect(await state.storage.getAlarm()).toBe(beforeAlarm);
    expect(setAlarm).not.toHaveBeenCalled();
    expect(deleteAlarm).not.toHaveBeenCalled();
    expect(noChild).not.toHaveBeenCalled();
    setAlarm.mockRestore();
    deleteAlarm.mockRestore();
    return result;
  });
}

function insertReservation(
  sql: SqlStorage,
  state: "PENDING" | "ACTIVATING" | "ACTIVE_GATEWAY" | "CANCELLED" | "EXPIRED",
  createdAt: number,
  index: number,
): void {
  sql.exec(
    `INSERT INTO reservations
     (reservation_id,token_do_id,token_generation,state,expires_at,
      activation_id,gateway_id,gateway_generation,prepared_activation_id,
      prepared_gateway_id,prepared_gateway_generation,token_terminal,
      gateway_terminal,terminal_token_verified,terminal_gateway_verified,
      terminal_token_proof_json,terminal_directory_proof_json,
      terminal_gateway_proof_json,media_proof_required,media_admission_epoch,
      media_qualification_id,cleanup_attempts,cleanup_next_at,created_at)
     VALUES (?,?,?, ?,?,NULL,NULL,NULL,NULL,NULL,NULL,0,0,0,0,NULL,NULL,NULL,
             0,NULL,NULL,0,NULL,?)`,
    crypto.randomUUID(),
    index.toString(16).padStart(64, "0"),
    crypto.randomUUID(),
    state,
    createdAt + 60_000,
    createdAt,
  );
}

describe("account private operation health", () => {
  it("returns the exact closed envelope without exposing retained proof data", async () => {
    const fixture = await issueAccount();
    const sentinel = "PRIVATE-ACCOUNT-PROOF-SENTINEL";
    await runInDurableObject(fixture.account, (_instance, state) => {
      state.storage.sql.exec(
        `UPDATE reservations SET terminal_token_proof_json=?
         WHERE reservation_id=?`,
        sentinel,
        fixture.reservation.reservationId,
      );
    });
    const result = await observe(fixture);
    expect(Object.keys(result)).toEqual([
      "version", "objectKind", "state", "identity", "schemaVersion",
      "schemaStatus", "sourceObservationAt", "evidence",
      "inventoryQualified", "providerProof",
    ]);
    expect(result).toMatchObject({
      version: 1,
      objectKind: "account",
      state: "KNOWN",
      identity: fixture.identity,
      schemaVersion: 5,
      schemaStatus: "SUPPORTED",
      inventoryQualified: false,
      providerProof: false,
      evidence: {
        deletion: { purgingCount: 0, oldestStartedAt: null },
        reservations: {
          pendingCount: 1,
          cleanupCount: 0,
          cleanupOldestCreatedAt: null,
        },
      },
    });
    expect(result.evidence?.reservations.pendingOldestCreatedAt)
      .toBeLessThanOrEqual(result.sourceObservationAt);
    expect(new TextEncoder().encode(JSON.stringify(result)).byteLength)
      .toBeLessThanOrEqual(16 * 1024);
    expect(JSON.stringify(result)).not.toContain(sentinel);
  });

  it("reports exact PURGING and reservation state predicates with oldest times", async () => {
    const fixture = await issueAccount();
    const now = Date.now();
    await runInDurableObject(fixture.account, (_instance, state) => {
      state.storage.sql.exec(
        "UPDATE reservations SET state='ACTIVATING',created_at=? WHERE reservation_id=?",
        now - 6_000,
        fixture.reservation.reservationId,
      );
      insertReservation(state.storage.sql, "PENDING", now - 8_000, 1);
      insertReservation(state.storage.sql, "CANCELLED", now - 7_000, 2);
      insertReservation(state.storage.sql, "EXPIRED", now - 9_000, 3);
      insertReservation(state.storage.sql, "ACTIVE_GATEWAY", now - 20_000, 4);
      state.storage.sql.exec(
        `INSERT INTO terminal_account_deletions
         (singleton,account_id,operation_id,account_generation,state,
          inventory_version,expected_token_count,expected_gateway_count,
          started_at,verified_at,automatic_attempts,next_retry_at,pending_reason,
          inventory_baseline_id,proof_unqualified,child_snapshots_json)
         VALUES (1,?,?,?,'PURGING',2,0,0,?,NULL,0,NULL,'cleanup_pending',
                 NULL,0,NULL)`,
        fixture.accountId,
        crypto.randomUUID(),
        fixture.identity.accountGeneration,
        now - 10_000,
      );
    });
    expect((await observe(fixture)).evidence).toEqual({
      deletion: { purgingCount: 1, oldestStartedAt: now - 10_000 },
      reservations: {
        pendingCount: 2,
        pendingOldestCreatedAt: now - 8_000,
        cleanupCount: 2,
        cleanupOldestCreatedAt: now - 9_000,
      },
    });
  });

  it("uses null oldest timestamps exactly when all health predicates are empty", async () => {
    const fixture = await issueAccount();
    const now = Date.now();
    await runInDurableObject(fixture.account, (_instance, state) => {
      state.storage.sql.exec(
        "UPDATE reservations SET state='ACTIVE_GATEWAY' WHERE reservation_id=?",
        fixture.reservation.reservationId,
      );
      state.storage.sql.exec(
        `INSERT INTO terminal_account_deletions
         (singleton,account_id,operation_id,account_generation,state,
          inventory_version,expected_token_count,expected_gateway_count,
          started_at,verified_at,automatic_attempts,next_retry_at,pending_reason,
          inventory_baseline_id,proof_unqualified,child_snapshots_json)
         VALUES (1,?,?,?,'COMPLETED',2,0,0,?,?,0,NULL,'cleanup_pending',
                 'private',0,'[]')`,
        fixture.accountId,
        crypto.randomUUID(),
        fixture.identity.accountGeneration,
        now - 2_000,
        now - 1_000,
      );
    });
    expect((await observe(fixture)).evidence).toEqual({
      deletion: { purgingCount: 0, oldestStartedAt: null },
      reservations: {
        pendingCount: 0,
        pendingOldestCreatedAt: null,
        cleanupCount: 0,
        cleanupOldestCreatedAt: null,
      },
    });
  });

  it.each(["reservation", "deletion"] as const)(
    "fails closed for malformed or future %s timestamps",
    async (kind) => {
      const fixture = await issueAccount();
      const future = Date.now() + 60_000;
      await runInDurableObject(fixture.account, (_instance, state) => {
        if (kind === "reservation") {
          state.storage.sql.exec(
            "UPDATE reservations SET created_at=? WHERE reservation_id=?",
            future,
            fixture.reservation.reservationId,
          );
        } else {
          state.storage.sql.exec(
            `INSERT INTO terminal_account_deletions
             (singleton,account_id,operation_id,account_generation,state,
              inventory_version,expected_token_count,expected_gateway_count,
              started_at,verified_at,automatic_attempts,next_retry_at,
              pending_reason,inventory_baseline_id,proof_unqualified,
              child_snapshots_json)
             VALUES (1,?,?,?,'PURGING',2,0,0,?,NULL,0,NULL,
                     'cleanup_pending',NULL,0,NULL)`,
            fixture.accountId,
            crypto.randomUUID(),
            fixture.identity.accountGeneration,
            future,
          );
        }
      });
      expect(await observe(fixture)).toMatchObject({
        state: "UNKNOWN",
        schemaStatus: "SUPPORTED",
        identity: fixture.identity,
        evidence: null,
      });
    },
  );

  it.each([
    ["pending", "future"],
    ["pending", "unsafe"],
    ["cleanup", "future"],
    ["cleanup", "unsafe"],
  ] as const)(
    "fails closed when a later %s timestamp is %s",
    async (category, invalidKind) => {
      const fixture = await issueAccount();
      const now = Date.now();
      const invalidCreatedAt = invalidKind === "future"
        ? now + 60_000
        : Number.MAX_SAFE_INTEGER + 1;
      await runInDurableObject(fixture.account, (_instance, state) => {
        if (category === "pending") {
          state.storage.sql.exec(
            "UPDATE reservations SET created_at=? WHERE reservation_id=?",
            now - 2_000,
            fixture.reservation.reservationId,
          );
          insertReservation(
            state.storage.sql,
            "ACTIVATING",
            invalidCreatedAt,
            10,
          );
        } else {
          insertReservation(
            state.storage.sql,
            "CANCELLED",
            now - 2_000,
            11,
          );
          insertReservation(
            state.storage.sql,
            "EXPIRED",
            invalidCreatedAt,
            12,
          );
        }
      });
      expect(await observe(fixture)).toMatchObject({
        state: "UNKNOWN",
        schemaStatus: "SUPPORTED",
        identity: fixture.identity,
        evidence: null,
      });
    },
  );

  it("fails closed for an unsafe PURGING start timestamp", async () => {
    const fixture = await issueAccount();
    await runInDurableObject(fixture.account, (_instance, state) => {
      state.storage.sql.exec(
        `INSERT INTO terminal_account_deletions
         (singleton,account_id,operation_id,account_generation,state,
          inventory_version,expected_token_count,expected_gateway_count,
          started_at,verified_at,automatic_attempts,next_retry_at,
          pending_reason,inventory_baseline_id,proof_unqualified,
          child_snapshots_json)
         VALUES (1,?,?,?,'PURGING',2,0,0,?,NULL,0,NULL,
                 'cleanup_pending',NULL,0,NULL)`,
        fixture.accountId,
        crypto.randomUUID(),
        fixture.identity.accountGeneration,
        Number.MAX_SAFE_INTEGER + 1,
      );
    });
    expect(await observe(fixture)).toMatchObject({
      state: "UNKNOWN",
      schemaStatus: "SUPPORTED",
      identity: fixture.identity,
      evidence: null,
    });
  });

  it.each(["version", "extra_column", "missing_column"] as const)(
    "fails closed for unsupported or non-exact schemas: %s",
    async (kind) => {
      const fixture = await issueAccount();
      await runInDurableObject(fixture.account, (_instance, state) => {
        if (kind === "version") {
          state.storage.sql.exec(
            "UPDATE _sql_schema_migrations SET version=99 WHERE version=5",
          );
        } else if (kind === "extra_column") {
          state.storage.sql.exec(
            "ALTER TABLE rate_windows ADD COLUMN unexpected_health_column TEXT",
          );
        } else {
          state.storage.sql.exec("ALTER TABLE rate_windows RENAME TO rate_windows_saved");
          state.storage.sql.exec("CREATE TABLE rate_windows (scope TEXT)");
          state.storage.sql.exec("DROP TABLE rate_windows_saved");
        }
      });
      expect(await observe(fixture)).toMatchObject({
        state: "UNKNOWN",
        schemaStatus: "UNSUPPORTED",
        evidence: null,
      });
    },
  );

  it("rejects malformed input, exact namespace mismatch, and identity disagreement", async () => {
    const fixture = await issueAccount();
    expect(await observe(fixture, {
      ...fixture.identity,
      extra: "private",
    } as unknown as OperationIdentity)).toMatchObject({
      state: "UNKNOWN",
      identity: null,
      evidence: null,
    });
    expect(await observe(fixture, {
      ...fixture.identity,
      accountId: crypto.randomUUID(),
    })).toMatchObject({ state: "UNKNOWN", identity: null, evidence: null });

    const disagreed = await issueAccount();
    await runInDurableObject(disagreed.account, (_instance, state) => {
      state.storage.sql.exec(
        "UPDATE account_meta SET generation=? WHERE singleton=1",
        crypto.randomUUID(),
      );
    });
    expect(await observe(disagreed)).toMatchObject({
      state: "UNKNOWN",
      identity: null,
      evidence: null,
    });
  });

  it("fails closed when the source clock regresses", async () => {
    const fixture = await issueAccount();
    await runInDurableObject(fixture.account, (_instance, state) => {
      const observer = new RelayAccount(state, {
        ...env,
        RELAY_OPERATIONS_MODE: "quarantine",
      });
      const clock = vi.spyOn(Date, "now").mockReturnValueOnce(2_000)
        .mockReturnValue(1_000);
      try {
        expect(observer.inspectOperationHealth(fixture.identity)).toMatchObject({
          state: "UNKNOWN",
          sourceObservationAt: 1_000,
          evidence: null,
        });
      } finally {
        clock.mockRestore();
      }
    });
  });

  it.each(["tombstone", "terminal", "control"] as const)(
    "fails closed on %s identity disagreement",
    async (source) => {
      const fixture = await issueAccount();
      await runInDurableObject(fixture.account, (_instance, state) => {
        const wrongGeneration = crypto.randomUUID();
        if (source === "tombstone") {
          state.storage.sql.exec(
            `INSERT INTO account_tombstones(singleton,generation,deleted_at)
             VALUES (1,?,?)`,
            wrongGeneration,
            Date.now(),
          );
        } else if (source === "terminal") {
          state.storage.sql.exec(
            `INSERT INTO terminal_account_deletions
             (singleton,account_id,operation_id,account_generation,state,
              inventory_version,expected_token_count,expected_gateway_count,
              started_at,verified_at,automatic_attempts,next_retry_at,
              pending_reason,inventory_baseline_id,proof_unqualified,
              child_snapshots_json)
             VALUES (1,?,?,?,'PURGING',2,0,0,?,NULL,0,NULL,
                     'cleanup_pending',NULL,0,NULL)`,
            fixture.accountId,
            crypto.randomUUID(),
            wrongGeneration,
            Date.now(),
          );
        } else {
          state.storage.kv.put("operation-control:v1:object:control", {
            version: 1,
            identity: {
              ...fixture.identity,
              accountGeneration: wrongGeneration,
            },
            operationId: crypto.randomUUID(),
            targetBindingHash: "a".repeat(64),
            planHash: "b".repeat(64),
            revision: 1,
            mode: "paused",
            lastAction: "pause",
            lastExpectedRevision: 0,
          });
        }
      });
      expect(await observe(fixture)).toMatchObject({
        state: "UNKNOWN",
        identity: null,
        evidence: null,
      });
    },
  );
});
