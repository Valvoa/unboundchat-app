// SPDX-License-Identifier: MIT
// deno-lint-ignore-file require-await
import { assert, assertEquals, assertRejects, assertThrows } from "@std/assert";
import { createGuardedAuthUserDeletion } from "./auth_deletion.ts";
import { DeletionStepError } from "./cleanup.ts";
import {
  advanceDeletionSaga,
  classifyRelationalRpcError,
  type DeletionOperation,
  type DeletionState,
  type LeaseHeartbeat,
  type SagaDependencies,
  type StorageCleanupPhase,
} from "./saga.ts";
import type { HermesTerminalPendingReason } from "./hermes_terminal_purge.ts";

const STATES: readonly DeletionState[] = [
  "quiescing",
  "external_storage",
  "revenuecat",
  "relational",
  "hermes",
  "auth",
  "verifying",
  "completed",
];

function nextState(state: DeletionState): DeletionState {
  return STATES[STATES.indexOf(state) + 1] ?? "completed";
}

function operation(status: DeletionState): DeletionOperation {
  const hermesVerified = status === "auth" || status === "verifying" ||
    status === "completed";
  return {
    operation_id: "44444444-4444-4444-8444-444444444444",
    user_id: "11111111-1111-4111-8111-111111111111",
    capability_hash: "a".repeat(64),
    caller_kind: "self",
    actor_user_id: "11111111-1111-4111-8111-111111111111",
    status,
    quiesce_until: "2026-07-21T00:00:00.000Z",
    attempt_count: 0,
    hermes_policy: "required",
    hermes_target_origin: "https://relay.example.test",
    hermes_inventory_baseline_id: "baseline-v1",
    hermes_verified: hermesVerified,
    hermes_inventory_version: hermesVerified ? 2 : null,
    hermes_expected_token_count: hermesVerified ? 2 : null,
    hermes_expected_gateway_count: hermesVerified ? 1 : null,
    hermes_started_at_ms: hermesVerified ? 1000 : null,
    hermes_verified_at_ms: hermesVerified ? 2000 : null,
  };
}

class FakeSaga implements SagaDependencies {
  constructor(public value: DeletionOperation) {}

  readonly events: string[] = [];
  failOnceAt: string | null = null;
  failOnceCode: string | null = null;
  leaseBusy = false;
  leaseValid = true;
  storageComplete = true;
  relationalComplete = true;
  revenueCatComplete = true;
  hermesPendingReason: HermesTerminalPendingReason | null = null;
  readonly hermesRequestIntents: Array<boolean | undefined> = [];
  loseHermesCheckpointResponseOnce = false;

  storageResidualRemains = false;
  readonly cleanupPhases: string[] = [];
  readonly cleanupOperations: DeletionOperation[] = [];
  legacyTraversal: string[] | undefined;
  residualsRemain = false;
  authRemains = false;
  authReadinessRelease: Promise<void> | null = null;
  onAuthReadinessEntry: (() => void) | null = null;
  authDeleteStatus = 200;
  authDeleteRejects = false;
  readonly authDeleteTargets: string[] = [];

  private readonly guardedAuthDelete = createGuardedAuthUserDeletion({
    assertReady: async () => {
      this.onAuthReadinessEntry?.();
      this.maybeFail("auth_ready");
      const release = this.authReadinessRelease;
      if (release !== null) await release;
    },
    requestDelete: (userId) => {
      this.maybeFail("auth");
      this.authDeleteTargets.push(userId);
      if (this.authDeleteRejects) {
        return Promise.reject(new TypeError("lost Auth DELETE response"));
      }
      return Promise.resolve(
        new Response(null, { status: this.authDeleteStatus }),
      );
    },
  });

  private maybeFail(point: string): void {
    this.events.push(point);
    if (this.failOnceAt === point) {
      this.failOnceAt = null;
      throw new DeletionStepError(
        this.failOnceCode ?? `INJECTED_${point.toUpperCase()}`,
      );
    }
  }

  now(): Date {
    return new Date("2026-07-21T00:30:00.000Z");
  }

  async acquireLease(
    _operationId: string,
    leaseToken: string,
  ): Promise<DeletionOperation | null> {
    this.events.push("acquire");
    this.maybeFail("acquire");
    if (this.leaseBusy) return null;
    this.value = {
      ...this.value,
      lease_token: leaseToken,
      attempt_count: this.value.attempt_count + 1,
    };
    return this.value;
  }

  async renewLease(
    _operationId: string,
    _leaseToken: string,
  ): Promise<boolean> {
    this.events.push("renew");
    return this.leaseValid;
  }

  async releaseLease(_operationId: string, _leaseToken: string): Promise<void> {
    this.events.push("release");
  }

  async checkpoint(
    _operationId: string,
    _leaseToken: string,
    expected: DeletionState,
    next: DeletionState,
    _progress: Readonly<Record<string, unknown>> = {},
  ): Promise<DeletionOperation> {
    this.maybeFail(`checkpoint_${expected}`);
    assertEquals(this.value.status, expected);
    assertEquals(next, nextState(expected));
    this.value = operation(next);
    if (next === "revenuecat") this.value.revenuecat_customer_ids = null;
    return this.value;
  }

  async persistProgress(
    _operationId: string,
    _leaseToken: string,
    progress: Readonly<Record<string, unknown>>,
  ): Promise<DeletionOperation> {
    this.maybeFail("persist_progress");
    this.value.progress = {
      ...(this.value.progress as Record<string, unknown> | undefined),
      ...progress,
    };
    return this.value;
  }

  async persistRevenueCatSnapshot(
    _operationId: string,
    _leaseToken: string,
    customerIds: readonly string[],
  ): Promise<DeletionOperation> {
    this.maybeFail("snapshot");
    this.value.revenuecat_customer_ids = [...customerIds];
    return this.value;
  }

  async recordFailure(
    _operationId: string,
    _leaseToken: string,
    code: string,
  ): Promise<void> {
    this.events.push(`failure:${code}`);
  }

  async cleanupExternalStorage(
    operation: DeletionOperation,
    heartbeat: LeaseHeartbeat,
    phase: StorageCleanupPhase,
  ) {
    this.cleanupPhases.push(phase);
    this.cleanupOperations.push(structuredClone(operation));
    this.maybeFail("external_storage");
    await heartbeat();
    return {
      complete: this.storageComplete,
      legacyDeleted: 2,
      s3Deleted: 3,
      legacyTraversal: this.legacyTraversal ??
        (this.storageComplete
          ? []
          : [operation.user_id, `${operation.user_id}/nested`]),
    };
  }

  async snapshotRevenueCatCustomers(
    userId: string,
    heartbeat: LeaseHeartbeat,
  ): Promise<readonly string[]> {
    this.maybeFail("revenuecat_snapshot");
    await heartbeat();
    await heartbeat();
    return [userId, "stored-id", "alias-id"];
  }

  async deleteAndVerifyRevenueCatCustomers(
    _customerIds: readonly string[],
    heartbeat: LeaseHeartbeat,
  ): Promise<boolean> {
    this.maybeFail("revenuecat_delete");
    await heartbeat();
    await heartbeat();
    assert(
      this.events.indexOf("snapshot") <
        this.events.indexOf("revenuecat_delete"),
    );
    return this.revenueCatComplete;
  }

  async deleteRelationalData(
    _operationId: string,
    _leaseToken: string,
  ) {
    this.maybeFail("relational");
    return {
      complete: this.relationalComplete,
      deleted: { sync_messages: 2 },
    };
  }

  async deleteAuthUser(
    current: DeletionOperation,
    leaseToken: string,
    heartbeat: LeaseHeartbeat,
  ): Promise<void> {
    await this.guardedAuthDelete(current, leaseToken, heartbeat);
  }

  async runHermesTerminalPurge(
    _operation: DeletionOperation,
    _leaseToken: string,
    heartbeat: LeaseHeartbeat,
    intent?: { retryHermesCleanup: boolean },
  ) {
    this.hermesRequestIntents.push(intent?.retryHermesCleanup);
    this.maybeFail("hermes_bind");
    await heartbeat();
    this.maybeFail("hermes_request");
    await heartbeat();
    if (this.hermesPendingReason !== null) {
      const reason = this.hermesPendingReason;
      return {
        kind: "pending" as const,
        operation: this.value,
        pending: {
          accountId: this.value.user_id,
          operationId: this.value.operation_id,
          state: "PURGING" as const,
          verified: false as const,
          inventoryVersion: 2 as const,
          startedAt: 1000,
          reason,
          retryable: reason === "cleanup_pending" ||
            reason === "cleanup_retry",
          retryAfterSeconds: 1,
        },
      };
    }
    this.maybeFail("hermes_checkpoint");
    this.value = operation("auth");
    if (this.loseHermesCheckpointResponseOnce) {
      this.loseHermesCheckpointResponseOnce = false;
      throw new DeletionStepError("HERMES_CHECKPOINT_RESPONSE_LOST");
    }
    return {
      kind: "completed" as const,
      operation: this.value,
      proof: {
        accountId: this.value.user_id,
        operationId: this.value.operation_id,
        state: "COMPLETED" as const,
        verified: true as const,
        inventoryVersion: 2 as const,
        accountGeneration: "55555555-5555-4555-8555-555555555555",
        expectedTokenCount: 2,
        expectedGatewayCount: 1,
        startedAt: 1000,
        verifiedAt: 2000,
        inventoryBaselineId: "baseline-v1",
      },
    };
  }

  async verifyTerminalState(
    _operation: DeletionOperation,
    heartbeat: LeaseHeartbeat,
  ) {
    this.maybeFail("verifying");
    await heartbeat();
    return {
      authAbsent: !this.authRemains,
      legacyStorageEmpty: !this.storageResidualRemains,
      revenueCatAbsent: true,
      relationalResiduals: { sync_messages: this.residualsRemain ? 1 : 0 },
      s3Empty: true,
    };
  }
}

Deno.test("quiescing returns 202 progress without taking a lease", async () => {
  const pending = operation("quiescing");
  pending.quiesce_until = "2026-07-21T01:00:00.000Z";
  const fake = new FakeSaga(pending);
  const result = await advanceDeletionSaga(pending, fake);
  assertEquals(result.kind, "pending");
  if (result.kind === "pending") assertEquals(result.reason, "quiescing");
  assertEquals(fake.events, []);
});

Deno.test("lease contention returns pending and lease expiry fails closed", async () => {
  const busy = new FakeSaga(operation("external_storage"));
  busy.leaseBusy = true;
  const busyResult = await advanceDeletionSaga(busy.value, busy);
  assertEquals(busyResult.kind, "pending");
  if (busyResult.kind === "pending") {
    assertEquals(busyResult.reason, "lease_busy");
  }

  const expired = new FakeSaga(operation("external_storage"));
  expired.leaseValid = false;
  const expiredResult = await advanceDeletionSaga(expired.value, expired);
  assertEquals(expiredResult.kind, "failed");
  if (expiredResult.kind === "failed") {
    assertEquals(expiredResult.errorCode, "LEASE_LOST");
    assertEquals(expiredResult.retryable, true);
  }
  assert(!expired.events.includes("external_storage"));
});

Deno.test("bounded storage returns pending until first-page drain is empty", async () => {
  const fake = new FakeSaga(operation("external_storage"));
  fake.storageComplete = false;
  const result = await advanceDeletionSaga(fake.value, fake);
  assertEquals(result.kind, "pending");
  if (result.kind === "pending") {
    assertEquals(result.reason, "storage_remaining");
  }
  assertEquals(fake.value.status, "external_storage");
  assertEquals(fake.value.progress, {
    legacy_storage_traversal: [
      fake.value.user_id,
      `${fake.value.user_id}/nested`,
    ],
  });
});

Deno.test("long provider phases renew their lease while work advances", async () => {
  const fake = new FakeSaga(operation("external_storage"));
  const result = await advanceDeletionSaga(fake.value, fake);
  assertEquals(result.kind, "completed");
  assert(fake.events.filter((event) => event === "renew").length >= 12);
});

Deno.test("malformed persisted RevenueCat snapshots fail closed", async () => {
  const invalid = operation("revenuecat");
  invalid.revenuecat_customer_ids = ["alias-without-account-id"];
  const fake = new FakeSaga(invalid);
  const result = await advanceDeletionSaga(invalid, fake);
  assertEquals(result.kind, "failed");
  if (result.kind === "failed") {
    assertEquals(result.errorCode, "INVALID_REVENUECAT_SNAPSHOT");
    assertEquals(result.retryable, false);
  }
  assert(!fake.events.includes("revenuecat_delete"));
});

Deno.test("bounded relational cleanup stays durable until every page is empty", async () => {
  const fake = new FakeSaga(operation("relational"));
  fake.relationalComplete = false;
  const result = await advanceDeletionSaga(fake.value, fake);
  assertEquals(result.kind, "pending");
  if (result.kind === "pending") {
    assertEquals(result.reason, "relational_remaining");
  }
  assertEquals(fake.value.status, "relational");
  assert(fake.events.includes("release"));
});

Deno.test("relational completion waits for verified Hermes terminal purge before Auth", async () => {
  const fake = new FakeSaga(operation("relational"));
  fake.hermesPendingReason = "cleanup_pending";

  const result = await advanceDeletionSaga(fake.value, fake);

  assertEquals(result.kind, "pending");
  if (result.kind === "pending") {
    assertEquals(result.reason, "cleanup_pending");
  }
  assertEquals(fake.events.includes("auth"), false);
});

Deno.test("paused Hermes reasons stay pending without Auth deletion", async () => {
  for (
    const reason of [
      "inventory_unqualified",
      "automatic_retries_exhausted",
    ] as const
  ) {
    const fake = new FakeSaga(operation("hermes"));
    fake.hermesPendingReason = reason;
    const result = await advanceDeletionSaga(fake.value, fake);
    assertEquals(result.kind, "pending");
    if (result.kind === "pending") {
      assertEquals(result.reason, reason);
      assertEquals(result.retryable, false);
    }
    assertEquals(fake.events.includes("auth"), false);
  }
});

Deno.test("explicit Hermes retry intent reaches the purge dependency once", async () => {
  const fake = new FakeSaga(operation("hermes"));
  fake.hermesPendingReason = "automatic_retries_exhausted";

  const result = await (
    advanceDeletionSaga as unknown as (
      initial: DeletionOperation,
      dependencies: SagaDependencies,
      intent: { retryHermesCleanup: boolean },
    ) => ReturnType<typeof advanceDeletionSaga>
  )(fake.value, fake, { retryHermesCleanup: true });

  assertEquals(result.kind, "pending");
  assertEquals(fake.hermesRequestIntents, [true]);
});

Deno.test("Hermes binding and proof checkpoint precede Auth readiness", async () => {
  const fake = new FakeSaga(operation("hermes"));

  const result = await advanceDeletionSaga(fake.value, fake);

  assertEquals(result.kind, "completed");
  assert(
    fake.events.indexOf("hermes_bind") <
      fake.events.indexOf("hermes_request"),
  );
  assert(
    fake.events.indexOf("hermes_checkpoint") <
      fake.events.indexOf("auth_ready"),
  );
  assert(
    fake.events.indexOf("auth_ready") < fake.events.indexOf("auth"),
  );
});

Deno.test("real Auth guard holds normal and repair DELETE until ready", async () => {
  for (const state of ["auth", "verifying"] as const) {
    let releaseReadiness!: () => void;
    const readinessGate = new Promise<void>((resolve) => {
      releaseReadiness = resolve;
    });
    let observeReadinessEntry!: () => void;
    const readinessEntry = new Promise<void>((resolve) => {
      observeReadinessEntry = resolve;
    });
    const fake = new FakeSaga(operation(state));
    fake.authRemains = state === "verifying";
    fake.authReadinessRelease = readinessGate;
    fake.onAuthReadinessEntry = observeReadinessEntry;

    const resultPromise = advanceDeletionSaga(fake.value, fake);
    try {
      const first = await Promise.race([
        readinessEntry.then(() => "readiness" as const),
        resultPromise.then(() => "saga" as const),
      ]);
      assertEquals(
        first,
        "readiness",
        `${state}: saga settled before readiness`,
      );
      assertEquals(fake.authDeleteTargets, [], state);
    } finally {
      releaseReadiness();
    }
    const result = await resultPromise;
    assertEquals(result.kind, state === "auth" ? "completed" : "pending");
    assertEquals(fake.authDeleteTargets, [fake.value.user_id], state);
  }
});

Deno.test("real Auth guard rejection blocks normal and repair DELETE", async () => {
  for (const state of ["auth", "verifying"] as const) {
    const fake = new FakeSaga(operation(state));
    fake.authRemains = state === "verifying";
    fake.failOnceAt = "auth_ready";
    fake.failOnceCode = "HERMES_AUTH_NOT_READY";

    const result = await advanceDeletionSaga(fake.value, fake);

    assertEquals(result.kind, "failed", state);
    if (result.kind === "failed") {
      assertEquals(result.errorCode, "HERMES_AUTH_NOT_READY", state);
    }
    assertEquals(fake.authDeleteTargets, [], state);
  }
});

Deno.test("real Auth guard deletes only operation user on both paths", async () => {
  for (const state of ["auth", "verifying"] as const) {
    const fake = new FakeSaga(operation(state));
    fake.authRemains = state === "verifying";

    const result = await advanceDeletionSaga(fake.value, fake);

    assertEquals(result.kind, state === "auth" ? "completed" : "pending");
    assertEquals(fake.authDeleteTargets, [fake.value.user_id], state);
    assert(
      fake.events.indexOf("auth_ready") < fake.events.indexOf("auth"),
      state,
    );
  }
});

Deno.test("real Auth guard accepts 404 after a guarded DELETE", async () => {
  const fake = new FakeSaga(operation("auth"));
  fake.authDeleteStatus = 404;

  const result = await advanceDeletionSaga(fake.value, fake);

  assertEquals(result.kind, "completed");
  assertEquals(fake.authDeleteTargets, [fake.value.user_id]);
});

Deno.test("lost Auth DELETE response remains retryable and does not advance", async () => {
  const fake = new FakeSaga(operation("auth"));
  fake.authDeleteRejects = true;

  const result = await advanceDeletionSaga(fake.value, fake);

  assertEquals(result.kind, "failed");
  if (result.kind === "failed") {
    assertEquals(result.errorCode, "AUTH_DELETE_FAILED");
    assertEquals(result.retryable, true);
  }
  assertEquals(fake.value.status, "auth");
  assertEquals(fake.authDeleteTargets, [fake.value.user_id]);
});

Deno.test("Auth guard heartbeat failures fence DELETE and result handling", async () => {
  const current = operation("auth");
  const events: string[] = [];
  const deleteAuthUser = createGuardedAuthUserDeletion({
    assertReady: async () => {
      events.push("ready");
    },
    requestDelete: (userId) => {
      events.push(`delete:${userId}`);
      return Promise.resolve(new Response(null, { status: 200 }));
    },
  });

  await assertRejects(
    () =>
      deleteAuthUser(current, "lease", async () => {
        events.push("heartbeat:first");
        throw new DeletionStepError("LEASE_LOST");
      }),
    DeletionStepError,
    "LEASE_LOST",
  );
  assertEquals(events, ["heartbeat:first"]);

  events.length = 0;
  let heartbeats = 0;
  await assertRejects(
    () =>
      deleteAuthUser(current, "lease", async () => {
        heartbeats++;
        events.push(`heartbeat:${heartbeats}`);
        if (heartbeats === 2) throw new DeletionStepError("LEASE_LOST");
      }),
    DeletionStepError,
    "LEASE_LOST",
  );
  assertEquals(events, [
    "heartbeat:1",
    "ready",
    `delete:${current.user_id}`,
    "heartbeat:2",
  ]);
});

Deno.test("Auth guard requires its readiness callback", () => {
  assertThrows(
    () =>
      createGuardedAuthUserDeletion(
        {
          requestDelete: () => Promise.resolve(new Response(null)),
        } as unknown as Parameters<typeof createGuardedAuthUserDeletion>[0],
      ),
    TypeError,
    "Auth deletion dependencies are required",
  );
});

Deno.test("a lost Hermes proof checkpoint response resumes from durable Auth", async () => {
  const fake = new FakeSaga(operation("hermes"));
  fake.loseHermesCheckpointResponseOnce = true;

  const first = await advanceDeletionSaga(fake.value, fake);
  assertEquals(first.kind, "failed");
  assertEquals(fake.value.status, "auth");
  assertEquals(fake.events.includes("auth"), false);

  const second = await advanceDeletionSaga(fake.value, fake);
  assertEquals(second.kind, "completed");
  assert(
    fake.events.indexOf("hermes_checkpoint") <
      fake.events.indexOf("auth_ready"),
  );
});

Deno.test("missing storage configuration is a sanitized terminal failure", async () => {
  const fake = new FakeSaga(operation("external_storage"));
  fake.failOnceAt = "external_storage";
  fake.failOnceCode = "MISSING_BLOB_STORE_CONFIG";
  const result = await advanceDeletionSaga(fake.value, fake);
  assertEquals(result.kind, "failed");
  if (result.kind === "failed") {
    assertEquals(result.errorCode, "MISSING_BLOB_STORE_CONFIG");
    assertEquals(result.retryable, false);
    assertEquals(result.retryAfterSeconds, 5);
  }
});

Deno.test("lease acquisition failures are sanitized instead of escaping", async () => {
  const fake = new FakeSaga(operation("external_storage"));
  fake.failOnceAt = "acquire";
  fake.failOnceCode = "DATABASE_IDENTIFIER secret-value";
  const result = await advanceDeletionSaga(fake.value, fake);
  assertEquals(result.kind, "failed");
  if (result.kind === "failed") {
    assertEquals(result.errorCode, "DATABASE_IDENTIFIER_SECRET_VALUE");
  }
});

Deno.test("RevenueCat aliases are snapshotted before delete", async () => {
  const fake = new FakeSaga(operation("revenuecat"));
  const result = await advanceDeletionSaga(fake.value, fake);
  assertEquals(result.kind, "completed");
  assert(
    fake.events.indexOf("snapshot") < fake.events.indexOf("revenuecat_delete"),
  );
});

Deno.test("queued RevenueCat deletion stays pending until DELETE is absent", async () => {
  const fake = new FakeSaga(operation("revenuecat"));
  fake.revenueCatComplete = false;
  const result = await advanceDeletionSaga(fake.value, fake);
  assertEquals(result.kind, "pending");
  if (result.kind === "pending") {
    assertEquals(result.reason, "revenuecat_pending");
  }
  assertEquals(fake.value.status, "revenuecat");
  assert(fake.events.includes("release"));
});

Deno.test("crash and retry at every checkpoint and side-effect step", async () => {
  const crashPoints: Array<[DeletionState, string]> = [
    ["quiescing", "checkpoint_quiescing"],
    ["external_storage", "external_storage"],
    ["external_storage", "checkpoint_external_storage"],
    ["revenuecat", "revenuecat_snapshot"],
    ["revenuecat", "snapshot"],
    ["revenuecat", "revenuecat_delete"],
    ["relational", "relational"],
    ["hermes", "hermes_bind"],
    ["hermes", "hermes_request"],
    ["hermes", "hermes_checkpoint"],
    ["auth", "auth_ready"],
    ["auth", "auth"],
    ["verifying", "verifying"],
    ["verifying", "checkpoint_verifying"],
  ];
  for (const [state, point] of crashPoints) {
    const fake = new FakeSaga(operation(state));
    fake.failOnceAt = point;
    const first = await advanceDeletionSaga(fake.value, fake);
    assertEquals(first.kind, "failed", point);
    const second = await advanceDeletionSaga(fake.value, fake);
    assertEquals(second.kind, "completed", point);
  }
});

Deno.test("Auth DELETE rejection is retryable and never advances", async () => {
  const fake = new FakeSaga(operation("auth"));
  fake.authDeleteStatus = 503;
  const result = await advanceDeletionSaga(fake.value, fake);
  assertEquals(result.kind, "failed");
  if (result.kind === "failed") {
    assertEquals(result.errorCode, "AUTH_DELETE_FAILED");
    assertEquals(result.retryable, true);
  }
  assertEquals(fake.value.status, "auth");
});

Deno.test("verification residual triggers a bounded cleanup sweep", async () => {
  const fake = new FakeSaga(operation("verifying"));
  fake.residualsRemain = true;
  const result = await advanceDeletionSaga(fake.value, fake);
  assertEquals(result.kind, "pending");
  if (result.kind === "pending") {
    assertEquals(result.reason, "verification_residual");
  }
  assertEquals(fake.value.status, "verifying");
  assert(fake.events.includes("relational"));
  assertEquals(fake.value.progress, { verifying_attempts: 1 });
  assertEquals(fake.cleanupPhases, []);
  assert(fake.events.includes("release"));
});

Deno.test("verification repair asserts Hermes proof before deleting Auth", async () => {
  const fake = new FakeSaga(operation("verifying"));
  fake.authRemains = true;

  const result = await advanceDeletionSaga(fake.value, fake);

  assertEquals(result.kind, "pending");
  assert(
    fake.events.indexOf("auth_ready") < fake.events.indexOf("auth"),
  );
});

Deno.test("verification residual exhaustion is terminal and greppable", async () => {
  const exhausted = operation("verifying");
  exhausted.progress = { verifying_attempts: 5 };
  const fake = new FakeSaga(exhausted);
  fake.residualsRemain = true;

  const result = await advanceDeletionSaga(fake.value, fake);

  assertEquals(result.kind, "failed");
  if (result.kind === "failed") {
    assertEquals(result.errorCode, "VERIFICATION_RESIDUAL_EXHAUSTED");
    assertEquals(result.retryable, false);
  }
  assertEquals(fake.value.status, "verifying");
  assert(!fake.events.includes("relational"));
  assert(
    fake.events.includes("failure:VERIFICATION_RESIDUAL_EXHAUSTED"),
  );
});

Deno.test("overall leased-attempt cap terminates persistent transient errors", async () => {
  const exhausted = operation("auth");
  exhausted.attempt_count = 25;
  const fake = new FakeSaga(exhausted);
  fake.failOnceAt = "auth";
  fake.failOnceCode = "AUTH_DELETE_FAILED";

  const result = await advanceDeletionSaga(fake.value, fake);

  assertEquals(result.kind, "failed");
  if (result.kind === "failed") {
    assertEquals(result.errorCode, "AUTH_DELETE_FAILED");
    assertEquals(result.retryable, false);
  }
});

Deno.test("storage cleanup receives the phase for initial and verification work", async () => {
  const initial = new FakeSaga(operation("external_storage"));
  assertEquals(
    (await advanceDeletionSaga(initial.value, initial)).kind,
    "completed",
  );
  assertEquals(initial.cleanupPhases, ["initial"]);
  const repair = new FakeSaga(operation("verifying"));
  repair.storageResidualRemains = true;
  assertEquals(
    (await advanceDeletionSaga(repair.value, repair)).kind,
    "pending",
  );
  assertEquals(repair.cleanupPhases, ["verification"]);
});

Deno.test("verification persists the returned repair cursor", async () => {
  const fake = new FakeSaga(operation("verifying"));
  fake.storageResidualRemains = true;
  fake.legacyTraversal = [fake.value.user_id, `${fake.value.user_id}/a`];
  assertEquals((await advanceDeletionSaga(fake.value, fake)).kind, "pending");
  assertEquals(fake.value.progress, {
    verifying_attempts: 1,
    verification_storage_traversal: fake.legacyTraversal,
  });
});

Deno.test("interrupted verification repair receives and replaces its saved cursor", async () => {
  const current = operation("verifying");
  const saved = [current.user_id, `${current.user_id}/a`];
  current.progress = {
    verifying_attempts: 1,
    verification_storage_traversal: saved,
  };
  const fake = new FakeSaga(current);
  fake.storageResidualRemains = true;
  fake.storageComplete = false;
  fake.legacyTraversal = [current.user_id, `${current.user_id}/b`];
  assertEquals((await advanceDeletionSaga(fake.value, fake)).kind, "pending");
  assertEquals(fake.cleanupOperations[0].progress, {
    verifying_attempts: 1,
    verification_storage_traversal: saved,
  });
  assertEquals(fake.cleanupPhases, ["verification"]);
  assertEquals(fake.value.progress, {
    verifying_attempts: 2,
    verification_storage_traversal: fake.legacyTraversal,
  });
});

Deno.test("verified final absence completes without storage cleanup", async () => {
  const fake = new FakeSaga(operation("verifying"));
  assertEquals((await advanceDeletionSaga(fake.value, fake)).kind, "completed");
  assertEquals(fake.value.status, "completed");
  assertEquals(fake.cleanupPhases, []);
});

const UNALLOWLISTED = "unallowlisted_auth_user_table";
const MISSING_OWNER = "deletion_owner_column_missing";
const UNALLOWLISTED_KEY =
  "relational_cut_unallowlisted_auth_user_table_retried";
const MISSING_OWNER_KEY =
  "relational_cut_deletion_owner_column_missing_retried";
const RPC_DETAIL = "private_table_sentinel";
const RPC_HINT = "private_hint_sentinel";

class CutReceiptSaga extends FakeSaga {
  fault?: DeletionStepError;
  writeMode: "normal" | "stale" | "missing" | "lost" | "unreadable" = "normal";
  readonly tokens: string[] = [];
  readonly writes: Array<{
    operationId: string;
    token: string;
    progress: Record<string, unknown>;
  }> = [];
  readonly failures: Array<{ token: string; code: string }> = [];
  readonly diagnostics: Array<
    Parameters<NonNullable<SagaDependencies["logRelationalCut"]>>[0]
  > = [];
  onDiagnostic?: () => void;
  uncommittedProgressReply?: (reply: DeletionOperation) => DeletionOperation;

  logRelationalCut(event: typeof this.diagnostics[number]) {
    this.diagnostics.push(event);
    this.onDiagnostic?.();
  }

  override async acquireLease(id: string, token: string) {
    assertEquals(id, this.value.operation_id);
    assert(!this.value.lease_token);
    this.tokens.push(token);
    return await super.acquireLease(id, token);
  }

  override async checkpoint(
    id: string,
    token: string,
    expected: DeletionState,
    next: DeletionState,
    progress: Readonly<Record<string, unknown>> = {},
  ) {
    assertEquals(id, this.value.operation_id);
    assertEquals(token, this.value.lease_token);
    assertEquals(expected, this.value.status);
    this.value = {
      ...this.value,
      status: next,
      progress: { ...this.value.progress as object, ...progress },
      lease_token: next === "completed" ? null : token,
    };
    return this.value;
  }

  override async persistProgress(
    operationId: string,
    token: string,
    progress: Readonly<Record<string, unknown>>,
  ) {
    this.writes.push({ operationId, token, progress });
    assertEquals(operationId, this.value.operation_id);
    if (this.writeMode === "stale") {
      // A replacement holder wins before the old holder attempts the write.
      this.value = { ...this.value, lease_token: "replacement_token_sentinel" };
    }
    if (token !== this.value.lease_token) {
      throw {
        code: "PT409",
        message: "deletion_lease_lost",
        details: RPC_DETAIL,
      };
    }
    if (this.writeMode === "missing") return structuredClone(this.value);
    if (this.uncommittedProgressReply) {
      // Simulate a bad confirmation without changing the durable receipt.
      return this.uncommittedProgressReply({
        ...this.value,
        progress: { ...this.value.progress as object, ...progress },
      });
    }
    this.value = {
      ...this.value,
      progress: { ...this.value.progress as object, ...progress },
    };
    if (this.writeMode === "lost") throw new TypeError(RPC_DETAIL);
    if (this.writeMode === "unreadable") {
      return {
        ...this.value,
        get progress(): unknown {
          throw new Error(RPC_DETAIL);
        },
      };
    }
    return this.value;
  }

  override async recordFailure(id: string, token: string, code: string) {
    assertEquals(id, this.value.operation_id);
    this.failures.push({ token, code });
    if (token === this.value.lease_token) {
      this.value = { ...this.value, lease_token: null };
    }
  }

  override async deleteRelationalData(id: string, token: string) {
    if (this.fault) throw this.fault;
    return await super.deleteRelationalData(id, token);
  }

  override async verifyTerminalState(
    current: DeletionOperation,
    heartbeat: LeaseHeartbeat,
  ) {
    if (this.fault) throw this.fault;
    return await super.verifyTerminalState(current, heartbeat);
  }
}

function cutFault(
  code: "RELATIONAL_DELETE_FAILED" | "RELATIONAL_VERIFY_FAILED",
  message: string,
) {
  return classifyRelationalRpcError(code, {
    code: "P0001",
    message,
    details: RPC_DETAIL,
    hint: RPC_HINT,
  });
}

Deno.test("migration-cut relational failures remain retryable after lease attempt 25", async (t) => {
  for (
    const [stage, code] of [
      ["relational", "RELATIONAL_DELETE_FAILED"],
      ["verifying", "RELATIONAL_VERIFY_FAILED"],
    ] as const
  ) {
    for (const signature of [UNALLOWLISTED, MISSING_OWNER]) {
      await t.step(`${stage}: ${signature}`, async () => {
        const fake = new CutReceiptSaga({
          ...operation(stage),
          attempt_count: 25,
        });
        fake.fault = cutFault(code, signature);
        const result = await advanceDeletionSaga(fake.value, fake);

        assert(result.kind === "failed");
        assertEquals(result.operation.attempt_count, 26);
        assertEquals(result.operation.status, stage);
        assertEquals(result.errorCode, code);
        assertEquals(fake.failures, [{ token: fake.tokens[0], code }]);
        assertEquals(result.retryable, true);
        assertEquals(result.retryAfterSeconds, 5);
      });
    }
  }
});

Deno.test("cut allowances survive fresh leases, unrelated progress and checkpoint through recovery", async () => {
  const fake = new CutReceiptSaga({
    ...operation("relational"),
    hermes_policy: "pre_hermes_not_applicable",
    attempt_count: 24,
    progress: { existing: "progress_sentinel" },
  });
  const code = "RELATIONAL_DELETE_FAILED";
  const initial = structuredClone(fake.value);
  const originalNow = performance.now;
  let elapsed = 0;
  performance.now = () => elapsed;
  fake.onDiagnostic = () => {
    elapsed += 7;
  };
  try {
    for (
      const [signature, count, retryable] of [
        [UNALLOWLISTED, 25, true],
        [UNALLOWLISTED, 26, true],
        [MISSING_OWNER, 27, true],
        [UNALLOWLISTED, 28, false],
        [MISSING_OWNER, 29, false],
      ] as const
    ) {
      fake.fault = cutFault(code, signature);
      // The incoming candidate can lag the receipt loaded under the lease.
      const result = await advanceDeletionSaga(initial, fake);
      assert(result.kind === "failed");
      assertEquals(result.retryable, retryable);
      assertEquals(result.operation.attempt_count, count);
      assertEquals(result.operation.capability_hash, initial.capability_hash);
      assertEquals(fake.value.lease_token, null);
      if (count === 25) {
        assertEquals(fake.writes, []);
        assertEquals(fake.diagnostics, []);
      } else {
        const fields = {
          operation_id: initial.operation_id,
          stage: "relational",
          attempt_count: count,
          code,
          signature,
        } as const;
        assertEquals(fake.diagnostics.slice(-2), [
          { ...fields, event: "account_deletion.relational_cut.started" },
          {
            ...fields,
            ...(retryable
              ? {
                event: "account_deletion.relational_cut.degraded",
                decision: "retry_granted",
              }
              : {
                event: "account_deletion.relational_cut.failed",
                decision: "retry_exhausted",
              }),
            elapsed_ms: 7,
          },
        ]);
      }
    }
  } finally {
    performance.now = originalNow;
  }
  assertEquals(new Set(fake.tokens).size, 5);
  assertEquals(fake.writes, [
    {
      operationId: initial.operation_id,
      token: fake.tokens[1],
      progress: { [UNALLOWLISTED_KEY]: true },
    },
    {
      operationId: initial.operation_id,
      token: fake.tokens[2],
      progress: { [MISSING_OWNER_KEY]: true },
    },
  ]);
  assertEquals(fake.failures, fake.tokens.map((token) => ({ token, code })));

  const patchLease = crypto.randomUUID();
  await fake.acquireLease(initial.operation_id, patchLease);
  await fake.persistProgress(initial.operation_id, patchLease, {
    unrelated: 3,
  });
  await fake.recordFailure(initial.operation_id, patchLease, code);
  fake.fault = undefined;
  const completed = await advanceDeletionSaga(initial, fake);
  assertEquals(completed.kind, "completed");
  assertEquals(completed.operation.operation_id, initial.operation_id);
  assertEquals(completed.operation.attempt_count, 31);
  assertEquals(completed.operation.progress, {
    existing: "progress_sentinel",
    unrelated: 3,
    [UNALLOWLISTED_KEY]: true,
    [MISSING_OWNER_KEY]: true,
    relational_rows_deleted: { sync_messages: 2 },
  });
});

Deno.test("a one-shot cut at attempt 101 resumes and completes the same receipt", async () => {
  const fake = new CutReceiptSaga({
    ...operation("verifying"),
    attempt_count: 100,
  });
  fake.fault = cutFault("RELATIONAL_VERIFY_FAILED", MISSING_OWNER);
  const initial = fake.value;
  const result = await advanceDeletionSaga(initial, fake);
  assert(result.kind === "failed");
  assertEquals(result.operation.attempt_count, 101);
  assertEquals(result.retryable, true);

  fake.fault = undefined;
  const completed = await advanceDeletionSaga(initial, fake);
  assertEquals(completed.kind, "completed");
  assertEquals(completed.operation.operation_id, initial.operation_id);
  assertEquals(completed.operation.attempt_count, 102);
  assertEquals(completed.operation.progress, { [MISSING_OWNER_KEY]: true });
});

Deno.test("unconfirmed cut progress yields a terminal outcome even when telemetry throws", async (t) => {
  for (const mode of ["stale", "missing", "lost", "unreadable"] as const) {
    await t.step(mode, async () => {
      const fake = new CutReceiptSaga({
        ...operation("verifying"),
        attempt_count: 25,
        progress: { existing: "progress_sentinel" },
      });
      const code = "RELATIONAL_VERIFY_FAILED";
      fake.fault = cutFault(code, MISSING_OWNER);
      fake.writeMode = mode;
      fake.onDiagnostic = () => {
        throw new Error("telemetry_sentinel");
      };
      const result = await advanceDeletionSaga(fake.value, fake);
      assert(result.kind === "failed");
      assertEquals(result.errorCode, code);
      assertEquals(result.retryable, false);
      assertEquals(fake.failures, [{ token: fake.tokens[0], code }]);
      assertEquals(fake.writes, [{
        operationId: fake.value.operation_id,
        token: fake.tokens[0],
        progress: { [MISSING_OWNER_KEY]: true },
      }]);
      const fields = {
        operation_id: fake.value.operation_id,
        stage: "verifying",
        attempt_count: 26,
        code,
        signature: MISSING_OWNER,
      } as const;
      assertEquals(fake.diagnostics.length, 2);
      const [start, decision] = fake.diagnostics;
      assert("elapsed_ms" in decision);
      const { elapsed_ms, ...record } = decision;
      assert(elapsed_ms >= 0);
      assertEquals(start, {
        ...fields,
        event: "account_deletion.relational_cut.started",
      });
      assertEquals(record, {
        ...fields,
        event: "account_deletion.relational_cut.failed",
        decision: "retry_progress_unconfirmed",
        reason: mode === "stale" ? "stale_fence" : "confirmation_unknown",
      });
      const diagnostics = JSON.stringify(fake.diagnostics);
      for (
        const sentinel of [
          RPC_DETAIL,
          RPC_HINT,
          "progress_sentinel",
          "telemetry_sentinel",
          "replacement_token_sentinel",
          fake.tokens[0],
          fake.value.user_id,
          fake.value.capability_hash,
        ]
      ) {
        assert(!diagnostics.includes(sentinel));
      }
      const committed = mode === "lost" || mode === "unreadable";
      assertEquals(fake.value.progress, {
        existing: "progress_sentinel",
        ...(committed ? { [MISSING_OWNER_KEY]: true } : {}),
      });
      if (mode === "stale") {
        assertEquals(fake.value.lease_token, "replacement_token_sentinel");
      }
      if (committed) {
        fake.writeMode = "normal";
        const next = await advanceDeletionSaga(fake.value, fake);
        assert(next.kind === "failed");
        assertEquals(next.retryable, false);
        assertEquals(fake.writes.length, 1);
        assert(fake.tokens[0] !== fake.tokens[1]);
        const exhausted = fake.diagnostics.at(-1);
        assert(exhausted && "decision" in exhausted);
        assertEquals(exhausted.decision, "retry_exhausted");
      }
    });
  }
});

Deno.test("failing telemetry preserves a confirmed cut retry and its exhaustion", async () => {
  const fake = new CutReceiptSaga({
    ...operation("relational"),
    attempt_count: 25,
  });
  const code = "RELATIONAL_DELETE_FAILED";
  fake.fault = cutFault(code, UNALLOWLISTED);
  fake.onDiagnostic = () => {
    throw new Error("telemetry_sentinel");
  };
  const initial = fake.value;

  const reserved = await advanceDeletionSaga(initial, fake);
  assert(reserved.kind === "failed");
  assertEquals(reserved.operation.attempt_count, 26);
  assertEquals(reserved.errorCode, code);
  assertEquals(reserved.retryable, true);
  assertEquals(reserved.retryAfterSeconds, 5);
  assertEquals(fake.value.progress, { [UNALLOWLISTED_KEY]: true });
  assertEquals(fake.value.lease_token, null);

  const exhausted = await advanceDeletionSaga(initial, fake);
  assert(exhausted.kind === "failed");
  assertEquals(exhausted.operation.attempt_count, 27);
  assertEquals(exhausted.errorCode, code);
  assertEquals(exhausted.retryable, false);
  assertEquals(fake.value.progress, { [UNALLOWLISTED_KEY]: true });
  assertEquals(fake.value.lease_token, null);
  assert(fake.tokens[0] !== fake.tokens[1]);
  assertEquals(fake.writes, [{
    operationId: initial.operation_id,
    token: fake.tokens[0],
    progress: { [UNALLOWLISTED_KEY]: true },
  }]);
  assertEquals(fake.failures, fake.tokens.map((token) => ({ token, code })));
  assertEquals(
    fake.diagnostics.map((event) =>
      "decision" in event ? event.decision : event.event
    ),
    [
      "account_deletion.relational_cut.started",
      "retry_granted",
      "account_deletion.relational_cut.started",
      "retry_exhausted",
    ],
  );
});

Deno.test("cut retry confirmation requires the same operation, current token and literal true marker", async (t) => {
  const invalidReplies: Record<
    string,
    (receipt: DeletionOperation) => DeletionOperation
  > = {
    "wrong operation": (receipt) => ({
      ...receipt,
      operation_id: "88888888-8888-4888-8888-888888888888",
    }),
    "wrong token": (receipt) => ({
      ...receipt,
      lease_token: crypto.randomUUID(),
    }),
    "string marker": (receipt) => ({
      ...receipt,
      progress: { [UNALLOWLISTED_KEY]: "true" },
    }),
    "number marker": (receipt) => ({
      ...receipt,
      progress: { [UNALLOWLISTED_KEY]: 1 },
    }),
  };
  for (const [label, invalidReply] of Object.entries(invalidReplies)) {
    await t.step(label, async () => {
      const initial = {
        ...operation("relational"),
        attempt_count: 25,
        progress: { existing: "progress_sentinel" },
      };
      const fake = new CutReceiptSaga(initial);
      const code = "RELATIONAL_DELETE_FAILED";
      fake.fault = cutFault(code, UNALLOWLISTED);
      fake.uncommittedProgressReply = invalidReply;

      const rejected = await advanceDeletionSaga(initial, fake);
      assert(rejected.kind === "failed");
      assertEquals(rejected.operation.attempt_count, 26);
      assertEquals(rejected.errorCode, code);
      assertEquals(rejected.retryable, false);
      assertEquals(fake.value.progress, initial.progress);
      assertEquals(fake.value.lease_token, null);
      const decision = fake.diagnostics.at(-1);
      assert(decision && "reason" in decision);
      assertEquals(decision.decision, "retry_progress_unconfirmed");
      assertEquals(decision.reason, "confirmation_unknown");

      fake.uncommittedProgressReply = undefined;
      const reserved = await advanceDeletionSaga(initial, fake);
      assert(reserved.kind === "failed");
      assertEquals(reserved.operation.attempt_count, 27);
      assertEquals(reserved.retryable, true);
      assertEquals(fake.value.progress, {
        ...initial.progress,
        [UNALLOWLISTED_KEY]: true,
      });
      assert(fake.tokens[0] !== fake.tokens[1]);
      assertEquals(
        fake.writes,
        fake.tokens.map((token) => ({
          operationId: initial.operation_id,
          token,
          progress: { [UNALLOWLISTED_KEY]: true },
        })),
      );
      assertEquals(
        fake.failures,
        fake.tokens.map((token) => ({ token, code })),
      );
    });
  }
});
