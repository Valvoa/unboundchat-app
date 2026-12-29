// SPDX-License-Identifier: MIT
import type { CleanupLease } from "./maintenance.ts";
import { readBoundedJson, RequestBodyError } from "../_shared/request_body.ts";
import {
  generationStorageKey,
  hasGenerationNamespace,
  parseGenerationKey,
  parseResetGeneration,
  type UploadAuthorization,
} from "../_shared/sync_blob_generation.ts";
import type { SignedUpload } from "./signing.ts";

export type RetirementCleanupLease = CleanupLease & { lease_until: string };

export class RetirementCleanupRefusal extends Error {
  constructor(readonly code: "PT423" | "PT426") {
    super(code);
  }
}

export const MAX_BLOB_REQUEST_BYTES = 1100 * 1024;
export const MAX_DELETE_KEYS = 1000;
export const MAX_LIST_KEYS = 10_000;

// Mirrors AttachmentSyncService's 50 MiB plaintext product limit. The client
// sends: 12 raw nonce bytes + an optional "v3:" prefix + base64(AES-GCM
// ciphertext + 16-byte authentication tag). Keep this formula aligned with
// SyncEncryptionService._encodeWrittenCiphertext and _uploadAttachment.
export const MAX_UPLOAD_PLAINTEXT_BYTES = 50 * 1024 * 1024;
export const AES_GCM_TAG_BYTES = 16;
export const ATTACHMENT_NONCE_BYTES = 12;
export const MAX_CIPHERTEXT_PREFIX_BYTES = 3;
export const MAX_UPLOAD_BYTES = ATTACHMENT_NONCE_BYTES +
  MAX_CIPHERTEXT_PREFIX_BYTES +
  4 * Math.ceil((MAX_UPLOAD_PLAINTEXT_BYTES + AES_GCM_TAG_BYTES) / 3);

export type ListKeysResult = {
  keys: string[];
  truncated: boolean;
};

const exactDeletionRefusals = {
  busy: { status: 503, error: "sync_owner_busy" },
  stale: { status: 409, error: "stale_reset_generation" },
  denied: { status: 403, error: "sync_delete_denied" },
  unauthenticated: { status: 401, error: "invalid_token" },
  malformed: { status: 400, error: "invalid_delete_reference" },
  capacity: { status: 429, error: "sync_blob_cleanup_capacity" },
} as const;

export type ExactDeletionDecision =
  | { status: "ok"; data: unknown }
  | { status: keyof typeof exactDeletionRefusals };

type ExactDeletionEvent =
  | { operationId: string; outcome: "start" }
  | {
    operationId: string;
    outcome: "ok" | "failed";
    durationMs: number;
    code?: string;
  };

export type DeleteObjectsResult = {
  Errors?: Array<{
    Key?: string;
    Code?: string;
    Message?: string;
  }>;
};

// S3-compatible multi-delete endpoints can return HTTP 200 while reporting
// individual object failures in the response body.
export function failedDeleteKeys(result: DeleteObjectsResult): string[] {
  return (result.Errors ?? [])
    .map((error) => error.Key)
    .filter((key): key is string => typeof key === "string" && key.length > 0);
}

export function requireSuccessfulDeleteObjects(
  result: DeleteObjectsResult,
): void {
  if ((result.Errors?.length ?? 0) === 0) return;
  const failedKeys = failedDeleteKeys(result);
  throw new Error(
    `S3 multi-delete failed for ${
      failedKeys.length || result.Errors!.length
    } object(s)`,
  );
}

export type SyncBlobHandlerDependencies = {
  authenticate(authHeader: string): Promise<string | null>;
  requireWriteAccess(authHeader: string, userId: string): Promise<boolean>;
  requireReadAccess(authHeader: string, userId: string): Promise<boolean>;
  requireDeleteAccess(authHeader: string, userId: string): Promise<boolean>;
  authorizeUpload?(
    authHeader: string,
    generation: string,
  ): Promise<UploadAuthorization>;
  reserveUpload?(
    authHeader: string,
    storageKey: string,
    logicalKey: string,
    generation: string | null,
    contentLength: number,
  ): Promise<UploadAuthorization>;
  finalizeUpload?(
    authHeader: string,
    storageKey: string,
    generation: string,
  ): Promise<UploadAuthorization>;
  claimDeletion?(
    authHeader: string,
    keys: string[],
  ): Promise<{ keys: string[]; pending: number }>;
  claimExactDeletion?(
    authHeader: string,
    key: string,
    generation: string,
  ): Promise<ExactDeletionDecision>;
  workspaceCandidates?(authHeader: string, syncId: string): Promise<string[]>;
  cleanupStatus?(authHeader: string): Promise<number>;
  retirementClaim?(
    authHeader: string,
    generation: string,
    capability: string,
    keys: string[],
  ): Promise<
    {
      keys: string[];
      legacyKeys: string[];
      pending: number;
      leases: RetirementCleanupLease[];
    } | null
  >;
  deleteLegacyKeys?(keys: string[]): Promise<void>;
  recordRetirementDeletes?(leases: CleanupLease[]): Promise<void>;
  headObject?(key: string): Promise<void>;
  signUpload(input: {
    key: string;
    contentType: string;
    contentLength: number;
  }): Promise<SignedUpload>;
  signDownload(key: string): Promise<{ url: string; expiresIn: number }>;
  deleteKeys(keys: string[]): Promise<void>;
  listKeys(
    prefix: string,
    maxKeys: number,
    retainBatch?: boolean,
  ): Promise<ListKeysResult>;
  onError?(action: unknown, error: unknown): void;
  onUploadBlocked?(code: string): void;
  onExactDeletionEvent?(event: ExactDeletionEvent): void;
};

function jsonResponse(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: {
      "Content-Type": "application/json",
      "Cache-Control": "no-store",
    },
  });
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

function validateKey(value: unknown, userId: string): string | null {
  if (typeof value !== "string") return null;
  const key = value.trim();
  if (
    key.length === 0 ||
    key.length > 1024 ||
    key.startsWith("/") ||
    key.includes("\0") ||
    key.includes("..") ||
    !key.startsWith(`${userId}/`)
  ) {
    return null;
  }
  return key;
}

function validateKeys(value: unknown, userId: string): string[] | null {
  if (!Array.isArray(value) || value.length > MAX_DELETE_KEYS) return null;
  const unique = new Set<string>();
  for (const item of value) {
    const key = validateKey(item, userId);
    if (key === null || unique.has(key)) return null;
    unique.add(key);
  }
  return [...unique];
}

function exactDeletionClaim(
  data: unknown,
  key: string,
  generation: string,
) {
  if (
    !isRecord(data) || Object.keys(data).length !== 6 ||
    !["key", "resetGeneration", "store", "state", "deleteRequired", "pending"]
      .every(
        (field) => Object.hasOwn(data, field),
      ) ||
    data.key !== key || data.resetGeneration !== generation ||
    data.store !== "s3"
  ) return null;

  const { state, deleteRequired, pending } = data;
  if (
    !((state === "live" || state === "settled") && deleteRequired === false &&
      pending === 0) &&
    !(state === "deferred" && deleteRequired === false && pending === 1) &&
    !(state === "fenced" && deleteRequired === true && pending === 1)
  ) return null;
  return { state, deleteRequired, pending };
}

function validateContentType(value: unknown): string | null {
  if (value === undefined) return "application/octet-stream";
  if (typeof value !== "string") return null;
  const contentType = value.trim();
  if (
    contentType.length === 0 ||
    contentType.length > 255 ||
    [...contentType].some((character) => {
      const code = character.charCodeAt(0);
      return code <= 0x1f || code >= 0x7f;
    })
  ) {
    return null;
  }
  return contentType;
}

export function createSyncBlobHandler(
  dependencies: SyncBlobHandlerDependencies,
): (request: Request) => Promise<Response> {
  async function deleteExact(
    body: Record<string, unknown>,
    authHeader: string,
    userId: string,
    claim: NonNullable<SyncBlobHandlerDependencies["claimExactDeletion"]>,
  ): Promise<Response> {
    const operationId = crypto.randomUUID();
    const started = performance.now();
    dependencies.onExactDeletionEvent?.({ operationId, outcome: "start" });

    function finish(
      response: Response,
      code?: string,
    ): Response {
      dependencies.onExactDeletionEvent?.({
        operationId,
        outcome: code === undefined ? "ok" : "failed",
        durationMs: performance.now() - started,
        ...(code === undefined ? {} : { code }),
      });
      return response;
    }

    function fail(code: string, status = 400, diagnosticCode = code): Response {
      return finish(jsonResponse({ error: code }, status), diagnosticCode);
    }

    const key = body.key;
    // Validate with the legacy bounds, then require byte-exact input.
    if (
      typeof key !== "string" || validateKey(key, userId) !== key ||
      new TextEncoder().encode(key).byteLength > 1024 ||
      /[\uD800-\uDFFF]/u.test(key)
    ) {
      return fail("invalid_key");
    }
    const generation = parseResetGeneration(body.resetGeneration);
    if (generation === null) return fail("invalid_reset_generation");
    if (hasGenerationNamespace(key)) {
      const parsed = parseGenerationKey(key, userId);
      if (parsed === null) return fail("invalid_key");
      if (parsed.resetGeneration !== generation) {
        return fail("stale_reset_generation", 409);
      }
    }

    // The exact claim owns all three access checks and the generation lock in
    // one SQL transaction. No separate preflight may bind the caller's session.
    let decision: ExactDeletionDecision;
    try {
      decision = await claim(authHeader, key, generation);
    } catch {
      return fail("blob_operation_failed", 500, "sync_blob_exact_claim_failed");
    }
    if (decision.status !== "ok") {
      const { error, status } = exactDeletionRefusals[decision.status];
      const response = jsonResponse({ error }, status);
      if (decision.status === "busy") response.headers.set("Retry-After", "1");
      return finish(response, error);
    }

    const result = exactDeletionClaim(decision.data, key, generation);
    if (result === null) {
      return fail(
        "blob_operation_failed",
        500,
        "sync_blob_exact_receipt_invalid",
      );
    }
    let deleted = 0;
    if (result.deleteRequired) {
      // Mirror the RPC's dispatch check if a mismatched server accepts a key
      // that DeleteObjects cannot represent as XML 1.0 text.
      if (/[\u0000-\u0008\u000B\u000C\u000E-\u001F\uFFFE\uFFFF]/u.test(key)) {
        return fail("invalid_delete_reference");
      }
      try {
        await dependencies.deleteKeys([key]);
        deleted = 1;
      } catch {
        return fail(
          "blob_operation_failed",
          500,
          "sync_blob_exact_s3_delete_failed",
        );
      }
    }
    return finish(jsonResponse({
      deleted,
      pending: result.pending,
      receipt: {
        store: "s3",
        key,
        resetGeneration: generation,
        state: result.state,
      },
    }));
  }

  async function authorize(
    authHeader: string,
    generation: string,
  ): Promise<Response | null> {
    if (!dependencies.authorizeUpload) {
      throw new Error("sync_blob_authorization_unavailable");
    }
    const result = await dependencies.authorizeUpload(authHeader, generation);
    if (
      result.status === "stale" ||
      (result.status === "ok" && result.resetGeneration !== generation)
    ) {
      return jsonResponse({ error: "stale_reset_generation" }, 409);
    }
    if (result.status !== "ok") {
      return jsonResponse({ error: "sync_write_denied" }, 403);
    }
    return null;
  }

  return async (request: Request): Promise<Response> => {
    if (request.method === "OPTIONS") {
      return new Response(null, { status: 204 });
    }
    if (request.method !== "POST") {
      return jsonResponse({ error: "method_not_allowed" }, 405);
    }

    const authHeader = request.headers.get("authorization") ?? "";
    if (!/^Bearer [^\s]+$/i.test(authHeader)) {
      return jsonResponse({ error: "missing_bearer_token" }, 401);
    }

    let userId: string | null;
    try {
      userId = await dependencies.authenticate(authHeader);
    } catch {
      return jsonResponse({ error: "authentication_unavailable" }, 503);
    }
    if (userId === null) {
      return jsonResponse({ error: "invalid_token" }, 401);
    }

    const contentType = request.headers.get("content-type")?.split(";", 1)[0]
      .trim().toLowerCase();
    if (contentType !== "application/json") {
      return jsonResponse({ error: "invalid_content_type" }, 415);
    }

    let body: Record<string, unknown>;
    try {
      const parsed = await readBoundedJson(request, MAX_BLOB_REQUEST_BYTES);
      if (!isRecord(parsed)) throw new RequestBodyError("INVALID_JSON");
      body = parsed;
    } catch (error) {
      const tooLarge = error instanceof RequestBodyError &&
        error.code === "REQUEST_TOO_LARGE";
      return jsonResponse(
        { error: tooLarge ? "request_too_large" : "invalid_json" },
        tooLarge ? 413 : 400,
      );
    }

    const action = body.action;
    try {
      if (action === "retirement-cleanup") {
        const generation = parseResetGeneration(body.resetGeneration);
        const capability = body.capability;
        if (
          generation === null || typeof capability !== "string" ||
          !/^[A-Za-z0-9+/]{43}=$/.test(capability)
        ) {
          return jsonResponse({ error: "invalid_reset_capability" }, 400);
        }
        if (!dependencies.retirementClaim || !dependencies.deleteLegacyKeys) {
          throw new Error("sync_blob_retirement_unavailable");
        }
        const claim = (keys: string[]) =>
          dependencies.retirementClaim!(
            authHeader,
            generation,
            capability,
            keys,
          );
        // Every external delete has a permanent claim and a bounded lease.
        // Delete from both stores before recording a real successful receipt.
        // Unlisted issued PUTs stay in the SQL inventory until late settlement.
        const remove = async (selected: Awaited<ReturnType<typeof claim>>) => {
          if (selected === null) return null;
          const keys = validateKeys(selected.keys, userId);
          if (
            keys === null || selected.leases.length !== keys.length ||
            selected.leases.some((lease) =>
              lease.user_id !== userId ||
              !keys.includes(lease.storage_key)
            )
          ) {
            throw new Error("sync_blob_retirement_inventory_invalid");
          }
          if (keys.length) {
            const requireWindow = (milliseconds: number) => {
              if (
                selected.leases.some((lease) =>
                  !Number.isFinite(Date.parse(lease.lease_until)) ||
                  Date.parse(lease.lease_until) - Date.now() < milliseconds
                )
              ) {
                throw new Error("sync_blob_retirement_lease_expired");
              }
            };
            // A delayed RPC response must never dispatch an expired delete.
            // Both external requests have a 30-second deadline plus headroom.
            requireWindow(70_000);
            await dependencies.deleteLegacyKeys!(keys);
            requireWindow(35_000);
            await dependencies.deleteKeys(keys);
            if (!dependencies.recordRetirementDeletes) {
              throw new Error("sync_blob_retirement_receipt_unavailable");
            }
            await dependencies.recordRetirementDeletes(selected.leases);
          }
          return keys.length;
        };
        // SQL decides deletion and build admission before any storage call.
        const initial = await remove(await claim([]));
        if (initial === null) {
          return jsonResponse({ error: "sync_delete_denied" }, 403);
        }
        const inventory = await dependencies.listKeys(
          `${userId}/`,
          MAX_DELETE_KEYS,
          true,
        );
        const keys = validateKeys(inventory.keys, userId);
        if (keys === null) {
          throw new Error("sync_blob_retirement_inventory_invalid");
        }
        let discovered = 0;
        if (keys.length) {
          const count = await remove(await claim(keys));
          if (count === null) {
            return jsonResponse({ error: "sync_delete_denied" }, 403);
          }
          discovered = count;
        }
        const status = await claim([]);
        if (status === null) {
          return jsonResponse({ error: "sync_delete_denied" }, 403);
        }
        return jsonResponse({
          deleted: initial + discovered,
          pending: Math.max(status.pending, inventory.truncated ? 1 : 0),
        });
      }

      if (action === "sign-upload") {
        let key = validateKey(body.key, userId);
        const uploadContentType = validateContentType(body.contentType);
        const contentLength = body.contentLength;
        if (key === null) return jsonResponse({ error: "invalid_key" }, 400);
        if (hasGenerationNamespace(key)) {
          return jsonResponse({ error: "invalid_key" }, 400);
        }
        const logicalKey = key;
        const protectedUpload = Object.hasOwn(body, "resetGeneration");
        const generation = parseResetGeneration(body.resetGeneration);
        if (protectedUpload && generation === null) {
          return jsonResponse({ error: "invalid_reset_generation" }, 400);
        }
        if (uploadContentType === null) {
          return jsonResponse({ error: "invalid_content_type" }, 400);
        }
        if (
          typeof contentLength !== "number" ||
          !Number.isSafeInteger(contentLength) ||
          contentLength < 0 ||
          contentLength > MAX_UPLOAD_BYTES
        ) {
          return jsonResponse({ error: "invalid_content_length" }, 400);
        }
        if (generation !== null) {
          const physicalKey = generationStorageKey(
            key,
            userId,
            generation,
            crypto.randomUUID(),
          );
          if (physicalKey === null) {
            return jsonResponse({ error: "invalid_key" }, 400);
          }
          const denied = await authorize(authHeader, generation);
          if (denied) return denied;
          key = physicalKey;
        }
        if (!await dependencies.requireWriteAccess(authHeader, userId)) {
          return jsonResponse({ error: "sync_write_denied" }, 403);
        }
        if (!dependencies.reserveUpload) {
          throw new Error("sync_blob_reservation_unavailable");
        }
        const reserved = await dependencies.reserveUpload(
          authHeader,
          key,
          logicalKey,
          generation,
          contentLength,
        );
        if (reserved.status === "full") {
          // 403, not 429: released apps retry a 429 at once, and only a
          // delete by the account owner can make room.
          dependencies.onUploadBlocked?.("sync_storage_limit_reached");
          return jsonResponse({ error: "sync_storage_limit_reached" }, 403);
        }
        if (reserved.status === "capacity") {
          return jsonResponse({ error: "sync_blob_cleanup_capacity" }, 429);
        }
        if (reserved.status === "stale") {
          return jsonResponse({ error: "stale_reset_generation" }, 409);
        }
        if (reserved.status !== "ok") {
          return jsonResponse({ error: "sync_write_denied" }, 403);
        }
        if (generation !== null && reserved.resetGeneration !== generation) {
          return jsonResponse({ error: "stale_reset_generation" }, 409);
        }
        const signed = await dependencies.signUpload({
          key,
          contentType: uploadContentType,
          contentLength,
        });
        return jsonResponse(
          protectedUpload
            ? { ...signed, resetGeneration: generation, storageKey: key }
            : signed,
        );
      }

      if (action === "finalize-upload") {
        const key = validateKey(body.storageKey, userId);
        const parsed = parseGenerationKey(body.storageKey, userId);
        const generation = parseResetGeneration(body.resetGeneration);
        if (
          key === null || parsed === null || generation === null ||
          parsed.resetGeneration !== generation
        ) {
          return jsonResponse({ error: "invalid_upload_reference" }, 400);
        }
        const denied = await authorize(authHeader, generation);
        if (denied) return denied;
        if (!await dependencies.requireWriteAccess(authHeader, userId)) {
          return jsonResponse({ error: "sync_write_denied" }, 403);
        }
        if (!dependencies.headObject) {
          throw new Error("sync_blob_head_unavailable");
        }
        await dependencies.headObject(key);
        const resetDuringHead = await authorize(authHeader, generation);
        if (resetDuringHead) return resetDuringHead;
        if (!dependencies.finalizeUpload) {
          throw new Error("sync_blob_reservation_unavailable");
        }
        const finalized = await dependencies.finalizeUpload(
          authHeader,
          key,
          generation,
        );
        if (finalized.status === "stale") {
          return jsonResponse({ error: "stale_reset_generation" }, 409);
        }
        if (finalized.status !== "ok") {
          return jsonResponse({ error: "sync_write_denied" }, 403);
        }
        // This is not a metadata commit. The attachment trigger checks again
        // while holding the profile lock through the real row commit.
        return jsonResponse(parsed);
      }

      if (action === "sign-download") {
        const key = validateKey(body.key, userId);
        if (key === null) return jsonResponse({ error: "invalid_key" }, 400);
        if (!await dependencies.requireReadAccess(authHeader, userId)) {
          return jsonResponse({ error: "sync_read_denied" }, 403);
        }
        return jsonResponse(await dependencies.signDownload(key));
      }

      if (action === "delete") {
        const keys = validateKeys(body.keys, userId);
        if (keys === null) {
          return jsonResponse({ error: "invalid_keys" }, 400);
        }
        if (!await dependencies.requireDeleteAccess(authHeader, userId)) {
          return jsonResponse({ error: "sync_delete_denied" }, 403);
        }
        if (!dependencies.claimDeletion) {
          throw new Error("sync_blob_claim_unavailable");
        }
        const claim = await dependencies.claimDeletion(authHeader, keys);
        if (claim.keys.some((key) => !keys.includes(key))) {
          throw new Error("sync_blob_claim_invalid");
        }
        if (claim.keys.length > 0) await dependencies.deleteKeys(claim.keys);
        return jsonResponse({
          deleted: claim.keys.length,
          pending: claim.pending,
        });
      }

      if (action === "delete-exact" && dependencies.claimExactDeletion) {
        return await deleteExact(
          body,
          authHeader,
          userId,
          dependencies.claimExactDeletion,
        );
      }

      if (action === "cleanup-status") {
        if (!await dependencies.requireDeleteAccess(authHeader, userId)) {
          return jsonResponse({ error: "sync_delete_denied" }, 403);
        }
        if (!dependencies.cleanupStatus) {
          throw new Error("sync_blob_status_unavailable");
        }
        const pending = await dependencies.cleanupStatus(authHeader);
        if (!Number.isSafeInteger(pending) || pending < 0 || pending > 4097) {
          throw new Error("sync_blob_status_invalid");
        }
        return jsonResponse({ pending });
      }

      if (action === "forget-workspace") {
        const syncId = body.syncId;
        if (
          typeof syncId !== "string" || !/^[A-Za-z0-9_-]{1,128}$/.test(syncId)
        ) {
          return jsonResponse({ error: "invalid_sync_id" }, 400);
        }
        if (!await dependencies.requireDeleteAccess(authHeader, userId)) {
          return jsonResponse({ error: "sync_delete_denied" }, 403);
        }
        if (!dependencies.workspaceCandidates || !dependencies.claimDeletion) {
          throw new Error("sync_blob_claim_unavailable");
        }
        const legacy = await dependencies.listKeys(
          `${userId}/workspace/${syncId}/`,
          MAX_LIST_KEYS,
        );
        if (legacy.truncated) {
          return jsonResponse({ error: "list_limit_exceeded" }, 409);
        }
        const retained = await dependencies.workspaceCandidates(
          authHeader,
          syncId,
        );
        const keys = [...new Set([...legacy.keys, ...retained])];
        if (
          keys.length > MAX_LIST_KEYS ||
          keys.some((key) => validateKey(key, userId) === null)
        ) {
          throw new Error("sync_blob_inventory_invalid");
        }
        let deleted = 0;
        let pending = 0;
        for (let start = 0; start < keys.length; start += MAX_DELETE_KEYS) {
          const batch = keys.slice(start, start + MAX_DELETE_KEYS);
          const claim = await dependencies.claimDeletion(authHeader, batch);
          if (claim.keys.some((key) => !batch.includes(key))) {
            throw new Error("sync_blob_claim_invalid");
          }
          if (claim.keys.length > 0) await dependencies.deleteKeys(claim.keys);
          deleted += claim.keys.length;
          pending += claim.pending;
        }
        return jsonResponse({ deleted, pending });
      }

      if (action === "list") {
        const prefix = validateKey(body.prefix, userId);
        if (prefix === null) {
          return jsonResponse({ error: "invalid_prefix" }, 400);
        }
        if (!await dependencies.requireReadAccess(authHeader, userId)) {
          return jsonResponse({ error: "sync_read_denied" }, 403);
        }
        const result = await dependencies.listKeys(prefix, MAX_LIST_KEYS);
        if (result.truncated) {
          return jsonResponse({ error: "list_limit_exceeded" }, 409);
        }
        return jsonResponse({ keys: result.keys });
      }

      return jsonResponse({ error: "unknown_action" }, 400);
    } catch (error) {
      dependencies.onError?.(action, error);
      if (error instanceof RetirementCleanupRefusal) {
        return error.code === "PT423"
          ? jsonResponse({ error: "sync_reset_account_deleting" }, 423)
          : jsonResponse({ error: "sync_reset_update_required" }, 426);
      }
      return jsonResponse({ error: "blob_operation_failed" }, 500);
    }
  };
}
