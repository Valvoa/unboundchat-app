// SPDX-License-Identifier: MIT
import { assertEquals, assertStrictEquals, assertThrows } from "@std/assert";
import { DeletionStepError } from "./cleanup.ts";
import type { DeletionOperation } from "./saga.ts";

import { legacyTraversalFromProgress } from "./storage_traversal.ts";

const userId = "11111111-1111-4111-8111-111111111111";
function operation(progress?: unknown): DeletionOperation {
  return {
    operation_id: "44444444-4444-4444-8444-444444444444",
    user_id: userId,
    capability_hash: "a".repeat(64),
    caller_kind: "self",
    actor_user_id: userId,
    status: "verifying",
    quiesce_until: "2026-07-21T00:00:00.000Z",
    attempt_count: 0,
    hermes_policy: "pre_hermes_not_applicable",
    hermes_target_origin: null,
    hermes_inventory_baseline_id: null,
    hermes_verified: false,
    hermes_inventory_version: null,
    hermes_expected_token_count: null,
    hermes_expected_gateway_count: null,
    hermes_started_at_ms: null,
    hermes_verified_at_ms: null,
    progress,
  };
}

Deno.test("initial traversal keeps absent, exhausted, resumed and invalid semantics", () => {
  assertEquals(legacyTraversalFromProgress(operation(), "initial"), [userId]);
  assertEquals(
    legacyTraversalFromProgress(
      operation({ legacy_storage_traversal: [] }),
      "initial",
    ),
    [],
  );
  const paths = [userId, `${userId}/nested`];
  assertStrictEquals(
    legacyTraversalFromProgress(
      operation({ legacy_storage_traversal: paths }),
      "initial",
    ),
    paths,
  );
  for (const value of [["other/x"], "not-an-array", Array(1025).fill(userId)]) {
    const error = assertThrows(
      () =>
        legacyTraversalFromProgress(
          operation({ legacy_storage_traversal: value }),
          "initial",
        ),
      DeletionStepError,
    );
    assertEquals(error.code, "INVALID_STORAGE_TRAVERSAL");
  }
});

Deno.test("verification starts fresh after initial traversal was exhausted", () => {
  assertEquals(
    legacyTraversalFromProgress(
      operation({ legacy_storage_traversal: [] }),
      "verification",
    ),
    [userId],
  );
});

Deno.test("verification resumes a multi-batch repair", () => {
  const paths = [userId, `${userId}/a`];
  assertStrictEquals(
    legacyTraversalFromProgress(
      operation({ verification_storage_traversal: paths }),
      "verification",
    ),
    paths,
  );
});

Deno.test("verification restarts an exhausted repair", () => {
  assertEquals(
    legacyTraversalFromProgress(
      operation({ verification_storage_traversal: [] }),
      "verification",
    ),
    [userId],
  );
});

Deno.test("traversal phases do not read each other's cursor", () => {
  const paths = [userId, `${userId}/deep`];
  const current = operation({
    legacy_storage_traversal: paths,
    verification_storage_traversal: [],
  });
  assertStrictEquals(legacyTraversalFromProgress(current, "initial"), paths);
  assertEquals(legacyTraversalFromProgress(current, "verification"), [userId]);
});

Deno.test("stored verification cursors are validated", () => {
  for (
    const value of [
      ["other/x"],
      "not-an-array",
      [123],
      Array(1025).fill(userId),
    ]
  ) {
    const error = assertThrows(
      () =>
        legacyTraversalFromProgress(
          operation({ verification_storage_traversal: value }),
          "verification",
        ),
      DeletionStepError,
    );
    assertEquals(error.code, "INVALID_STORAGE_TRAVERSAL");
  }
});
