// SPDX-License-Identifier: MIT
// Rollout: migration, compatible edge, then a separately reviewed client that
// sends a generation, PUTs this physical key, finalizes, and commits that key.
// An issued upload URL is valid until its time runs out.
const RESERVED = ".sync-generation";
const MAX_GENERATION = "9223372036854775807";
const UPLOAD_UUID =
  /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/;

export function parseResetGeneration(value: unknown): string | null {
  if (
    typeof value !== "string" || !/^(0|[1-9][0-9]*)$/.test(value) ||
    value !== value.trim() || value.length > MAX_GENERATION.length ||
    (value.length === MAX_GENERATION.length && value > MAX_GENERATION)
  ) return null;
  return value;
}

export function hasGenerationNamespace(key: string): boolean {
  return key.split("/").includes(RESERVED);
}

function canonicalKey(key: string, userId: string): boolean {
  return key.length <= 1024 && key.startsWith(`${userId}/`) &&
    !/[\x00-\x20\x7f\\%]/.test(key) && !key.includes("..") &&
    key.split("/").every((part) => part !== "" && part !== ".");
}

export function parseGenerationKey(
  value: unknown,
  userId: string,
): { storageKey: string; resetGeneration: string } | null {
  if (typeof value !== "string" || !canonicalKey(value, userId)) return null;
  const parts = value.split("/");
  if (
    parts.length < 5 || parts[1] !== RESERVED ||
    parseResetGeneration(parts[2]) === null || !UPLOAD_UUID.test(parts[3]) ||
    parts.slice(4).includes(RESERVED)
  ) return null;
  return { storageKey: value, resetGeneration: parts[2] };
}

export function generationStorageKey(
  key: string,
  userId: string,
  resetGeneration: string,
  uploadId: string,
): string | null {
  if (
    !canonicalKey(key, userId) || hasGenerationNamespace(key) ||
    parseResetGeneration(resetGeneration) === null ||
    !UPLOAD_UUID.test(uploadId)
  ) return null;
  const storageKey = `${userId}/${RESERVED}/${resetGeneration}/${uploadId}/${
    key.slice(userId.length + 1)
  }`;
  return parseGenerationKey(storageKey, userId)?.storageKey ?? null;
}

export type UploadAuthorization =
  | { status: "ok"; resetGeneration: string }
  | { status: "stale" }
  | { status: "denied" }
  | { status: "capacity" }
  | { status: "full" };

type GenerationRpcClient = {
  rpc(
    name: string,
    args: { p_reset_generation: string },
  ): PromiseLike<{ data: unknown; error: { code?: string } | null }>;
};

// The factory receives the caller's header; no service-role client is needed.
// SQL returns TEXT so PostgREST cannot round a BIGINT through a JSON number.
export function createUploadAuthorizer(
  clientForAuth: (authHeader: string) => GenerationRpcClient,
): (authHeader: string, generation: string) => Promise<UploadAuthorization> {
  return async (authHeader, generation) => {
    if (parseResetGeneration(generation) === null) return { status: "denied" };
    const { data, error } = await clientForAuth(authHeader).rpc(
      "authorize_own_sync_blob_upload",
      { p_reset_generation: generation },
    );
    if (error?.code === "PT409") return { status: "stale" };
    if (error?.code === "42501") return { status: "denied" };
    if (error || parseResetGeneration(data) === null) {
      throw new Error("sync_blob_authorization_unavailable");
    }
    if (data !== generation) return { status: "stale" };
    return { status: "ok", resetGeneration: generation };
  };
}
