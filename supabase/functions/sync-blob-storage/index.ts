// SPDX-License-Identifier: MIT
import {
  createSupabaseUserClient,
  requireSupabasePublishableKey,
} from "../_shared/supabase_publishable.ts";
import {
  type CleanupLease,
  createBlobCleanupWorker,
  createCleanupAuthenticator,
} from "./maintenance.ts";
import { liveSessionUser } from "../_shared/live_session.ts";
import {
  createSupabaseSecretClient,
  requireSupabaseSecretKey,
} from "../_shared/supabase_secret.ts";
// Supabase Edge Function: sync-blob-storage
// Authenticates the caller, validates user-owned object keys, and performs
// S3-compatible signing/list/delete operations without exposing object storage
// credentials to the Flutter client.
//
// Deploy with:
//   supabase functions deploy sync-blob-storage --project-ref <project-ref>

import {
  DeleteObjectsCommand,
  GetObjectCommand,
  HeadObjectCommand,
  ListObjectsV2Command,
} from "@aws-sdk/client-s3";
import { getSignedUrl } from "@aws-sdk/s3-request-presigner";
import {
  createSyncBlobHandler,
  type ListKeysResult,
  requireSuccessfulDeleteObjects,
} from "./handler.ts";
import { listAllKeys } from "./listing.ts";
import { createS3DeleteKeys } from "./s3_delete.ts";
import { createBlobStorageClient, signUploadRequest } from "./signing.ts";
import { createRequestAccessChecks } from "./request_clients.ts";

const SUPABASE_URL = getRequiredEnv("SUPABASE_URL");
const SUPABASE_PUBLIC_KEY = requireSupabasePublishableKey({
  allowLegacy: true,
});
const SUPABASE_SECRET_KEY = requireSupabaseSecretKey({ allowLegacy: true });
const BLOB_STORE = getBlobStoreConfig();
const authorizeCleanup = createCleanupAuthenticator();

// An issued storage capability cannot be recalled. Keep new transfer starts
// within one session-check window after remote sign-out; active streams may
// still finish. Clients obtain a new URL for each transfer/retry.
const SIGNED_URL_TTL_SECONDS = 60;

const s3 = createBlobStorageClient({
  region: BLOB_STORE.region,
  endpoint: BLOB_STORE.endpoint,
  forcePathStyle: BLOB_STORE.forcePathStyle,
  credentials: {
    accessKeyId: BLOB_STORE.accessKeyId,
    secretAccessKey: BLOB_STORE.secretAccessKey,
  },
});

function getRequiredEnv(name: string): string {
  const value = Deno.env.get(name)?.trim();
  if (!value) throw new Error(`${name} is not configured`);
  return value;
}

function getOptionalEnv(name: string): string | undefined {
  const value = Deno.env.get(name)?.trim();
  return value && value.length > 0 ? value : undefined;
}

function getBoolEnv(name: string, fallback: boolean): boolean {
  const value = getOptionalEnv(name)?.toLowerCase();
  if (!value) return fallback;
  return ["1", "true", "yes", "on"].includes(value);
}

function normalizeEndpoint(endpoint: string): string {
  return endpoint.replace(/\/+$/, "");
}

function getBlobStoreConfig() {
  const legacyR2AccountId = getOptionalEnv("R2_ACCOUNT_ID");
  const endpoint = getOptionalEnv("SYNC_BLOB_S3_ENDPOINT") ??
    (legacyR2AccountId
      ? `https://${legacyR2AccountId}.r2.cloudflarestorage.com`
      : undefined);

  if (!endpoint) {
    throw new Error("SYNC_BLOB_S3_ENDPOINT is not configured");
  }

  const accessKeyId = getOptionalEnv("SYNC_BLOB_S3_ACCESS_KEY_ID") ??
    getOptionalEnv("R2_ACCESS_KEY_ID");
  const secretAccessKey = getOptionalEnv("SYNC_BLOB_S3_SECRET_ACCESS_KEY") ??
    getOptionalEnv("R2_SECRET_ACCESS_KEY");
  const bucket = getOptionalEnv("SYNC_BLOB_S3_BUCKET") ??
    getOptionalEnv("R2_BUCKET");

  if (!accessKeyId) {
    throw new Error("SYNC_BLOB_S3_ACCESS_KEY_ID is not configured");
  }
  if (!secretAccessKey) {
    throw new Error("SYNC_BLOB_S3_SECRET_ACCESS_KEY is not configured");
  }
  if (!bucket) {
    throw new Error("SYNC_BLOB_S3_BUCKET is not configured");
  }

  return {
    endpoint: normalizeEndpoint(endpoint),
    region: getOptionalEnv("SYNC_BLOB_S3_REGION") ??
      getOptionalEnv("R2_REGION") ??
      "auto",
    accessKeyId,
    secretAccessKey,
    bucket,
    forcePathStyle: getBoolEnv("SYNC_BLOB_S3_FORCE_PATH_STYLE", true),
  };
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

function sanitizeError(error: unknown): Record<string, unknown> {
  if (!isRecord(error)) return { type: typeof error };
  return {
    type: typeof error.name === "string" ? error.name : "object",
    code: typeof error.code === "string" ? error.code : undefined,
    status: typeof error.status === "number"
      ? error.status
      : typeof error.statusCode === "number"
      ? error.statusCode
      : undefined,
  };
}

async function listKeys(
  prefix: string,
  maxKeys: number,
  retainBatch = false,
): Promise<ListKeysResult> {
  return await listAllKeys(
    async (ContinuationToken, keysSoFar) => {
      return await s3.send(
        new ListObjectsV2Command({
          Bucket: BLOB_STORE.bucket,
          Prefix: prefix,
          MaxKeys: Math.min(1000, maxKeys + 1 - keysSoFar),
          ContinuationToken,
        }),
      );
    },
    maxKeys,
    retainBatch,
  );
}

const deleteKeys = createS3DeleteKeys(
  BLOB_STORE.bucket,
  (command, options) => s3.send(command, options),
);

function authenticate(authHeader: string): Promise<string | null> {
  const userClient = createSupabaseUserClient(
    SUPABASE_URL,
    SUPABASE_PUBLIC_KEY,
    authHeader,
  );
  return liveSessionUser(userClient);
}

async function signDownload(
  key: string,
): Promise<{ url: string; expiresIn: number }> {
  const url = await getSignedUrl(
    s3,
    new GetObjectCommand({ Bucket: BLOB_STORE.bucket, Key: key }),
    { expiresIn: SIGNED_URL_TTL_SECONDS },
  );
  return { url, expiresIn: SIGNED_URL_TTL_SECONDS };
}

const createRequestHandler = (request: Request) => {
  const accessChecks = createRequestAccessChecks(
    request,
    (headers) =>
      createSupabaseUserClient(
        SUPABASE_URL,
        SUPABASE_PUBLIC_KEY,
        headers.Authorization,
        headers,
      ),
  );
  return createSyncBlobHandler({
    ...accessChecks,
    async headObject(key) {
      await s3.send(
        new HeadObjectCommand({ Bucket: BLOB_STORE.bucket, Key: key }),
      );
    },
    authenticate,
    signUpload: ({ key, contentType, contentLength }) =>
      signUploadRequest({
        client: s3,
        bucket: BLOB_STORE.bucket,
        key,
        contentType,
        contentLength,
        expiresIn: SIGNED_URL_TTL_SECONDS,
      }),
    signDownload,
    // Each object-store request is bounded below the SQL two-minute lease.
    deleteKeys,
    async recordRetirementDeletes(leases) {
      const service = createSupabaseSecretClient(
        SUPABASE_URL,
        SUPABASE_SECRET_KEY,
      );
      for (let offset = 0; offset < leases.length; offset += 100) {
        const batch = leases.slice(offset, offset + 100);
        const { data, error } = await workerRpc((signal) =>
          service.rpc(
            "record_sync_blob_cleanup_attempts",
            { p_attempts: batch, p_succeeded: true },
          ).abortSignal(signal)
        );
        if (error || data !== batch.length) {
          throw new Error("sync_blob_retirement_receipt_failed");
        }
      }
    },
    async deleteLegacyKeys(keys) {
      const service = createSupabaseSecretClient(
        SUPABASE_URL,
        SUPABASE_SECRET_KEY,
        (input, init) =>
          fetch(input, {
            ...init,
            signal: AbortSignal.timeout(30_000),
          }),
      );
      const { error } = await service.storage.from("sync-attachments").remove(
        keys,
      );
      if (error) throw new Error("sync_blob_legacy_delete_failed");
    },
    listKeys,
    onExactDeletionEvent(event) {
      console.info("sync-blob-storage: exact deletion", event);
    },
    onUploadBlocked(code) {
      console.warn("sync-blob-storage: upload blocked", { code });
    },
    onError(action, error) {
      console.error("sync-blob-storage: operation failed", {
        action,
        error: sanitizeError(error),
      });
    },
  });
};

async function workerRpc<T>(
  operation: (signal: AbortSignal) => PromiseLike<T>,
): Promise<T> {
  const abort = new AbortController();
  let deadline: ReturnType<typeof setTimeout> | undefined;
  try {
    return await Promise.race([
      Promise.resolve(operation(abort.signal)),
      new Promise<never>((_, reject) => {
        deadline = setTimeout(() => {
          abort.abort();
          reject(new Error("cleanup_rpc_deadline"));
        }, 20_000);
      }),
    ]);
  } finally {
    if (deadline !== undefined) clearTimeout(deadline);
  }
}

const handler = (request: Request): Promise<Response> => {
  if (!new URL(request.url).pathname.endsWith("/maintenance")) {
    return createRequestHandler(request)(request);
  }
  const client = (credential: string) =>
    createSupabaseSecretClient(SUPABASE_URL, credential);
  return createBlobCleanupWorker({
    authorize: authorizeCleanup,
    async claim(authorization) {
      const { data, error } = await workerRpc((signal) =>
        client(authorization).rpc("claim_sync_blob_cleanup_jobs", {
          p_limit: 100,
        }).abortSignal(signal)
      );
      if (error || !Array.isArray(data)) {
        throw new Error("cleanup_claim_failed");
      }
      return data as CleanupLease[];
    },
    async deleteKeys(keys) {
      const abort = new AbortController();
      const deadline = setTimeout(() => abort.abort(), 30_000);
      try {
        const result = await s3.send(
          new DeleteObjectsCommand({
            Bucket: BLOB_STORE.bucket,
            Delete: { Objects: keys.map((Key) => ({ Key })), Quiet: true },
          }),
          { abortSignal: abort.signal },
        );
        requireSuccessfulDeleteObjects(result);
      } finally {
        clearTimeout(deadline);
      }
    },
    async record(authorization, jobs, succeeded) {
      const { data, error } = await workerRpc((signal) =>
        client(authorization).rpc("record_sync_blob_cleanup_attempts", {
          p_attempts: jobs,
          p_succeeded: succeeded,
        }).abortSignal(signal)
      );
      if (error || typeof data !== "number") {
        throw new Error("cleanup_record_failed");
      }
      return data;
    },
    onError(error) {
      console.error(
        "sync-blob-storage: cleanup degraded",
        sanitizeError(error),
      );
    },
  })(request);
};

Deno.serve(handler);
