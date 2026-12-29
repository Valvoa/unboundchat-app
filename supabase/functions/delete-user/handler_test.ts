// SPDX-License-Identifier: MIT
// deno-lint-ignore-file require-await
import { assert, assertEquals, assertRejects } from "@std/assert";
import { S3Client } from "@aws-sdk/client-s3";
import { hashDeletionCapability } from "./cleanup.ts";
import {
  completedOperationFromTombstone,
  createDeleteUserHandler,
  type DeleteUserHandlerDependencies,
  type OperationLookup,
  type VerifiedJwt,
} from "./handler.ts";
import type { DeletionOperation, SagaDependencies } from "./saga.ts";

const TARGET = "11111111-1111-4111-8111-111111111111";
const ADMIN = "22222222-2222-4222-8222-222222222222";
const OTHER = "33333333-3333-4333-8333-333333333333";
const OPERATION = "44444444-4444-4444-8444-444444444444";
const CAPABILITY = btoa(String.fromCharCode(...new Uint8Array(32).fill(9)));

function operation(
  overrides: Partial<DeletionOperation> = {},
): DeletionOperation {
  return {
    operation_id: OPERATION,
    user_id: TARGET,
    capability_hash: "0".repeat(64),
    caller_kind: "self",
    actor_user_id: TARGET,
    status: "quiescing",
    quiesce_until: "2099-01-01T00:00:00.000Z",
    attempt_count: 0,
    hermes_policy: "required",
    hermes_target_origin: "https://relay.example.test",
    hermes_inventory_baseline_id: "baseline-v1",
    hermes_verified: false,
    hermes_inventory_version: null,
    hermes_expected_token_count: null,
    hermes_expected_gateway_count: null,
    hermes_started_at_ms: null,
    hermes_verified_at_ms: null,
    ...overrides,
  };
}

function inertSaga(): SagaDependencies {
  const unused = (): never => {
    throw new Error("unexpected saga dependency call");
  };
  return {
    now: () => new Date("2026-07-21T00:00:00.000Z"),
    acquireLease: unused,
    renewLease: unused,
    releaseLease: unused,
    checkpoint: unused,
    persistRevenueCatSnapshot: unused,
    recordFailure: unused,
    cleanupExternalStorage: unused,
    snapshotRevenueCatCustomers: unused,
    deleteAndVerifyRevenueCatCustomers: unused,
    deleteRelationalData: unused,
    runHermesTerminalPurge: unused,
    deleteAuthUser: unused,
    verifyTerminalState: unused,
  } as unknown as SagaDependencies;
}

function dependencies(options: {
  verified?: VerifiedJwt | null;
  lookup?: OperationLookup;
  adminEmail?: string;
  saga?: SagaDependencies;
} = {}): {
  value: DeleteUserHandlerDependencies;
  starts: Array<Record<string, unknown>>;
} {
  const starts: Array<Record<string, unknown>> = [];
  return {
    starts,
    value: {
      configuredAdminEmail: options.adminEmail ?? "admin@example.test",
      verifyJwt: async () => options.verified ?? null,
      lookupOperation: async () => options.lookup ?? { kind: "none" },
      beginOperation: async (input) => {
        starts.push(input);
        return operation({
          caller_kind: input.callerKind,
          actor_user_id: input.actorUserId,
          capability_hash: input.capabilityHash,
        });
      },
      saga: options.saga ?? inertSaga(),
    },
  };
}

function request(token = "token", body: unknown = {
  user_id: TARGET,
  deletion_capability: CAPABILITY,
}): Request {
  return new Request("https://example.test/delete-user", {
    method: "POST",
    headers: {
      "content-type": "application/json",
      ...(token ? { authorization: `Bearer ${token}` } : {}),
    },
    body: JSON.stringify(body),
  });
}

Deno.test("self start requires an exact verified subject and capability", async () => {
  const fixture = dependencies({
    verified: { subject: TARGET, email: "user@example.test", aal: "aal1" },
  });
  const response = await createDeleteUserHandler(fixture.value)(request());
  assertEquals(response.status, 202);
  const pendingBody = await response.clone().json();
  assertEquals(typeof pendingBody.retry_after_seconds, "number");
  assertEquals(pendingBody.retryable, true);
  assertEquals(pendingBody.hermes_cleanup, "pending");
  assertEquals(fixture.starts.length, 1);
  assertEquals(fixture.starts[0].callerKind, "self");
  assertEquals(fixture.starts[0].actorUserId, TARGET);
  assertEquals(
    fixture.starts[0].capabilityHash,
    await hashDeletionCapability(CAPABILITY),
  );

  const mismatch = dependencies({
    verified: { subject: OTHER, email: "user@example.test", aal: "aal2" },
  });
  assertEquals(
    (await createDeleteUserHandler(mismatch.value)(request())).status,
    403,
  );
});

Deno.test("missing or invalid JWT is never admin authority", async () => {
  for (const token of ["", "invalid-token"]) {
    const fixture = dependencies({ verified: null });
    const response = await createDeleteUserHandler(fixture.value)(
      request(token),
    );
    assertEquals(response.status, 401, token || "missing");
    assertEquals(fixture.starts.length, 0, token || "missing");
  }
});

Deno.test("transient lookup and start failures return a retry contract", async () => {
  const lookup = dependencies();
  lookup.value.lookupOperation = async () => {
    throw new Error("database unavailable");
  };
  const lookupResponse = await createDeleteUserHandler(lookup.value)(
    request(),
  );
  assertEquals(lookupResponse.status, 503);
  assertEquals(await lookupResponse.json(), {
    error: "operation_lookup_failed",
    retryable: true,
    retry_after_seconds: 5,
  });

  const start = dependencies({
    verified: { subject: TARGET, email: "user@example.test", aal: "aal1" },
  });
  start.value.beginOperation = async () => {
    throw new Error("database unavailable");
  };
  const startResponse = await createDeleteUserHandler(start.value)(request());
  assertEquals(startResponse.status, 503);
  assertEquals(await startResponse.json(), {
    error: "operation_start_failed",
    retryable: true,
    retry_after_seconds: 5,
  });
});

Deno.test("admin start requires exact configured email and JWT aal2", async () => {
  const exact = dependencies({
    verified: { subject: ADMIN, email: "admin@example.test", aal: "aal2" },
  });
  const response = await createDeleteUserHandler(exact.value)(request());
  assertEquals(response.status, 202);
  assertEquals(exact.starts[0].callerKind, "admin");

  for (
    const verified of [
      { subject: ADMIN, email: "Admin@example.test", aal: "aal2" },
      { subject: ADMIN, email: "admin@example.test", aal: "aal1" },
      { subject: ADMIN, email: "admin@example.test", aal: null },
    ]
  ) {
    const denied = dependencies({ verified });
    assertEquals(
      (await createDeleteUserHandler(denied.value)(request())).status,
      403,
    );
    assertEquals(denied.starts.length, 0);
  }
});

Deno.test("configured admin cannot take the self-delete path", async () => {
  const fixture = dependencies({
    verified: { subject: TARGET, email: "admin@example.test", aal: "aal2" },
  });
  const response = await createDeleteUserHandler(fixture.value)(request());
  assertEquals(response.status, 403);
  assertEquals((await response.json()).error, "admin_self_delete_forbidden");
});

Deno.test("post-auth self resume accepts stored capability but admin resume re-verifies", async () => {
  const completedSelf = operation({
    status: "completed",
    completed_at: "2026-07-21T00:00:00Z",
    hermes_policy: "historical_unknown",
    hermes_target_origin: null,
    hermes_inventory_baseline_id: null,
  });
  const self = dependencies({
    lookup: { kind: "match", operation: completedSelf },
  });
  assertEquals(
    (await createDeleteUserHandler(self.value)(request(""))).status,
    200,
  );

  const adminOperation = operation({
    caller_kind: "admin",
    actor_user_id: ADMIN,
  });
  const admin = dependencies({
    lookup: { kind: "match", operation: adminOperation },
  });
  assertEquals(
    (await createDeleteUserHandler(admin.value)(request(""))).status,
    403,
  );

  const verifiedAdmin = dependencies({
    verified: { subject: ADMIN, email: "admin@example.test", aal: "aal2" },
    lookup: { kind: "match", operation: adminOperation },
  });
  assertEquals(
    (await createDeleteUserHandler(verifiedAdmin.value)(request())).status,
    202,
  );
});

Deno.test("exact aal2 admin can resume its target operation with a fresh capability", async () => {
  const existing = operation({
    caller_kind: "admin",
    actor_user_id: ADMIN,
  });
  const exactAdmin = dependencies({
    verified: { subject: ADMIN, email: "admin@example.test", aal: "aal2" },
    lookup: { kind: "mismatch", operation: existing },
  });
  const response = await createDeleteUserHandler(exactAdmin.value)(request());
  assertEquals(response.status, 202);
  assertEquals(exactAdmin.starts.length, 0);

  for (
    const verified of [
      { subject: OTHER, email: "admin@example.test", aal: "aal2" },
      { subject: ADMIN, email: "admin@example.test", aal: "aal1" },
      { subject: ADMIN, email: "other@example.test", aal: "aal2" },
    ]
  ) {
    const denied = dependencies({
      verified,
      lookup: { kind: "mismatch", operation: existing },
    });
    const deniedResponse = await createDeleteUserHandler(denied.value)(
      request(),
    );
    assertEquals(deniedResponse.status, 403);
    assertEquals(denied.starts.length, 0);
  }
});

Deno.test("restored self resumes the same receipt after quiescence without rebinding", async () => {
  const existing = operation({ quiesce_until: "2026-07-20T00:00:00Z" });
  const leased: string[] = [];
  const fixture = dependencies({
    verified: { subject: TARGET, email: null, aal: "aal1" },
    lookup: { kind: "mismatch", operation: existing },
    saga: {
      ...inertSaga(),
      acquireLease: async (id) => {
        leased.push(id);
        return null;
      },
    },
  });
  const response = await createDeleteUserHandler(fixture.value)(request());
  assertEquals(response.status, 202);
  const body = await response.json();
  assertEquals(body.operation_id, OPERATION);
  assertEquals(body.reason, "lease_busy");
  assertEquals(leased, [OPERATION]);
  assertEquals(fixture.starts.length, 0);
  assertEquals(existing.capability_hash, "0".repeat(64));
  // The replacement capability is never granted unauthenticated authority.
  fixture.value.verifyJwt = async () => null;
  assertEquals(
    (await createDeleteUserHandler(fixture.value)(request())).status,
    401,
  );
});

Deno.test("restored self preserves quiescence then completes the original saga", async () => {
  let current = operation({ quiesce_until: "2026-07-21T00:18:00Z" });
  let now = new Date("2026-07-21T00:00:00Z");
  const stages: string[] = [];
  const operationIds: string[] = [];
  const fixture = dependencies({
    verified: { subject: TARGET, email: null, aal: "aal1" },
    lookup: { kind: "mismatch", operation: current },
    saga: {
      ...inertSaga(),
      now: () => now,
      acquireLease: async (id, leaseToken) => {
        operationIds.push(id);
        return current = {
          ...current,
          lease_token: leaseToken,
          attempt_count: 1,
        };
      },
      renewLease: async () => true,
      checkpoint: async (id, _lease, expected, next) => {
        assertEquals(id, OPERATION);
        assertEquals(current.status, expected);
        stages.push(next);
        return current = { ...current, status: next };
      },
      cleanupExternalStorage: async () => ({
        complete: true,
        s3Deleted: 0,
        legacyDeleted: 0,
        legacyTraversal: [],
      }),
      snapshotRevenueCatCustomers: async () => [TARGET],
      persistRevenueCatSnapshot: async (_id, _lease, customerIds) =>
        current = { ...current, revenuecat_customer_ids: customerIds },
      deleteAndVerifyRevenueCatCustomers: async () => true,
      deleteRelationalData: async () => ({ complete: true, deleted: {} }),
      runHermesTerminalPurge: async (value) => {
        assertEquals(value.operation_id, OPERATION);
        assertEquals(value.hermes_policy, "required");
        current = { ...value, status: "auth", hermes_verified: true };
        stages.push("auth");
        return {
          kind: "completed",
          operation: current,
          proof: {
            accountId: TARGET,
            operationId: OPERATION,
            state: "COMPLETED",
            verified: true,
            inventoryVersion: 2,
            accountGeneration: null,
            expectedTokenCount: 0,
            expectedGatewayCount: 0,
            startedAt: 1,
            verifiedAt: 2,
            inventoryBaselineId: "baseline-v1",
          },
        };
      },
      deleteAuthUser: async (value) => {
        assertEquals(value.hermes_verified, true);
        stages.push("delete_auth");
      },
      verifyTerminalState: async () => ({
        relationalResiduals: {},
        s3Empty: true,
        legacyStorageEmpty: true,
        revenueCatAbsent: true,
        authAbsent: true,
      }),
    },
  });
  const handler = createDeleteUserHandler(fixture.value);
  const pending = await handler(request());
  assertEquals(pending.status, 202);
  assertEquals((await pending.json()).reason, "quiescing");
  assertEquals(pending.headers.get("Retry-After"), "1080");
  assertEquals(operationIds, []);
  now = new Date("2026-07-21T00:18:00Z");
  const completed = await handler(request());
  assertEquals(completed.status, 200);
  const body = await completed.json();
  assertEquals(body.operation_id, OPERATION);
  assertEquals(body.status, "completed");
  assertEquals(operationIds, [OPERATION]);
  assertEquals(stages, [
    "external_storage",
    "revenuecat",
    "relational",
    "hermes",
    "auth",
    "delete_auth",
    "verifying",
    "completed",
  ]);
  assertEquals(fixture.starts.length, 0);
  assertEquals(current.capability_hash, "0".repeat(64));
});

Deno.test("restored self cannot resume another actor or target receipt", async () => {
  for (
    const existing of [
      operation({ actor_user_id: OTHER }),
      operation({ user_id: OTHER }),
      operation({ caller_kind: "admin", actor_user_id: ADMIN }),
    ]
  ) {
    const fixture = dependencies({
      verified: { subject: TARGET, email: null, aal: "aal1" },
      lookup: { kind: "mismatch", operation: existing },
    });
    assertEquals(
      (await createDeleteUserHandler(fixture.value)(request())).status,
      409,
    );
    assertEquals(fixture.starts.length, 0);
  }
});

Deno.test("admin fresh-capability resume cannot take over a self operation", async () => {
  const fixture = dependencies({
    verified: { subject: ADMIN, email: "admin@example.test", aal: "aal2" },
    lookup: {
      kind: "mismatch",
      operation: operation({ caller_kind: "self", actor_user_id: TARGET }),
    },
  });
  const response = await createDeleteUserHandler(fixture.value)(request());
  assertEquals(response.status, 409);
  assertEquals((await response.json()).error, "operation_binding_mismatch");
  assertEquals(fixture.starts.length, 0);
});

Deno.test("purged completion tombstone remains capability-resumable", async () => {
  const completed = completedOperationFromTombstone({
    operation_id: OPERATION,
    user_id: TARGET,
    capability_hash: await hashDeletionCapability(CAPABILITY),
    caller_kind: "self",
    actor_user_id: TARGET,
    deleted_at: "2026-07-21T00:00:00Z",
    hermes_policy: "historical_unknown",
    hermes_target_origin: null,
    hermes_inventory_baseline_id: null,
    hermes_verified: false,
    hermes_inventory_version: null,
    hermes_expected_token_count: null,
    hermes_expected_gateway_count: null,
    hermes_started_at_ms: null,
    hermes_verified_at_ms: null,
  });
  const fixture = dependencies({
    lookup: { kind: "match", operation: completed },
  });
  const response = await createDeleteUserHandler(fixture.value)(request(""));
  assertEquals(response.status, 200);
  assertEquals(await response.json(), {
    success: true,
    status: "completed",
    operation_id: OPERATION,
    idempotent: true,
    hermes_cleanup: "historical_unknown",
  });
});

Deno.test("completed required operation reports verified Hermes cleanup", async () => {
  const completed = operation({
    status: "completed",
    completed_at: "2026-07-21T00:00:00Z",
    hermes_verified: true,
    hermes_inventory_version: 2,
    hermes_expected_token_count: 2,
    hermes_expected_gateway_count: 1,
    hermes_started_at_ms: 1000,
    hermes_verified_at_ms: 2000,
  });
  const fixture = dependencies({
    lookup: { kind: "match", operation: completed },
  });

  const response = await createDeleteUserHandler(fixture.value)(request(""));

  assertEquals(response.status, 200);
  assertEquals((await response.json()).hermes_cleanup, "verified");
});

Deno.test("paused Hermes responses carry retryable false and a safe reason", async () => {
  for (
    const reason of [
      "inventory_unqualified",
      "automatic_retries_exhausted",
    ] as const
  ) {
    const current = operation({ status: "hermes" });
    const fixture = dependencies({
      lookup: { kind: "match", operation: current },
      saga: {
        ...inertSaga(),
        acquireLease: async (_operationId, leaseToken) => ({
          ...current,
          lease_token: leaseToken,
          attempt_count: 1,
        }),
        renewLease: async () => true,
        releaseLease: async () => {},
        runHermesTerminalPurge: async () => ({
          kind: "pending",
          operation: current,
          pending: {
            accountId: TARGET,
            operationId: OPERATION,
            state: "PURGING",
            verified: false,
            inventoryVersion: 2,
            startedAt: 1000,
            reason,
            retryable: false,
            retryAfterSeconds: 5,
          },
        }),
      },
    });

    const response = await createDeleteUserHandler(fixture.value)(request(""));

    assertEquals(response.status, 202);
    const body = await response.json();
    assertEquals(body.reason, reason);
    assertEquals(body.retryable, false);
    assertEquals(body.hermes_cleanup, "pending");
  }
});

Deno.test("self capability resume rejects a conflicting authenticated subject", async () => {
  const fixture = dependencies({
    verified: { subject: OTHER, email: "other@example.test", aal: "aal1" },
    lookup: {
      kind: "match",
      operation: operation({ status: "completed" }),
    },
  });
  const response = await createDeleteUserHandler(fixture.value)(request());
  assertEquals(response.status, 403);
  assertEquals((await response.json()).error, "authorization_required");
});

Deno.test("malformed persisted bindings fail closed", async () => {
  const fixture = dependencies({
    lookup: {
      kind: "match",
      operation: operation({ actor_user_id: OTHER }),
    },
  });
  const response = await createDeleteUserHandler(fixture.value)(request(""));
  assertEquals(response.status, 503);
  assertEquals((await response.json()).error, "invalid_operation_binding");
});

Deno.test("unexpected saga failures return only a sanitized retry contract", async () => {
  const fixture = dependencies({
    lookup: {
      kind: "match",
      operation: operation(),
    },
    saga: {
      ...inertSaga(),
      now: () => {
        throw new Error("provider-secret-detail");
      },
    },
  });
  const response = await createDeleteUserHandler(fixture.value)(request(""));
  assertEquals(response.status, 503);
  assertEquals(await response.json(), {
    error: "deletion_step_failed",
    error_code: "UNEXPECTED_STEP_FAILURE",
    status: "quiescing",
    operation_id: OPERATION,
    retryable: true,
    retry_after_seconds: 5,
  });
});

Deno.test("terminal saga failures omit every retry instruction", async () => {
  const fixture = dependencies({
    lookup: {
      kind: "match",
      operation: operation({ quiesce_until: "not-a-timestamp" }),
    },
  });

  const response = await createDeleteUserHandler(fixture.value)(request(""));

  assertEquals(response.status, 500);
  assertEquals(response.headers.get("retry-after"), null);
  assertEquals(await response.json(), {
    error: "deletion_step_failed",
    error_code: "INVALID_QUIESCE_DEADLINE",
    status: "quiescing",
    operation_id: OPERATION,
    retryable: false,
    hermes_cleanup: "pending",
  });
});

Deno.test("binding mismatch is disclosed only to the target or exact admin", async () => {
  const anonymous = dependencies({ lookup: { kind: "mismatch" } });
  assertEquals(
    (await createDeleteUserHandler(anonymous.value)(request(""))).status,
    401,
  );

  const unrelated = dependencies({
    verified: { subject: OTHER, email: "other@example.test", aal: "aal1" },
    lookup: { kind: "mismatch" },
  });
  assertEquals(
    (await createDeleteUserHandler(unrelated.value)(request())).status,
    403,
  );

  const target = dependencies({
    verified: { subject: TARGET, email: "user@example.test", aal: "aal1" },
    lookup: { kind: "mismatch" },
  });
  const response = await createDeleteUserHandler(target.value)(request());
  assertEquals(response.status, 409);
  assertEquals((await response.json()).error, "operation_binding_mismatch");
});

Deno.test("handler bounds bytes before JSON parsing", async () => {
  const fixture = dependencies();
  const response = await createDeleteUserHandler(fixture.value)(
    new Request(
      "https://example.test/delete-user",
      {
        method: "POST",
        headers: {
          "content-type": "application/json",
          "content-length": "20000",
        },
        body: "{}",
      },
    ),
  );
  assertEquals(response.status, 413);
  assertEquals(fixture.starts.length, 0);
});

Deno.test("handler rejects malformed Hermes retry flags", async () => {
  for (const retryFlag of [null, 0, "true", {}]) {
    const fixture = dependencies();
    const response = await createDeleteUserHandler(fixture.value)(
      request("", {
        user_id: TARGET,
        deletion_capability: CAPABILITY,
        retry_hermes_cleanup: retryFlag,
      }),
    );
    assertEquals(response.status, 400);
    assertEquals((await response.json()).error, "invalid_request");
  }
});

Deno.test("handler carries explicit Hermes retry intent and defaults false", async () => {
  const intents: Array<boolean | undefined> = [];
  const current = operation({ status: "hermes" });
  const fixture = dependencies({
    lookup: { kind: "match", operation: current },
    saga: {
      ...inertSaga(),
      acquireLease: async (_operationId, leaseToken) => ({
        ...current,
        lease_token: leaseToken,
        attempt_count: 1,
      }),
      renewLease: async () => true,
      releaseLease: async () => {},
      runHermesTerminalPurge: async (
        _operation,
        _leaseToken,
        _heartbeat,
        intent?: { retryHermesCleanup: boolean },
      ) => {
        intents.push(intent?.retryHermesCleanup);
        return {
          kind: "pending" as const,
          operation: current,
          pending: {
            accountId: TARGET,
            operationId: OPERATION,
            state: "PURGING" as const,
            verified: false as const,
            inventoryVersion: 2 as const,
            startedAt: 1000,
            reason: "automatic_retries_exhausted" as const,
            retryable: false,
            retryAfterSeconds: 5,
          },
        };
      },
    },
  });
  const handler = createDeleteUserHandler(fixture.value);

  await handler(
    request("", {
      user_id: TARGET,
      deletion_capability: CAPABILITY,
      retry_hermes_cleanup: true,
    }),
  );
  await handler(request(""));

  assertEquals(intents, [true, false]);
});

Deno.test("session verification outage returns 503 instead of 401", async () => {
  const fixture = dependencies();
  fixture.value.verifyJwt = async () => {
    throw new Error("probe unavailable");
  };
  const response = await createDeleteUserHandler(fixture.value)(request());
  assertEquals(response.status, 503);
  assertEquals(await response.json(), { error: "authentication_unavailable" });
  assertEquals(fixture.starts.length, 0);
});

Deno.test("native/server callers need no CORS for success, errors or OPTIONS", async () => {
  // No browser origins are allowed, including our own website.
  for (
    const origin of [null, "https://foreign.invalid", "https://unboundchat.net"]
  ) {
    for (const method of ["POST", "GET", "OPTIONS"]) {
      const handler = createDeleteUserHandler(
        dependencies({
          verified: {
            subject: TARGET,
            email: "user@example.test",
            aal: "aal1",
          },
        }).value,
      );
      const incoming = method === "POST"
        ? request()
        : new Request("https://example.test", { method });
      if (origin !== null) incoming.headers.set("Origin", origin);
      const response = await handler(incoming);
      assertEquals(
        response.status,
        method === "POST" ? 202 : method === "GET" ? 405 : 204,
      );
      for (
        const header of [
          "Access-Control-Allow-Origin",
          "Access-Control-Allow-Methods",
          "Access-Control-Allow-Headers",
          "Access-Control-Allow-Credentials",
        ]
      ) {
        assertEquals(response.headers.get(header), null);
      }
      await response.text();
    }
  }
});

const DELETE_RPC = "delete_account_relational_data";
const VERIFY_RPC = "account_deletion_relational_residuals";
const UNALLOWLISTED = "unallowlisted_auth_user_table";
const MISSING_OWNER = "deletion_owner_column_missing";
const UNALLOWLISTED_KEY =
  "relational_cut_unallowlisted_auth_user_table_retried";
const MISSING_OWNER_KEY =
  "relational_cut_deletion_owner_column_missing_retried";
const DETAIL = "private_table_sentinel";
const HINT = "private_hint_sentinel";
const SDK_ENV: Record<string, string> = {
  SUPABASE_URL: "https://local.test",
  SUPABASE_ANON_KEY: "anon_fixture",
  SUPABASE_SECRET_KEYS: JSON.stringify({ default: "sb_secret_fixture" }),
  REVENUECAT_SECRET_API_KEY: "revenuecat_fixture",
  SYNC_BLOB_S3_ENDPOINT: "https://blob.test",
  SYNC_BLOB_S3_REGION: "auto",
  SYNC_BLOB_S3_ACCESS_KEY_ID: "fixture",
  SYNC_BLOB_S3_SECRET_ACCESS_KEY: "fixture",
  SYNC_BLOB_S3_BUCKET: "fixture",
  ACCOUNT_DELETION_SCHEDULER_SECRET: "scheduler_fixture".repeat(3),
};

function postgrestFailure(message: string, code = "P0001"): Response {
  return Response.json({ code, message, details: DETAIL, hint: HINT }, {
    status: 400,
  });
}

class CutRpcFixture {
  receipt: DeletionOperation;
  handler?: (input: Request) => Promise<Response>;
  replies: Record<string, () => Response> = {};
  loseHeartbeatAfterVerify = false;
  verifyResponded = false;
  telemetryThrows = false;
  loseProgressReply = false;
  readonly calls: string[] = [];
  readonly interceptedErrors: unknown[] = [];
  readonly logs: Array<Record<string, unknown>> = [];
  readonly tokens: string[] = [];
  readonly writes: Record<string, unknown>[] = [];
  readonly failures: string[] = [];

  constructor(readonly capabilityHash: string) {
    this.receipt = this.initialReceipt("relational");
  }

  initialReceipt(status: "relational" | "verifying") {
    return operation({
      status,
      attempt_count: 25,
      capability_hash: this.capabilityHash,
      quiesce_until: "2026-01-01T00:00:00.000Z",
      hermes_policy: "pre_hermes_not_applicable",
      hermes_target_origin: null,
      hermes_inventory_baseline_id: null,
      revenuecat_customer_ids: [TARGET],
      progress: { existing: "private_progress_sentinel" },
    });
  }

  async fetch(input: RequestInfo | URL, init?: RequestInit): Promise<Response> {
    const req = new Request(input, init);
    const url = new URL(req.url);
    const path = url.pathname;
    if (path === "/rest/v1/account_deletion_receipts") {
      assertEquals(
        url.searchParams.get("capability_hash"),
        `eq.${this.capabilityHash}`,
      );
      return Response.json([this.receipt]);
    }
    if (path.startsWith("/rest/v1/rpc/")) {
      const rpc = path.split("/").at(-1)!;
      return this.rpc(rpc, req.body ? await req.json() : {});
    }
    if (path.startsWith("/storage/v1/object/list/")) return Response.json([]);
    if (
      url.hostname === "api.revenuecat.com" ||
      path.startsWith("/auth/v1/admin/users/")
    ) {
      return Response.json({}, { status: 404 });
    }
    throw new Error(`unexpected fixture path ${path}`);
  }

  private rpc(rpc: string, params: Record<string, unknown>): Response {
    this.calls.push(rpc);
    switch (rpc) {
      case "purge_expired_account_deletion_receipts":
        return Response.json(null);
      case "list_due_account_deletions":
        return Response.json([this.receipt]);
      case "acquire_account_deletion_lease": {
        assertEquals(params.p_operation_id, OPERATION);
        assert(!this.receipt.lease_token);
        const token = params.p_lease_token;
        assert(typeof token === "string" && !this.tokens.includes(token));
        this.tokens.push(token);
        this.receipt = {
          ...this.receipt,
          lease_token: token,
          attempt_count: this.receipt.attempt_count + 1,
        };
        return Response.json([this.receipt]);
      }
      case "renew_account_deletion_lease":
        this.assertFence(params);
        return Response.json(
          !(this.loseHeartbeatAfterVerify && this.verifyResponded),
        );
      case "assert_account_deletion_auth_ready":
        this.assertFence(params);
        assertEquals(this.receipt.status, "auth");
        return Response.json(null);
      case "checkpoint_account_deletion": {
        this.assertFence(params);
        const status = this.receipt.status === "relational"
          ? "auth"
          : "verifying";
        assertEquals(params.p_expected_status, this.receipt.status);
        assertEquals(params.p_next_status, status);
        this.receipt = {
          ...this.receipt,
          status,
          progress: {
            ...this.receipt.progress as object,
            ...params.p_progress as object,
          },
        };
        return Response.json([this.receipt]);
      }
      case "persist_account_deletion_progress": {
        this.assertFence(params);
        const patch = params.p_progress as Record<string, unknown>;
        this.writes.push(patch);
        this.receipt = {
          ...this.receipt,
          progress: { ...this.receipt.progress as object, ...patch },
        };
        return Response.json(this.loseProgressReply ? [] : [this.receipt]);
      }
      case "record_account_deletion_failure":
        this.assertFence(params);
        assert(typeof params.p_error_code === "string");
        this.failures.push(params.p_error_code);
        this.receipt = { ...this.receipt, lease_token: null };
        return Response.json(null);
      case DELETE_RPC:
        this.assertFence(params);
        return this.replies[rpc]();
      case VERIFY_RPC:
        assertEquals(params.p_operation_id, OPERATION);
        this.verifyResponded = true;
        return this.replies[rpc]();
      default:
        throw new Error(`unexpected fixture RPC ${rpc}`);
    }
  }

  private assertFence(params: Record<string, unknown>) {
    assertEquals(params.p_operation_id, OPERATION);
    assert(this.receipt.lease_token);
    assertEquals(params.p_lease_token, this.receipt.lease_token);
  }

  async publicFailure(
    errorCode: string,
    retryable: boolean,
  ) {
    const response = await this.handler!(request(""));
    assertEquals(response.status, retryable ? 503 : 500);
    assertEquals(response.headers.get("Retry-After"), retryable ? "5" : null);
    assertEquals(response.headers.get("Cache-Control"), "no-store");
    assertEquals(response.headers.get("Content-Type"), "application/json");
    assertEquals(await response.json(), {
      error: "deletion_step_failed",
      error_code: errorCode,
      status: this.receipt.status,
      operation_id: OPERATION,
      retryable,
      hermes_cleanup: "pre_hermes_not_applicable",
      ...(retryable ? { reason: "cleanup_retry", retry_after_seconds: 5 } : {}),
    });
    assertEquals(this.failures.at(-1), errorCode);
    assertEquals(this.receipt.lease_token, null);
  }

  async scheduledFailure(code: string) {
    const response = await this.handler!(
      new Request(
        "https://local.test/delete-user/advance-due",
        {
          method: "POST",
          headers: {
            authorization:
              `Bearer ${SDK_ENV.ACCOUNT_DELETION_SCHEDULER_SECRET}`,
          },
        },
      ),
    );
    assertEquals(response.status, 200);
    assertEquals(await response.json(), {
      selected: 1,
      completed: 0,
      pending: 0,
      failed: 1,
    });
    assertEquals(this.failures.at(-1), code);
    assertEquals(this.receipt.lease_token, null);
  }
}

async function withCutRpcFixture(
  name: string,
  run: (fixture: CutRpcFixture) => Promise<void>,
) {
  const fixture = new CutRpcFixture(await hashDeletionCapability(CAPABILITY));
  const registered = new Error("server_registered");
  const originalGet = Deno.env.get;
  const originalServe = Deno.serve;
  const originalFetch = globalThis.fetch;
  const originalSend = S3Client.prototype.send;
  const originalLog = console.log;
  Deno.env.get = (key) =>
    SDK_ENV[key] ?? (key === "HOME" ? originalGet(key) : undefined);
  Deno.serve = ((callback: typeof fixture.handler) => {
    fixture.handler = callback;
    throw registered;
  }) as unknown as typeof Deno.serve;
  globalThis.fetch = async (input, init) => {
    try {
      return await fixture.fetch(input, init);
    } catch (error) {
      // The SDK can convert a thrown fetch/fake assertion to an error result.
      fixture.interceptedErrors.push(error);
      throw error;
    }
  };
  S3Client.prototype.send = (() => Promise.resolve({})) as typeof originalSend;
  console.log = (line: string) => {
    fixture.logs.push(JSON.parse(line));
    if (fixture.telemetryThrows) throw new Error("telemetry_sentinel");
  };
  try {
    await assertRejects(
      () => import(new URL(`./index.ts?cut=${name}`, import.meta.url).href),
      Error,
      registered.message,
    );
    assert(fixture.handler);
    await run(fixture);
  } finally {
    Deno.env.get = originalGet;
    Deno.serve = originalServe;
    globalThis.fetch = originalFetch;
    S3Client.prototype.send = originalSend;
    console.log = originalLog;
  }
}

Deno.test("public and scheduler entry points share both relational cut allowances through the real RPC adapters", async () => {
  await withCutRpcFixture("shared", async (fixture) => {
    fixture.replies[DELETE_RPC] = () => postgrestFailure(UNALLOWLISTED);
    await fixture.publicFailure("RELATIONAL_DELETE_FAILED", true);
    assertEquals(fixture.receipt.attempt_count, 26);
    assertEquals(fixture.calls.slice(-3), [
      DELETE_RPC,
      "persist_account_deletion_progress",
      "record_account_deletion_failure",
    ]);

    // Let the scheduler advance the same receipt through Auth to verification.
    fixture.replies[DELETE_RPC] = () =>
      Response.json({
        complete: true,
        deleted: { sync_messages: 1 },
      });
    fixture.replies[VERIFY_RPC] = () => postgrestFailure(UNALLOWLISTED);
    await fixture.scheduledFailure("RELATIONAL_VERIFY_FAILED");
    assertEquals(fixture.receipt.status, "verifying");
    assertEquals(fixture.writes, [{ [UNALLOWLISTED_KEY]: true }]);

    fixture.replies[VERIFY_RPC] = () => Response.json({ sync_messages: 1 });
    fixture.replies[DELETE_RPC] = () => postgrestFailure(MISSING_OWNER);
    await fixture.scheduledFailure("RELATIONAL_DELETE_FAILED");

    await fixture.publicFailure("RELATIONAL_DELETE_FAILED", false);
    fixture.replies[VERIFY_RPC] = () => postgrestFailure(MISSING_OWNER);
    await fixture.publicFailure("RELATIONAL_VERIFY_FAILED", false);
    assertEquals(fixture.receipt.attempt_count, 30);

    const events = fixture.logs.filter((log) =>
      String(log.event).startsWith("account_deletion.relational_cut.")
    );
    assertEquals(
      events.map((log) => log.event),
      [
        "started",
        "degraded",
        "started",
        "failed",
        "started",
        "degraded",
        "started",
        "failed",
        "started",
        "failed",
      ].map((event) => `account_deletion.relational_cut.${event}`),
    );
    assertEquals(events.flatMap((log) => log.decision ? [log.decision] : []), [
      "retry_granted",
      "retry_exhausted",
      "retry_granted",
      "retry_exhausted",
      "retry_exhausted",
    ]);
    assertEquals(fixture.writes, [
      { [UNALLOWLISTED_KEY]: true },
      { [MISSING_OWNER_KEY]: true },
    ]);
    assertEquals(fixture.receipt.progress, {
      existing: "private_progress_sentinel",
      relational_rows_deleted: { sync_messages: 1 },
      [UNALLOWLISTED_KEY]: true,
      [MISSING_OWNER_KEY]: true,
    });
    assertEquals(fixture.calls.filter((rpc) => rpc === DELETE_RPC).length, 4);
    assertEquals(fixture.calls.filter((rpc) => rpc === VERIFY_RPC).length, 4);
    assertEquals(fixture.interceptedErrors, []);
    const emitted = JSON.stringify(fixture.logs);
    for (
      const sentinel of [
        DETAIL,
        HINT,
        TARGET,
        CAPABILITY,
        fixture.capabilityHash,
        "private_progress_sentinel",
        ...fixture.tokens,
      ]
    ) {
      assert(!emitted.includes(sentinel));
    }
  });
});

Deno.test("failed post-RPC heartbeat takes precedence over an exact verification cut", async () => {
  await withCutRpcFixture("heartbeat", async (fixture) => {
    fixture.receipt = fixture.initialReceipt("verifying");
    fixture.replies[VERIFY_RPC] = () => postgrestFailure(MISSING_OWNER);
    fixture.loseHeartbeatAfterVerify = true;
    await fixture.publicFailure("LEASE_LOST", false);
    assertEquals(fixture.receipt.attempt_count, 26);
    assertEquals(fixture.calls.slice(-4), [
      "renew_account_deletion_lease",
      VERIFY_RPC,
      "renew_account_deletion_lease",
      "record_account_deletion_failure",
    ]);
    assertEquals(fixture.interceptedErrors, []);
    assertEquals(fixture.writes, []);
    assertEquals(fixture.logs, []);
  });
});

Deno.test("generic relational RPC errors and malformed results remain terminal at attempt 26", async (t) => {
  await withCutRpcFixture("generic", async (fixture) => {
    for (
      const [stage, rpc, code] of [
        ["relational", DELETE_RPC, "RELATIONAL_DELETE_FAILED"],
        ["verifying", VERIFY_RPC, "RELATIONAL_VERIFY_FAILED"],
      ] as const
    ) {
      const network = new TypeError("fetch_sentinel");
      for (
        const [label, reply] of [
          [
            "generic SQL error",
            () => postgrestFailure("provider_error", "XX000"),
          ],
          ["unrelated P0001", () => postgrestFailure("unrelated")],
          [
            "different SQLSTATE",
            () => postgrestFailure(UNALLOWLISTED, "XX000"),
          ],
          ["extra text", () => postgrestFailure(`${MISSING_OWNER} extra`)],
          ["malformed result", () =>
            Response.json(
              stage === "relational"
                ? { complete: true, deleted: { count: "bad" } }
                : [],
            )],
          ["fetch rejection", () => {
            throw network;
          }],
        ] as const
      ) {
        await t.step(`${stage}: ${label}`, async () => {
          fixture.receipt = fixture.initialReceipt(stage);
          fixture.replies[rpc] = reply;
          await fixture.publicFailure(code, false);
          assertEquals(fixture.receipt.attempt_count, 26);
          assertEquals(fixture.writes, []);
          assertEquals(fixture.logs, []);
          assertEquals(
            fixture.interceptedErrors.splice(0),
            label === "fetch rejection" ? [network] : [],
          );
        });
      }
    }
  });
});

Deno.test("unconfirmed reservation and failing telemetry do not turn a cut into a public retry", async () => {
  await withCutRpcFixture("unconfirmed", async (fixture) => {
    fixture.replies[DELETE_RPC] = () => postgrestFailure(UNALLOWLISTED);
    fixture.loseProgressReply = true;
    fixture.telemetryThrows = true;
    await fixture.publicFailure("RELATIONAL_DELETE_FAILED", false);
    assertEquals(fixture.logs.at(-1)?.decision, "retry_progress_unconfirmed");
    assertEquals(fixture.logs.at(-1)?.reason, "confirmation_unknown");
    await fixture.publicFailure("RELATIONAL_DELETE_FAILED", false);
    assertEquals(fixture.logs.at(-1)?.decision, "retry_exhausted");
    assertEquals(fixture.writes, [{ [UNALLOWLISTED_KEY]: true }]);
    assertEquals(fixture.interceptedErrors, []);
  });
});

Deno.test("failing telemetry preserves a confirmed public cut 503 and the next mapped 500", async () => {
  await withCutRpcFixture("confirmed-telemetry", async (fixture) => {
    const code = "RELATIONAL_DELETE_FAILED";
    const progress = {
      ...fixture.receipt.progress as object,
      [UNALLOWLISTED_KEY]: true,
    };
    fixture.replies[DELETE_RPC] = () => postgrestFailure(UNALLOWLISTED);
    fixture.telemetryThrows = true;

    await fixture.publicFailure(code, true);
    assertEquals(fixture.receipt.attempt_count, 26);
    assertEquals(fixture.receipt.progress, progress);
    assertEquals(fixture.calls.slice(-3), [
      DELETE_RPC,
      "persist_account_deletion_progress",
      "record_account_deletion_failure",
    ]);
    assertEquals(fixture.logs.at(-1)?.decision, "retry_granted");

    await fixture.publicFailure(code, false);
    assertEquals(fixture.receipt.attempt_count, 27);
    assertEquals(fixture.receipt.progress, progress);
    assertEquals(fixture.writes, [{ [UNALLOWLISTED_KEY]: true }]);
    assertEquals(fixture.failures, [code, code]);
    assertEquals(fixture.logs.at(-1)?.decision, "retry_exhausted");
    assertEquals(fixture.interceptedErrors, []);
  });
});
