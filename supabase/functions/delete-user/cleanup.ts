// SPDX-License-Identifier: MIT
export {
  DEFAULT_MAX_REQUEST_BYTES as MAX_REQUEST_BYTES,
  readBoundedJson,
} from "../_shared/request_body.ts";
export const STORAGE_PAGE_SIZE = 100;
export const MAX_STORAGE_LIST_CALLS = 32;
export const STORAGE_CLEANUP_BUDGET_MS = 30_000;

export type DeleteObjectsResult = {
  Errors?: readonly unknown[];
};

export type StorageListEntry = {
  name: string;
  id?: string | null;
  metadata?: unknown;
};

export type FirstStoragePage = (
  path: string,
  limit: number,
) => Promise<readonly StorageListEntry[]>;

export class DeletionStepError extends Error {
  constructor(readonly code: string) {
    super(code);
    this.name = "DeletionStepError";
  }
}

export function sanitizedErrorCode(error: unknown): string {
  if (error instanceof DeletionStepError) return normalizeErrorCode(error.code);
  if (typeof error === "object" && error !== null && "code" in error) {
    const code = (error as { code?: unknown }).code;
    if (typeof code === "string") return normalizeErrorCode(code);
  }
  return "UNEXPECTED_STEP_FAILURE";
}

function normalizeErrorCode(value: string): string {
  const normalized = value.toUpperCase().replace(/[^A-Z0-9_]/g, "_");
  return /^[A-Z][A-Z0-9_]{0,63}$/.test(normalized)
    ? normalized
    : "UNEXPECTED_STEP_FAILURE";
}

export function assertDeleteObjectsSucceeded(
  result: DeleteObjectsResult,
): void {
  if ((result.Errors?.length ?? 0) === 0) return;
  throw new DeletionStepError("BLOB_PARTIAL_DELETE");
}

export function assertRevenueCatDeletionConfirmed(response: Response): void {
  if (response.ok || response.status === 404) return;
  throw new DeletionStepError("REVENUECAT_DELETE_FAILED");
}

/**
 * Finds one bounded deletion batch using offset zero at every level. Callers
 * delete the returned keys and invoke this again, so mutations can never make
 * offset pagination skip objects.
 */
export async function collectFirstStorageObjectKeys(
  prefix: string,
  listFirstPage: FirstStoragePage,
  options: {
    pageSize?: number;
    maxKeys?: number;
    maxListCalls?: number;
    resumePaths?: readonly string[];
    now?: () => number;
    maxDurationMs?: number;
    shouldContinue?: () => boolean;
  } = {},
): Promise<{
  keys: string[];
  listingComplete: boolean;
  resumePaths: string[];
}> {
  const pageSize = options.pageSize ?? STORAGE_PAGE_SIZE;
  const maxKeys = options.maxKeys ?? STORAGE_PAGE_SIZE;
  const maxListCalls = options.maxListCalls ?? MAX_STORAGE_LIST_CALLS;
  const now = options.now ?? (() => performance.now());
  const deadline = now() + (options.maxDurationMs ?? STORAGE_CLEANUP_BUDGET_MS);
  const resumePaths = options.resumePaths == null
    ? [prefix]
    : [...options.resumePaths];
  if (
    resumePaths.some((path) =>
      path !== prefix && !path.startsWith(`${prefix}/`)
    )
  ) {
    throw new DeletionStepError("INVALID_STORAGE_TRAVERSAL");
  }

  const keys: string[] = [];
  let listCalls = 0;
  while (
    resumePaths.length > 0 &&
    keys.length < maxKeys &&
    listCalls < maxListCalls && now() < deadline &&
    (options.shouldContinue?.() ?? true)
  ) {
    const path = resumePaths[resumePaths.length - 1];
    listCalls++;
    const entries = await listFirstPage(path, pageSize);
    if (entries.length === 0) {
      resumePaths.pop();
      continue;
    }

    const files = entries.filter((entry) =>
      entry.id != null || entry.metadata != null
    );
    if (files.length > 0) {
      for (const entry of files) {
        if (keys.length >= maxKeys) break;
        keys.push(path ? `${path}/${entry.name}` : entry.name);
      }
      // Deleting these objects shifts the listing. Revisit the same path from
      // offset zero on the next bounded pass.
      break;
    }

    const child = entries[0];
    resumePaths.push(path ? `${path}/${child.name}` : child.name);
  }

  return {
    keys: [...new Set(keys)],
    listingComplete: resumePaths.length === 0,
    resumePaths,
  };
}

export async function hashDeletionCapability(
  capability: string,
): Promise<string> {
  let bytes: Uint8Array;
  try {
    bytes = Uint8Array.from(atob(capability), (value) => value.charCodeAt(0));
  } catch {
    throw new DeletionStepError("INVALID_DELETION_CAPABILITY");
  }
  if (bytes.length !== 32) {
    throw new DeletionStepError("INVALID_DELETION_CAPABILITY");
  }
  const digestInput = new ArrayBuffer(bytes.byteLength);
  new Uint8Array(digestInput).set(bytes);
  const digest = new Uint8Array(
    await crypto.subtle.digest("SHA-256", digestInput),
  );
  return [...digest].map((byte) => byte.toString(16).padStart(2, "0")).join("");
}
