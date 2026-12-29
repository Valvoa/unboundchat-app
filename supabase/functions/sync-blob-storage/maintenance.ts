// SPDX-License-Identifier: MIT
import { readBoundedJson } from "../_shared/request_body.ts";
import {
  configuredSupabaseSecretKeys,
  requireSupabaseSecretKey,
} from "../_shared/supabase_secret.ts";

// Resolve at startup; compare credentials before constructing a privileged client.
export function createCleanupAuthenticator(): (
  request: Request,
) => string | null {
  const selected = requireSupabaseSecretKey({ allowLegacy: true });
  const secrets = new Set(
    configuredSupabaseSecretKeys() ??
      (selected.startsWith("sb_secret_") ? [selected] : []),
  );
  const legacy = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")?.trim();
  return (request) => {
    const apiKey = request.headers.get("apikey");
    if (apiKey && secrets.has(apiKey)) return apiKey;
    const bearer = /^Bearer ([^\s]+)$/i.exec(
      request.headers.get("authorization") ?? "",
    )?.[1];
    if (
      legacy && !legacy.startsWith("sb_") &&
      (bearer === legacy || apiKey === legacy)
    ) return legacy;
    return null;
  };
}

export type CleanupLease = {
  user_id: string;
  storage_key: string;
  lease: string;
};
export type CleanupWorkerDependencies = {
  authorize(request: Request): string | null;
  claim(authorization: string): Promise<CleanupLease[]>;
  deleteKeys(keys: string[]): Promise<void>;
  record(
    authorization: string,
    jobs: CleanupLease[],
    succeeded: boolean,
  ): Promise<number>;
  onError?(error: unknown): void;
};

const uuid =
  /^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/;
function valid(job: CleanupLease): boolean {
  return uuid.test(job.user_id) && uuid.test(job.lease) &&
    typeof job.storage_key === "string" && job.storage_key.length <= 1024 &&
    job.storage_key.startsWith(`${job.user_id}/`) &&
    !job.storage_key.includes("..") && !job.storage_key.includes("\0");
}

export function createBlobCleanupWorker(
  dependencies: CleanupWorkerDependencies,
) {
  return async (request: Request): Promise<Response> => {
    const response = (body: unknown, status = 200) =>
      new Response(JSON.stringify(body), {
        status,
        headers: {
          "content-type": "application/json",
          "cache-control": "no-store",
        },
      });
    if (request.method !== "POST") {
      return response({ error: "method_not_allowed" }, 405);
    }
    const authorization = dependencies.authorize(request);
    if (authorization === null) {
      console.error(JSON.stringify({
        event: "sync_blob.cleanup.blocked",
        errorType: "AuthorizationError",
        errorCode: "worker_denied",
      }));
      return response({ error: "worker_denied" }, 401);
    }
    try {
      // All job selection lives in the service-role RPC. User-provided keys,
      // limits, identities and successful-delete claims are never accepted.
      const body = await readBoundedJson(request, 512);
      if (
        typeof body !== "object" || body === null || Array.isArray(body) ||
        Object.keys(body).length !== 0
      ) {
        return response({ error: "invalid_request" }, 400);
      }
      const jobs = await dependencies.claim(authorization);
      if (jobs.length > 100 || jobs.some((job) => !valid(job))) {
        throw new Error("cleanup_lease_invalid");
      }
      if (jobs.length === 0) return response({ attempted: 0, pending: 0 });
      let succeeded = false;
      try {
        await dependencies.deleteKeys(jobs.map((job) => job.storage_key));
        succeeded = true;
      } catch (error) {
        // Record the refusal under the owned lease; every job stays retryable.
        dependencies.onError?.(error);
      }
      const recorded = await dependencies.record(
        authorization,
        jobs,
        succeeded,
      );
      if (
        !Number.isInteger(recorded) || recorded < 0 || recorded > jobs.length
      ) throw new Error("cleanup_receipt_invalid");
      // Successful S3 deletion does not settle an unknown admitted PUT. The
      // durable scheduler retains/repeats these jobs, including retired owners.
      return response({
        attempted: jobs.length,
        recorded,
        pending: jobs.length,
      }, recorded !== jobs.length ? 409 : succeeded ? 200 : 503);
    } catch (error) {
      dependencies.onError?.(error);
      return response({ error: "worker_unavailable" }, 503);
    }
  };
}
