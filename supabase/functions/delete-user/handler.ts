// SPDX-License-Identifier: MIT
import { DeletionStepError, hashDeletionCapability } from "./cleanup.ts";
import { readBoundedJson, RequestBodyError } from "../_shared/request_body.ts";
import {
  advanceDeletionSaga,
  type CallerKind,
  type DeletionOperation,
  type SagaDependencies,
} from "./saga.ts";

const UUID_PATTERN =
  /^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;

export type VerifiedJwt = {
  subject: string;
  email: string | null;
  aal: string | null;
};

export type OperationLookup =
  | { kind: "none" }
  | { kind: "match"; operation: DeletionOperation }
  | { kind: "mismatch"; operation?: DeletionOperation };

export type CompletedOperationTombstone = {
  operation_id: string;
  user_id: string;
  capability_hash: string;
  caller_kind: CallerKind;
  actor_user_id: string;
  deleted_at: string;
  hermes_policy:
    | "required"
    | "pre_hermes_not_applicable"
    | "historical_unknown";
  hermes_target_origin: string | null;
  hermes_inventory_baseline_id: string | null;
  hermes_verified: boolean;
  hermes_inventory_version: number | null;
  hermes_expected_token_count: number | null;
  hermes_expected_gateway_count: number | null;
  hermes_started_at_ms: number | null;
  hermes_verified_at_ms: number | null;
};

export type DeleteUserHandlerDependencies = {
  configuredAdminEmail: string;
  verifyJwt(bearerToken: string): Promise<VerifiedJwt | null>;
  lookupOperation(
    targetUserId: string,
    capabilityHash: string,
  ): Promise<OperationLookup>;
  beginOperation(input: {
    targetUserId: string;
    capabilityHash: string;
    callerKind: CallerKind;
    actorUserId: string;
  }): Promise<DeletionOperation>;
  saga: SagaDependencies;
};

function jsonResponse(
  body: unknown,
  status = 200,
  extraHeaders: Record<string, string> = {},
): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: {
      ...extraHeaders,
      "Content-Type": "application/json",
      "Cache-Control": "no-store",
    },
  });
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

export function completedOperationFromTombstone(
  value: unknown,
): DeletionOperation {
  if (
    !isRecord(value) ||
    typeof value.operation_id !== "string" ||
    !UUID_PATTERN.test(value.operation_id) ||
    typeof value.user_id !== "string" ||
    !UUID_PATTERN.test(value.user_id) ||
    typeof value.capability_hash !== "string" ||
    !/^[0-9a-f]{64}$/.test(value.capability_hash) ||
    (value.caller_kind !== "self" && value.caller_kind !== "admin") ||
    typeof value.actor_user_id !== "string" ||
    !UUID_PATTERN.test(value.actor_user_id) ||
    typeof value.deleted_at !== "string" ||
    !Number.isFinite(Date.parse(value.deleted_at)) ||
    (value.caller_kind === "self" &&
      value.actor_user_id !== value.user_id) ||
    (value.caller_kind === "admin" &&
      value.actor_user_id === value.user_id) ||
    !validCompletedHermesState(value)
  ) {
    throw new DeletionStepError("INVALID_COMPLETION_TOMBSTONE");
  }
  const tombstone = value as CompletedOperationTombstone;
  return {
    operation_id: value.operation_id,
    user_id: value.user_id,
    capability_hash: value.capability_hash,
    caller_kind: value.caller_kind,
    actor_user_id: value.actor_user_id,
    status: "completed",
    quiesce_until: value.deleted_at,
    attempt_count: 0,
    completed_at: value.deleted_at,
    hermes_policy: tombstone.hermes_policy,
    hermes_target_origin: tombstone.hermes_target_origin,
    hermes_inventory_baseline_id: tombstone.hermes_inventory_baseline_id,
    hermes_verified: tombstone.hermes_verified,
    hermes_inventory_version: tombstone.hermes_inventory_version,
    hermes_expected_token_count: tombstone.hermes_expected_token_count,
    hermes_expected_gateway_count: tombstone.hermes_expected_gateway_count,
    hermes_started_at_ms: tombstone.hermes_started_at_ms,
    hermes_verified_at_ms: tombstone.hermes_verified_at_ms,
  };
}

function validCompletedHermesState(value: Record<string, unknown>): boolean {
  if (
    value.hermes_policy === "historical_unknown" ||
    value.hermes_policy === "pre_hermes_not_applicable"
  ) {
    return value.hermes_target_origin == null &&
      value.hermes_inventory_baseline_id == null &&
      value.hermes_verified === false &&
      value.hermes_inventory_version == null &&
      value.hermes_expected_token_count == null &&
      value.hermes_expected_gateway_count == null &&
      value.hermes_started_at_ms == null &&
      value.hermes_verified_at_ms == null;
  }
  const historicalVersion = value.hermes_inventory_version === 1 ||
    value.hermes_inventory_version === 2;
  return value.hermes_policy === "required" &&
    typeof value.hermes_target_origin === "string" &&
    typeof value.hermes_inventory_baseline_id === "string" &&
    value.hermes_verified === true &&
    historicalVersion &&
    isNonNegativeSafeInteger(value.hermes_expected_token_count) &&
    isNonNegativeSafeInteger(value.hermes_expected_gateway_count) &&
    isNonNegativeSafeInteger(value.hermes_started_at_ms) &&
    isNonNegativeSafeInteger(value.hermes_verified_at_ms) &&
    value.hermes_verified_at_ms >= value.hermes_started_at_ms;
}

function isNonNegativeSafeInteger(value: unknown): value is number {
  return typeof value === "number" && Number.isSafeInteger(value) && value >= 0;
}

function hermesCleanupState(
  operation: DeletionOperation,
): "verified" | "pending" | "pre_hermes_not_applicable" | "historical_unknown" {
  if (operation.hermes_policy === "historical_unknown") {
    return "historical_unknown";
  }
  if (operation.hermes_policy === "pre_hermes_not_applicable") {
    return "pre_hermes_not_applicable";
  }
  return operation.hermes_verified ? "verified" : "pending";
}

function bearerToken(request: Request): string | null {
  const authorization = request.headers.get("authorization") ?? "";
  const match = /^Bearer ([^\s]+)$/i.exec(authorization);
  return match?.[1] ?? null;
}

function isExactAdmin(
  verified: VerifiedJwt | null,
  configuredAdminEmail: string,
): boolean {
  return configuredAdminEmail.length > 0 &&
    verified?.email === configuredAdminEmail &&
    verified.aal === "aal2";
}

async function resolveVerifiedJwt(
  request: Request,
  dependencies: DeleteUserHandlerDependencies,
): Promise<VerifiedJwt | null> {
  const token = bearerToken(request);
  if (token === null) return null;
  return await dependencies.verifyJwt(token);
}

export function createDeleteUserHandler(
  dependencies: DeleteUserHandlerDependencies,
): (request: Request) => Promise<Response> {
  return async (request: Request): Promise<Response> => {
    if (request.method === "OPTIONS") {
      return new Response(null, {
        status: 204,
      });
    }
    if (request.method !== "POST") {
      return jsonResponse({ error: "method_not_allowed" }, 405);
    }
    const contentType = request.headers.get("content-type")?.split(";", 1)[0]
      .trim().toLowerCase();
    if (contentType !== "application/json") {
      return jsonResponse({ error: "invalid_content_type" }, 415);
    }

    let body: unknown;
    try {
      body = await readBoundedJson(request);
    } catch (error) {
      const status = error instanceof RequestBodyError &&
          error.code === "REQUEST_TOO_LARGE"
        ? 413
        : 400;
      return jsonResponse({
        error: status === 413 ? "request_too_large" : "invalid_request",
      }, status);
    }
    if (
      !isRecord(body) ||
      typeof body.user_id !== "string" ||
      !UUID_PATTERN.test(body.user_id) ||
      typeof body.deletion_capability !== "string" ||
      (Object.hasOwn(body, "retry_hermes_cleanup") &&
        typeof body.retry_hermes_cleanup !== "boolean")
    ) {
      return jsonResponse({ error: "invalid_request" }, 400);
    }

    const targetUserId = body.user_id;
    const retryHermesCleanup = body.retry_hermes_cleanup === true;
    let capabilityHash: string;
    try {
      capabilityHash = await hashDeletionCapability(body.deletion_capability);
    } catch {
      return jsonResponse({ error: "invalid_deletion_capability" }, 400);
    }

    let lookup: OperationLookup;
    try {
      lookup = await dependencies.lookupOperation(targetUserId, capabilityHash);
    } catch {
      return jsonResponse(
        {
          error: "operation_lookup_failed",
          retryable: true,
          retry_after_seconds: 5,
        },
        503,
        { "Retry-After": "5" },
      );
    }
    let verified: VerifiedJwt | null;
    try {
      verified = await resolveVerifiedJwt(request, dependencies);
    } catch {
      return jsonResponse({ error: "authentication_unavailable" }, 503);
    }
    let operation: DeletionOperation | null = null;
    if (lookup.kind === "mismatch") {
      if (verified === null) {
        return jsonResponse({ error: "valid_jwt_required" }, 401);
      }
      if (
        verified.subject !== targetUserId &&
        !isExactAdmin(verified, dependencies.configuredAdminEmail)
      ) {
        return jsonResponse({ error: "authorization_required" }, 403);
      }
      const resumableOperation = lookup.operation;
      if (
        resumableOperation !== undefined &&
        resumableOperation.user_id === targetUserId &&
        resumableOperation.caller_kind === "admin" &&
        isExactAdmin(verified, dependencies.configuredAdminEmail)
      ) {
        if (
          resumableOperation.actor_user_id !== verified.subject ||
          resumableOperation.actor_user_id ===
            resumableOperation.user_id
        ) {
          return jsonResponse({ error: "admin_authorization_required" }, 403);
        }
        operation = resumableOperation;
      } else if (
        resumableOperation !== undefined &&
        resumableOperation.user_id === targetUserId &&
        resumableOperation.caller_kind === "self" &&
        resumableOperation.actor_user_id === targetUserId &&
        verified.subject === targetUserId &&
        verified.email !== dependencies.configuredAdminEmail
      ) {
        // A restored device has no original capability. A live, verified
        // owner can advance its existing receipt, just as the original actor
        // can resume an admin receipt. Never rebind the capability or reset
        // quiescence/proofs: every such request still requires a live JWT.
        operation = resumableOperation;
      } else {
        return jsonResponse({ error: "operation_binding_mismatch" }, 409);
      }
    }

    if (lookup.kind === "match") {
      operation = lookup.operation;
      if (operation.caller_kind === "admin") {
        if (
          !isExactAdmin(verified, dependencies.configuredAdminEmail) ||
          verified?.subject !== operation.actor_user_id ||
          verified.subject === operation.user_id
        ) {
          return jsonResponse({ error: "admin_authorization_required" }, 403);
        }
      } else if (
        operation.caller_kind !== "self" ||
        operation.actor_user_id !== operation.user_id
      ) {
        return jsonResponse({ error: "invalid_operation_binding" }, 503);
      } else if (verified !== null && verified.subject !== operation.user_id) {
        return jsonResponse({ error: "authorization_required" }, 403);
      }
    } else if (lookup.kind === "none") {
      if (verified === null) {
        return jsonResponse({ error: "valid_jwt_required" }, 401);
      }

      let callerKind: CallerKind;
      if (verified.subject === targetUserId) {
        if (verified.email === dependencies.configuredAdminEmail) {
          return jsonResponse({ error: "admin_self_delete_forbidden" }, 403);
        }
        callerKind = "self";
      } else {
        if (dependencies.configuredAdminEmail.length === 0) {
          return jsonResponse({ error: "admin_not_configured" }, 503);
        }
        if (!isExactAdmin(verified, dependencies.configuredAdminEmail)) {
          return jsonResponse({ error: "admin_authorization_required" }, 403);
        }
        callerKind = "admin";
      }

      try {
        operation = await dependencies.beginOperation({
          targetUserId,
          capabilityHash,
          callerKind,
          actorUserId: verified.subject,
        });
      } catch (error) {
        const code = typeof error === "object" && error !== null &&
            "code" in error
          ? (error as { code?: unknown }).code
          : null;
        if (code === "OPERATION_BINDING_MISMATCH") {
          return jsonResponse({ error: "operation_binding_mismatch" }, 409);
        }
        if (
          error instanceof DeletionStepError &&
          error.code === "MISSING_HERMES_PURGE_CONFIG"
        ) {
          return jsonResponse(
            {
              error: "operation_start_failed",
              error_code: error.code,
              retryable: false,
            },
            500,
          );
        }
        return jsonResponse(
          {
            error: "operation_start_failed",
            retryable: true,
            retry_after_seconds: 5,
          },
          503,
          { "Retry-After": "5" },
        );
      }
    }

    if (operation === null) {
      return jsonResponse({ error: "invalid_operation_binding" }, 503);
    }

    try {
      const outcome = await advanceDeletionSaga(operation, dependencies.saga, {
        retryHermesCleanup,
      });
      if (outcome.kind === "completed") {
        return jsonResponse({
          success: true,
          status: "completed",
          operation_id: outcome.operation.operation_id,
          idempotent: operation.status === "completed",
          hermes_cleanup: hermesCleanupState(outcome.operation),
        });
      }
      if (outcome.kind === "pending") {
        return jsonResponse(
          {
            success: false,
            pending: true,
            status: outcome.operation.status,
            reason: outcome.reason,
            retryable: outcome.retryable,
            hermes_cleanup: hermesCleanupState(outcome.operation),
            operation_id: outcome.operation.operation_id,
            retry_after_seconds: outcome.retryAfterSeconds,
          },
          202,
          { "Retry-After": String(outcome.retryAfterSeconds) },
        );
      }
      const failureBody = {
        error: "deletion_step_failed",
        error_code: outcome.errorCode,
        status: outcome.operation.status,
        operation_id: outcome.operation.operation_id,
        retryable: outcome.retryable,
        hermes_cleanup: hermesCleanupState(outcome.operation),
        ...(outcome.retryable
          ? {
            reason: "cleanup_retry",
            retry_after_seconds: outcome.retryAfterSeconds,
          }
          : {}),
      };
      return outcome.retryable
        ? jsonResponse(
          failureBody,
          503,
          { "Retry-After": String(outcome.retryAfterSeconds) },
        )
        : jsonResponse(failureBody, 500);
    } catch {
      return jsonResponse(
        {
          error: "deletion_step_failed",
          error_code: "UNEXPECTED_STEP_FAILURE",
          status: operation.status,
          operation_id: operation.operation_id,
          retryable: true,
          retry_after_seconds: 5,
        },
        503,
        { "Retry-After": "5" },
      );
    }
  };
}
