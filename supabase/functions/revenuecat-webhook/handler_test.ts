// SPDX-License-Identifier: MIT
import { assertEquals } from "@std/assert";
import {
  type AcceptedWebhookEvent,
  fetchRevenueCatCustomerInfo,
  parseRevenueCatCustomerInfo,
  type RevenueCatSubscriptionSnapshot,
  validateRevenueCatWebhookEvent,
} from "../_shared/revenuecat_billing.ts";
import {
  createRevenueCatWebhookHandler,
  MAX_REVENUECAT_WEBHOOK_BYTES,
  type RevenueCatWebhookHandlerDependencies,
  verifyWebhookBearer,
} from "./handler.ts";

const USER = "11111111-1111-4111-8111-111111111111";
const SOURCE_USER = "22222222-2222-4222-8222-222222222222";
const SOURCE_ALIAS = "33333333-3333-4333-8333-333333333333";
const DESTINATION_ALIAS = "44444444-4444-4444-8444-444444444444";
const ANONYMOUS_SOURCE = "$RCAnonymousID:8a1f0c9b2d3e4f5061728394a5b6c7d8";
const ANONYMOUS_DESTINATION = "$RCAnonymousID:1b2c3d4e5f60718293a4b5c6d7e8f900";
const APP_ID = "app-production";
const EVENT: AcceptedWebhookEvent = {
  eventId: "event-1",
  eventTimestampMs: 1784678400000,
  eventType: "INITIAL_PURCHASE",
  appId: APP_ID,
  userId: USER,
  affectedUserIds: [USER],
  transferAccounts: null,
};

Deno.test("verifyWebhookBearer accepts only the exact configured bearer token", () => {
  assertEquals(
    verifyWebhookBearer("Bearer webhook-secret", "webhook-secret"),
    true,
  );
  assertEquals(verifyWebhookBearer(null, "webhook-secret"), false);
  assertEquals(verifyWebhookBearer("Bearer webhook-secret", ""), false);
  assertEquals(
    verifyWebhookBearer("bearer webhook-secret", "webhook-secret"),
    false,
  );
  assertEquals(verifyWebhookBearer("Bearer wrong", "webhook-secret"), false);
});

function snapshot(userId = USER): RevenueCatSubscriptionSnapshot {
  return {
    user_id: userId,
    revenuecat_app_user_id: userId,
    plan_id: "free",
    is_pro: false,
    status: "none",
    subscription_started_at: null,
    subscription_expires_at: null,
    auto_renew_enabled: false,
    original_purchase_platform: null,
    current_store: null,
    billing_source: "revenuecat",
    billing_verified_at: "2026-07-22T00:00:00.000Z",
    revenuecat_product_id: null,
    revenuecat_entitlement_id: null,
    revenuecat_environment: "production",
    revenuecat_observed_at_ms: 1784678400000,
    updated_at: "2026-07-22T00:00:00.000Z",
  };
}

function dependencies(
  overrides: Partial<RevenueCatWebhookHandlerDependencies> = {},
) {
  const calls: string[] = [];
  const value: RevenueCatWebhookHandlerDependencies = {
    configured: true,
    authorize: () => {
      calls.push("authorize");
      return true;
    },
    verifySignature: () => {
      calls.push("verify");
      return Promise.resolve(true);
    },
    validateEvent: () => {
      calls.push("validate");
      return { accepted: true, event: EVENT };
    },
    fetchCustomerInfo: () => {
      calls.push("fetch");
      return Promise.resolve({});
    },
    parseCustomerInfo: () => {
      calls.push("parse");
      return snapshot();
    },
    applySnapshot: () => {
      calls.push("apply");
      return Promise.resolve("applied");
    },
    ...overrides,
  };
  return { value, calls };
}

function request(body = '{"event":{}}', contentLength?: string): Request {
  return new Request("https://example.test/revenuecat-webhook", {
    method: "POST",
    headers: {
      authorization: "Bearer webhook-secret",
      "content-type": "application/json",
      "x-revenuecat-webhook-signature": "t=1,v1=signature",
      ...(contentLength === undefined
        ? {}
        : { "content-length": contentLength }),
    },
    body,
  });
}

Deno.test("raw body is bounded before HMAC and JSON", async () => {
  const fixture = dependencies();
  const response = await createRevenueCatWebhookHandler(fixture.value)(
    request("{}", String(MAX_REVENUECAT_WEBHOOK_BYTES + 1)),
  );
  assertEquals(response.status, 413);
  assertEquals(await response.json(), { error: "request_too_large" });
  assertEquals(fixture.calls, ["authorize"]);
});

Deno.test("HMAC receives exact bytes and runs before JSON parsing", async () => {
  const raw = "not-json";
  let signedBytes: number[] = [];
  const fixture = dependencies({
    verifySignature: (bytes) => {
      fixture.calls.push("verify");
      signedBytes = [...bytes];
      return Promise.resolve(true);
    },
  });
  const response = await createRevenueCatWebhookHandler(fixture.value)(
    request(raw),
  );
  assertEquals(signedBytes, [...new TextEncoder().encode(raw)]);
  assertEquals(response.status, 400);
  assertEquals(await response.json(), { error: "invalid_payload" });
  assertEquals(fixture.calls, ["authorize", "verify"]);
});

Deno.test("invalid signature never reaches event validation", async () => {
  const fixture = dependencies({
    verifySignature: () => Promise.resolve(false),
  });
  const response = await createRevenueCatWebhookHandler(fixture.value)(
    request(),
  );
  assertEquals(response.status, 401);
  assertEquals(await response.json(), { error: "invalid_signature" });
  assertEquals(fixture.calls, ["authorize"]);
});

Deno.test("accepted event reconciles through the ordered writer", async () => {
  const fixture = dependencies();
  const response = await createRevenueCatWebhookHandler(fixture.value)(
    request(),
  );
  assertEquals(response.status, 200);
  assertEquals(await response.json(), { success: true, outcome: "applied" });
  assertEquals(fixture.calls, [
    "authorize",
    "verify",
    "validate",
    "fetch",
    "parse",
    "apply",
  ]);
});

Deno.test("confirmed missing customer clears a former paid webhook row", async () => {
  let stored: RevenueCatSubscriptionSnapshot = {
    ...snapshot(),
    plan_id: "pro_monthly",
    is_pro: true,
    status: "active",
    subscription_expires_at: "2026-08-22T00:00:00.000Z",
    auto_renew_enabled: true,
    original_purchase_platform: "play_store",
    current_store: "play_store",
    revenuecat_product_id: "pro_subscription:monthly-plan",
    revenuecat_entitlement_id: "UnboundChat Pro",
  };
  const observedAt = new Date("2026-07-23T00:00:00.000Z");
  const fixture = dependencies({
    fetchCustomerInfo: (userId) =>
      fetchRevenueCatCustomerInfo(userId, "api-key", {
        fetcher: () => Promise.resolve(new Response(null, { status: 404 })),
        now: () => observedAt,
      }),
    parseCustomerInfo: parseRevenueCatCustomerInfo,
    applySnapshot: (next) => {
      stored = next;
      return Promise.resolve("applied");
    },
  });

  const response = await createRevenueCatWebhookHandler(fixture.value)(
    request(),
  );

  assertEquals(response.status, 200);
  assertEquals(stored.is_pro, false);
  assertEquals(stored.plan_id, "free");
});

Deno.test("A-to-B transfer clears former paid source and grants destination", async () => {
  const transferEvent: AcceptedWebhookEvent = {
    ...EVENT,
    eventType: "TRANSFER",
    userId: USER,
    affectedUserIds: [SOURCE_USER, USER],
    transferAccounts: {
      sourceUserIds: [SOURCE_USER],
      destinationUserIds: [USER],
    },
  };
  const observedAt = new Date("2026-07-23T00:00:00.000Z");
  const stored = new Map<string, RevenueCatSubscriptionSnapshot>([
    [
      SOURCE_USER,
      {
        ...snapshot(SOURCE_USER),
        plan_id: "pro_monthly",
        is_pro: true,
        status: "active",
        subscription_expires_at: "2099-08-22T00:00:00.000Z",
        auto_renew_enabled: true,
        original_purchase_platform: "play_store",
        current_store: "play_store",
        revenuecat_product_id: "pro_subscription:monthly-plan",
        revenuecat_entitlement_id: "UnboundChat Pro",
      },
    ],
    [USER, snapshot(USER)],
  ]);
  const fixture = dependencies({
    validateEvent: () => ({ accepted: true, event: transferEvent }),
    fetchCustomerInfo: (userId) =>
      fetchRevenueCatCustomerInfo(userId, "api-key", {
        fetcher: () =>
          Promise.resolve(
            userId === SOURCE_USER
              ? new Response(null, { status: 404 })
              : Response.json(paidCustomerInfo(userId, observedAt)),
          ),
        now: () => observedAt,
      }),
    parseCustomerInfo: parseRevenueCatCustomerInfo,
    applySnapshot: (next) => {
      stored.set(next.user_id, next);
      return Promise.resolve("applied");
    },
  });

  const response = await createRevenueCatWebhookHandler(fixture.value)(
    request(),
  );

  assertEquals(await response.json(), { success: true, outcome: "applied" });
  assertEquals(stored.get(SOURCE_USER)?.is_pro, false);
  assertEquals(stored.get(USER)?.is_pro, true);
});

Deno.test("env-less transfer clears the app source and grants the destination", async () => {
  const observedAt = new Date("2026-07-23T00:00:00.000Z");
  const stored = new Map<string, RevenueCatSubscriptionSnapshot>([
    [
      SOURCE_USER,
      {
        ...snapshot(SOURCE_USER),
        plan_id: "pro_monthly",
        is_pro: true,
        status: "active",
        subscription_expires_at: "2099-08-22T00:00:00.000Z",
        auto_renew_enabled: true,
        original_purchase_platform: "play_store",
        current_store: "play_store",
        revenuecat_product_id: "pro_subscription:monthly-plan",
        revenuecat_entitlement_id: "UnboundChat Pro",
      },
    ],
    [USER, snapshot(USER)],
  ]);
  const fetched: string[] = [];
  const fixture = dependencies({
    validateEvent: (payload) =>
      validateRevenueCatWebhookEvent(payload, new Set([APP_ID])),
    fetchCustomerInfo: (userId) => {
      fetched.push(userId);
      return fetchRevenueCatCustomerInfo(userId, "api-key", {
        fetcher: () =>
          Promise.resolve(
            userId === SOURCE_USER
              ? new Response(null, { status: 404 })
              : Response.json(paidCustomerInfo(userId, observedAt)),
          ),
        now: () => observedAt,
      });
    },
    parseCustomerInfo: parseRevenueCatCustomerInfo,
    applySnapshot: (next) => {
      stored.set(next.user_id, next);
      return Promise.resolve("applied");
    },
  });

  const response = await createRevenueCatWebhookHandler(fixture.value)(
    request(transferBody([SOURCE_USER], [USER])),
  );

  assertEquals(response.status, 200);
  assertEquals(await response.json(), { success: true, outcome: "applied" });
  assertEquals(fetched, [SOURCE_USER, USER]);
  assertEquals(stored.get(SOURCE_USER)?.is_pro, false);
  assertEquals(stored.get(USER)?.is_pro, true);
});

Deno.test("env-less transfer to an anonymous customer touches only the source", async () => {
  const fetched: string[] = [];
  const writes: string[] = [];
  const fixture = dependencies({
    validateEvent: (payload) =>
      validateRevenueCatWebhookEvent(payload, new Set([APP_ID])),
    fetchCustomerInfo: (userId) => {
      fetched.push(userId);
      return Promise.resolve({});
    },
    parseCustomerInfo: (userId) => snapshot(userId),
    applySnapshot: (next) => {
      writes.push(next.user_id);
      return Promise.resolve("applied");
    },
  });

  const response = await createRevenueCatWebhookHandler(fixture.value)(
    request(transferBody([SOURCE_USER], [ANONYMOUS_DESTINATION])),
  );

  assertEquals(response.status, 200);
  assertEquals(await response.json(), { success: true, outcome: "applied" });
  assertEquals(fetched, [SOURCE_USER]);
  assertEquals(writes, [SOURCE_USER]);
});

Deno.test("transfer between anonymous customers is acknowledged without a write", async () => {
  const ignored: unknown[] = [];
  const fixture = dependencies({
    validateEvent: (payload) =>
      validateRevenueCatWebhookEvent(payload, new Set([APP_ID])),
    onIgnored: (reason, shape) => ignored.push({ reason, shape }),
  });

  const response = await createRevenueCatWebhookHandler(fixture.value)(
    request(transferBody([ANONYMOUS_SOURCE], [ANONYMOUS_DESTINATION])),
  );

  assertEquals(response.status, 200);
  assertEquals(await response.json(), {
    success: true,
    ignored: "transfer_without_app_accounts",
  });
  assertEquals(fixture.calls, ["authorize", "verify"]);
  // The ignored line names the event kind and id shapes, never the ids.
  assertEquals(ignored.length, 1);
  const logged = JSON.stringify(ignored[0]);
  assertEquals(logged.includes("transfer_without_app_accounts"), true);
  assertEquals(logged.includes('"event_type":"TRANSFER"'), true);
  assertEquals(logged.includes('"anonymous":1'), true);
  assertEquals(logged.includes(ANONYMOUS_SOURCE), false);
  assertEquals(logged.includes(ANONYMOUS_DESTINATION), false);
});

Deno.test("duplicate env-less transfer delivery is deduped once per account", async () => {
  const completedEventKeys = new Set<string>();
  const writes: string[] = [];
  const fixture = dependencies({
    validateEvent: (payload) =>
      validateRevenueCatWebhookEvent(payload, new Set([APP_ID])),
    parseCustomerInfo: (userId) => snapshot(userId),
    applySnapshot: (next, event) => {
      const duplicate = completedEventKeys.has(event.eventId);
      completedEventKeys.add(event.eventId);
      writes.push(`${next.user_id}:${duplicate ? "duplicate" : "applied"}`);
      return Promise.resolve(duplicate ? "duplicate" : "applied");
    },
  });
  const handler = createRevenueCatWebhookHandler(fixture.value);
  const body = transferBody([SOURCE_USER], [USER]);

  const first = await handler(request(body));
  const duplicate = await handler(request(body));

  assertEquals(await first.json(), { success: true, outcome: "applied" });
  assertEquals(await duplicate.json(), {
    success: true,
    outcome: "duplicate",
  });
  assertEquals(writes, [
    `${SOURCE_USER}:applied`,
    `${USER}:applied`,
    `${SOURCE_USER}:duplicate`,
    `${USER}:duplicate`,
  ]);
});

Deno.test("env-less transfer retry resumes after a failure between writes", async () => {
  const completedEventKeys = new Set<string>();
  const writes: string[] = [];
  const processed: string[] = [];
  let destinationFailed = false;
  const fixture = dependencies({
    validateEvent: (payload) =>
      validateRevenueCatWebhookEvent(payload, new Set([APP_ID])),
    parseCustomerInfo: (userId) => snapshot(userId),
    applySnapshot: (next, event) => {
      if (completedEventKeys.has(event.eventId)) {
        writes.push(`${next.user_id}:duplicate`);
        return Promise.resolve("duplicate");
      }
      if (next.user_id === USER && !destinationFailed) {
        destinationFailed = true;
        writes.push(`${next.user_id}:failed`);
        return Promise.reject(new Error("db unavailable"));
      }
      completedEventKeys.add(event.eventId);
      writes.push(`${next.user_id}:applied`);
      return Promise.resolve("applied");
    },
    onProcessed: (_event, next, outcome) => {
      processed.push(`${next.user_id}:${outcome}`);
    },
  });
  const handler = createRevenueCatWebhookHandler(fixture.value);
  const body = transferBody([SOURCE_USER], [USER]);

  const first = await handler(request(body));
  assertEquals(processed, []);
  const retry = await handler(request(body));

  assertEquals(first.status, 500);
  assertEquals(retry.status, 200);
  assertEquals(writes, [
    `${SOURCE_USER}:applied`,
    `${USER}:failed`,
    `${SOURCE_USER}:duplicate`,
    `${USER}:applied`,
  ]);
  assertEquals(processed, [
    `${SOURCE_USER}:duplicate`,
    `${USER}:applied`,
  ]);
});

Deno.test("transfer refreshes every account with per-account event keys", async () => {
  const fetched: string[] = [];
  const writes: Array<{
    userId: string;
    eventId: string;
    timestamp: number;
  }> = [];
  const fixture = dependencies({
    validateEvent: (payload) =>
      validateRevenueCatWebhookEvent(payload, new Set([APP_ID])),
    fetchCustomerInfo: (userId) => {
      fetched.push(userId);
      return Promise.resolve({});
    },
    parseCustomerInfo: (userId) => snapshot(userId),
    applySnapshot: (next, event) => {
      writes.push({
        userId: next.user_id,
        eventId: event.eventId,
        timestamp: event.eventTimestampMs,
      });
      return Promise.resolve("applied");
    },
  });

  const response = await createRevenueCatWebhookHandler(fixture.value)(
    request(JSON.stringify({
      event: {
        id: EVENT.eventId,
        type: "TRANSFER",
        event_timestamp_ms: EVENT.eventTimestampMs,
        app_id: APP_ID,
        environment: "PRODUCTION",
        transferred_from: [SOURCE_USER, SOURCE_ALIAS, SOURCE_USER],
        transferred_to: [USER, DESTINATION_ALIAS, USER],
      },
    })),
  );

  assertEquals(response.status, 200);
  assertEquals(fetched, [SOURCE_USER, SOURCE_ALIAS, USER, DESTINATION_ALIAS]);
  assertEquals(writes.map((write) => write.userId), [
    SOURCE_USER,
    SOURCE_ALIAS,
    USER,
    DESTINATION_ALIAS,
  ]);
  assertEquals(new Set(writes.map((write) => write.eventId)).size, 4);
  assertEquals(writes.map((write) => write.timestamp), [
    EVENT.eventTimestampMs,
    EVENT.eventTimestampMs,
    EVENT.eventTimestampMs,
    EVENT.eventTimestampMs,
  ]);
});

Deno.test("duplicate transfer delivery is deduped once per account", async () => {
  const transferEvent = {
    ...EVENT,
    eventType: "TRANSFER",
    userId: USER,
    affectedUserIds: [SOURCE_USER, USER],
    transferAccounts: {
      sourceUserIds: [SOURCE_USER],
      destinationUserIds: [USER],
    },
  };
  const completedEventKeys = new Set<string>();
  const writes: string[] = [];
  const fixture = dependencies({
    validateEvent: () => ({ accepted: true, event: transferEvent }),
    parseCustomerInfo: (userId) => snapshot(userId),
    applySnapshot: (next, event) => {
      const duplicate = completedEventKeys.has(event.eventId);
      completedEventKeys.add(event.eventId);
      writes.push(`${next.user_id}:${duplicate ? "duplicate" : "applied"}`);
      return Promise.resolve(duplicate ? "duplicate" : "applied");
    },
  });
  const handler = createRevenueCatWebhookHandler(fixture.value);

  const first = await handler(request());
  const duplicate = await handler(request());

  assertEquals(await first.json(), { success: true, outcome: "applied" });
  assertEquals(await duplicate.json(), {
    success: true,
    outcome: "duplicate",
  });
  assertEquals(writes, [
    `${SOURCE_USER}:applied`,
    `${USER}:applied`,
    `${SOURCE_USER}:duplicate`,
    `${USER}:duplicate`,
  ]);
});

Deno.test("stale transfer keeps source ordering data for every account", async () => {
  const transferEvent = {
    ...EVENT,
    eventType: "TRANSFER",
    userId: USER,
    affectedUserIds: [SOURCE_USER, USER],
    transferAccounts: {
      sourceUserIds: [SOURCE_USER],
      destinationUserIds: [USER],
    },
  };
  const observedEvents: AcceptedWebhookEvent[] = [];
  const fixture = dependencies({
    validateEvent: () => ({ accepted: true, event: transferEvent }),
    parseCustomerInfo: (userId) => snapshot(userId),
    applySnapshot: (_next, event) => {
      observedEvents.push(event);
      return Promise.resolve("stale");
    },
  });

  const response = await createRevenueCatWebhookHandler(fixture.value)(
    request(),
  );

  assertEquals(await response.json(), { success: true, outcome: "stale" });
  assertEquals(
    observedEvents.map((event) => event.eventTimestampMs),
    [EVENT.eventTimestampMs, EVENT.eventTimestampMs],
  );
  assertEquals(
    observedEvents.map((event) => event.transferAccounts),
    [
      {
        sourceUserIds: [SOURCE_USER],
        destinationUserIds: [USER],
      },
      {
        sourceUserIds: [SOURCE_USER],
        destinationUserIds: [USER],
      },
    ],
  );
});

Deno.test("transfer retry resumes after a failure between account writes", async () => {
  const transferEvent = {
    ...EVENT,
    eventType: "TRANSFER",
    userId: USER,
    affectedUserIds: [SOURCE_USER, USER],
    transferAccounts: {
      sourceUserIds: [SOURCE_USER],
      destinationUserIds: [USER],
    },
  };
  const completedEventKeys = new Set<string>();
  const writes: string[] = [];
  const processed: string[] = [];
  let destinationFailed = false;
  const fixture = dependencies({
    validateEvent: () => ({ accepted: true, event: transferEvent }),
    parseCustomerInfo: (userId) => snapshot(userId),
    applySnapshot: (next, event) => {
      if (completedEventKeys.has(event.eventId)) {
        writes.push(`${next.user_id}:duplicate`);
        return Promise.resolve("duplicate");
      }
      if (next.user_id === USER && !destinationFailed) {
        destinationFailed = true;
        writes.push(`${next.user_id}:failed`);
        return Promise.reject(new Error("db unavailable"));
      }
      completedEventKeys.add(event.eventId);
      writes.push(`${next.user_id}:applied`);
      return Promise.resolve("applied");
    },
    onProcessed: (_event, next, outcome) => {
      processed.push(`${next.user_id}:${outcome}`);
    },
  });
  const handler = createRevenueCatWebhookHandler(fixture.value);

  const first = await handler(request());
  assertEquals(processed, []);
  const retry = await handler(request());

  assertEquals(first.status, 500);
  assertEquals(retry.status, 200);
  assertEquals(writes, [
    `${SOURCE_USER}:applied`,
    `${USER}:failed`,
    `${SOURCE_USER}:duplicate`,
    `${USER}:applied`,
  ]);
  assertEquals(processed, [
    `${SOURCE_USER}:duplicate`,
    `${USER}:applied`,
  ]);
});

Deno.test("rejected production event is acknowledged without a write", async () => {
  const fixture = dependencies({
    validateEvent: () => ({ accepted: false, reason: "unexpected_product" }),
  });
  const response = await createRevenueCatWebhookHandler(fixture.value)(
    request(),
  );
  assertEquals(response.status, 200);
  assertEquals(await response.json(), {
    success: true,
    ignored: "unexpected_product",
  });
  assertEquals(fixture.calls, ["authorize", "verify"]);
});

Deno.test("configuration, custom auth, and provider failures fail closed", async () => {
  const cases: Array<{
    overrides: Partial<RevenueCatWebhookHandlerDependencies>;
    status: number;
    error: string;
  }> = [
    {
      overrides: { configured: false },
      status: 503,
      error: "webhook_not_configured",
    },
    {
      overrides: { authorize: () => false },
      status: 401,
      error: "unauthorized",
    },
    {
      overrides: {
        fetchCustomerInfo: (userId) =>
          fetchRevenueCatCustomerInfo(userId, "api-key", {
            fetcher: () => Promise.reject(new Error("offline")),
          }),
      },
      status: 502,
      error: "revenuecat_request_failed",
    },
    {
      overrides: {
        fetchCustomerInfo: (userId) =>
          fetchRevenueCatCustomerInfo(userId, "api-key", {
            fetcher: () =>
              Promise.resolve(
                Response.json({ subscriber: {} }),
              ),
          }),
        parseCustomerInfo: parseRevenueCatCustomerInfo,
      },
      status: 502,
      error: "invalid_revenuecat_response",
    },
    {
      overrides: { applySnapshot: () => Promise.reject(new Error("db")) },
      status: 500,
      error: "subscription_update_failed",
    },
  ];
  for (const testCase of cases) {
    const fixture = dependencies(testCase.overrides);
    const response = await createRevenueCatWebhookHandler(fixture.value)(
      request(),
    );
    assertEquals(response.status, testCase.status);
    assertEquals(await response.json(), { error: testCase.error });
  }
});

// RevenueCat sends TRANSFER with a reduced field set: no app_user_id, no
// product or entitlement fields, and no environment.
function transferBody(
  transferredFrom: string[],
  transferredTo: string[],
): string {
  return JSON.stringify({
    api_version: "1.0",
    event: {
      id: EVENT.eventId,
      type: "TRANSFER",
      event_timestamp_ms: EVENT.eventTimestampMs,
      app_id: APP_ID,
      store: "PLAY_STORE",
      transferred_from: transferredFrom,
      transferred_to: transferredTo,
    },
  });
}

function paidCustomerInfo(
  userId: string,
  observedAt: Date,
): Record<string, unknown> {
  return {
    request_date: observedAt.toISOString(),
    request_date_ms: observedAt.getTime(),
    subscriber: {
      original_app_user_id: userId,
      entitlements: {
        "UnboundChat Pro": {
          product_identifier: "pro_subscription",
          product_plan_identifier: "monthly-plan",
          expires_date: "2099-08-22T00:00:00.000Z",
        },
      },
      subscriptions: {
        pro_subscription: {
          product_plan_identifier: "monthly-plan",
          is_sandbox: false,
          expires_date: "2099-08-22T00:00:00.000Z",
          original_purchase_date: "2026-06-19T12:00:00.000Z",
          purchase_date: "2026-07-19T12:00:00.000Z",
          billing_issues_detected_at: null,
          unsubscribe_detected_at: null,
          refunded_at: null,
          store: "play_store",
        },
      },
    },
  };
}

Deno.test("native/server callers need no CORS for success, errors or OPTIONS", async () => {
  // No browser origins are allowed, including our own website.
  for (
    const origin of [null, "https://foreign.invalid", "https://unboundchat.net"]
  ) {
    for (const method of ["POST", "GET", "OPTIONS"]) {
      const handler = createRevenueCatWebhookHandler(dependencies().value);
      const incoming = method === "POST"
        ? request()
        : new Request("https://example.test", { method });
      if (origin !== null) incoming.headers.set("Origin", origin);
      const response = await handler(incoming);
      assertEquals(
        response.status,
        method === "POST" ? 200 : method === "GET" ? 405 : 204,
      );
      for (
        const header of [
          "Access-Control-Allow-Origin",
          "Access-Control-Allow-Methods",
          "Access-Control-Allow-Headers",
          "Access-Control-Allow-Credentials",
        ]
      ) {
        assertEquals(response.headers.get(header), null);
      }
      await response.text();
    }
  }
});
