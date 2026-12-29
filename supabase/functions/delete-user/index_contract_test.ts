// SPDX-License-Identifier: MIT
import { assertStringIncludes } from "@std/assert";

const source = await Deno.readTextFile(new URL("./index.ts", import.meta.url));

Deno.test("production lookup opportunistically enforces receipt retention", () => {
  assertStringIncludes(
    source,
    'adminClient.rpc(\n    "purge_expired_account_deletion_receipts",',
  );
  assertStringIncludes(source, "if (purge.error) throw purge.error");
});

Deno.test("delete-user owns authentication and uses Deno.serve", () => {
  assertStringIncludes(source, "async function verifyJwt(");
  assertStringIncludes(source, "Deno.serve(handler)");
});

Deno.test("production Auth DELETE uses the guarded helper directly", () => {
  assertStringIncludes(
    source,
    "deleteAuthUser: createGuardedAuthUserDeletion({",
  );
  assertStringIncludes(
    source,
    '"assert_account_deletion_auth_ready",',
  );
  assertStringIncludes(source, "requestDelete(userId)");
});

Deno.test("production storage cleanup seeds traversal from its required phase", () => {
  assertStringIncludes(
    source,
    `async function cleanupExternalStorage(
  operation: DeletionOperation,
  heartbeat: LeaseHeartbeat,
  phase: StorageCleanupPhase,
): Promise<StorageCleanupResult> {
  const userId = operation.user_id;
  let legacyTraversal = legacyTraversalFromProgress(operation, phase);`,
  );
});
