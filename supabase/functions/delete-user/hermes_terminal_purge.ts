// SPDX-License-Identifier: MIT
import { DeletionStepError } from "./cleanup.ts";

const UUID_PATTERN =
  /^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
const BASELINE_PATTERN = /^[A-Za-z0-9._:-]+$/;
const MAX_RESPONSE_BYTES = 64 * 1024;

export const HERMES_TERMINAL_PURGE_TIMEOUT_MS = 25_000;

export type HermesCleanupRequestIntent = Readonly<{
  retryHermesCleanup: boolean;
}>;

const DEFAULT_HERMES_CLEANUP_REQUEST_INTENT: HermesCleanupRequestIntent = {
  retryHermesCleanup: false,
};

export type HermesTerminalPurgeConfig = {
  policy: "required";
  targetOrigin: string;
  inventoryBaselineId: string;
  serviceBearer: string;
};

type HermesTerminalProofFields = {
  accountId: string;
  operationId: string;
  state: "COMPLETED";
  verified: true;
  expectedTokenCount: number;
  expectedGatewayCount: number;
  startedAt: number;
  verifiedAt: number;
  inventoryBaselineId: string;
};

export type HermesTerminalProof =
  & HermesTerminalProofFields
  & (
    | { inventoryVersion: 1 }
    | { inventoryVersion: 2; accountGeneration: string | null }
  );

export type HermesTerminalPendingReason =
  | "cleanup_pending"
  | "cleanup_retry"
  | "inventory_unqualified"
  | "automatic_retries_exhausted";

export type HermesTerminalPending = {
  accountId: string;
  operationId: string;
  state: "PURGING";
  verified: false;
  inventoryVersion: 2;
  startedAt: number;
  reason: HermesTerminalPendingReason;
  retryable: boolean;
  retryAfterSeconds: number;
};

export type HermesTerminalPurgeResult<T> =
  | { kind: "completed"; operation: T; proof: HermesTerminalProof }
  | { kind: "pending"; operation: T; pending: HermesTerminalPending };

export type HermesDeletionOperation = {
  operation_id: string;
  user_id: string;
  caller_kind: "self" | "admin";
  actor_user_id: string;
  status: string;
  progress?: unknown;
  hermes_policy?: string | null;
  hermes_target_origin?: string | null;
  hermes_inventory_baseline_id?: string | null;
};

export type HermesTerminalPurgePersistence<T extends HermesDeletionOperation> =
  {
    bind(
      operation: T,
      leaseToken: string,
      config: HermesTerminalPurgeConfig,
    ): Promise<T>;
    persistPending(
      operationId: string,
      leaseToken: string,
      pending: HermesTerminalPending,
    ): Promise<T>;
    checkpoint(
      operationId: string,
      leaseToken: string,
      proof: HermesTerminalProof,
    ): Promise<T>;
  };

export type HermesTerminalPurgeOptions = {
  readEnv?: (name: string) => string | undefined;
  fetcher?: typeof fetch;
  deadlineSignal?: () => AbortSignal;
};

export function loadHermesTerminalPurgeConfig(
  readEnv: (name: string) => string | undefined = (name) => Deno.env.get(name),
): HermesTerminalPurgeConfig {
  const policy = readEnv("HERMES_ACCOUNT_DELETION_POLICY")?.trim();
  const targetOrigin = readEnv("HERMES_TERMINAL_PURGE_ORIGIN")?.trim();
  const inventoryBaselineId = readEnv("HERMES_INVENTORY_BASELINE_ID")?.trim();
  const serviceBearer = readEnv("RELAY_DELETION_TOKEN")?.trim();
  if (
    policy !== "required" ||
    targetOrigin === undefined ||
    !isCanonicalHttpsOrigin(targetOrigin) ||
    inventoryBaselineId === undefined ||
    inventoryBaselineId.length < 1 ||
    inventoryBaselineId.length > 128 ||
    !BASELINE_PATTERN.test(inventoryBaselineId) ||
    serviceBearer === undefined ||
    serviceBearer.length === 0
  ) {
    throw new DeletionStepError("MISSING_HERMES_PURGE_CONFIG");
  }
  return {
    policy: "required",
    targetOrigin,
    inventoryBaselineId,
    serviceBearer,
  };
}

export function isCanonicalHttpsOrigin(value: string): boolean {
  try {
    const parsed = new URL(value);
    return parsed.protocol === "https:" &&
      parsed.username === "" &&
      parsed.password === "" &&
      parsed.pathname === "/" &&
      parsed.search === "" &&
      parsed.hash === "" &&
      parsed.origin === value;
  } catch {
    return false;
  }
}

export async function runHermesTerminalPurge<
  T extends HermesDeletionOperation,
>(
  operation: T,
  leaseToken: string,
  heartbeat: () => Promise<void>,
  persistence: HermesTerminalPurgePersistence<T>,
  options: HermesTerminalPurgeOptions = {},
  requestIntent: HermesCleanupRequestIntent =
    DEFAULT_HERMES_CLEANUP_REQUEST_INTENT,
): Promise<HermesTerminalPurgeResult<T>> {
  const config = loadHermesTerminalPurgeConfig(options.readEnv);
  const bound = await persistence.bind(operation, leaseToken, config);
  assertBoundOperation(operation, bound, config);
  await heartbeat();
  const result = await requestHermesTerminalPurge(
    bound,
    config,
    options.fetcher ?? fetch,
    options.deadlineSignal ??
      (() => AbortSignal.timeout(HERMES_TERMINAL_PURGE_TIMEOUT_MS)),
    requestIntent,
  );
  await heartbeat();
  if (result.kind === "pending") {
    const persisted = await persistence.persistPending(
      bound.operation_id,
      leaseToken,
      result.pending,
    );
    return { kind: "pending", operation: persisted, pending: result.pending };
  }
  // Historical completion is readable, but cannot authorize a new Auth delete.
  if (result.proof.inventoryVersion !== 2) {
    throw new DeletionStepError("INVALID_HERMES_PURGE_PROOF");
  }
  const checkpointed = await persistence.checkpoint(
    bound.operation_id,
    leaseToken,
    result.proof,
  );
  return { kind: "completed", operation: checkpointed, proof: result.proof };
}

export async function requestHermesTerminalPurge(
  operation: HermesDeletionOperation,
  config: HermesTerminalPurgeConfig,
  fetcher: typeof fetch = fetch,
  deadlineSignal: () => AbortSignal = () =>
    AbortSignal.timeout(HERMES_TERMINAL_PURGE_TIMEOUT_MS),
  requestIntent: HermesCleanupRequestIntent =
    DEFAULT_HERMES_CLEANUP_REQUEST_INTENT,
): Promise<
  | { kind: "completed"; proof: HermesTerminalProof }
  | { kind: "pending"; pending: HermesTerminalPending }
> {
  if (
    !UUID_PATTERN.test(operation.user_id) ||
    !UUID_PATTERN.test(operation.operation_id)
  ) {
    throw new DeletionStepError("INVALID_OPERATION_ROW");
  }
  const started = hermesRequestStarted(operation.progress);
  const shouldPost = !started ||
    (requestIntent.retryHermesCleanup &&
      hermesPendingReason(operation.progress) ===
        "automatic_retries_exhausted");
  const accountPath = encodeURIComponent(operation.user_id);
  const operationPath = encodeURIComponent(operation.operation_id);
  const url = shouldPost
    ? `${config.targetOrigin}/internal/v1/accounts/${accountPath}/terminal-purge`
    : `${config.targetOrigin}/internal/v1/accounts/${accountPath}/terminal-purge/${operationPath}`;
  let response: Response;
  try {
    response = await fetcher(url, {
      method: shouldPost ? "POST" : "GET",
      headers: {
        "Authorization": `Bearer ${config.serviceBearer}`,
        "Accept": "application/json",
        ...(shouldPost ? { "Content-Type": "application/json" } : {}),
      },
      ...(shouldPost
        ? { body: JSON.stringify({ operation_id: operation.operation_id }) }
        : {}),
      redirect: "error",
      signal: deadlineSignal(),
    });
  } catch {
    throw new DeletionStepError("HERMES_PURGE_UNAVAILABLE");
  }
  if (response.status === 401 || response.status === 403) {
    throw new DeletionStepError("HERMES_PURGE_AUTH_FAILED");
  }
  if (response.status === 409) {
    throw new DeletionStepError("HERMES_OPERATION_MISMATCH");
  }
  if (response.status !== 200 && response.status !== 202) {
    throw new DeletionStepError("HERMES_PURGE_UNAVAILABLE");
  }
  const payload = await readBoundedJson(response);
  if (response.status === 200) {
    return {
      kind: "completed",
      proof: parseHermesTerminalProof(payload, operation, config),
    };
  }
  return {
    kind: "pending",
    pending: parseHermesTerminalPending(payload, operation),
  };
}

export function parseHermesTerminalProof(
  value: unknown,
  operation: Pick<HermesDeletionOperation, "user_id" | "operation_id">,
  config: Pick<HermesTerminalPurgeConfig, "inventoryBaselineId">,
): HermesTerminalProof {
  const keys = [
    "account_id",
    "operation_id",
    "state",
    "verified",
    "inventory_version",
    "expected_token_count",
    "expected_gateway_count",
    "started_at",
    "verified_at",
    "inventory_baseline_id",
    ...((value as Record<string, unknown> | null)?.inventory_version === 2
      ? ["account_generation"]
      : []),
  ];
  if (
    !isExactRecord(value, keys) ||
    value.account_id !== operation.user_id ||
    value.operation_id !== operation.operation_id ||
    value.state !== "COMPLETED" ||
    value.verified !== true ||
    (value.inventory_version !== 1 && value.inventory_version !== 2) ||
    !isNonNegativeSafeInteger(value.expected_token_count) ||
    !isNonNegativeSafeInteger(value.expected_gateway_count) ||
    !isNonNegativeSafeInteger(value.started_at) ||
    !isNonNegativeSafeInteger(value.verified_at) ||
    value.verified_at < value.started_at ||
    value.inventory_baseline_id !== config.inventoryBaselineId ||
    (value.inventory_version === 2 &&
      !(typeof value.account_generation === "string"
        ? UUID_PATTERN.test(value.account_generation)
        : value.account_generation === null &&
          value.expected_token_count === 0 &&
          value.expected_gateway_count === 0))
  ) {
    throw new DeletionStepError("INVALID_HERMES_PURGE_PROOF");
  }
  return {
    accountId: value.account_id,
    operationId: value.operation_id,
    state: "COMPLETED",
    verified: true,
    ...(value.inventory_version === 1 ? { inventoryVersion: 1 as const } : {
      inventoryVersion: 2 as const,
      accountGeneration: value.account_generation as string | null,
    }),
    expectedTokenCount: value.expected_token_count,
    expectedGatewayCount: value.expected_gateway_count,
    startedAt: value.started_at,
    verifiedAt: value.verified_at,
    inventoryBaselineId: value.inventory_baseline_id,
  };
}

export function parseHermesTerminalPending(
  value: unknown,
  operation: Pick<HermesDeletionOperation, "user_id" | "operation_id">,
): HermesTerminalPending {
  const keys = [
    "account_id",
    "operation_id",
    "state",
    "verified",
    "pending_reason",
    "inventory_version",
    "started_at",
  ] as const;
  if (
    !isExactRecord(value, keys) ||
    value.account_id !== operation.user_id ||
    value.operation_id !== operation.operation_id ||
    value.state !== "PURGING" ||
    value.verified !== false ||
    value.inventory_version !== 2 ||
    !isNonNegativeSafeInteger(value.started_at) ||
    !isPendingReason(value.pending_reason)
  ) {
    throw new DeletionStepError("INVALID_HERMES_PURGE_PROOF");
  }
  const retryable = value.pending_reason === "cleanup_pending" ||
    value.pending_reason === "cleanup_retry";
  return {
    accountId: value.account_id,
    operationId: value.operation_id,
    state: "PURGING",
    verified: false,
    inventoryVersion: 2,
    startedAt: value.started_at,
    reason: value.pending_reason,
    retryable,
    retryAfterSeconds: retryable ? 1 : 5,
  };
}

function assertBoundOperation(
  original: HermesDeletionOperation,
  bound: HermesDeletionOperation,
  config: HermesTerminalPurgeConfig,
): void {
  if (
    bound.operation_id !== original.operation_id ||
    bound.user_id !== original.user_id ||
    bound.caller_kind !== original.caller_kind ||
    bound.actor_user_id !== original.actor_user_id ||
    bound.status !== "hermes"
  ) {
    throw new DeletionStepError("INVALID_OPERATION_ROW");
  }
  if (
    bound.hermes_policy !== "required" ||
    bound.hermes_target_origin !== config.targetOrigin ||
    bound.hermes_inventory_baseline_id !== config.inventoryBaselineId
  ) {
    throw new DeletionStepError("HERMES_TARGET_MISMATCH");
  }
}

function hermesRequestStarted(progress: unknown): boolean {
  return isRecord(progress) && progress.hermes_request_started === true;
}

function hermesPendingReason(progress: unknown): unknown {
  return isRecord(progress) ? progress.hermes_pending_reason : undefined;
}

async function readBoundedJson(response: Response): Promise<unknown> {
  const declaredLength = response.headers.get("content-length");
  if (
    declaredLength !== null &&
    (!/^\d+$/.test(declaredLength) ||
      Number(declaredLength) > MAX_RESPONSE_BYTES)
  ) {
    throw new DeletionStepError("INVALID_HERMES_PURGE_PROOF");
  }
  const reader = response.body?.getReader();
  if (reader === undefined) {
    throw new DeletionStepError("INVALID_HERMES_PURGE_PROOF");
  }
  const chunks: Uint8Array[] = [];
  let length = 0;
  while (true) {
    const chunk = await reader.read();
    if (chunk.done) break;
    length += chunk.value.byteLength;
    if (length > MAX_RESPONSE_BYTES) {
      await reader.cancel();
      throw new DeletionStepError("INVALID_HERMES_PURGE_PROOF");
    }
    chunks.push(chunk.value);
  }
  const bytes = new Uint8Array(length);
  let offset = 0;
  for (const chunk of chunks) {
    bytes.set(chunk, offset);
    offset += chunk.byteLength;
  }
  try {
    return JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(bytes));
  } catch {
    throw new DeletionStepError("INVALID_HERMES_PURGE_PROOF");
  }
}

function isExactRecord<const T extends readonly string[]>(
  value: unknown,
  keys: T,
): value is Record<T[number], unknown> {
  if (!isRecord(value)) return false;
  const actual = Object.keys(value).sort();
  const expected = [...keys].sort();
  return actual.length === expected.length &&
    actual.every((key, index) => key === expected[index]);
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

function isNonNegativeSafeInteger(value: unknown): value is number {
  return typeof value === "number" &&
    Number.isSafeInteger(value) &&
    value >= 0;
}

function isPendingReason(value: unknown): value is HermesTerminalPendingReason {
  return value === "cleanup_pending" ||
    value === "cleanup_retry" ||
    value === "inventory_unqualified" ||
    value === "automatic_retries_exhausted";
}
