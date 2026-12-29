// SPDX-License-Identifier: MIT
import {
  configuredSupabasePublishableKeys,
  requireSupabasePublishableKey,
} from "../_shared/supabase_publishable.ts";
import {
  createSupabaseSecretClient,
  requireSupabaseSecretKey,
} from "../_shared/supabase_secret.ts";
// Supabase Edge Function: Free Tier Proxy
// Provides limited free access to OpenRouter models for new users
// Deploy with: supabase functions deploy free-tier-proxy --project-ref <project-ref>

import {
  proxyOperation,
  type ProxyResponseMetadata,
  trackProxyResponse,
} from "./failure_counters.ts";
import {
  type CatalogFailureReason,
  type MessageValidationRule,
} from "./failure_diagnostics.ts";
import {
  ADMISSION_HEADER,
  ADMISSION_NONCE_HEADER,
  deriveAdmissionToken,
  hashAdmissionToken,
  isAdmissionNonce,
  isAdmissionToken,
} from "./admission.ts";
import { getClientHash, requireClientHashSecret } from "./client_hash.ts";
import { CooldownTracker } from "./cooldown.ts";
import {
  fetchWithHeaderTimeout,
  withIdleTimeout,
} from "./upstream_timeouts.ts";
import { isUpstreamModerationRefusal } from "./upstream_moderation.ts";
import { buildOpenRouterProviderPreferences } from "./provider_preferences.ts";
import { withAiSafetyPolicy } from "./safety_policy.ts";
import { normalizeLegacySystemPrompt } from "./legacy_system_prompt.ts";
import { CURRENT_TOOL_NAMES } from "./current_tool_names.ts";
import {
  type AttachmentBudget,
  consumeAttachmentBudget,
  freeTierBodyErrorStatus,
  isWithinAggregateInputBudget,
  readFreeTierBody,
} from "./request_limits.ts";
import {
  applyFreeTierNamingPolicy,
  DEFAULT_FREE_TIER_NAMING_MODEL,
  isFreeTierNamingPurpose,
  readFreeTierNamingBody,
} from "./naming_policy.ts";
import {
  type FreeTierRequestKind,
  type FreeTierRpcClient,
  markDispatchStarted,
  reserveWithAmbiguousFailureCleanup,
  settleWithRetry,
  shouldConsumeQuota,
  type UpstreamRequestState,
} from "./settlement.ts";
import {
  type ObservedOpenRouterUsage,
  observeOpenRouterUsage,
} from "./usage_accounting.ts";
import {
  isWithinFreeTierPriceLimits,
  type OpenRouterModelPricing,
} from "./model_filter.ts";

function getRequiredEnv(name: string): string {
  const value = Deno.env.get(name)?.trim();
  if (!value) throw new Error(`${name} is not configured`);
  return value;
}

function getPositiveEnvNumber(name: string, fallback: number): number {
  const value = Number(Deno.env.get(name)?.trim());
  return Number.isFinite(value) && value > 0 ? value : fallback;
}

// Environment variables
const OPENROUTER_FREE_TIER_KEY = getRequiredEnv("OPENROUTER_FREE_TIER_KEY");
const SUPABASE_URL = getRequiredEnv("SUPABASE_URL");
const SUPABASE_SECRET_KEY = requireSupabaseSecretKey({ allowLegacy: true });
const FREE_TIER_CLIENT_HASH_SECRET = requireClientHashSecret();
const SUPABASE_PUBLIC_KEY = requireSupabasePublishableKey({
  allowLegacy: true,
});
const FREE_TIER_DISABLED =
  Deno.env.get("FREE_TIER_DISABLED")?.trim().toLowerCase() === "true";
const FREE_TIER_NAMING_MODEL = Deno.env.get("FREE_TIER_NAMING_MODEL")?.trim() ||
  DEFAULT_FREE_TIER_NAMING_MODEL;

// Limits
const MESSAGE_LIMIT = 10;
const COST_LIMIT_USD = 0.50;
const CLIENT_MESSAGE_LIMIT = 20;
const CLIENT_COST_LIMIT_USD = 1.00;
const GLOBAL_DAILY_REQUEST_LIMIT = Math.floor(
  getPositiveEnvNumber("FREE_TIER_GLOBAL_DAILY_REQUESTS", 2000),
);
const GLOBAL_DAILY_COST_LIMIT_USD = getPositiveEnvNumber(
  "FREE_TIER_GLOBAL_DAILY_COST_USD",
  10,
);
const MAX_OUTPUT_TOKENS = 2000;
const MAX_INPUT_CHARS = 8000;
// The default native plain-chat system prompt is ~22K including safety and
// visual schemas. Bound it separately from conversation/tools; model price,
// output, per-request reservation and every quota ceiling remain unchanged.
const MAX_SYSTEM_INPUT_CHARS = 24000;
const MAX_MESSAGES = 32;
const MAX_CONTENT_PARTS = 16;
const MAX_TOOL_DEFINITIONS = 16;
const MAX_TOOL_CALLS = 16;
const MAX_TOOL_ARGUMENT_CHARS = 4000;
const MAX_TOOL_SCHEMA_CHARS = 6000;
const MAX_ATTACHMENT_DATA_CHARS = 1_000_000;
const PRICE_LIMIT_PROMPT_PER_M = 1.0;
const PRICE_LIMIT_COMPLETION_PER_M = 3.5;

// Bounded whole-request timeout for the cached OpenRouter model list.
const MODELS_FETCH_TIMEOUT_MS = 10_000;
// Bounded wait for the upstream completion response headers; slow models queue.
const UPSTREAM_HEADER_TIMEOUT_MS = 60_000;
// Abort a streamed completion whose body delivers no bytes for this long.
// OpenRouter sends ": OPENROUTER PROCESSING" SSE comment keep-alives during
// long reasoning (docs/llms-full.txt line 12336), and the transform below
// enqueues every chunk unchanged before scanning it, so a keep-alive counts as
// a byte and resets this timer. Only a genuinely silent upstream trips it.
const UPSTREAM_STREAM_IDLE_TIMEOUT_MS = 120_000;
// Hard cap on per-isolate cooldown entries, above expiry-driven eviction.
const MAX_COOLDOWN_ENTRIES = 10_000;

// In-memory rate limiting (5-second cooldown per device)
const COOLDOWN_MS = 5000;
const cooldownTracker = new CooldownTracker(COOLDOWN_MS, MAX_COOLDOWN_ENTRIES);

// In-memory model cache
interface OpenRouterModelSummary {
  id: string;
  pricing: OpenRouterModelPricing;
}

let cachedModels: OpenRouterModelSummary[] | null = null;
let cachedCatalog: OpenRouterModelSummary[] | null = null;
let catalogFailure: CatalogFailureReason | null = null;
let modelsCachedAt = 0;
let modelsRefresh: Promise<OpenRouterModelSummary[]> | null = null;
// Only IDs removed from the current snapshot while a refresh is in flight.
// This is bounded by that snapshot and discarded when the refresh finishes.
let modelsRefreshEvictions: Set<string> | null = null;
const MODELS_CACHE_TTL_MS = 5 * 60 * 1000; // 5 minutes

const ALLOWED_ORIGINS = new Set([
  "https://unboundchat.net",
  "https://www.unboundchat.net",
]);

const BASE_CORS_HEADERS = {
  "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
  "Access-Control-Allow-Headers":
    "authorization, x-client-info, apikey, content-type, x-device-id, x-free-tier-admission, x-free-tier-admission-nonce, x-free-tier-purpose",
  "Vary": "Origin",
};

const UUID_REGEX =
  /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

interface FreeTierUsage {
  device_id: string;
  messages_used: number;
  total_cost_usd: number;
  reserved_cost_usd: number;
  is_exhausted: boolean;
  first_used_at: string;
  last_used_at: string;
}

/** Per-address usage of the rolling 24-hour window (#2436). */
interface ClientWindowUsage {
  messages_used: number;
  cost_usd: number;
}

interface AtomicUsageReservation {
  requestId: string;
  messagesUsed: number;
  remaining: number;
}

function createServiceClient() {
  return createSupabaseSecretClient(SUPABASE_URL, SUPABASE_SECRET_KEY);
}

type SupabaseClientLike = ReturnType<typeof createServiceClient>;

type ChatMessageRole = "system" | "user" | "assistant" | "tool";

const ALLOWED_ROLES = new Set<ChatMessageRole>([
  "system",
  "user",
  "assistant",
  "tool",
]);

const ALLOWED_TOOL_NAMES = new Set([
  // Generated from the app registry; regenerate when its shipped tools change.
  // Keep admission closed for history as well as definitions and tool choice.
  ...CURRENT_TOOL_NAMES,
  // Previously shipped clients still replay these legacy tool names.
  "memory_store",
  "memory_query",
  "memory_update",
  "memory_delete",
  "memory_aggregate",
  "calculate",
  "task_create",
  "task_list",
  "task_update",
  "task_complete",
  "task_delete",
  "web_search",
  "url_fetch",
]);

const ALLOWED_WEB_SEARCH_ENGINES = new Set(["native", "exa"]);
const ALLOWED_SEARCH_CONTEXT_SIZES = new Set(["low", "medium", "high"]);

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

function logError(
  event: string,
  error: unknown,
  extra: Record<string, unknown> = {},
) {
  console.error(event, { ...extra, error: sanitizeError(error) });
}

function getBoundedNumber(
  value: unknown,
  fallback: number,
  min: number,
  max: number,
): number {
  if (typeof value !== "number" || !Number.isFinite(value)) return fallback;
  return Math.max(min, Math.min(max, Math.floor(value)));
}

function corsHeaders(req: Request, extraHeaders: Record<string, string> = {}) {
  const headers: Record<string, string> = {
    ...BASE_CORS_HEADERS,
    ...extraHeaders,
  };
  const origin = req.headers.get("Origin");
  if (origin !== null && ALLOWED_ORIGINS.has(origin)) {
    headers["Access-Control-Allow-Origin"] = origin;
  }
  return headers;
}

function jsonResponse(
  req: Request,
  body: unknown,
  status = 200,
  extraHeaders: Record<string, string> = {},
) {
  return new Response(JSON.stringify(body), {
    status,
    headers: {
      "Content-Type": "application/json",
      ...corsHeaders(req, extraHeaders),
    },
  });
}

function errorResponse(
  req: Request,
  message: string,
  status: number,
  code?: string,
  reason?: string,
  reasonDetail?: string,
  extraHeaders: Record<string, string> = {},
) {
  return jsonResponse(
    req,
    {
      error: message,
      ...(code ? { code } : {}),
      ...(reason ? { reason } : {}),
      ...(reasonDetail ? { reason_detail: reasonDetail } : {}),
    },
    status,
    extraHeaders,
  );
}

function freeTierUnavailableResponse(
  req: Request,
  reason?: "service_disabled" | "global_limit",
): Response {
  // Stable code for the kill switch and global daily circuit breaker.
  return errorResponse(
    req,
    "Free tier temporarily unavailable",
    503,
    "free_tier_unavailable",
    reason,
  );
}

// The platform maps contain new keys; legacy runtime variables retain legacy
// keys. Keep released Bearer-only clients and every configured public rotation.
const ACCEPTED_CLIENT_KEYS = (() => {
  const keys = (Deno.env.get("FREE_TIER_ACCEPTED_KEYS") ?? "")
    .split(",").map((key) => key.trim());
  keys.push(
    SUPABASE_PUBLIC_KEY,
    ...(configuredSupabasePublishableKeys() ?? []),
  );
  const legacy = Deno.env.get("SUPABASE_ANON_KEY")?.trim();
  if (legacy) keys.push(legacy);
  return new Set(keys.filter((key) => key && !isPrivilegedKey(key)));
})();

function isPrivilegedKey(key: string): boolean {
  if (
    key.startsWith("sb_secret_") || key === SUPABASE_SECRET_KEY ||
    key === Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")?.trim()
  ) return true;
  // Legacy service-role JWTs must not become public via the extra allowlist.
  try {
    const payload = key.split(".")[1];
    return payload !== undefined &&
      JSON.parse(atob(payload.replace(/-/g, "+").replace(/_/g, "/"))).role ===
        "service_role";
  } catch {
    // Opaque extra public credentials have no JWT role to inspect.
    return false;
  }
}

function isAuthorized(req: Request): boolean {
  const authHeader = req.headers.get("Authorization") ?? "";
  const apiKeyHeader = req.headers.get("apikey") ?? "";
  const bearer = authHeader.startsWith("Bearer ") ? authHeader.slice(7) : "";
  return ACCEPTED_CLIENT_KEYS.has(bearer) ||
    ACCEPTED_CLIENT_KEYS.has(apiKeyHeader);
}

/**
 * Validate device ID from request headers
 */
function getDeviceId(req: Request): string | null {
  const deviceId = req.headers.get("x-device-id");
  if (!deviceId || !UUID_REGEX.test(deviceId)) return null;
  return deviceId;
}

async function resolveAuthoritativeDeviceId(
  req: Request,
  supabase: SupabaseClientLike,
): Promise<string | null> {
  const token = req.headers.get(ADMISSION_HEADER);
  if (token !== null) {
    if (!isAdmissionToken(token)) return null;
    const tokenHash = await hashAdmissionToken(token);
    const { data, error } = await supabase.rpc(
      "resolve_free_tier_install_admission",
      { p_token_hash: tokenHash },
    );
    if (error) {
      logError("free-tier: admission resolution failed", error);
      return null;
    }
    return typeof data === "string" && UUID_REGEX.test(data) ? data : null;
  }
  // Supported requests always require server-resolved installation authority.
  // A caller-supplied device ID is registration input, never quota authority;
  // omitted, false or malformed deployment flags cannot re-enable that path.
  return null;
}

async function handleIssueAdmission(req: Request): Promise<Response> {
  const deviceId = getDeviceId(req);
  if (!deviceId) {
    return errorResponse(
      req,
      "Missing or invalid X-Device-Id header",
      400,
      "free_tier_bad_request",
      "admission_invalid",
    );
  }
  const nonce = req.headers.get(ADMISSION_NONCE_HEADER);
  if (!isAdmissionNonce(nonce)) {
    return errorResponse(
      req,
      "Missing or invalid admission nonce",
      400,
      "free_tier_bad_request",
      "admission_nonce_invalid",
    );
  }
  const supabase = createServiceClient();
  const clientHash = await getClientHash(
    req,
    FREE_TIER_CLIENT_HASH_SECRET,
  );
  const token = await deriveAdmissionToken(
    deviceId,
    nonce,
    FREE_TIER_CLIENT_HASH_SECRET,
  );
  const tokenHash = await hashAdmissionToken(token);
  const { data, error } = await supabase.rpc(
    "issue_free_tier_install_admission",
    {
      p_device_id: deviceId,
      p_client_hash: clientHash,
      p_token_hash: tokenHash,
    },
  );
  if (error || !isRecord(data)) {
    logError("free-tier: admission issuance failed", error);
    return freeTierUnavailableResponse(req);
  }
  if (data.issued !== true) {
    // Clients keep branching on the code; the reason names which refusal the
    // issuance RPC reported so the failure counters can tell them apart.
    return errorResponse(
      req,
      "Free tier admission unavailable",
      429,
      "free_tier_admission_limit",
      data.code === "already_issued" || data.code === "revoked"
        ? data.code
        : "admission_limit",
    );
  }
  return jsonResponse(
    req,
    { admission_token: token },
    200,
    { "Cache-Control": "no-store" },
  );
}

/**
 * Check rate limit cooldown for a device. Returns 0 when the request may
 * proceed, otherwise the milliseconds left in the device's window.
 */
function cooldownRemainingMs(
  deviceId: string,
  purpose: FreeTierRequestKind,
): number {
  return cooldownTracker.acquire(deviceId, Date.now(), purpose);
}

function retryAfterHeaders(waitMs: number): Record<string, string> {
  return {
    "Retry-After": String(Math.max(1, Math.ceil(waitMs / 1000))),
    "Access-Control-Expose-Headers": "Retry-After",
  };
}

/**
 * Get or create usage record for a device
 */
async function getUsage(
  supabase: SupabaseClientLike,
  deviceId: string,
): Promise<FreeTierUsage | null> {
  const { data, error } = await supabase
    .from("free_tier_usage")
    .select("*")
    .eq("device_id", deviceId)
    .maybeSingle();

  if (error) {
    logError("free-tier: failed to fetch device usage", error);
    throw error;
  }

  return data;
}

/**
 * The address's usage in the last 24 hours, as reserve_free_tier_request
 * counts it. The lifetime counters on free_tier_client_usage must not decide
 * limiting.
 */
async function getClientWindowUsage(
  supabase: SupabaseClientLike,
  clientHash: string,
): Promise<ClientWindowUsage> {
  const { data, error } = await supabase.rpc(
    "free_tier_client_window_usage",
    { p_client_hash: clientHash },
  );

  if (error) {
    logError("free-tier: failed to fetch client window usage", error);
    throw error;
  }
  // The aggregate always returns exactly one row.
  const row = Array.isArray(data) ? data[0] : null;
  if (!isRecord(row)) {
    throw new Error("client window usage returned no row");
  }

  return {
    messages_used: Number(row.messages_used),
    cost_usd: Number(row.cost_usd),
  };
}

function getUtcUsageDay(): string {
  return new Date().toISOString().slice(0, 10);
}

function accountingRpcClient(
  supabase: SupabaseClientLike,
): FreeTierRpcClient {
  return {
    async rpc(functionName, parameters, signal) {
      const rpc = supabase.rpc(functionName, parameters);
      const { data, error } = await (signal ? rpc.abortSignal(signal) : rpc);
      return { data, error };
    },
  };
}

async function reserveAtomicUsage(
  supabase: SupabaseClientLike,
  deviceId: string,
  clientHash: string,
  kind: FreeTierRequestKind,
): Promise<{ reservation: AtomicUsageReservation | null; code: string }> {
  const requestId = crypto.randomUUID();
  let data: Record<string, unknown>;
  try {
    data = await reserveWithAmbiguousFailureCleanup(
      accountingRpcClient(supabase),
      requestId,
      deviceId,
      clientHash,
      GLOBAL_DAILY_REQUEST_LIMIT,
      GLOBAL_DAILY_COST_LIMIT_USD,
      {
        kind,
        onCleanupFailure: (error) =>
          logError(
            "free-tier: ambiguous reservation cleanup permanently failed, reservation may be pending",
            error,
            { request_id: requestId, device_id: deviceId },
          ),
      },
    );
  } catch (error) {
    logError("free-tier: atomic reservation failed", error, {
      request_id: requestId,
      device_id: deviceId,
    });
    throw error;
  }
  const code = typeof data.code === "string" ? data.code : "unavailable";
  if (data.granted !== true) return { reservation: null, code };
  return {
    reservation: {
      requestId,
      messagesUsed: Number(data.messages_used),
      remaining: Number(data.remaining),
    },
    code,
  };
}

async function settleAtomicUsage(
  supabase: SupabaseClientLike,
  requestId: string,
  delivered: boolean,
  actualCostUsd: number | null,
): Promise<void> {
  try {
    await settleWithRetry(
      accountingRpcClient(supabase),
      requestId,
      delivered,
      actualCostUsd,
    );
  } catch (error) {
    const timedOut = error instanceof DOMException &&
      error.name === "TimeoutError";
    console.error(JSON.stringify({
      event: timedOut ? "proxy.settlement.timedOut" : "proxy.settlement.failed",
      error_code: timedOut
        ? "free_tier_settlement_timeout"
        : "free_tier_settlement_failed",
      errorType: error instanceof Error ? "Error" : "non_error",
      request_id: requestId,
      reservation_pending: true,
    }));
    throw error;
  }
}

async function isGlobalAvailable(
  supabase: SupabaseClientLike,
  usageDay: string,
): Promise<boolean> {
  const { data, error } = await supabase
    .from("free_tier_global_usage")
    .select("request_count, estimated_cost_usd, reserved_cost_usd")
    .eq("usage_day", usageDay)
    .maybeSingle();
  if (error) {
    logError("free-tier: failed to fetch global usage", error);
    return false;
  }
  return !data ||
    (Number(data.request_count) < GLOBAL_DAILY_REQUEST_LIMIT &&
      Number(data.estimated_cost_usd) + Number(data.reserved_cost_usd ?? 0) <
        GLOBAL_DAILY_COST_LIMIT_USD);
}

/**
 * Fetch and cache filtered model list from OpenRouter
 */
async function getFilteredModels(): Promise<OpenRouterModelSummary[]> {
  const now = Date.now();
  if (cachedModels && now - modelsCachedAt < MODELS_CACHE_TTL_MS) {
    return cachedModels;
  }

  if (modelsRefresh !== null) return await modelsRefresh;
  modelsRefreshEvictions = new Set();
  modelsRefresh = refreshModels();
  try {
    return await modelsRefresh;
  } finally {
    modelsRefresh = null;
    modelsRefreshEvictions = null;
  }
}

async function refreshModels(): Promise<OpenRouterModelSummary[]> {
  const now = Date.now();
  try {
    const response = await fetch("https://openrouter.ai/api/v1/models", {
      signal: AbortSignal.timeout(MODELS_FETCH_TIMEOUT_MS),
    });
    if (!response.ok) {
      catalogFailure = "catalog_http_error";
      console.log(
        JSON.stringify({
          event: "proxy.catalog.failed",
          error_code: "proxy_catalog_http_error",
          reason_detail: catalogFailure,
          status: response.status,
        }),
      );
      await response.body?.cancel();
      return cachedModels ?? [];
    }

    const json: unknown = await response.json();
    // A malformed 200 is an outage, not proof that every model was removed.
    // Keep the last validated policy, as for an HTTP/transport failure.
    if (
      !isRecord(json) || !Array.isArray(json.data) ||
      !json.data.every((model) =>
        isRecord(model) && typeof model.id === "string" &&
        isRecord(model.pricing)
      )
    ) {
      catalogFailure = "catalog_invalid";
      console.log(
        JSON.stringify({
          event: "proxy.catalog.failed",
          error_code: "proxy_catalog_invalid",
          reason_detail: catalogFailure,
        }),
      );
      return cachedModels ?? [];
    }
    // A refresh started before a completion's 404 cannot resurrect that model.
    const allModels = (json.data as OpenRouterModelSummary[]).filter((model) =>
      !modelsRefreshEvictions?.has(model.id)
    );

    // Filter by price limits
    cachedModels = allModels.filter((model) => {
      const pricing = model.pricing;
      if (!pricing) return false;

      return isWithinFreeTierPriceLimits(
        pricing,
        PRICE_LIMIT_PROMPT_PER_M,
        PRICE_LIMIT_COMPLETION_PER_M,
      );
    });
    cachedCatalog = allModels;
    catalogFailure = null;

    modelsCachedAt = now;
    console.log("free-tier: models cache refreshed", {
      allowed_count: cachedModels!.length,
      total_count: allModels.length,
    });
    return cachedModels!;
  } catch (err) {
    catalogFailure = err instanceof DOMException &&
        (err.name === "TimeoutError" || err.name === "AbortError")
      ? "catalog_timeout"
      : err instanceof SyntaxError
      ? "catalog_invalid"
      : "catalog_fetch_failed";
    console.log(
      JSON.stringify({
        event: catalogFailure === "catalog_timeout"
          ? "proxy.catalog.timedOut"
          : "proxy.catalog.failed",
        error_code: `proxy_${catalogFailure}`,
        errorType: err instanceof SyntaxError
          ? "SyntaxError"
          : err instanceof DOMException
          ? "DOMException"
          : err instanceof Error
          ? "Error"
          : "non_error",
        reason_detail: catalogFailure,
      }),
    );
    return cachedModels ?? [];
  }
}

function evictUnavailableModel(modelId: string): void {
  const previousCount = cachedModels?.length ?? 0;
  if (cachedModels?.some((model) => model.id === modelId)) {
    modelsRefreshEvictions?.add(modelId);
  }
  cachedModels = cachedModels?.filter((model) => model.id !== modelId) ?? null;
  cachedCatalog = cachedCatalog?.filter((model) => model.id !== modelId) ??
    null;
  // Preserve the snapshot's original TTL and last-good policy on fetch failure.
  console.log(JSON.stringify({
    event: "proxy.catalog.degraded",
    error_code: "proxy_upstream_model_not_found",
    reason_detail: "upstream_not_found",
    upstream_status: 404,
    evicted_count: previousCount - (cachedModels?.length ?? 0),
    allowed_count: cachedModels?.length ?? 0,
  }));
}

/**
 * Check if a model ID is allowed (in the filtered list)
 */
async function modelUnavailableReason(
  modelId: string,
): Promise<CatalogFailureReason | null> {
  const models = await getFilteredModels();
  if (models.some((model) => model.id === modelId)) return null;
  if (catalogFailure) {
    return cachedModels === null ? catalogFailure : "catalog_stale";
  }
  return cachedCatalog?.some((model) => model.id === modelId)
    ? "price_limit"
    : "not_in_catalog";
}

/**
 * Estimate cost from token usage
 * Uses the model's pricing from cached list
 */
/* Cached-price estimation is superseded by authoritative usage.cost.
function estimateCost(
  modelId: string,
  promptTokens: number,
  completionTokens: number,
): number {
  const model = cachedModels?.find((candidate) => candidate.id === modelId);
  if (!model?.pricing) return 0;

  const promptPrice = parseFloat(model.pricing.prompt ?? "0");
  const completionPrice = parseFloat(model.pricing.completion ?? "0");

  return promptTokens * promptPrice + completionTokens * completionPrice;
}
*/

function validateString(value: unknown, maxLength: number): string | null {
  if (typeof value !== "string") return null;
  if (value.length > maxLength) return null;
  return value;
}

function validateToolCall(
  value: unknown,
): Record<string, unknown> | MessageValidationRule {
  if (!isRecord(value)) return "tool_call_shape";
  const id = validateString(value.id, 128);
  const type = value.type === undefined ? "function" : value.type;
  const fn = value.function;
  if (!id || !isRecord(fn)) return "tool_call_shape";
  if (type !== "function") return "tool_call_type";
  const name = validateString(fn.name, 128);
  const args = validateString(fn.arguments, MAX_TOOL_ARGUMENT_CHARS);
  if (fn.arguments !== undefined && args === null) return "tool_call_arguments";
  if (!name || !ALLOWED_TOOL_NAMES.has(name)) return "tool_call_name";
  return {
    id,
    type: "function",
    function: {
      name,
      arguments: args ?? "{}",
    },
  };
}

function validateContentPart(
  part: unknown,
  textBudget: { used: number },
  attachmentBudget: AttachmentBudget,
  textLimit = MAX_INPUT_CHARS,
): Record<string, unknown> | MessageValidationRule {
  if (!isRecord(part) || typeof part.type !== "string") {
    return "content_part_shape";
  }

  if (part.type === "text") {
    if (typeof part.text !== "string") return "text_type";
    const text = part.text;
    if (textBudget.used + text.length > textLimit) {
      return textLimit === MAX_SYSTEM_INPUT_CHARS
        ? "system_size"
        : "conversation_size";
    }
    textBudget.used += text.length;
    return { type: "text", text };
  }

  if (part.type === "image_url") {
    if (!isRecord(part.image_url)) return "image_shape";
    const url = part.image_url.url;
    if (typeof url !== "string" || !url) return "attachment_data";
    if (url.length > MAX_ATTACHMENT_DATA_CHARS) return "attachment_size";
    if (!consumeAttachmentBudget(url, attachmentBudget)) {
      return "attachment_total_size";
    }
    return { type: "image_url", image_url: { url } };
  }

  if (part.type === "file") {
    if (!isRecord(part.file)) return "file_shape";
    const filename = validateString(part.file.filename, 256);
    if (!filename) return "file_name";
    const fileData = part.file.file_data;
    if (typeof fileData !== "string" || !fileData) return "attachment_data";
    // Neither a remote URL nor encoded document bytes bound provider-expanded
    // input or parsing charges. Refuse files on the subsidized route until
    // expansion can be bounded and its maximum cost reserved before dispatch.
    // Paid BYOK requests use the provider directly and retain file support.
    return "content_part_type";
  }

  if (part.type === "input_audio") {
    if (!isRecord(part.input_audio)) return "audio_shape";
    const data = part.input_audio.data;
    const format = validateString(part.input_audio.format, 16);
    if (!format) return "audio_format";
    if (typeof data !== "string" || !data) return "attachment_data";
    if (data.length > MAX_ATTACHMENT_DATA_CHARS) return "attachment_size";
    if (!consumeAttachmentBudget(data, attachmentBudget)) {
      return "attachment_total_size";
    }
    return { type: "input_audio", input_audio: { data, format } };
  }

  return "content_part_type";
}

async function validateMessages(
  value: unknown,
): Promise<Record<string, unknown>[] | MessageValidationRule> {
  if (!Array.isArray(value)) return "messages_type";
  if (value.length === 0 || value.length > MAX_MESSAGES) return "message_count";

  const textBudget = { used: 0 };
  const systemBudget = { used: 0 };
  const attachmentBudget = { used: 0 };
  const sanitized: Record<string, unknown>[] = [];

  for (const msg of value) {
    if (!isRecord(msg)) return "message_type";
    const role = msg.role;
    if (
      typeof role !== "string" || !ALLOWED_ROLES.has(role as ChatMessageRole)
    ) {
      return "role";
    }

    const sanitizedMsg: Record<string, unknown> = { role };

    if (role === "tool") {
      const toolCallId = validateString(msg.tool_call_id, 128);
      if (!toolCallId) return "tool_call_id";
      sanitizedMsg.tool_call_id = toolCallId;
    }

    if (Array.isArray(msg.tool_calls)) {
      if (role !== "assistant") return "tool_call_role";
      if (msg.tool_calls.length > MAX_TOOL_CALLS) return "tool_call_count";
      const toolCalls = [];
      for (const call of msg.tool_calls) {
        const toolCall = validateToolCall(call);
        if (typeof toolCall === "string") return toolCall;
        toolCalls.push(toolCall);
      }
      sanitizedMsg.tool_calls = toolCalls;
    }

    let content = msg.content;
    if (role === "system") {
      if (typeof content === "string") {
        content = await normalizeLegacySystemPrompt(content);
      } else if (
        Array.isArray(content) && content.length <= MAX_CONTENT_PARTS &&
        content.every((part) =>
          isRecord(part) && part.type === "text" &&
          typeof part.text === "string"
        )
      ) {
        // Explicit cache breakpoints can bisect the old catalog. Coalesce only
        // a recognized legacy text catalog; other multipart validation is intact.
        const text = content.map((part) => part.text).join("");
        const normalized = await normalizeLegacySystemPrompt(text);
        if (normalized !== text) content = normalized;
      }
    }
    const budget = role === "system" ? systemBudget : textBudget;
    const limit = role === "system" ? MAX_SYSTEM_INPUT_CHARS : MAX_INPUT_CHARS;
    if (typeof content === "string") {
      if (budget.used + content.length > limit) {
        return role === "system" ? "system_size" : "conversation_size";
      }
      budget.used += content.length;
      sanitizedMsg.content = content;
    } else if (Array.isArray(content)) {
      if (content.length > MAX_CONTENT_PARTS) return "content_part_count";
      const parts = [];
      for (const part of content) {
        const sanitizedPart = validateContentPart(
          part,
          budget,
          attachmentBudget,
          limit,
        );
        if (typeof sanitizedPart === "string") return sanitizedPart;
        parts.push(sanitizedPart);
      }
      sanitizedMsg.content = parts;
    } else if (!sanitizedMsg.tool_calls) {
      return "content_type";
    }

    sanitized.push(sanitizedMsg);
  }

  return sanitized;
}

function validateToolDefinitions(
  value: unknown,
): Record<string, unknown>[] | null {
  if (value === undefined) return null;
  if (!Array.isArray(value) || value.length > MAX_TOOL_DEFINITIONS) return null;

  const sanitized: Record<string, unknown>[] = [];
  for (const tool of value) {
    if (
      !isRecord(tool) || tool.type !== "function" || !isRecord(tool.function)
    ) {
      return null;
    }
    const name = validateString(tool.function.name, 128);
    const description = validateString(tool.function.description, 2000);
    if (!name || !description || !ALLOWED_TOOL_NAMES.has(name)) return null;
    if (!isRecord(tool.function.parameters)) return null;
    if (
      JSON.stringify(tool.function.parameters).length > MAX_TOOL_SCHEMA_CHARS
    ) {
      return null;
    }
    sanitized.push({
      type: "function",
      function: {
        name,
        description,
        parameters: tool.function.parameters,
      },
    });
  }
  return sanitized;
}

function validateToolChoice(
  value: unknown,
  tools: Record<string, unknown>[] | null,
): unknown {
  if (value === undefined) return undefined;
  if (value === "auto" || value === "none" || value === "required") {
    return value;
  }
  if (
    !isRecord(value) || value.type !== "function" || !isRecord(value.function)
  ) {
    return null;
  }
  const name = validateString(value.function.name, 128);
  const availableTools = new Set(
    (tools ?? []).map((tool) =>
      (tool.function as Record<string, unknown>).name
    ),
  );
  if (!name || !ALLOWED_TOOL_NAMES.has(name) || !availableTools.has(name)) {
    return null;
  }
  return { type: "function", function: { name } };
}

function validatePlugins(value: unknown): Record<string, unknown>[] | null {
  if (value === undefined) return null;
  if (!Array.isArray(value) || value.length !== 1 || !isRecord(value[0])) {
    return null;
  }
  const plugin = value[0];
  if (plugin.id !== "web") return null;
  const sanitized: Record<string, unknown> = { id: "web" };
  if (plugin.max_results !== undefined) {
    if (
      typeof plugin.max_results !== "number" ||
      !Number.isFinite(plugin.max_results)
    ) {
      return null;
    }
    sanitized.max_results = Math.max(
      1,
      Math.min(10, Math.floor(plugin.max_results)),
    );
  }
  if (plugin.engine !== undefined) {
    if (
      typeof plugin.engine !== "string" ||
      !ALLOWED_WEB_SEARCH_ENGINES.has(plugin.engine)
    ) {
      return null;
    }
    sanitized.engine = plugin.engine;
  }
  return [sanitized];
}

function validateWebSearchOptions(
  value: unknown,
): Record<string, unknown> | null {
  if (value === undefined) return null;
  if (!isRecord(value)) return null;
  const size = value.search_context_size;
  if (typeof size !== "string" || !ALLOWED_SEARCH_CONTEXT_SIZES.has(size)) {
    return null;
  }
  return { search_context_size: size };
}

// Route: POST / - Chat Completions Proxy (SSE)

async function handleChatCompletion(
  req: Request,
  metadata: ProxyResponseMetadata,
): Promise<Response> {
  if (FREE_TIER_DISABLED) {
    return freeTierUnavailableResponse(req, "service_disabled");
  }

  const supabase = createServiceClient();
  const deviceId = await resolveAuthoritativeDeviceId(req, supabase);
  if (!deviceId) {
    // Stable code for a malformed free-tier request.
    return errorResponse(
      req,
      "Missing or invalid X-Device-Id header",
      400,
      "free_tier_bad_request",
      "admission_invalid",
    );
  }

  const requestKind: FreeTierRequestKind = isFreeTierNamingPurpose(
      req.headers.get("x-free-tier-purpose"),
    )
    ? "naming"
    : "chat";

  const cooldownMs = cooldownRemainingMs(deviceId, requestKind);
  if (cooldownMs > 0) {
    // Still no code: shipped apps keep reading this as a plain rate limit.
    // The reason keeps it apart from upstream 429s in the counters, and
    // Retry-After says when the window ends, so a retry does not land in it.
    return errorResponse(
      req,
      "Too many requests. Please wait a few seconds.",
      429,
      undefined,
      "client_cooldown",
      undefined,
      retryAfterHeaders(cooldownMs),
    );
  }

  const clientHash = await getClientHash(
    req,
    FREE_TIER_CLIENT_HASH_SECRET,
  );

  // Parse and sanitize the request body
  let body: unknown;
  try {
    body = requestKind === "naming"
      ? await readFreeTierNamingBody(req)
      : await readFreeTierBody(req);
  } catch (error) {
    const status = freeTierBodyErrorStatus(error);
    // Stable code for a malformed free-tier request.
    return errorResponse(
      req,
      status === 413 ? "JSON body too large" : "Invalid JSON body",
      status,
      "free_tier_bad_request",
      status === 413 ? "body_too_large" : "body_invalid",
    );
  }
  if (!isRecord(body)) {
    // Stable code for a malformed free-tier request.
    return errorResponse(
      req,
      "Invalid JSON body",
      400,
      "free_tier_bad_request",
      "body_invalid",
    );
  }
  const requestBody = requestKind === "naming"
    ? applyFreeTierNamingPolicy(body, FREE_TIER_NAMING_MODEL)
    : body;

  const modelId = requestBody.model;
  if (!modelId || typeof modelId !== "string") {
    // Stable code for a malformed free-tier request.
    return errorResponse(
      req,
      "Missing or invalid model field",
      400,
      "free_tier_bad_request",
      "model_invalid",
    );
  }

  const sanitizedMessages = await validateMessages(requestBody.messages);
  if (typeof sanitizedMessages === "string") {
    // Stable code for a malformed free-tier request.
    return errorResponse(
      req,
      "Invalid chat messages",
      400,
      "free_tier_bad_request",
      "messages_invalid",
      sanitizedMessages,
    );
  }

  // If no system prompt was provided, add a default
  if (!sanitizedMessages.some((message) => message.role === "system")) {
    sanitizedMessages.unshift({
      role: "system",
      content: "You are a helpful assistant.",
    });
  }
  const guardedMessages = withAiSafetyPolicy(sanitizedMessages);

  const sanitizedTools = validateToolDefinitions(requestBody.tools);
  if (requestBody.tools !== undefined && !sanitizedTools) {
    // Stable code for a malformed free-tier request.
    return errorResponse(
      req,
      "Unsupported tools in free tier request",
      400,
      "free_tier_bad_request",
      "tools_invalid",
    );
  }

  const sanitizedToolChoice = validateToolChoice(
    requestBody.tool_choice,
    sanitizedTools,
  );
  if (
    requestBody.tool_choice !== undefined && sanitizedToolChoice === null
  ) {
    // Stable code for a malformed free-tier request.
    return errorResponse(
      req,
      "Unsupported tool_choice in free tier request",
      400,
      "free_tier_bad_request",
      "tool_choice_invalid",
    );
  }

  const sanitizedPlugins = validatePlugins(requestBody.plugins);
  if (requestBody.plugins !== undefined && !sanitizedPlugins) {
    // Stable code for a malformed free-tier request.
    return errorResponse(
      req,
      "Unsupported plugins in free tier request",
      400,
      "free_tier_bad_request",
      "plugins_invalid",
    );
  }

  const sanitizedWebSearchOptions = validateWebSearchOptions(
    requestBody.web_search_options,
  );
  if (
    requestBody.web_search_options !== undefined &&
    !sanitizedWebSearchOptions
  ) {
    // Stable code for a malformed free-tier request.
    return errorResponse(
      req,
      "Unsupported web_search_options in free tier request",
      400,
      "free_tier_bad_request",
      "web_search_options_invalid",
    );
  }

  const sanitizedProvider = buildOpenRouterProviderPreferences(
    requestBody.provider,
    PRICE_LIMIT_PROMPT_PER_M,
    PRICE_LIMIT_COMPLETION_PER_M,
  );
  if (sanitizedProvider === null) {
    return errorResponse(
      req,
      "Unsupported provider preferences in free tier request",
      400,
      "free_tier_bad_request",
      "provider_preferences_invalid",
    );
  }

  // Build request with only the free-tier-compatible OpenRouter fields.
  const openRouterRequest: Record<string, unknown> = {
    model: modelId,
    messages: guardedMessages,
    max_tokens: getBoundedNumber(
      requestBody.max_tokens,
      MAX_OUTPUT_TOKENS,
      1,
      MAX_OUTPUT_TOKENS,
    ),
    stream: true,
    usage: { include: true },
  };

  if (sanitizedTools?.length) openRouterRequest.tools = sanitizedTools;
  if (sanitizedToolChoice !== undefined) {
    openRouterRequest.tool_choice = sanitizedToolChoice;
  }
  if (sanitizedPlugins) openRouterRequest.plugins = sanitizedPlugins;
  if (sanitizedWebSearchOptions) {
    openRouterRequest.web_search_options = sanitizedWebSearchOptions;
  }
  openRouterRequest.provider = sanitizedProvider;

  if (
    !isWithinAggregateInputBudget(
      openRouterRequest,
      MAX_INPUT_CHARS,
      MAX_SYSTEM_INPUT_CHARS,
    )
  ) {
    return errorResponse(
      req,
      "Chat input exceeds the free tier limit",
      400,
      "free_tier_bad_request",
      "input_limit",
    );
  }

  // Validate model is in allowed list
  const unavailableReason = await modelUnavailableReason(modelId);
  if (unavailableReason !== null) {
    // Stable code for a model outside the accepted request shape.
    return errorResponse(
      req,
      "Model not available in free tier",
      403,
      "free_tier_bad_request",
      "model_unavailable",
      unavailableReason,
    );
  }

  let reservationResult: {
    reservation: AtomicUsageReservation | null;
    code: string;
  };
  try {
    reservationResult = await reserveAtomicUsage(
      supabase,
      deviceId,
      clientHash,
      requestKind,
    );
  } catch {
    return freeTierUnavailableResponse(req);
  }
  const reservation = reservationResult.reservation;
  if (!reservation) {
    if (reservationResult.code === "naming_limit") {
      return errorResponse(
        req,
        "Free tier naming limit reached",
        429,
        "free_tier_naming_limit",
        "naming_limit",
      );
    }
    if (reservationResult.code === "device_busy") {
      return errorResponse(
        req,
        "Free tier busy",
        429,
        "free_tier_busy",
        "device_busy",
      );
    }
    if (reservationResult.code === "device_limit") {
      return errorResponse(
        req,
        "Free tier exhausted",
        402,
        "free_tier_exhausted",
      );
    }
    if (reservationResult.code === "client_limit") {
      return errorResponse(
        req,
        "Free tier temporarily unavailable for this client",
        429,
        "free_tier_client_limit",
        "client_limit",
      );
    }
    return freeTierUnavailableResponse(
      req,
      reservationResult.code === "global_limit" ? "global_limit" : undefined,
    );
  }

  // Forward to OpenRouter
  let openRouterResponse: globalThis.Response;
  let upstreamRequestState: UpstreamRequestState = "never_dispatched";
  try {
    req.signal.throwIfAborted();
    await markDispatchStarted(
      accountingRpcClient(supabase),
      reservation.requestId,
    );
    req.signal.throwIfAborted();
    upstreamRequestState = "dispatched";
    // Only the wait for response headers is bounded here: the body is an SSE
    // stream whose legitimate length is governed by the idle timeout below.
    openRouterResponse = await fetchWithHeaderTimeout(
      fetch,
      "https://openrouter.ai/api/v1/chat/completions",
      {
        method: "POST",
        headers: {
          Authorization: `Bearer ${OPENROUTER_FREE_TIER_KEY}`,
          "Content-Type": "application/json",
          "HTTP-Referer": "https://unboundchat.net",
          "X-Title": "UnboundChat Free Tier",
        },
        body: JSON.stringify(openRouterRequest),
      },
      UPSTREAM_HEADER_TIMEOUT_MS,
      req.signal,
    );
    metadata.upstreamStatus = openRouterResponse.status;
  } catch (err) {
    if (req.signal.aborted) {
      console.error(JSON.stringify({
        event: "proxy.upstream.cancelled",
        error_code: "free_tier_client_cancelled",
        errorType: err instanceof Error ? "Error" : "non_error",
        request_id: reservation.requestId,
      }));
    } else {
      logError("free-tier: OpenRouter request failed", err);
    }
    try {
      await settleAtomicUsage(
        supabase,
        reservation.requestId,
        shouldConsumeQuota(upstreamRequestState),
        null,
      );
    } catch (settlementError) {
      logError(
        "free-tier: settlement permanently failed after retries, reservation left pending",
        settlementError,
        { request_id: reservation.requestId, device_id: deviceId },
      );
    }
    return errorResponse(
      req,
      "Failed to connect to AI service",
      502,
      undefined,
      !req.signal.aborted && err instanceof DOMException &&
        (err.name === "TimeoutError" || err.name === "AbortError")
        ? "upstream_timeout"
        : "upstream_failed",
    );
  }

  if (!openRouterResponse.ok) {
    if (openRouterResponse.status === 404) evictUnavailableModel(modelId);
    // Releases the upstream body; only a 403 body is read, for the marker.
    const moderationRefusal = await isUpstreamModerationRefusal(
      openRouterResponse,
    );
    if (
      openRouterResponse.status !== 429 &&
      openRouterResponse.status !== 404 && !moderationRefusal
    ) {
      console.error("free-tier: OpenRouter error", {
        status: openRouterResponse.status,
      });
    }
    try {
      // Upstream replied with an error status, so no generation began and
      // nothing is billable. Refunding here cannot externalize cost, and it
      // keeps a provider incident from burning through user quota. Only
      // paths where generation may have started (dispatch failures after
      // send, missing/errored streams, cancellation) consume quota.
      await settleAtomicUsage(supabase, reservation.requestId, false, null);
    } catch (settlementError) {
      logError(
        "free-tier: settlement permanently failed after retries, reservation left pending",
        settlementError,
        { request_id: reservation.requestId, device_id: deviceId },
      );
    }
    if (openRouterResponse.status === 429) {
      const retryAfter = openRouterResponse.headers.get("Retry-After");
      return errorResponse(
        req,
        "AI service rate limit exceeded",
        429,
        "rate_limit",
        "upstream_rate_limited",
        "status_429",
        retryAfter === null ? {} : {
          "Retry-After": retryAfter,
          "Access-Control-Expose-Headers": "Retry-After",
        },
      );
    }
    if (openRouterResponse.status === 404) {
      return errorResponse(
        req,
        "Model not available in free tier",
        403,
        "free_tier_bad_request",
        "model_unavailable",
        "upstream_not_found",
      );
    }
    if (moderationRefusal) {
      return errorResponse(
        req,
        "Request declined by moderation",
        400,
        "content_policy_violation",
        "upstream_forbidden",
        "status_403",
      );
    }
    if ([401, 402, 403].includes(openRouterResponse.status)) {
      return errorResponse(
        req,
        "Free tier temporarily unavailable",
        503,
        "free_tier_unavailable",
        "upstream_http_error",
        `status_${openRouterResponse.status}`,
      );
    }
    return errorResponse(
      req,
      "AI service error",
      openRouterResponse.status,
      openRouterResponse.status === 400 ? "free_tier_bad_request" : undefined,
      openRouterResponse.status === 400
        ? "upstream_invalid_request"
        : "upstream_http_error",
      `status_${openRouterResponse.status}`,
    );
  }

  if (!openRouterResponse.body) {
    try {
      await settleAtomicUsage(
        supabase,
        reservation.requestId,
        shouldConsumeQuota(upstreamRequestState),
        null,
      );
    } catch (settlementError) {
      logError(
        "free-tier: settlement permanently failed after retries, reservation left pending",
        settlementError,
        { request_id: reservation.requestId, device_id: deviceId },
      );
    }
    return errorResponse(req, "AI service error", 502);
  }

  // Stream SSE through to client, intercepting usage data
  let observedUsage: ObservedOpenRouterUsage = {
    promptTokens: 0,
    completionTokens: 0,
    costUsd: null,
  };
  let streamBuffer = "";

  const transformStream = new TransformStream({
    transform(chunk, controller) {
      // Pass through to client
      controller.enqueue(chunk);

      // Decode and scan for usage data
      const text = new TextDecoder().decode(chunk);
      streamBuffer += text;

      // Look for usage in SSE data lines
      const lines = streamBuffer.split("\n");
      // Keep last potentially incomplete line
      streamBuffer = lines.pop() ?? "";

      for (const line of lines) {
        if (!line.startsWith("data: ")) continue;
        const data = line.substring(6).trim();
        if (data === "[DONE]") continue;

        try {
          observedUsage = observeOpenRouterUsage(
            JSON.parse(data),
            observedUsage,
          );
        } catch {
          // Ignore parse errors in stream scanning
        }
      }
    },
    flush() {
      // Process any remaining buffer
      if (streamBuffer.startsWith("data: ")) {
        const data = streamBuffer.substring(6).trim();
        if (data !== "[DONE]") {
          try {
            observedUsage = observeOpenRouterUsage(
              JSON.parse(data),
              observedUsage,
            );
          } catch {
            // Ignore
          }
        }
      }
    },
  });

  // Pipe OpenRouter stream through our transform. A stalled upstream body
  // errors the stream like any other mid-stream failure, so it settles through
  // the same path exactly once instead of pinning the isolate.
  const responseStream = withIdleTimeout(
    openRouterResponse.body.pipeThrough(transformStream),
    UPSTREAM_STREAM_IDLE_TIMEOUT_MS,
    () =>
      console.error("free-tier: upstream stream idle timeout", {
        request_id: reservation.requestId,
      }),
  );

  let usageFinalizationInFlight: Promise<void> | null = null;
  const updateUsageAfterStream = (
    reason: "complete" | "cancel",
  ): Promise<void> => {
    if (usageFinalizationInFlight) return usageFinalizationInFlight;
    // EOF, stream failure and cancellation all own the same handled promise.
    // Register before closing the response so isolate retirement cannot lose it.
    usageFinalizationInFlight = (async () => {
      try {
        await settleAtomicUsage(
          supabase,
          reservation.requestId,
          true,
          observedUsage.costUsd,
        );
        console.log("free-tier: usage updated", {
          messages_used: reservation.messagesUsed,
          messages_limit: MESSAGE_LIMIT,
          cost_delta_usd: observedUsage.costUsd,
          cost_limit_usd: COST_LIMIT_USD,
          prompt_tokens: observedUsage.promptTokens,
          completion_tokens: observedUsage.completionTokens,
          reason,
          fail_safe_charged: observedUsage.costUsd === null,
        });
      } catch (err) {
        logError(
          "free-tier: settlement permanently failed after retries, reservation left pending",
          err,
          { request_id: reservation.requestId, device_id: deviceId },
        );
      }
    })();
    EdgeRuntime.waitUntil(usageFinalizationInFlight);
    return usageFinalizationInFlight;
  };

  // We need to ensure the usage update happens after the stream completes.
  // Use a ReadableStream wrapper that triggers the update on completion.
  const reader = responseStream.getReader();
  const trackedStream = new ReadableStream({
    async pull(controller) {
      try {
        const { done, value } = await reader.read();
        if (done) {
          const settlement = updateUsageAfterStream("complete");
          controller.close();
          await settlement;
          return;
        }
        controller.enqueue(value);
      } catch (err) {
        await updateUsageAfterStream("complete");
        controller.error(err);
      }
    },
    cancel() {
      // OpenRouter may continue billing after downstream cancellation.
      void updateUsageAfterStream("cancel");
      return reader.cancel();
    },
  });

  return new Response(trackedStream, {
    status: 200,
    headers: {
      "Content-Type": "text/event-stream",
      "Cache-Control": "no-cache",
      Connection: "keep-alive",
      "X-Free-Tier-Remaining": String(Math.max(0, reservation.remaining)),
      ...corsHeaders(req),
    },
  });
}

// Route: GET /models - Filtered Model List

async function handleGetModels(req: Request): Promise<Response> {
  const models = await getFilteredModels();
  return jsonResponse(req, { data: models });
}

// Route: GET /status - Usage Status

async function handleGetStatus(req: Request): Promise<Response> {
  const supabase = createServiceClient();
  const deviceId = await resolveAuthoritativeDeviceId(req, supabase);
  if (!deviceId) {
    // Stable code for a malformed free-tier request.
    return errorResponse(
      req,
      "Missing or invalid X-Device-Id header",
      400,
      "free_tier_bad_request",
      "admission_invalid",
    );
  }

  const clientHash = await getClientHash(
    req,
    FREE_TIER_CLIENT_HASH_SECRET,
  );
  let status;
  try {
    status = await Promise.all([
      getUsage(supabase, deviceId),
      getClientWindowUsage(supabase, clientHash),
      FREE_TIER_DISABLED
        ? Promise.resolve(false)
        : isGlobalAvailable(supabase, getUtcUsageDay()),
    ]);
  } catch (error) {
    console.error(JSON.stringify({
      event: "proxy.status.failed",
      error_code: "free_tier_usage_unavailable",
      errorType: error instanceof Error ? "Error" : "non_error",
    }));
    return freeTierUnavailableResponse(req);
  }
  const [usage, clientWindow, globalAvailable] = status;
  // is_exhausted is the device's own lifetime quota only. A device that is
  // exhausted keeps that reason, because it never resets; otherwise a full
  // address window (same comparison as client_limit in
  // reserve_free_tier_request) is reported as network_limited.
  const deviceExhausted = usage !== null &&
    (usage.is_exhausted ||
      Number(usage.total_cost_usd) + Number(usage.reserved_cost_usd ?? 0) >=
        COST_LIMIT_USD);
  const networkLimited = !deviceExhausted &&
    (clientWindow.messages_used >= CLIENT_MESSAGE_LIMIT ||
      clientWindow.cost_usd >= CLIENT_COST_LIMIT_USD);

  return jsonResponse(req, {
    messages_used: usage?.messages_used ?? 0,
    messages_limit: MESSAGE_LIMIT,
    cost_usd: Number(usage?.total_cost_usd ?? 0),
    cost_limit: COST_LIMIT_USD,
    is_exhausted: deviceExhausted,
    network_limited: networkLimited,
    available: globalAvailable,
    resets_at: null,
  });
}

// Router

async function handleRequestUntracked(
  req: Request,
  metadata: ProxyResponseMetadata,
): Promise<Response> {
  // Handle CORS preflight
  if (req.method === "OPTIONS") {
    return new Response("ok", { headers: corsHeaders(req) });
  }

  const url = new URL(req.url);
  const path =
    url.pathname.replace(/\/free-tier-proxy\/?/, "/").replace(/\/$/, "") || "/";

  try {
    if (!isAuthorized(req)) {
      return errorResponse(req, "Unauthorized", 401);
    }

    if (
      req.method === "POST" && path === "/admission"
    ) {
      return await handleIssueAdmission(req);
    }

    if (
      req.method === "POST" &&
      (path === "/" || path === "" || path === "/chat/completions")
    ) {
      return await handleChatCompletion(req, metadata);
    }

    if (
      req.method === "GET" && (path === "/models" || path === "/models/user")
    ) {
      return await handleGetModels(req);
    }

    if (req.method === "GET" && path === "/status") {
      return await handleGetStatus(req);
    }

    return errorResponse(req, "Not found", 404);
  } catch (err) {
    logError("free-tier: unhandled error", err);
    return errorResponse(req, "Internal server error", 500);
  }
}

declare const EdgeRuntime: { waitUntil(task: Promise<unknown>): void };

export async function handleRequest(req: Request): Promise<Response> {
  const metadata: ProxyResponseMetadata = {};
  const response = await handleRequestUntracked(req, metadata);
  if (req.method === "OPTIONS") return response;
  return await trackProxyResponse(
    proxyOperation(req),
    response,
    async (counter, signal) => {
      const { error } = await createServiceClient()
        .rpc("record_failure_proxy_outcome", counter).abortSignal(signal);
      if (error) throw error;
    },
    (task) => EdgeRuntime.waitUntil(task),
    metadata,
  );
}

Deno.serve(handleRequest);
