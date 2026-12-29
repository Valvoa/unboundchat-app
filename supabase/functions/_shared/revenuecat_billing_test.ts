// SPDX-License-Identifier: MIT
import {
  canonicalProProductId,
  describeRevenueCatWebhookEventShape,
  fetchRevenueCatCustomerInfo,
  isProProductForStore,
  isRevenueCatSnapshotWriteOutcome,
  parseRevenueCatCustomerInfo,
  PRO_ANDROID_MONTHLY_PLAN_ID,
  PRO_ANDROID_MONTHLY_PRODUCT_ID,
  PRO_ANDROID_SUBSCRIPTION_ID,
  PRO_ANDROID_YEARLY_PLAN_ID,
  PRO_ANDROID_YEARLY_PRODUCT_ID,
  PRO_ENTITLEMENT_ID,
  PRO_WEB_YEARLY_PRODUCT_ID,
  proPlanForProductId,
  revenueCatWebhookEventIdForUser,
  validateRevenueCatWebhookEvent,
  verifyRevenueCatWebhookSignature,
} from "./revenuecat_billing.ts";

const NOW = new Date("2026-07-19T12:00:00.000Z");
const USER_ID = "11111111-1111-4111-8111-111111111111";
const SOURCE_USER_ID = "22222222-2222-4222-8222-222222222222";
const DESTINATION_ALIAS_ID = "33333333-3333-4333-8333-333333333333";
const ANONYMOUS_SOURCE_ID = "$RCAnonymousID:8a1f0c9b2d3e4f5061728394a5b6c7d8";
const ANONYMOUS_DESTINATION_ID =
  "$RCAnonymousID:1b2c3d4e5f60718293a4b5c6d7e8f900";
const APP_ID = "app_test_unboundchat";

interface CustomerInfoFixtureOptions {
  productId?: string;
  productPlanId?: string | null;
  entitlementProduct?: string;
  entitlementPlanId?: string | null;
  includeEntitlement?: boolean;
  sandbox?: boolean;
  store?: string;
  expiresAt?: string | null;
  graceExpiresAt?: string | null;
  billingIssue?: boolean;
}

interface WebhookEventFixtureOptions {
  eventType?: string;
  environment?: string;
  productId?: string;
  entitlementIds?: string[];
  appId?: string;
  store?: string;
}

interface TransferEventFixtureOptions {
  environment?: string | null;
  transferredFrom?: string[];
  transferredTo?: string[];
  appId?: string;
}

Deno.test("live Android product and base plan grant monthly Pro", () => {
  const snapshot = parseRevenueCatCustomerInfo(
    USER_ID,
    customerInfo(),
    NOW,
  );

  assertEquals(snapshot.is_pro, true);
  assertEquals(snapshot.plan_id, "pro_monthly");
  assertEquals(snapshot.status, "active");
  assertEquals(
    snapshot.revenuecat_product_id,
    PRO_ANDROID_MONTHLY_PRODUCT_ID,
  );
  assertEquals(snapshot.revenuecat_entitlement_id, PRO_ENTITLEMENT_ID);
  assertEquals(snapshot.revenuecat_environment, "production");
});

Deno.test("live product catalog maps only exact product and plan pairs", () => {
  assertEquals(
    canonicalProProductId(
      PRO_ANDROID_SUBSCRIPTION_ID,
      PRO_ANDROID_MONTHLY_PLAN_ID,
    ),
    PRO_ANDROID_MONTHLY_PRODUCT_ID,
  );
  assertEquals(
    canonicalProProductId(
      PRO_ANDROID_SUBSCRIPTION_ID,
      PRO_ANDROID_YEARLY_PLAN_ID,
    ),
    PRO_ANDROID_YEARLY_PRODUCT_ID,
  );
  assertEquals(
    canonicalProProductId(PRO_WEB_YEARLY_PRODUCT_ID),
    PRO_WEB_YEARLY_PRODUCT_ID,
  );
  assertEquals(
    proPlanForProductId(PRO_ANDROID_MONTHLY_PRODUCT_ID),
    "pro_monthly",
  );
  assertEquals(
    proPlanForProductId(PRO_ANDROID_YEARLY_PRODUCT_ID),
    "pro_yearly",
  );
  assertEquals(proPlanForProductId(PRO_WEB_YEARLY_PRODUCT_ID), "pro_yearly");
  assertEquals(
    canonicalProProductId(PRO_ANDROID_SUBSCRIPTION_ID, null),
    null,
  );
  assertEquals(canonicalProProductId("unboundchat_pro_monthly"), null);
  assertEquals(
    isProProductForStore(PRO_ANDROID_MONTHLY_PRODUCT_ID, "play_store"),
    true,
  );
  assertEquals(
    isProProductForStore(PRO_ANDROID_MONTHLY_PRODUCT_ID, "rc_billing"),
    false,
  );
});

Deno.test("RevenueCat Billing yearly product grants yearly Pro", () => {
  const snapshot = parseRevenueCatCustomerInfo(
    USER_ID,
    customerInfo({
      productId: PRO_WEB_YEARLY_PRODUCT_ID,
      productPlanId: null,
      entitlementProduct: PRO_WEB_YEARLY_PRODUCT_ID,
      entitlementPlanId: null,
      store: "rc_billing",
    }),
    NOW,
  );

  assertEquals(snapshot.is_pro, true);
  assertEquals(snapshot.plan_id, "pro_yearly");
  assertEquals(snapshot.revenuecat_product_id, PRO_WEB_YEARLY_PRODUCT_ID);
});

Deno.test("Tip Jar product cannot grant Pro", () => {
  const tipProduct = "unboundchat_tip_small";
  const snapshot = parseRevenueCatCustomerInfo(
    USER_ID,
    customerInfo({ entitlementProduct: tipProduct, productId: tipProduct }),
    NOW,
  );

  assertEquals(snapshot.is_pro, false);
  assertEquals(snapshot.subscription_expires_at, null);
});

Deno.test("exact product without exact entitlement cannot grant Pro", () => {
  const snapshot = parseRevenueCatCustomerInfo(
    USER_ID,
    customerInfo({ includeEntitlement: false }),
    NOW,
  );

  assertEquals(snapshot.is_pro, false);
  assertEquals(snapshot.revenuecat_product_id, null);
});

Deno.test("sandbox product cannot grant production Pro", () => {
  const snapshot = parseRevenueCatCustomerInfo(
    USER_ID,
    customerInfo({ sandbox: true }),
    NOW,
  );

  assertEquals(snapshot.is_pro, false);
  assertEquals(snapshot.subscription_expires_at, null);
});

Deno.test("mismatched entitlement and subscription base plans fail closed", () => {
  const snapshot = parseRevenueCatCustomerInfo(
    USER_ID,
    customerInfo({
      entitlementPlanId: PRO_ANDROID_YEARLY_PLAN_ID,
      productPlanId: PRO_ANDROID_MONTHLY_PLAN_ID,
    }),
    NOW,
  );

  assertEquals(snapshot.is_pro, false);
  assertEquals(snapshot.revenuecat_product_id, null);
});

Deno.test("expired production Pro retains only its grace anchor", () => {
  const snapshot = parseRevenueCatCustomerInfo(
    USER_ID,
    customerInfo({ expiresAt: "2026-07-10T12:00:00.000Z" }),
    NOW,
  );

  assertEquals(snapshot.is_pro, false);
  assertEquals(snapshot.status, "expired");
  assertEquals(snapshot.subscription_expires_at, "2026-07-10T12:00:00.000Z");
});

Deno.test("RevenueCat billing grace uses the bounded grace expiry", () => {
  const snapshot = parseRevenueCatCustomerInfo(
    USER_ID,
    customerInfo({
      productId: PRO_ANDROID_SUBSCRIPTION_ID,
      productPlanId: PRO_ANDROID_YEARLY_PLAN_ID,
      entitlementProduct: PRO_ANDROID_SUBSCRIPTION_ID,
      entitlementPlanId: PRO_ANDROID_YEARLY_PLAN_ID,
      expiresAt: "2026-07-18T12:00:00.000Z",
      graceExpiresAt: "2026-07-22T12:00:00.000Z",
      billingIssue: true,
    }),
    NOW,
  );

  assertEquals(snapshot.is_pro, true);
  assertEquals(snapshot.plan_id, "pro_yearly");
  assertEquals(snapshot.status, "grace_period");
  assertEquals(snapshot.subscription_expires_at, "2026-07-22T12:00:00.000Z");
});

Deno.test("subscription without a server expiry cannot grant Pro", () => {
  const snapshot = parseRevenueCatCustomerInfo(
    USER_ID,
    customerInfo({ expiresAt: null }),
    NOW,
  );

  assertEquals(snapshot.is_pro, false);
  assertEquals(snapshot.subscription_expires_at, null);
});

Deno.test("malformed Customer Info cannot become verified free", () => {
  for (
    const payload of [
      {},
      {
        request_date_ms: NOW.getTime(),
        subscriber: { original_app_user_id: USER_ID, entitlements: {} },
      },
    ]
  ) {
    let rejected = false;
    try {
      parseRevenueCatCustomerInfo(USER_ID, payload, NOW);
    } catch {
      rejected = true;
    }
    assert(rejected);
  }
});

Deno.test("ordered write outcomes reject unknown RPC responses", () => {
  assert(isRevenueCatSnapshotWriteOutcome("applied"));
  assert(isRevenueCatSnapshotWriteOutcome("duplicate"));
  assert(isRevenueCatSnapshotWriteOutcome("stale"));
  assert(!isRevenueCatSnapshotWriteOutcome(null));
  assert(!isRevenueCatSnapshotWriteOutcome("success"));
});

Deno.test("per-account event keys are stable, distinct, and database-safe", async () => {
  const longEventId = "e".repeat(200);
  const first = await revenueCatWebhookEventIdForUser(longEventId, USER_ID);
  const repeated = await revenueCatWebhookEventIdForUser(longEventId, USER_ID);
  const otherAccount = await revenueCatWebhookEventIdForUser(
    longEventId,
    SOURCE_USER_ID,
  );

  assertEquals(first, repeated);
  assert(first !== otherAccount);
  assert(first.length <= 200);
});

Deno.test("production Pro webhook event is accepted", () => {
  const result = validateRevenueCatWebhookEvent(
    webhookEvent(),
    new Set([APP_ID]),
  );

  assert(result.accepted);
  if (result.accepted) {
    assertEquals(result.event.userId, USER_ID);
    assertEquals(result.event.eventId, "evt-1");
  }
});

Deno.test("RevenueCat Billing Pro webhook event is accepted", () => {
  const result = validateRevenueCatWebhookEvent(
    webhookEvent({
      productId: PRO_WEB_YEARLY_PRODUCT_ID,
      store: "RC_BILLING",
    }),
    new Set([APP_ID]),
  );

  assert(result.accepted);
});

Deno.test("new production event types still trigger reconciliation", () => {
  const result = validateRevenueCatWebhookEvent(
    webhookEvent({ eventType: "FUTURE_SUBSCRIPTION_EVENT" }),
    new Set([APP_ID]),
  );

  assert(result.accepted);
  if (result.accepted) {
    assertEquals(result.event.eventType, "FUTURE_SUBSCRIPTION_EVENT");
  }
});

Deno.test("sandbox webhook event is ignored", () => {
  const result = validateRevenueCatWebhookEvent(
    webhookEvent({ environment: "SANDBOX" }),
    new Set([APP_ID]),
  );

  assertEquals(result, { accepted: false, reason: "non_production_event" });
});

Deno.test("Tip Jar webhook event is ignored", () => {
  const result = validateRevenueCatWebhookEvent(
    webhookEvent({ productId: "unboundchat_tip_small" }),
    new Set([APP_ID]),
  );

  assertEquals(result, { accepted: false, reason: "unexpected_product" });
});

Deno.test("exact product on the wrong store is ignored", () => {
  const result = validateRevenueCatWebhookEvent(
    webhookEvent({ store: "RC_BILLING" }),
    new Set([APP_ID]),
  );

  assertEquals(result, { accepted: false, reason: "unexpected_product" });
});

Deno.test("webhook event without exact entitlement is ignored", () => {
  const result = validateRevenueCatWebhookEvent(
    webhookEvent({ entitlementIds: ["pro"] }),
    new Set([APP_ID]),
  );

  assertEquals(result, {
    accepted: false,
    reason: "missing_pro_entitlement",
  });
});

Deno.test("webhook event from an unexpected RevenueCat app is ignored", () => {
  const result = validateRevenueCatWebhookEvent(
    webhookEvent({ appId: "app_other" }),
    new Set([APP_ID]),
  );

  assertEquals(result, { accepted: false, reason: "unexpected_app" });
});

Deno.test("production transfer keeps every unique valid account alias", () => {
  const payload = webhookEvent({ eventType: "TRANSFER" });
  const event = payload.event;
  assertRecord(event);
  delete event.app_user_id;
  delete event.product_id;
  delete event.entitlement_id;
  delete event.entitlement_ids;
  event.transferred_from = [
    SOURCE_USER_ID,
    SOURCE_USER_ID,
    "$RCAnonymousID:source-alias",
  ];
  event.transferred_to = [
    USER_ID,
    DESTINATION_ALIAS_ID,
    USER_ID,
    "not-an-account-id",
  ];

  const result = validateRevenueCatWebhookEvent(payload, new Set([APP_ID]));

  assert(result.accepted);
  if (result.accepted) {
    assertEquals(result.event.userId, USER_ID);
    assertEquals(result.event.affectedUserIds, [
      SOURCE_USER_ID,
      USER_ID,
      DESTINATION_ALIAS_ID,
    ]);
    assertEquals(result.event.transferAccounts, {
      sourceUserIds: [SOURCE_USER_ID],
      destinationUserIds: [USER_ID, DESTINATION_ALIAS_ID],
    });
  }
});

Deno.test("transfer without an environment field reconciles both accounts", () => {
  const result = validateRevenueCatWebhookEvent(
    transferEvent(),
    new Set([APP_ID]),
  );

  assert(result.accepted);
  if (result.accepted) {
    assertEquals(result.event.userId, USER_ID);
    assertEquals(result.event.affectedUserIds, [SOURCE_USER_ID, USER_ID]);
    assertEquals(result.event.transferAccounts, {
      sourceUserIds: [SOURCE_USER_ID],
      destinationUserIds: [USER_ID],
    });
  }
});

Deno.test("transfer to an anonymous customer still reconciles the source", () => {
  const result = validateRevenueCatWebhookEvent(
    transferEvent({ transferredTo: [ANONYMOUS_DESTINATION_ID] }),
    new Set([APP_ID]),
  );

  assert(result.accepted);
  if (result.accepted) {
    assertEquals(result.event.userId, SOURCE_USER_ID);
    assertEquals(result.event.affectedUserIds, [SOURCE_USER_ID]);
    assertEquals(result.event.transferAccounts, {
      sourceUserIds: [SOURCE_USER_ID],
      destinationUserIds: [],
    });
  }
});

Deno.test("transfer from an anonymous customer still reconciles the destination", () => {
  const result = validateRevenueCatWebhookEvent(
    transferEvent({ transferredFrom: [ANONYMOUS_SOURCE_ID] }),
    new Set([APP_ID]),
  );

  assert(result.accepted);
  if (result.accepted) {
    assertEquals(result.event.userId, USER_ID);
    assertEquals(result.event.affectedUserIds, [USER_ID]);
    assertEquals(result.event.transferAccounts, {
      sourceUserIds: [],
      destinationUserIds: [USER_ID],
    });
  }
});

Deno.test("sandbox transfer is still ignored", () => {
  const result = validateRevenueCatWebhookEvent(
    transferEvent({ environment: "SANDBOX" }),
    new Set([APP_ID]),
  );

  assertEquals(result, { accepted: false, reason: "non_production_event" });
});

Deno.test("non-transfer event without an environment field is ignored", () => {
  const payload = webhookEvent();
  const event = payload.event;
  assertRecord(event);
  delete event.environment;

  const result = validateRevenueCatWebhookEvent(payload, new Set([APP_ID]));

  assertEquals(result, { accepted: false, reason: "non_production_event" });
});

Deno.test("transfer between anonymous customers is an accounted no-op", () => {
  const result = validateRevenueCatWebhookEvent(
    transferEvent({
      transferredFrom: [ANONYMOUS_SOURCE_ID],
      transferredTo: [ANONYMOUS_DESTINATION_ID],
    }),
    new Set([APP_ID]),
  );

  assertEquals(result, {
    accepted: false,
    reason: "transfer_without_app_accounts",
  });
});

Deno.test("RevenueCat HMAC verifies raw bytes and timestamp", async () => {
  const body = new TextEncoder().encode(
    '{"api_version":"1.0","event":{"id":"evt-1"}}',
  );
  const header =
    "t=1784462400,v1=1b111d96158595dd66e80709e3b1075678c9de61aa4601a9d6dbe0555dc55b2a";

  assert(
    await verifyRevenueCatWebhookSignature(
      body,
      header,
      "whsec_test_secret",
      1784462400 * 1000,
    ),
  );
  assert(
    !await verifyRevenueCatWebhookSignature(
      new TextEncoder().encode("{}"),
      header,
      "whsec_test_secret",
      1784462400 * 1000,
    ),
  );
  assert(
    !await verifyRevenueCatWebhookSignature(
      body,
      header,
      "whsec_test_secret",
      (1784462400 + 301) * 1000,
    ),
  );
});

function customerInfo({
  productId = PRO_ANDROID_SUBSCRIPTION_ID,
  productPlanId = PRO_ANDROID_MONTHLY_PLAN_ID,
  entitlementProduct = productId,
  entitlementPlanId = productPlanId,
  includeEntitlement = true,
  sandbox = false,
  store = "play_store",
  expiresAt = "2026-08-19T12:00:00.000Z",
  graceExpiresAt = null,
  billingIssue = false,
}: CustomerInfoFixtureOptions = {}): Record<string, unknown> {
  return {
    request_date: NOW.toISOString(),
    request_date_ms: NOW.getTime(),
    subscriber: {
      original_app_user_id: USER_ID,
      entitlements: includeEntitlement
        ? {
          [PRO_ENTITLEMENT_ID]: {
            product_identifier: entitlementProduct,
            product_plan_identifier: entitlementPlanId,
            expires_date: expiresAt,
          },
        }
        : {},
      subscriptions: {
        [productId]: {
          product_plan_identifier: productPlanId,
          is_sandbox: sandbox,
          expires_date: expiresAt,
          grace_period_expires_date: graceExpiresAt,
          original_purchase_date: "2026-06-19T12:00:00.000Z",
          purchase_date: "2026-07-19T12:00:00.000Z",
          billing_issues_detected_at: billingIssue
            ? "2026-07-18T12:00:00.000Z"
            : null,
          unsubscribe_detected_at: null,
          refunded_at: null,
          store,
        },
      },
    },
  };
}

function webhookEvent({
  eventType = "INITIAL_PURCHASE",
  environment = "PRODUCTION",
  productId = PRO_ANDROID_MONTHLY_PRODUCT_ID,
  entitlementIds = [PRO_ENTITLEMENT_ID],
  appId = APP_ID,
  store = "PLAY_STORE",
}: WebhookEventFixtureOptions = {}): Record<string, unknown> {
  return {
    api_version: "1.0",
    event: {
      id: "evt-1",
      type: eventType,
      event_timestamp_ms: NOW.getTime(),
      app_id: appId,
      app_user_id: USER_ID,
      original_app_user_id: USER_ID,
      aliases: [USER_ID],
      environment,
      store,
      product_id: productId,
      entitlement_id: entitlementIds[0] ?? null,
      entitlement_ids: entitlementIds,
    },
  };
}

// RevenueCat sends TRANSFER with a reduced field set: no app_user_id, no
// product or entitlement fields, and no environment.
function transferEvent({
  environment = null,
  transferredFrom = [SOURCE_USER_ID],
  transferredTo = [USER_ID],
  appId = APP_ID,
}: TransferEventFixtureOptions = {}): Record<string, unknown> {
  const event: Record<string, unknown> = {
    id: "evt-transfer-1",
    type: "TRANSFER",
    event_timestamp_ms: NOW.getTime(),
    app_id: appId,
    store: "PLAY_STORE",
    transferred_from: transferredFrom,
    transferred_to: transferredTo,
  };
  if (environment !== null) event.environment = environment;
  return { api_version: "1.0", event };
}

function assert(
  condition: unknown,
  message = "Expected condition to be true",
): asserts condition {
  if (!condition) throw new Error(message);
}

function assertRecord(
  value: unknown,
): asserts value is Record<string, unknown> {
  if (typeof value !== "object" || value == null || Array.isArray(value)) {
    throw new Error("Expected a record");
  }
}

function assertEquals(actual: unknown, expected: unknown): void {
  if (JSON.stringify(actual) !== JSON.stringify(expected)) {
    throw new Error(
      `Expected ${JSON.stringify(expected)}, got ${JSON.stringify(actual)}`,
    );
  }
}

Deno.test("Customer Info fetch fails within its timeout bound", async () => {
  const REQUEST_TIMEOUT_MS = 60;
  const GUARD_MS = 1000;
  let seenSignal: AbortSignal | null = null;
  const fetcher = ((_url: string | URL | Request, init?: RequestInit) => {
    seenSignal = init?.signal ?? null;
    return new Promise<Response>((_resolve, reject) => {
      const signal = init?.signal;
      if (!signal) return;
      if (signal.aborted) {
        reject(signal.reason);
        return;
      }
      signal.addEventListener("abort", () => reject(signal.reason), {
        once: true,
      });
    });
  }) as typeof fetch;

  let guard: ReturnType<typeof setTimeout> | undefined;
  const timedOut = new Promise<"hung">((resolve) => {
    guard = setTimeout(() => resolve("hung"), GUARD_MS);
  });
  let outcome: "hung" | "resolved" | "rejected";
  try {
    outcome = await Promise.race([
      fetchRevenueCatCustomerInfo(USER_ID, "api-key", {
        fetcher,
        timeoutMs: REQUEST_TIMEOUT_MS,
      }).then(() => "resolved" as const, () => "rejected" as const),
      timedOut,
    ]);
  } finally {
    if (guard !== undefined) clearTimeout(guard);
  }

  // Callers treat any throw from this fetch as revenuecat_request_failed, so a
  // timeout must reject rather than hang the isolate.
  assertEquals(outcome, "rejected");
  assert(seenSignal !== null, "no abort signal was handed to the fetcher");
  assertEquals((seenSignal as AbortSignal).aborted, true);
});

Deno.test("event shape counts id kinds without carrying any identifier", () => {
  const appUser = "11111111-1111-4111-8111-111111111111";
  const source = "22222222-2222-4222-8222-222222222222";
  const anonymous = "$RCAnonymousID:0123456789abcdef0123456789abcdef";
  const odd = "someone@example.com";
  const payload = {
    event: {
      id: "evt_private_1",
      type: "TRANSFER",
      store: "PLAY_STORE",
      app_user_id: appUser,
      transferred_from: [source, anonymous],
      transferred_to: [anonymous, odd],
      product_id: "pro_subscription:yearly-plan",
      country_code: "HR",
    },
  };

  const shape = describeRevenueCatWebhookEventShape(payload);

  assertEquals(shape, {
    event_type: "TRANSFER",
    environment: "absent",
    store: "PLAY_STORE",
    app_user_id: "uuid",
    transferred_from: { uuid: 1, anonymous: 1, other: 0 },
    transferred_to: { uuid: 0, anonymous: 1, other: 1 },
  });
  const logged = JSON.stringify(shape);
  for (
    const secret of [
      appUser,
      source,
      anonymous,
      odd,
      "evt_private_1",
      "yearly",
      "HR",
    ]
  ) {
    assertEquals(logged.includes(secret), false);
  }
});

Deno.test("event shape collapses free-form values instead of logging them", () => {
  const shape = describeRevenueCatWebhookEventShape({
    event: {
      type: "transfer of someone@example.com",
      environment: "staging-for-someone@example.com",
      store: "x".repeat(200),
      app_user_id: "someone@example.com",
    },
  });

  assertEquals(shape.event_type, "other");
  assertEquals(shape.environment, "other");
  assertEquals(shape.store, "other");
  assertEquals(shape.app_user_id, "other");
  assertEquals(JSON.stringify(shape).includes("example.com"), false);
});

Deno.test("event shape of a malformed payload is all absent", () => {
  for (const payload of [null, 7, "x", {}, { event: [] }]) {
    assertEquals(describeRevenueCatWebhookEventShape(payload), {
      event_type: "absent",
      environment: "absent",
      store: "absent",
      app_user_id: "absent",
      transferred_from: { uuid: 0, anonymous: 0, other: 0 },
      transferred_to: { uuid: 0, anonymous: 0, other: 0 },
    });
  }
});

Deno.test("event shape reports an explicit environment", () => {
  for (const environment of ["PRODUCTION", "SANDBOX"] as const) {
    assertEquals(
      describeRevenueCatWebhookEventShape({
        event: { type: "RENEWAL", environment },
      }).environment,
      environment,
    );
  }
});
