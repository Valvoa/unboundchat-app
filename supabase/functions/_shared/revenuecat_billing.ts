// SPDX-License-Identifier: MIT
export const PRO_ENTITLEMENT_ID = "UnboundChat Pro";
export const PRO_ANDROID_SUBSCRIPTION_ID = "pro_subscription";
export const PRO_ANDROID_MONTHLY_PLAN_ID = "monthly-plan";
export const PRO_ANDROID_YEARLY_PLAN_ID = "yearly-plan";
export const PRO_ANDROID_MONTHLY_PRODUCT_ID =
  `${PRO_ANDROID_SUBSCRIPTION_ID}:${PRO_ANDROID_MONTHLY_PLAN_ID}` as const;
export const PRO_ANDROID_YEARLY_PRODUCT_ID =
  `${PRO_ANDROID_SUBSCRIPTION_ID}:${PRO_ANDROID_YEARLY_PLAN_ID}` as const;
export const PRO_WEB_YEARLY_PRODUCT_ID = "pro_yearly_web";

export type ProProductId =
  | typeof PRO_ANDROID_MONTHLY_PRODUCT_ID
  | typeof PRO_ANDROID_YEARLY_PRODUCT_ID
  | typeof PRO_WEB_YEARLY_PRODUCT_ID;

const PRO_PRODUCT_PLANS: Record<
  ProProductId,
  "pro_monthly" | "pro_yearly"
> = {
  [PRO_ANDROID_MONTHLY_PRODUCT_ID]: "pro_monthly",
  [PRO_ANDROID_YEARLY_PRODUCT_ID]: "pro_yearly",
  [PRO_WEB_YEARLY_PRODUCT_ID]: "pro_yearly",
};

const PRO_PRODUCT_STORES: Record<ProProductId, "play_store" | "rc_billing"> = {
  [PRO_ANDROID_MONTHLY_PRODUCT_ID]: "play_store",
  [PRO_ANDROID_YEARLY_PRODUCT_ID]: "play_store",
  [PRO_WEB_YEARLY_PRODUCT_ID]: "rc_billing",
};

const UUID_REGEX =
  /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

export type SubscriptionPlanStatus =
  | "none"
  | "active"
  | "cancelled"
  | "expired"
  | "grace_period";

interface RevenueCatSubscriptionSnapshotBase {
  user_id: string;
  revenuecat_app_user_id: string;
  subscription_started_at: string | null;
  original_purchase_platform: string | null;
  current_store: string | null;
  billing_source: "revenuecat";
  billing_verified_at: string;
  revenuecat_environment: "production";
  revenuecat_observed_at_ms: number;
  updated_at: string;
}

interface RevenueCatProSnapshot extends RevenueCatSubscriptionSnapshotBase {
  plan_id: "pro_monthly" | "pro_yearly";
  is_pro: true;
  status: "active" | "cancelled" | "grace_period";
  subscription_expires_at: string;
  auto_renew_enabled: boolean;
  revenuecat_product_id: ProProductId;
  revenuecat_entitlement_id: typeof PRO_ENTITLEMENT_ID;
}

interface RevenueCatFreeSnapshot extends RevenueCatSubscriptionSnapshotBase {
  plan_id: "free";
  is_pro: false;
  status: "none" | "expired";
  subscription_expires_at: string | null;
  auto_renew_enabled: false;
  revenuecat_product_id: ProProductId | null;
  revenuecat_entitlement_id: typeof PRO_ENTITLEMENT_ID | null;
}

export type RevenueCatSubscriptionSnapshot =
  | RevenueCatProSnapshot
  | RevenueCatFreeSnapshot;

export type RevenueCatSnapshotWriteOutcome =
  | "applied"
  | "duplicate"
  | "stale"
  | "account_retired";

export interface RevenueCatTransferAccounts {
  sourceUserIds: readonly string[];
  destinationUserIds: readonly string[];
}

export interface AcceptedWebhookEvent {
  eventId: string;
  eventTimestampMs: number;
  eventType: string;
  appId: string;
  userId: string;
  affectedUserIds: readonly string[];
  transferAccounts: RevenueCatTransferAccounts | null;
}

export interface RevenueCatCustomerInfoFetchOptions {
  fetcher?: typeof fetch;
  now?: () => Date;
  onRequestFailure?: (status: number) => void;
  /** Whole-request bound (connect, headers and body). */
  timeoutMs?: number;
}

/**
 * What a webhook event looked like, with every identifier removed. Logged for
 * ignored and processed events so a rejected event can be counted and explained
 * from the function logs alone: the event table only ever holds accepted rows.
 */
export interface RevenueCatWebhookEventShape {
  event_type: string;
  environment: "PRODUCTION" | "SANDBOX" | "absent" | "other";
  store: string;
  app_user_id: RevenueCatIdShape;
  transferred_from: RevenueCatIdShapeCounts;
  transferred_to: RevenueCatIdShapeCounts;
}

export type RevenueCatIdShape = "uuid" | "anonymous" | "other" | "absent";

export interface RevenueCatIdShapeCounts {
  uuid: number;
  anonymous: number;
  other: number;
}

export type WebhookEventValidation =
  | { accepted: true; event: AcceptedWebhookEvent }
  | { accepted: false; reason: string };

export function isProProductId(
  productId: string | null,
): productId is ProProductId {
  return productId != null && Object.hasOwn(PRO_PRODUCT_PLANS, productId);
}

export function canonicalProProductId(
  productId: string | null,
  productPlanId: string | null = null,
): ProProductId | null {
  if (productId === PRO_ANDROID_SUBSCRIPTION_ID) {
    if (productPlanId === PRO_ANDROID_MONTHLY_PLAN_ID) {
      return PRO_ANDROID_MONTHLY_PRODUCT_ID;
    }
    if (productPlanId === PRO_ANDROID_YEARLY_PLAN_ID) {
      return PRO_ANDROID_YEARLY_PRODUCT_ID;
    }
    return null;
  }
  if (isProProductId(productId)) {
    if (productId === PRO_WEB_YEARLY_PRODUCT_ID) {
      return productPlanId == null ? productId : null;
    }
    const expectedPlan = productId === PRO_ANDROID_MONTHLY_PRODUCT_ID
      ? PRO_ANDROID_MONTHLY_PLAN_ID
      : PRO_ANDROID_YEARLY_PLAN_ID;
    return productPlanId == null || productPlanId === expectedPlan
      ? productId
      : null;
  }
  return null;
}

export function proPlanForProductId(
  productId: string | null,
): "pro_monthly" | "pro_yearly" | null {
  return isProProductId(productId) ? PRO_PRODUCT_PLANS[productId] : null;
}

export function isProProductForStore(
  productId: string | null,
  store: string | null,
): productId is ProProductId {
  return isProProductId(productId) &&
    PRO_PRODUCT_STORES[productId] === store?.toLowerCase();
}

export function isRevenueCatSnapshotWriteOutcome(
  value: unknown,
): value is RevenueCatSnapshotWriteOutcome {
  return value === "applied" || value === "duplicate" || value === "stale" ||
    value === "account_retired";
}

const SHAPE_TOKEN_REGEX = /^[A-Z][A-Z0-9_]{0,39}$/;
const REVENUECAT_ANONYMOUS_ID_PREFIX = "$RCAnonymousID:";

function idShape(value: string | null): RevenueCatIdShape {
  if (value == null) return "absent";
  if (UUID_REGEX.test(value)) return "uuid";
  return value.startsWith(REVENUECAT_ANONYMOUS_ID_PREFIX)
    ? "anonymous"
    : "other";
}

function idShapeCounts(values: readonly string[]): RevenueCatIdShapeCounts {
  const counts: RevenueCatIdShapeCounts = { uuid: 0, anonymous: 0, other: 0 };
  for (const value of values) {
    const shape = idShape(value);
    if (shape !== "absent") counts[shape]++;
  }
  return counts;
}

/**
 * Summarises a webhook payload without carrying any identifier, product,
 * price or country out of it. Free-form values collapse to "other" unless
 * they are short upper-case tokens, so nothing user-supplied reaches a log.
 */
export function describeRevenueCatWebhookEventShape(
  payload: unknown,
): RevenueCatWebhookEventShape {
  const event = isRecord(payload) && isRecord(payload.event)
    ? payload.event
    : {};
  const token = (value: string | null, missing: string) =>
    value == null ? missing : SHAPE_TOKEN_REGEX.test(value) ? value : "other";
  const environment = getString(event, "environment");
  return {
    event_type: token(getString(event, "type"), "absent"),
    environment: environment == null
      ? "absent"
      : environment === "PRODUCTION" || environment === "SANDBOX"
      ? environment
      : "other",
    store: token(getString(event, "store"), "absent"),
    app_user_id: idShape(getString(event, "app_user_id")),
    transferred_from: idShapeCounts(getStringArray(event, "transferred_from")),
    transferred_to: idShapeCounts(getStringArray(event, "transferred_to")),
  };
}

export function validateRevenueCatWebhookEvent(
  payload: unknown,
  allowedAppIds: ReadonlySet<string>,
): WebhookEventValidation {
  if (!isRecord(payload) || !isRecord(payload.event)) {
    return rejected("invalid_payload");
  }

  const event = payload.event;
  const eventId = getString(event, "id");
  const eventType = getString(event, "type");
  const appId = getString(event, "app_id");
  const eventTimestampMs = getSafeInteger(event, "event_timestamp_ms");

  if (
    !eventId ||
    eventId.length > 200 ||
    !eventType ||
    eventType.length > 100 ||
    !appId ||
    appId.length > 200
  ) {
    return rejected("missing_event_metadata");
  }
  if (eventTimestampMs == null || eventTimestampMs <= 0) {
    return rejected("invalid_event_timestamp");
  }
  if (!allowedAppIds.has(appId)) return rejected("unexpected_app");
  const environment = getString(event, "environment");
  if (environment != null && environment !== "PRODUCTION") {
    return rejected("non_production_event");
  }
  // TRANSFER carries a reduced field set without `environment`. Entitlement
  // still comes from the authoritative Customer Info refresh, which drops
  // sandbox subscriptions, so an absent value cannot grant sandbox access.
  if (environment == null && eventType !== "TRANSFER") {
    return rejected("non_production_event");
  }

  let userId: string | null;
  let affectedUserIds: string[];
  let transferAccounts: RevenueCatTransferAccounts | null;
  if (eventType === "TRANSFER") {
    const uniqueSources = [
      ...new Set(
        getStringArray(event, "transferred_from").filter((value) =>
          UUID_REGEX.test(value)
        ),
      ),
    ];
    const uniqueDestinations = [
      ...new Set(
        getStringArray(event, "transferred_to").filter((value) =>
          UUID_REGEX.test(value)
        ),
      ),
    ];
    // Clear former owners first so a partial failure cannot leave both sides
    // with cached access while the webhook waits for its retry.
    affectedUserIds = [
      ...new Set([
        ...uniqueSources,
        ...uniqueDestinations,
      ]),
    ];
    // Anonymous RevenueCat customers are not app accounts, so a transfer
    // between two of them has nothing to reconcile here.
    if (affectedUserIds.length === 0) {
      return rejected("transfer_without_app_accounts");
    }
    userId = uniqueDestinations[0] ?? uniqueSources[0];
    transferAccounts = {
      sourceUserIds: uniqueSources,
      destinationUserIds: uniqueDestinations,
    };
  } else {
    userId = getString(event, "app_user_id");
    if (!userId || !UUID_REGEX.test(userId)) {
      return rejected("invalid_app_user_id");
    }
    if (
      !isProProductForStore(
        getString(event, "product_id"),
        getString(event, "store"),
      )
    ) {
      return rejected("unexpected_product");
    }
    const entitlementIds = new Set(getStringArray(event, "entitlement_ids"));
    const singularEntitlement = getString(event, "entitlement_id");
    if (singularEntitlement) entitlementIds.add(singularEntitlement);
    if (!entitlementIds.has(PRO_ENTITLEMENT_ID)) {
      return rejected("missing_pro_entitlement");
    }
    affectedUserIds = [userId];
    transferAccounts = null;
  }

  return {
    accepted: true,
    event: {
      eventId,
      eventTimestampMs,
      eventType,
      appId,
      userId,
      affectedUserIds,
      transferAccounts,
    },
  };
}

/** Whole-request bound for RevenueCat REST calls, matching delete-user. */
export const REVENUECAT_REQUEST_TIMEOUT_MS = 15_000;

export async function fetchRevenueCatCustomerInfo(
  userId: string,
  apiKey: string,
  options: RevenueCatCustomerInfoFetchOptions = {},
): Promise<unknown> {
  const controller = new AbortController();
  const timer = setTimeout(
    () =>
      controller.abort(
        new DOMException("RevenueCat request timed out", "TimeoutError"),
      ),
    options.timeoutMs ?? REVENUECAT_REQUEST_TIMEOUT_MS,
  );
  try {
    const response = await (options.fetcher ?? fetch)(
      `https://api.revenuecat.com/v1/subscribers/${encodeURIComponent(userId)}`,
      {
        headers: {
          "Authorization": `Bearer ${apiKey}`,
          "Content-Type": "application/json",
        },
        signal: controller.signal,
      },
    );
    if (response.status === 404) {
      const now = (options.now ?? (() => new Date()))();
      return {
        request_date: now.toISOString(),
        request_date_ms: now.getTime(),
        subscriber: {
          original_app_user_id: userId,
          entitlements: {},
          subscriptions: {},
        },
      };
    }
    if (!response.ok) {
      options.onRequestFailure?.(response.status);
      throw new Error("revenuecat_request_failed");
    }
    return await response.json();
  } finally {
    clearTimeout(timer);
  }
}

export async function revenueCatWebhookEventIdForUser(
  eventId: string,
  userId: string,
): Promise<string> {
  const digest = new Uint8Array(
    await crypto.subtle.digest(
      "SHA-256",
      new TextEncoder().encode(eventId),
    ),
  );
  const hexDigest = [...digest]
    .map((byte) => byte.toString(16).padStart(2, "0"))
    .join("");
  return `account:${userId}:${hexDigest}`;
}

export function parseRevenueCatCustomerInfo(
  userId: string,
  payload: unknown,
  now = new Date(),
): RevenueCatSubscriptionSnapshot {
  if (!isRecord(payload) || !isRecord(payload.subscriber)) {
    throw new Error("Invalid RevenueCat Customer Info response");
  }
  const root = payload;
  const subscriber = payload.subscriber;
  const observedAtMs = parseObservedAtMs(root);
  const originalAppUserId = getString(subscriber, "original_app_user_id");
  if (
    observedAtMs == null ||
    originalAppUserId == null ||
    !isRecord(subscriber.entitlements) ||
    !isRecord(subscriber.subscriptions)
  ) {
    throw new Error("Incomplete RevenueCat Customer Info response");
  }
  const observedAt = new Date(observedAtMs).toISOString();
  const free = (
    status: "none" | "expired" = "none",
    expiresAt: Date | null = null,
    productId: ProProductId | null = null,
    store: string | null = null,
  ): RevenueCatFreeSnapshot => ({
    user_id: userId,
    revenuecat_app_user_id: originalAppUserId,
    plan_id: "free",
    is_pro: false,
    status,
    subscription_started_at: null,
    subscription_expires_at: expiresAt?.toISOString() ?? null,
    auto_renew_enabled: false,
    original_purchase_platform: store,
    current_store: store,
    billing_source: "revenuecat",
    billing_verified_at: observedAt,
    revenuecat_product_id: productId,
    revenuecat_entitlement_id: productId == null ? null : PRO_ENTITLEMENT_ID,
    revenuecat_environment: "production",
    revenuecat_observed_at_ms: observedAtMs,
    updated_at: observedAt,
  });

  const entitlements = subscriber.entitlements;
  const entitlementValue = entitlements[PRO_ENTITLEMENT_ID];
  const proEntitlement = isRecord(entitlementValue) ? entitlementValue : null;
  const rawProductId = proEntitlement == null
    ? null
    : getString(proEntitlement, "product_identifier");
  const entitlementPlanId = proEntitlement == null
    ? null
    : getString(proEntitlement, "product_plan_identifier");
  const productId = canonicalProProductId(rawProductId, entitlementPlanId);
  if (productId == null || rawProductId == null) return free();

  const subscriptions = subscriber.subscriptions;
  const subscriptionValue = subscriptions[rawProductId];
  const subscription = isRecord(subscriptionValue) ? subscriptionValue : null;
  if (subscription == null || subscription.is_sandbox !== false) return free();
  if (getString(subscription, "refunded_at") != null) return free();

  const subscriptionProductId = canonicalProProductId(
    rawProductId,
    getString(subscription, "product_plan_identifier"),
  );
  if (subscriptionProductId !== productId) return free();

  const store = getString(subscription, "store")?.toLowerCase() ?? null;
  if (!isProProductForStore(productId, store)) return free();
  const expiresAt = parseDate(getString(subscription, "expires_date"));
  if (expiresAt == null) return free();

  const graceExpiresAt = parseDate(
    getString(subscription, "grace_period_expires_date"),
  );
  const accessExpiresAt = graceExpiresAt != null && graceExpiresAt > expiresAt
    ? graceExpiresAt
    : expiresAt;
  if (accessExpiresAt <= now) {
    return free("expired", accessExpiresAt, productId, store);
  }

  const billingIssue =
    getString(subscription, "billing_issues_detected_at") != null;
  const unsubscribeDetected =
    getString(subscription, "unsubscribe_detected_at") != null;
  const status: SubscriptionPlanStatus = billingIssue
    ? "grace_period"
    : unsubscribeDetected
    ? "cancelled"
    : "active";
  const planId = proPlanForProductId(productId);
  if (planId == null) return free();

  return {
    user_id: userId,
    revenuecat_app_user_id: originalAppUserId,
    plan_id: planId,
    is_pro: true,
    status,
    subscription_started_at:
      getIsoDate(subscription, "original_purchase_date") ??
        getIsoDate(subscription, "purchase_date"),
    subscription_expires_at: accessExpiresAt.toISOString(),
    auto_renew_enabled: !unsubscribeDetected,
    original_purchase_platform: store,
    current_store: store,
    billing_source: "revenuecat",
    billing_verified_at: observedAt,
    revenuecat_product_id: productId,
    revenuecat_entitlement_id: PRO_ENTITLEMENT_ID,
    revenuecat_environment: "production",
    revenuecat_observed_at_ms: observedAtMs,
    updated_at: observedAt,
  };
}

export async function verifyRevenueCatWebhookSignature(
  rawBody: Uint8Array,
  signatureHeader: string | null,
  secret: string,
  nowMs = Date.now(),
  toleranceMs = 5 * 60 * 1000,
): Promise<boolean> {
  if (!signatureHeader || !secret || toleranceMs < 0) return false;

  const parts = new Map<string, string>();
  for (const rawPart of signatureHeader.split(",")) {
    const separator = rawPart.indexOf("=");
    if (separator <= 0) continue;
    parts.set(
      rawPart.slice(0, separator).trim(),
      rawPart.slice(separator + 1).trim(),
    );
  }

  const timestamp = parts.get("t");
  const signature = parts.get("v1");
  if (!timestamp || !/^\d+$/.test(timestamp) || !signature) return false;
  const timestampMs = Number(timestamp) * 1000;
  if (!Number.isSafeInteger(timestampMs)) return false;
  if (Math.abs(nowMs - timestampMs) > toleranceMs) return false;

  const expected = decodeHex(signature);
  if (expected == null || expected.length !== 32) return false;

  const prefix = new TextEncoder().encode(`${timestamp}.`);
  const signedPayload = new Uint8Array(prefix.length + rawBody.length);
  signedPayload.set(prefix);
  signedPayload.set(rawBody, prefix.length);
  const key = await crypto.subtle.importKey(
    "raw",
    new TextEncoder().encode(secret),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"],
  );
  const computed = new Uint8Array(
    await crypto.subtle.sign("HMAC", key, signedPayload),
  );

  let difference = 0;
  for (let index = 0; index < computed.length; index++) {
    difference |= computed[index] ^ expected[index];
  }
  return difference === 0;
}

function rejected(reason: string): WebhookEventValidation {
  return { accepted: false, reason };
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

function getString(
  record: Record<string, unknown>,
  key: string,
): string | null {
  const value = record[key];
  return typeof value === "string" && value.trim() ? value.trim() : null;
}

function getStringArray(
  record: Record<string, unknown>,
  key: string,
): string[] {
  const value = record[key];
  return Array.isArray(value)
    ? value.filter((entry): entry is string => typeof entry === "string")
    : [];
}

function getSafeInteger(
  record: Record<string, unknown>,
  key: string,
): number | null {
  const value = record[key];
  return typeof value === "number" && Number.isSafeInteger(value)
    ? value
    : null;
}

function parseDate(value: string | null): Date | null {
  if (!value) return null;
  const parsed = new Date(value);
  return Number.isNaN(parsed.getTime()) ? null : parsed;
}

function getIsoDate(
  record: Record<string, unknown>,
  key: string,
): string | null {
  return parseDate(getString(record, key))?.toISOString() ?? null;
}

function parseObservedAtMs(
  payload: Record<string, unknown>,
): number | null {
  const requestDateMs = getSafeInteger(payload, "request_date_ms");
  if (requestDateMs != null && requestDateMs > 0) return requestDateMs;
  return parseDate(getString(payload, "request_date"))?.getTime() ?? null;
}

function decodeHex(value: string): Uint8Array | null {
  if (value.length % 2 !== 0 || !/^[0-9a-f]+$/i.test(value)) return null;
  const result = new Uint8Array(value.length / 2);
  for (let index = 0; index < result.length; index++) {
    result[index] = Number.parseInt(value.slice(index * 2, index * 2 + 2), 16);
  }
  return result;
}
