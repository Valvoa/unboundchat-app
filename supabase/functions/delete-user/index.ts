// SPDX-License-Identifier: MIT
import {
  createSupabaseUserClient,
  requireSupabasePublishableKey,
} from "../_shared/supabase_publishable.ts";
import {
  createSupabaseSecretClient,
  requireSupabaseSecretKey,
  supabaseSecretHeaders,
} from "../_shared/supabase_secret.ts";
// Durable account-deletion saga. Authentication is intentionally performed in
// this function because config.toml permits post-auth capability resumes.

import {
  AbortMultipartUploadCommand,
  DeleteObjectsCommand,
  ListMultipartUploadsCommand,
  ListObjectsV2Command,
  ListObjectVersionsCommand,
  S3Client,
} from "@aws-sdk/client-s3";
import {
  assertDeleteObjectsSucceeded,
  assertRevenueCatDeletionConfirmed,
  collectFirstStorageObjectKeys,
  DeletionStepError,
  STORAGE_CLEANUP_BUDGET_MS,
  type StorageListEntry,
} from "./cleanup.ts";
import {
  completedOperationFromTombstone,
  createDeleteUserHandler,
  type OperationLookup,
  type VerifiedJwt,
} from "./handler.ts";
import {
  classifyRelationalRpcError,
  type DeletionOperation,
  type LeaseHeartbeat,
  revenueCatCustomerIdsFromOperation,
  type SagaDependencies,
  type StorageCleanupPhase,
  type StorageCleanupResult,
  type VerificationResult,
} from "./saga.ts";
import {
  type HermesTerminalProof,
  loadHermesTerminalPurgeConfig,
  runHermesTerminalPurge as executeHermesTerminalPurge,
} from "./hermes_terminal_purge.ts";
import { createGuardedAuthUserDeletion } from "./auth_deletion.ts";
import { legacyTraversalFromProgress } from "./storage_traversal.ts";
import { createDeletionSchedulerHandler } from "./scheduler.ts";

const STORAGE_BUCKET = "sync-attachments";
const EXTERNAL_BATCH_ROUNDS = 4;
const REVENUECAT_ID_MAX_LENGTH = 512;
const PROVIDER_REQUEST_TIMEOUT_MS = 15_000;
const UUID_PATTERN =
  /^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;

function requiredEnv(name: string): string {
  const value = Deno.env.get(name)?.trim();
  if (!value) throw new Error(`${name} is not configured`);
  return value;
}

function optionalEnv(name: string): string | undefined {
  const value = Deno.env.get(name)?.trim();
  return value ? value : undefined;
}

function boolEnv(name: string, fallback: boolean): boolean {
  const value = optionalEnv(name)?.toLowerCase();
  if (!value) return fallback;
  return ["1", "true", "yes", "on"].includes(value);
}

const SUPABASE_URL = requiredEnv("SUPABASE_URL");
const SUPABASE_PUBLIC_KEY = requireSupabasePublishableKey({
  allowLegacy: true,
});
const SUPABASE_SECRET_KEY = requireSupabaseSecretKey({ allowLegacy: true });
const ADMIN_EMAIL = optionalEnv("ADMIN_EMAIL") ?? "";
const REVENUECAT_API_KEY = optionalEnv("REVENUECAT_SECRET_API_KEY") ??
  optionalEnv("REVENUECAT_REST_API_KEY") ?? "";

const adminClient = createSupabaseSecretClient(
  SUPABASE_URL,
  SUPABASE_SECRET_KEY,
);
const adminAuth = adminClient.auth as unknown as {
  getUser(token: string): Promise<{
    data: { user: { id: string; email?: string } | null };
    error: unknown;
  }>;
  admin: {
    getUserById(userId: string): Promise<{
      data: { user: { id: string } | null };
      error: unknown;
    }>;
    deleteUser(userId: string): Promise<{ error: unknown }>;
  };
};

type BlobStoreConfig = {
  endpoint: string;
  region: string;
  accessKeyId: string;
  secretAccessKey: string;
  bucket: string;
  forcePathStyle: boolean;
  versionedInventory: boolean;
};

function blobStoreConfig(): BlobStoreConfig | null {
  const accountId = optionalEnv("R2_ACCOUNT_ID");
  const endpoint = optionalEnv("SYNC_BLOB_S3_ENDPOINT") ??
    (accountId ? `https://${accountId}.r2.cloudflarestorage.com` : undefined);
  const accessKeyId = optionalEnv("SYNC_BLOB_S3_ACCESS_KEY_ID") ??
    optionalEnv("R2_ACCESS_KEY_ID");
  const secretAccessKey = optionalEnv("SYNC_BLOB_S3_SECRET_ACCESS_KEY") ??
    optionalEnv("R2_SECRET_ACCESS_KEY");
  const bucket = optionalEnv("SYNC_BLOB_S3_BUCKET") ?? optionalEnv("R2_BUCKET");
  if (!endpoint || !accessKeyId || !secretAccessKey || !bucket) return null;
  let endpointHost: string;
  try {
    endpointHost = new URL(endpoint).hostname.toLowerCase();
  } catch {
    return null;
  }
  return {
    endpoint: endpoint.replace(/\/+$/, ""),
    region: optionalEnv("SYNC_BLOB_S3_REGION") ?? optionalEnv("R2_REGION") ??
      "auto",
    accessKeyId,
    secretAccessKey,
    bucket,
    forcePathStyle: boolEnv("SYNC_BLOB_S3_FORCE_PATH_STYLE", true),
    versionedInventory: !endpointHost.endsWith(
      ".r2.cloudflarestorage.com",
    ),
  };
}

let cachedS3: { config: BlobStoreConfig; client: S3Client } | null = null;

function requireS3(): { config: BlobStoreConfig; client: S3Client } {
  if (cachedS3) return cachedS3;
  const config = blobStoreConfig();
  if (!config) throw new DeletionStepError("MISSING_BLOB_STORE_CONFIG");
  cachedS3 = {
    config,
    client: new S3Client({
      region: config.region,
      endpoint: config.endpoint,
      forcePathStyle: config.forcePathStyle,
      credentials: {
        accessKeyId: config.accessKeyId,
        secretAccessKey: config.secretAccessKey,
      },
    }),
  };
  return cachedS3;
}
async function withLeaseBoundRequest<T>(
  heartbeat: LeaseHeartbeat,
  errorCode: string,
  request: (signal: AbortSignal) => Promise<T>,
): Promise<T> {
  await heartbeat();
  let result: T;
  try {
    result = await request(
      AbortSignal.timeout(PROVIDER_REQUEST_TIMEOUT_MS),
    );
  } catch {
    throw new DeletionStepError(errorCode);
  }
  await heartbeat();
  return result;
}

function secretKeyHeaders(): Record<string, string> {
  return {
    ...supabaseSecretHeaders(SUPABASE_SECRET_KEY),
    "Accept": "application/json",
    "Content-Type": "application/json",
  };
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

function operationFrom(value: unknown): DeletionOperation {
  const candidate = Array.isArray(value) ? value[0] : value;
  if (
    !isRecord(candidate) ||
    typeof candidate.operation_id !== "string" ||
    !UUID_PATTERN.test(candidate.operation_id) ||
    typeof candidate.user_id !== "string" ||
    !UUID_PATTERN.test(candidate.user_id) ||
    typeof candidate.capability_hash !== "string" ||
    !/^[0-9a-f]{64}$/.test(candidate.capability_hash) ||
    (candidate.caller_kind !== "self" && candidate.caller_kind !== "admin") ||
    typeof candidate.actor_user_id !== "string" ||
    !UUID_PATTERN.test(candidate.actor_user_id) ||
    (candidate.caller_kind === "self" &&
      candidate.actor_user_id !== candidate.user_id) ||
    (candidate.caller_kind === "admin" &&
      candidate.actor_user_id === candidate.user_id) ||
    typeof candidate.status !== "string" ||
    ![
      "quiescing",
      "external_storage",
      "revenuecat",
      "relational",
      "hermes",
      "auth",
      "verifying",
      "completed",
    ].includes(candidate.status) ||
    typeof candidate.quiesce_until !== "string" ||
    typeof candidate.attempt_count !== "number" ||
    !Number.isSafeInteger(candidate.attempt_count) ||
    candidate.attempt_count < 0 ||
    !validHermesOperationState(candidate)
  ) {
    throw new DeletionStepError("INVALID_OPERATION_ROW");
  }
  return candidate as DeletionOperation;
}

function validHermesOperationState(
  candidate: Record<string, unknown>,
): boolean {
  const policy = candidate.hermes_policy;
  const required = policy === "required";
  const unbound = policy === "historical_unknown" ||
    policy === "pre_hermes_not_applicable";
  if (!required && !unbound) return false;
  if (required) {
    if (
      typeof candidate.hermes_target_origin !== "string" ||
      typeof candidate.hermes_inventory_baseline_id !== "string"
    ) return false;
  } else if (
    candidate.hermes_target_origin != null ||
    candidate.hermes_inventory_baseline_id != null
  ) return false;
  if (candidate.hermes_verified !== true) {
    return candidate.hermes_verified === false &&
      candidate.hermes_inventory_version == null &&
      candidate.hermes_expected_token_count == null &&
      candidate.hermes_expected_gateway_count == null &&
      candidate.hermes_started_at_ms == null &&
      candidate.hermes_verified_at_ms == null;
  }
  const historicalVersion = candidate.hermes_inventory_version === 1 ||
    candidate.hermes_inventory_version === 2;
  return required && historicalVersion &&
    isSafeCount(candidate.hermes_expected_token_count) &&
    isSafeCount(candidate.hermes_expected_gateway_count) &&
    isSafeCount(candidate.hermes_started_at_ms) &&
    isSafeCount(candidate.hermes_verified_at_ms) &&
    candidate.hermes_verified_at_ms >= candidate.hermes_started_at_ms;
}

function isSafeCount(value: unknown): value is number {
  return typeof value === "number" && Number.isSafeInteger(value) && value >= 0;
}
function countRecord(
  value: unknown,
): Readonly<Record<string, number>> | null {
  if (!isRecord(value)) return null;
  for (const count of Object.values(value)) {
    if (
      typeof count !== "number" ||
      !Number.isSafeInteger(count) ||
      count < 0
    ) {
      return null;
    }
  }
  return value as Readonly<Record<string, number>>;
}

function jwtAal(token: string): string | null {
  try {
    const payloadPart = token.split(".")[1];
    if (!payloadPart) return null;
    const padded = payloadPart.replace(/-/g, "+").replace(/_/g, "/")
      .padEnd(Math.ceil(payloadPart.length / 4) * 4, "=");
    const payload = JSON.parse(atob(padded));
    return isRecord(payload) && typeof payload.aal === "string"
      ? payload.aal
      : null;
  } catch {
    return null;
  }
}

async function verifyJwt(token: string): Promise<VerifiedJwt | null> {
  const { data, error } = await adminAuth.getUser(token);
  if (error || !data.user) return null;
  const callerClient = createSupabaseUserClient(
    SUPABASE_URL,
    SUPABASE_PUBLIC_KEY,
    `Bearer ${token}`,
  );
  const live = await callerClient.rpc("is_own_auth_session_live");
  if (live.error) throw live.error;
  if (live.data !== true) return null;

  return {
    subject: data.user.id,
    email: data.user.email ?? null,
    aal: jwtAal(token),
  };
}

async function lookupOperation(
  targetUserId: string,
  capabilityHash: string,
): Promise<OperationLookup> {
  const purge = await adminClient.rpc(
    "purge_expired_account_deletion_receipts",
  );
  if (purge.error) throw purge.error;
  const byCapability = await adminClient.from("account_deletion_receipts")
    .select("*").eq("capability_hash", capabilityHash).maybeSingle();
  if (byCapability.error) throw byCapability.error;
  if (byCapability.data) {
    return byCapability.data.user_id === targetUserId
      ? { kind: "match", operation: operationFrom(byCapability.data) }
      : { kind: "mismatch" };
  }
  const completedByCapability = await adminClient.from(
    "account_deletion_tombstones",
  ).select("*").eq("capability_hash", capabilityHash).maybeSingle();
  if (completedByCapability.error) throw completedByCapability.error;
  if (completedByCapability.data) {
    return completedByCapability.data.user_id === targetUserId
      ? {
        kind: "match",
        operation: completedOperationFromTombstone(completedByCapability.data),
      }
      : { kind: "mismatch" };
  }
  const byTarget = await adminClient.from("account_deletion_receipts")
    .select("*").eq("user_id", targetUserId).maybeSingle();
  if (byTarget.error) throw byTarget.error;
  if (byTarget.data) {
    return {
      kind: "mismatch",
      operation: operationFrom(byTarget.data),
    };
  }
  const completedByTarget = await adminClient.from(
    "account_deletion_tombstones",
  ).select("*").eq("user_id", targetUserId).maybeSingle();
  if (completedByTarget.error) throw completedByTarget.error;
  if (completedByTarget.data) {
    return {
      kind: "mismatch",
      operation: completedOperationFromTombstone(completedByTarget.data),
    };
  }
  return { kind: "none" };
}

async function beginOperation(input: {
  targetUserId: string;
  capabilityHash: string;
  callerKind: "self" | "admin";
  actorUserId: string;
}): Promise<DeletionOperation> {
  const hermes = loadHermesTerminalPurgeConfig();
  const { data, error } = await adminClient.rpc("begin_account_deletion", {
    p_target_user_id: input.targetUserId,
    p_capability_hash: input.capabilityHash,
    p_caller_kind: input.callerKind,
    p_actor_user_id: input.actorUserId,
    p_hermes_policy: hermes.policy,
    p_target_origin: hermes.targetOrigin,
    p_inventory_baseline_id: hermes.inventoryBaselineId,
  });
  if (error) {
    if (String(error.message).includes("operation_binding_mismatch")) {
      throw { code: "OPERATION_BINDING_MISMATCH" };
    }
    if (String(error.message).includes("HERMES_TARGET_MISMATCH")) {
      throw new DeletionStepError("HERMES_TARGET_MISMATCH");
    }
    throw error;
  }
  return operationFrom(data);
}

async function listLegacyFirstPage(
  path: string,
  limit: number,
  heartbeat: LeaseHeartbeat,
): Promise<readonly StorageListEntry[]> {
  return await withLeaseBoundRequest(
    heartbeat,
    "LEGACY_STORAGE_LIST_FAILED",
    async (signal) => {
      const response = await fetch(
        `${SUPABASE_URL}/storage/v1/object/list/${
          encodeURIComponent(STORAGE_BUCKET)
        }`,
        {
          method: "POST",
          headers: secretKeyHeaders(),
          body: JSON.stringify({
            prefix: path,
            limit,
            offset: 0,
            sortBy: { column: "name", order: "asc" },
          }),
          signal,
        },
      );
      if (!response.ok) {
        throw new DeletionStepError("LEGACY_STORAGE_LIST_FAILED");
      }
      const payload: unknown = await response.json();
      if (
        !Array.isArray(payload) ||
        payload.some((entry) =>
          !isRecord(entry) || typeof entry.name !== "string"
        )
      ) {
        throw new DeletionStepError("LEGACY_STORAGE_LIST_INVALID");
      }
      return payload as StorageListEntry[];
    },
  );
}

async function deleteLegacyObjects(
  keys: readonly string[],
  heartbeat: LeaseHeartbeat,
): Promise<void> {
  await withLeaseBoundRequest(
    heartbeat,
    "LEGACY_STORAGE_DELETE_FAILED",
    async (signal) => {
      const response = await fetch(
        `${SUPABASE_URL}/storage/v1/object/${
          encodeURIComponent(STORAGE_BUCKET)
        }`,
        {
          method: "DELETE",
          headers: secretKeyHeaders(),
          body: JSON.stringify({ prefixes: keys }),
          signal,
        },
      );
      if (!response.ok) {
        throw new DeletionStepError("LEGACY_STORAGE_DELETE_FAILED");
      }
    },
  );
}

async function deleteLegacyStorageBatch(
  userId: string,
  resumePaths: readonly string[],
  heartbeat: LeaseHeartbeat,
  shouldContinue: () => boolean,
): Promise<{ deleted: number; empty: boolean; resumePaths: string[] }> {
  const batch = await collectFirstStorageObjectKeys(
    userId,
    (path, limit) => listLegacyFirstPage(path, limit, heartbeat),
    { resumePaths, shouldContinue },
  );
  if (batch.keys.length > 0 && shouldContinue()) {
    await deleteLegacyObjects(batch.keys, heartbeat);
  } else if (batch.keys.length > 0) {
    // The cursor still includes this path, so offset-zero retry reconciles
    // objects whose deletion was deferred by the budget.
    return { deleted: 0, empty: false, resumePaths: batch.resumePaths };
  }
  return {
    deleted: batch.keys.length,
    empty: batch.keys.length === 0 && batch.listingComplete,
    resumePaths: batch.resumePaths,
  };
}

async function listS3Inventory(
  prefix: string,
  heartbeat: LeaseHeartbeat,
  shouldContinue: () => boolean = () => true,
) {
  if (!shouldContinue()) return null;
  const { config, client } = requireS3();
  let objects: { Key: string; VersionId?: string }[];
  if (config.versionedInventory) {
    const versions = await withLeaseBoundRequest(
      heartbeat,
      "BLOB_VERSION_INVENTORY_UNSUPPORTED",
      (signal) =>
        client.send(
          new ListObjectVersionsCommand({
            Bucket: config.bucket,
            Prefix: prefix,
            MaxKeys: 1000,
          }),
          { abortSignal: signal },
        ),
    );
    objects = [
      ...(versions.Versions ?? []),
      ...(versions.DeleteMarkers ?? []),
    ]
      .filter((entry) => entry.Key)
      .map((entry) => ({ Key: entry.Key!, VersionId: entry.VersionId }));
    if (versions.IsTruncated && objects.length === 0) {
      throw new DeletionStepError("BLOB_VERSION_INVENTORY_AMBIGUOUS");
    }
  } else {
    const current = await withLeaseBoundRequest(
      heartbeat,
      "BLOB_INVENTORY_FAILED",
      (signal) =>
        client.send(
          new ListObjectsV2Command({
            Bucket: config.bucket,
            Prefix: prefix,
            MaxKeys: 1000,
          }),
          { abortSignal: signal },
        ),
    );
    objects = (current.Contents ?? [])
      .filter((entry) => entry.Key)
      .map((entry) => ({ Key: entry.Key! }));
    if (current.IsTruncated && objects.length === 0) {
      throw new DeletionStepError("BLOB_INVENTORY_AMBIGUOUS");
    }
  }

  if (!shouldContinue()) return null;
  const multipart = await withLeaseBoundRequest(
    heartbeat,
    "BLOB_MULTIPART_INVENTORY_UNSUPPORTED",
    (signal) =>
      client.send(
        new ListMultipartUploadsCommand({
          Bucket: config.bucket,
          Prefix: prefix,
          MaxUploads: 20,
        }),
        { abortSignal: signal },
      ),
  );
  const uploads = (multipart.Uploads ?? []).filter((entry) =>
    entry.Key && entry.UploadId
  );
  if (multipart.IsTruncated && uploads.length === 0) {
    throw new DeletionStepError("BLOB_MULTIPART_INVENTORY_AMBIGUOUS");
  }
  return { objects, uploads, config, client };
}

async function deleteS3Batch(
  prefix: string,
  heartbeat: LeaseHeartbeat,
  shouldContinue: () => boolean,
): Promise<{ deleted: number; empty: boolean }> {
  const inventory = await listS3Inventory(prefix, heartbeat, shouldContinue);
  let deleted = 0;
  if (!inventory) return { deleted, empty: false };
  if (inventory.objects.length === 0 && inventory.uploads.length === 0) {
    return { deleted, empty: true };
  }
  if (inventory.objects.length > 0) {
    if (!shouldContinue()) return { deleted, empty: false };
    const result = await withLeaseBoundRequest(
      heartbeat,
      "BLOB_DELETE_FAILED",
      (signal) =>
        inventory.client.send(
          new DeleteObjectsCommand({
            Bucket: inventory.config.bucket,
            Delete: { Objects: inventory.objects, Quiet: true },
          }),
          { abortSignal: signal },
        ),
    );
    assertDeleteObjectsSucceeded(result);
    deleted += inventory.objects.length;
  }
  for (const upload of inventory.uploads) {
    if (!shouldContinue()) return { deleted, empty: false };
    await withLeaseBoundRequest(
      heartbeat,
      "BLOB_MULTIPART_ABORT_FAILED",
      (signal) =>
        inventory.client.send(
          new AbortMultipartUploadCommand({
            Bucket: inventory.config.bucket,
            Key: upload.Key!,
            UploadId: upload.UploadId!,
          }),
          { abortSignal: signal },
        ),
    );
    deleted++;
  }
  const verify = await listS3Inventory(prefix, heartbeat, shouldContinue);
  return {
    deleted,
    empty: verify !== null && verify.objects.length === 0 &&
      verify.uploads.length === 0,
  };
}

async function externalStorageEmpty(
  operation: DeletionOperation,
  heartbeat: LeaseHeartbeat,
): Promise<{
  s3: boolean;
  legacy: boolean;
  legacyTraversal?: readonly string[];
}> {
  const deadline = performance.now() + STORAGE_CLEANUP_BUDGET_MS;
  const shouldContinue = () => performance.now() < deadline;
  const userId = operation.user_id;
  const legacy = await collectFirstStorageObjectKeys(
    userId,
    (path, limit) => listLegacyFirstPage(path, limit, heartbeat),
    {
      maxKeys: 1,
      resumePaths: legacyTraversalFromProgress(operation, "verification"),
      shouldContinue,
    },
  );
  const s3 = legacy.keys.length === 0 && !legacy.listingComplete
    ? null
    : await listS3Inventory(`${userId}/`, heartbeat, shouldContinue);
  return {
    s3: s3 !== null && s3.objects.length === 0 && s3.uploads.length === 0,
    legacy: legacy.keys.length === 0 && legacy.listingComplete,
    ...(legacy.keys.length === 0 && !legacy.listingComplete
      ? { legacyTraversal: legacy.resumePaths }
      : {}),
  };
}

async function cleanupExternalStorage(
  operation: DeletionOperation,
  heartbeat: LeaseHeartbeat,
  phase: StorageCleanupPhase,
): Promise<StorageCleanupResult> {
  const userId = operation.user_id;
  let legacyTraversal = legacyTraversalFromProgress(operation, phase);
  let s3Deleted = 0;
  let legacyDeleted = 0;
  // Leave room for the final in-flight provider request (bounded to 15s),
  // lease-fenced cursor persistence and lease release before hosted expiry.
  const deadline = performance.now() + STORAGE_CLEANUP_BUDGET_MS;
  const shouldContinue = () => performance.now() < deadline;
  for (let round = 0; round < EXTERNAL_BATCH_ROUNDS; round++) {
    if (!shouldContinue()) break;
    const legacy = await deleteLegacyStorageBatch(
      userId,
      legacyTraversal,
      heartbeat,
      shouldContinue,
    );
    legacyTraversal = legacy.resumePaths;
    legacyDeleted += legacy.deleted;
    // Drain the durable legacy cursor first: a slow S3 inventory must not
    // consume every attempt before this traversal can advance.
    const s3 = await deleteS3Batch(`${userId}/`, heartbeat, shouldContinue);
    s3Deleted += s3.deleted;
    if (s3.empty && legacy.empty) {
      return {
        complete: true,
        s3Deleted,
        legacyDeleted,
        legacyTraversal,
      };
    }
  }
  if (!shouldContinue()) {
    console.log(JSON.stringify({
      event: "account_deletion.storage.progress",
      code: "STORAGE_BUDGET_REACHED",
      phase,
      traversal_depth: legacyTraversal.length,
      s3_deleted: s3Deleted,
      legacy_deleted: legacyDeleted,
    }));
  }
  return {
    complete: false,
    budgetReached: !shouldContinue(),
    s3Deleted,
    legacyDeleted,
    legacyTraversal,
  };
}

function requireRevenueCatKey(): string {
  if (!REVENUECAT_API_KEY) {
    throw new DeletionStepError("MISSING_REVENUECAT_CONFIG");
  }
  return REVENUECAT_API_KEY;
}

async function revenueCatRequest(
  appUserId: string,
  method: "DELETE",
  heartbeat: LeaseHeartbeat,
): Promise<Response> {
  if (
    appUserId.length === 0 ||
    appUserId.length > REVENUECAT_ID_MAX_LENGTH
  ) {
    throw new DeletionStepError("INVALID_REVENUECAT_CUSTOMER_ID");
  }
  const apiKey = requireRevenueCatKey();
  return await withLeaseBoundRequest(
    heartbeat,
    "REVENUECAT_REQUEST_FAILED",
    (signal) =>
      fetch(
        `https://api.revenuecat.com/v1/subscribers/${
          encodeURIComponent(appUserId)
        }`,
        {
          method,
          headers: {
            "Authorization": `Bearer ${apiKey}`,
            "Accept": "application/json",
          },
          signal,
        },
      ),
  );
}

async function snapshotRevenueCatCustomers(
  userId: string,
  heartbeat: LeaseHeartbeat,
): Promise<readonly string[]> {
  await heartbeat();
  const subscription = await adminClient.from("user_subscriptions")
    .select("revenuecat_app_user_id").eq("user_id", userId).maybeSingle();
  await heartbeat();
  if (subscription.error) {
    throw new DeletionStepError("REVENUECAT_ID_LOOKUP_FAILED");
  }
  const customerIds = new Set<string>([userId]);
  const storedId = subscription.data?.revenuecat_app_user_id;
  if (typeof storedId === "string" && storedId.trim()) {
    customerIds.add(storedId.trim());
  }
  for (const id of customerIds) {
    if (id.length > REVENUECAT_ID_MAX_LENGTH) {
      throw new DeletionStepError("INVALID_REVENUECAT_CUSTOMER_ID");
    }
  }
  return [...customerIds];
}

async function deleteAndVerifyRevenueCatCustomers(
  customerIds: readonly string[],
  heartbeat: LeaseHeartbeat,
): Promise<boolean> {
  for (const id of customerIds) {
    const response = await revenueCatRequest(id, "DELETE", heartbeat);
    assertRevenueCatDeletionConfirmed(response);
  }
  return true;
}

async function verifyRevenueCatCustomersAbsent(
  customerIds: readonly string[],
  heartbeat: LeaseHeartbeat,
): Promise<boolean> {
  return await deleteAndVerifyRevenueCatCustomers(customerIds, heartbeat);
}

async function authRequest(
  userId: string,
  method: "GET" | "DELETE",
  heartbeat: LeaseHeartbeat,
): Promise<Response> {
  return await withLeaseBoundRequest(
    heartbeat,
    method === "GET" ? "AUTH_VERIFY_AMBIGUOUS" : "AUTH_DELETE_FAILED",
    (signal) =>
      fetch(
        `${SUPABASE_URL}/auth/v1/admin/users/${encodeURIComponent(userId)}`,
        {
          method,
          headers: secretKeyHeaders(),
          signal,
        },
      ),
  );
}

async function authUserAbsent(
  userId: string,
  heartbeat: LeaseHeartbeat,
): Promise<boolean> {
  const response = await authRequest(userId, "GET", heartbeat);
  if (response.status === 404) return true;
  if (!response.ok) throw new DeletionStepError("AUTH_VERIFY_AMBIGUOUS");
  return false;
}

function mappedDeletionRpcError(error: unknown): unknown {
  const message = isRecord(error) && typeof error.message === "string"
    ? error.message
    : String(error);
  for (
    const code of [
      "HERMES_TARGET_MISMATCH",
      "invalid_hermes_purge_proof",
      "invalid_hermes_target",
      "hermes_auth_not_ready",
      "invalid_operation_binding",
      "deletion_lease_lost",
    ]
  ) {
    if (message.includes(code)) {
      return new DeletionStepError(code.toUpperCase());
    }
  }
  return error;
}

function hermesCheckpointParameters(
  operationId: string,
  leaseToken: string,
  proof: HermesTerminalProof,
): Record<string, unknown> {
  return {
    p_operation_id: operationId,
    p_lease_token: leaseToken,
    p_account_generation: proof.inventoryVersion === 2
      ? proof.accountGeneration
      : null,
    p_proof_account_id: proof.accountId,
    p_proof_operation_id: proof.operationId,
    p_state: proof.state,
    p_verified: proof.verified,
    p_inventory_version: proof.inventoryVersion,
    p_expected_token_count: proof.expectedTokenCount,
    p_expected_gateway_count: proof.expectedGatewayCount,
    p_started_at_ms: proof.startedAt,
    p_verified_at_ms: proof.verifiedAt,
    p_inventory_baseline_id: proof.inventoryBaselineId,
  };
}

async function rpcOperation(
  name: string,
  parameters: Record<string, unknown>,
): Promise<DeletionOperation> {
  const { data, error } = await adminClient.rpc(name, parameters);
  if (error) throw error;
  return operationFrom(data);
}

const sagaDependencies: SagaDependencies = {
  now: () => new Date(),
  logRelationalCut: (event) => console.log(JSON.stringify(event)),
  async acquireLease(operationId, leaseToken) {
    const { data, error } = await adminClient.rpc(
      "acquire_account_deletion_lease",
      { p_operation_id: operationId, p_lease_token: leaseToken },
    );
    if (error) throw error;
    if (data == null || (Array.isArray(data) && data.length === 0)) return null;
    return operationFrom(data);
  },
  async renewLease(operationId, leaseToken) {
    const { data, error } = await adminClient.rpc(
      "renew_account_deletion_lease",
      { p_operation_id: operationId, p_lease_token: leaseToken },
    );
    if (error) throw error;
    return data === true;
  },
  async releaseLease(operationId, leaseToken) {
    const { error } = await adminClient.rpc("release_account_deletion_lease", {
      p_operation_id: operationId,
      p_lease_token: leaseToken,
    });
    if (error) throw error;
  },
  checkpoint(operationId, leaseToken, expected, next, progress) {
    return rpcOperation("checkpoint_account_deletion", {
      p_operation_id: operationId,
      p_lease_token: leaseToken,
      p_expected_status: expected,
      p_next_status: next,
      p_progress: progress ?? {},
    });
  },
  persistProgress(operationId, leaseToken, progress) {
    return rpcOperation("persist_account_deletion_progress", {
      p_operation_id: operationId,
      p_lease_token: leaseToken,
      p_progress: progress,
    });
  },
  persistRevenueCatSnapshot(operationId, leaseToken, customerIds) {
    return rpcOperation("snapshot_account_deletion_revenuecat_ids", {
      p_operation_id: operationId,
      p_lease_token: leaseToken,
      p_customer_ids: customerIds,
    });
  },
  async recordFailure(operationId, leaseToken, code) {
    const { error } = await adminClient.rpc("record_account_deletion_failure", {
      p_operation_id: operationId,
      p_lease_token: leaseToken,
      p_error_code: code,
    });
    if (error) throw error;
  },
  cleanupExternalStorage,
  snapshotRevenueCatCustomers,
  deleteAndVerifyRevenueCatCustomers,
  async deleteRelationalData(operationId, leaseToken) {
    const { data, error } = await adminClient.rpc(
      "delete_account_relational_data",
      { p_operation_id: operationId, p_lease_token: leaseToken },
    );
    if (error) {
      throw classifyRelationalRpcError("RELATIONAL_DELETE_FAILED", error);
    }
    const deleted = isRecord(data) ? countRecord(data.deleted) : null;
    if (
      !isRecord(data) ||
      typeof data.complete !== "boolean" ||
      deleted === null
    ) {
      throw new DeletionStepError("RELATIONAL_DELETE_FAILED");
    }
    return { complete: data.complete, deleted };
  },
  runHermesTerminalPurge(
    operation,
    leaseToken,
    heartbeat,
    requestIntent,
  ) {
    return executeHermesTerminalPurge(
      operation,
      leaseToken,
      heartbeat,
      {
        async bind(current, currentLeaseToken, config) {
          const { data, error } = await adminClient.rpc(
            "bind_account_deletion_hermes_required",
            {
              p_operation_id: current.operation_id,
              p_target_user_id: current.user_id,
              p_caller_kind: current.caller_kind,
              p_actor_user_id: current.actor_user_id,
              p_lease_token: currentLeaseToken,
              p_target_origin: config.targetOrigin,
              p_inventory_baseline_id: config.inventoryBaselineId,
            },
          );
          if (error) throw mappedDeletionRpcError(error);
          return operationFrom(data);
        },
        persistPending(operationId, currentLeaseToken, pending) {
          return rpcOperation("persist_account_deletion_progress", {
            p_operation_id: operationId,
            p_lease_token: currentLeaseToken,
            p_progress: {
              hermes_request_started: true,
              hermes_pending_reason: pending.reason,
            },
          });
        },
        async checkpoint(operationId, currentLeaseToken, proof) {
          const { data, error } = await adminClient.rpc(
            "checkpoint_account_deletion_hermes",
            hermesCheckpointParameters(
              operationId,
              currentLeaseToken,
              proof,
            ),
          );
          if (error) throw mappedDeletionRpcError(error);
          return operationFrom(data);
        },
      },
      {},
      requestIntent,
    );
  },
  deleteAuthUser: createGuardedAuthUserDeletion({
    async assertReady(operationId, leaseToken) {
      const readiness = await adminClient.rpc(
        "assert_account_deletion_auth_ready",
        {
          p_operation_id: operationId,
          p_lease_token: leaseToken,
        },
      );
      if (readiness.error) {
        throw mappedDeletionRpcError(readiness.error);
      }
    },
    requestDelete(userId) {
      return fetch(
        `${SUPABASE_URL}/auth/v1/admin/users/${encodeURIComponent(userId)}`,
        {
          method: "DELETE",
          headers: secretKeyHeaders(),
          signal: AbortSignal.timeout(PROVIDER_REQUEST_TIMEOUT_MS),
        },
      );
    },
  }),
  async verifyTerminalState(operation, heartbeat): Promise<VerificationResult> {
    await heartbeat();
    const { data, error } = await adminClient.rpc(
      "account_deletion_relational_residuals",
      { p_operation_id: operation.operation_id },
    );
    await heartbeat();
    if (error) {
      throw classifyRelationalRpcError("RELATIONAL_VERIFY_FAILED", error);
    }
    if (!isRecord(data)) {
      throw new DeletionStepError("RELATIONAL_VERIFY_FAILED");
    }
    const storage = await externalStorageEmpty(operation, heartbeat);
    const customerIds = revenueCatCustomerIdsFromOperation(operation);
    if (customerIds === null) {
      throw new DeletionStepError("MISSING_REVENUECAT_SNAPSHOT");
    }
    return {
      relationalResiduals: data as Readonly<Record<string, number>>,
      s3Empty: storage.s3,
      legacyStorageEmpty: storage.legacy,
      ...(storage.legacyTraversal === undefined
        ? {}
        : { legacyTraversal: storage.legacyTraversal }),
      revenueCatAbsent: await verifyRevenueCatCustomersAbsent(
        customerIds,
        heartbeat,
      ),
      authAbsent: await authUserAbsent(operation.user_id, heartbeat),
    };
  },
};

const userHandler = createDeleteUserHandler({
  configuredAdminEmail: ADMIN_EMAIL,
  verifyJwt,
  lookupOperation,
  beginOperation,
  saga: sagaDependencies,
});

// Keep scheduled authority separate from JWT/capability authority. The route
// ignores request bodies: it can only advance receipts already authorized.
const schedulerHandler = createDeletionSchedulerHandler({
  secret: optionalEnv("ACCOUNT_DELETION_SCHEDULER_SECRET") ?? "",
  parseOperation: operationFrom,
  saga: sagaDependencies,
  async listDue() {
    const purge = await adminClient.rpc(
      "purge_expired_account_deletion_receipts",
    );
    if (purge.error) throw purge.error;
    const { data, error } = await adminClient.rpc("list_due_account_deletions");
    if (error) throw error;
    if (!Array.isArray(data)) {
      throw new DeletionStepError("INVALID_OPERATION_ROWS");
    }
    return data;
  },
});
const handler = (request: Request): Promise<Response> => {
  const path = new URL(request.url).pathname;
  return path === "/delete-user/advance-due" ||
      path === "/functions/v1/delete-user/advance-due"
    ? schedulerHandler(request)
    : userHandler(request);
};

Deno.serve(handler);
