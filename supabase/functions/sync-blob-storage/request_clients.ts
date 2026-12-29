// SPDX-License-Identifier: MIT
import {
  type ExactDeletionDecision,
  type RetirementCleanupLease,
  RetirementCleanupRefusal,
} from "./handler.ts";
import {
  createUploadAuthorizer,
  type UploadAuthorization,
} from "../_shared/sync_blob_generation.ts";

type RpcClient = {
  rpc(name: string, args: Record<string, unknown>): PromiseLike<{
    data: unknown;
    error: { code?: string; message?: string } | null;
  }>;
};

// The SQL entitlement gate reads PostgREST's request.headers. Bind one validated
// platform to each Edge request, then use the same client factory for ordinary
// access checks and generation-protected upload authorization.
const PLATFORM_HEADER = "x-unbound-platform";
const BUILD_HEADER = "x-unbound-app-build";
const PLATFORMS = new Set(["android", "ios", "linux", "macos", "windows"]);

function createRequestClientFactory<Client>(
  request: Request,
  clientForHeaders: (headers: Record<string, string>) => Client,
): (authorization: string, retirementBuild?: string | null) => Client {
  const raw = request.headers.get(PLATFORM_HEADER);
  const platform = raw !== null && PLATFORMS.has(raw) ? raw : null;
  return (authorization, retirementBuild = null) => {
    const headers: Record<string, string> = { Authorization: authorization };
    if (platform !== null) headers[PLATFORM_HEADER] = platform;
    if (retirementBuild !== null) headers[BUILD_HEADER] = retirementBuild;
    return clientForHeaders(headers);
  };
}

// All SQL decisions share this request's platform context. Authentication is a
// separate live-session check; callers never receive a service-role client.
export function createRequestAccessChecks(
  request: Request,
  clientForHeaders: (headers: Record<string, string>) => RpcClient,
) {
  const clientForAuth = createRequestClientFactory(request, clientForHeaders);
  const retirementBuild = request.headers.get(BUILD_HEADER);
  const requireReadAccess = async (authHeader: string, userId: string) => {
    const { data, error } = await clientForAuth(authHeader).rpc(
      "is_sync_read_format_compatible",
      { check_user_id: userId },
    );
    return error === null && data === true;
  };
  async function uploadDecision(
    authHeader: string,
    name: string,
    args: Record<string, unknown>,
    generation: string | null,
    older?: { name: string; args: Record<string, unknown> },
  ): Promise<UploadAuthorization> {
    const { data, error } = await clientForAuth(authHeader).rpc(name, args);
    if (error?.code === "PT429") return { status: "capacity" } as const;
    if (error?.code === "PT409") return { status: "stale" } as const;
    if (error?.code === "42501") {
      return {
        status: error.message === "sync_storage_limit_reached"
          ? "full"
          : "denied",
      } as const;
    }
    if (error?.code === "PGRST202" && older) {
      // The database is older than this code. Function and migration may be
      // deployed or rolled back in either order.
      console.warn("sync-blob-storage: sized reservation unavailable");
      return await uploadDecision(
        authHeader,
        older.name,
        older.args,
        generation,
      );
    }
    if (error) throw new Error("sync_blob_reservation_failed");
    const returnedGeneration =
      typeof data === "object" && data !== null && "resetGeneration" in data
        ? data.resetGeneration
        : generation;
    if (typeof returnedGeneration !== "string") {
      throw new Error("sync_blob_reservation_invalid");
    }
    return { status: "ok", resetGeneration: returnedGeneration } as const;
  }
  return {
    async retirementClaim(
      authHeader: string,
      generation: string,
      capability: string,
      keys: string[],
    ) {
      const build = retirementBuild !== null &&
          /^[0-9]{1,19}$/.test(retirementBuild) &&
          BigInt(retirementBuild) >= 1n &&
          BigInt(retirementBuild) <= 9223372036854775807n
        ? retirementBuild
        : null;
      // The claim checks deletion before its build gate. Omit malformed
      // proof so it reaches the same authoritative decision as missing proof.
      const { data, error } = await clientForAuth(authHeader, build)
        .rpc(
          "claim_own_retired_sync_blob_cleanup",
          {
            p_reset_generation: generation,
            p_capability: capability,
            p_keys: keys,
          },
        );
      if (error?.code === "PT423") {
        throw new RetirementCleanupRefusal("PT423");
      }
      if (build === null || error?.code === "PT426") {
        throw new RetirementCleanupRefusal("PT426");
      }
      if (error?.code === "42501") return null;
      if (
        error || typeof data !== "object" || data === null ||
        !("keys" in data) || !Array.isArray(data.keys) ||
        !data.keys.every((key: unknown) => typeof key === "string") ||
        !("legacyKeys" in data) || !Array.isArray(data.legacyKeys) ||
        !data.legacyKeys.every((key: unknown) => typeof key === "string") ||
        !("leases" in data) || !Array.isArray(data.leases) ||
        data.leases.length > 1000 ||
        !data.leases.every((item: unknown) =>
          typeof item === "object" && item !== null &&
          "user_id" in item && typeof item.user_id === "string" &&
          "storage_key" in item && typeof item.storage_key === "string" &&
          "lease" in item && typeof item.lease === "string" &&
          "lease_until" in item && typeof item.lease_until === "string"
        ) ||
        !("pending" in data) || typeof data.pending !== "number" ||
        !Number.isSafeInteger(data.pending) || data.pending < 0 ||
        data.pending > 4097
      ) {
        throw new Error("sync_blob_retirement_claim_failed");
      }
      return {
        keys: data.keys as string[],
        legacyKeys: data.legacyKeys as string[],
        pending: data.pending,
        leases: data.leases as RetirementCleanupLease[],
      };
    },
    reserveUpload: (
      authHeader: string,
      storageKey: string,
      logicalKey: string,
      generation: string | null,
      contentLength: number,
    ) => {
      const args = {
        p_storage_key: storageKey,
        p_logical_key: logicalKey,
        p_reset_generation: generation,
      };
      return uploadDecision(
        authHeader,
        "reserve_own_sync_blob_upload_sized",
        { ...args, p_content_length: contentLength },
        generation,
        { name: "reserve_own_sync_blob_upload", args },
      );
    },
    finalizeUpload: (
      authHeader: string,
      storageKey: string,
      generation: string,
    ) =>
      uploadDecision(
        authHeader,
        "finalize_own_sync_blob_upload",
        { p_storage_key: storageKey, p_reset_generation: generation },
        generation,
      ),
    async claimDeletion(authHeader: string, keys: string[]) {
      const { data, error } = await clientForAuth(authHeader).rpc(
        "claim_own_sync_blob_deletion",
        { p_keys: keys },
      );
      if (
        error || typeof data !== "object" || data === null ||
        !("keys" in data) || !("pending" in data) ||
        !Array.isArray(data.keys) ||
        !data.keys.every((key: unknown) => typeof key === "string") ||
        typeof data.pending !== "number" ||
        !Number.isSafeInteger(data.pending) || data.pending < 0
      ) {
        throw new Error("sync_blob_claim_failed");
      }
      return { keys: data.keys as string[], pending: data.pending };
    },
    async claimExactDeletion(
      authHeader: string,
      key: string,
      generation: string,
    ): Promise<ExactDeletionDecision> {
      const { data, error } = await clientForAuth(authHeader).rpc(
        "claim_own_sync_blob_deletion_exact",
        { p_storage_key: key, p_expected_generation: generation },
      );
      if (error === null) return { status: "ok", data };
      switch (error.code) {
        case "55P03":
          return { status: "busy" };
        case "PT409":
          return { status: "stale" };
        case "PT401":
          return { status: "unauthenticated" };
        case "42501":
          return { status: "denied" };
        case "22023":
          return { status: "malformed" };
        case "PT429":
          return { status: "capacity" };
        default:
          throw new Error("sync_blob_exact_claim_failed");
      }
    },
    async cleanupStatus(authHeader: string) {
      const { data, error } = await clientForAuth(authHeader).rpc(
        "get_own_sync_blob_cleanup_status",
        {},
      );
      if (
        error || typeof data !== "object" || data === null ||
        !("pending" in data) || typeof data.pending !== "number" ||
        !Number.isSafeInteger(data.pending) || data.pending < 0 ||
        data.pending > 4097
      ) {
        throw new Error("sync_blob_status_invalid");
      }
      return data.pending;
    },
    async workspaceCandidates(authHeader: string, syncId: string) {
      const { data, error } = await clientForAuth(authHeader).rpc(
        "list_own_workspace_blob_candidates",
        { p_sync_id: syncId },
      );
      if (
        error || !Array.isArray(data) ||
        !data.every((key: unknown) => typeof key === "string")
      ) throw new Error("sync_blob_inventory_failed");
      return data as string[];
    },
    authorizeUpload: createUploadAuthorizer(clientForAuth),
    requireReadAccess,
    async requireWriteAccess(authHeader: string, userId: string) {
      const client = clientForAuth(authHeader);
      const { data: allowed, error: accessError } = await client.rpc(
        "can_user_sync",
        { check_user_id: userId },
      );
      if (accessError || allowed !== true) return false;
      const { data: active, error } = await client.rpc(
        "is_sync_profile_active",
        { check_user_id: userId },
      );
      return error === null && active === true;
    },
    async requireDeleteAccess(authHeader: string, userId: string) {
      if (!await requireReadAccess(authHeader, userId)) return false;
      const { data, error } = await clientForAuth(authHeader).rpc(
        "is_current_sync_session_generation",
        { check_user_id: userId },
      );
      if (error !== null || data !== true) return false;
      const { data: compatible, error: formatError } = await clientForAuth(
        authHeader,
      ).rpc(
        "is_sync_write_format_compatible",
        { check_user_id: userId },
      );
      // Cleanup remains independent of paid entitlement, but has the same
      // ciphertext-epoch boundary as an ordinary write.
      return formatError === null && compatible === true;
    },
  };
}
