// SPDX-License-Identifier: MIT
import { DeletionStepError } from "./cleanup.ts";
import type { DeletionOperation, StorageCleanupPhase } from "./saga.ts";

export const LEGACY_TRAVERSAL_PROGRESS_KEY = "legacy_storage_traversal";
export const VERIFICATION_TRAVERSAL_PROGRESS_KEY =
  "verification_storage_traversal";

export function legacyTraversalFromProgress(
  operation: DeletionOperation,
  phase: StorageCleanupPhase,
): string[] {
  const key = phase === "initial"
    ? LEGACY_TRAVERSAL_PROGRESS_KEY
    : VERIFICATION_TRAVERSAL_PROGRESS_KEY;
  const value = isRecord(operation.progress)
    ? operation.progress[key]
    : undefined;
  if (value === undefined) return [operation.user_id];
  if (
    !Array.isArray(value) ||
    value.length > 1024 ||
    value.some((path) =>
      typeof path !== "string" ||
      (path !== operation.user_id &&
        !path.startsWith(`${operation.user_id}/`))
    )
  ) {
    throw new DeletionStepError("INVALID_STORAGE_TRAVERSAL");
  }
  if (phase === "verification" && value.length === 0) {
    return [operation.user_id];
  }
  return value as string[];
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}
