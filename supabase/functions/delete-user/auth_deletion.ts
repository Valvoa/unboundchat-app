// SPDX-License-Identifier: MIT
import { DeletionStepError } from "./cleanup.ts";
import type { SagaDependencies } from "./saga.ts";

export type GuardedAuthUserDeletionDependencies = Readonly<{
  assertReady(operationId: string, leaseToken: string): Promise<void>;
  requestDelete(userId: string): Promise<Response>;
}>;

export function createGuardedAuthUserDeletion(
  dependencies: GuardedAuthUserDeletionDependencies,
): SagaDependencies["deleteAuthUser"] {
  const { assertReady, requestDelete } = dependencies;
  if (
    typeof assertReady !== "function" || typeof requestDelete !== "function"
  ) {
    throw new TypeError("Auth deletion dependencies are required");
  }
  return async (operation, leaseToken, heartbeat) => {
    await heartbeat();
    await assertReady(operation.operation_id, leaseToken);

    let response: Response;
    try {
      response = await requestDelete(operation.user_id);
    } catch {
      throw new DeletionStepError("AUTH_DELETE_FAILED");
    }

    await heartbeat();
    if (response.status === 404) return;
    if (!response.ok) throw new DeletionStepError("AUTH_DELETE_FAILED");
  };
}
