// SPDX-License-Identifier: MIT
import { assertEquals } from "@std/assert";
import {
  fetchRevenueCatCustomerInfo,
  parseRevenueCatCustomerInfo,
  type RevenueCatSubscriptionSnapshot,
} from "../_shared/revenuecat_billing.ts";
import {
  createSyncSubscriptionHandler,
  type SyncSubscriptionHandlerDependencies,
} from "./handler.ts";

const USER = "11111111-1111-4111-8111-111111111111";
const SERVER_NOW_MS = 1784678400123;

function snapshot(): RevenueCatSubscriptionSnapshot {
  return {
    user_id: USER,
    revenuecat_app_user_id: USER,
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
  overrides: Partial<SyncSubscriptionHandlerDependencies> = {},
) {
  const calls: string[] = [];
  const value: SyncSubscriptionHandlerDependencies = {
    configured: true,
    authenticate: () => {
      calls.push("authenticate");
      return Promise.resolve(USER);
    },
    admitRefresh: (userId) => {
      assertEquals(userId, USER);
      calls.push("admit");
      return Promise.resolve({ admitted: true, retryAfterSeconds: 0 });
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
    readSubscription: () => {
      calls.push("read");
      return Promise.resolve({ user_id: USER, is_pro: false });
    },
    ...overrides,
  };
  return { value, calls };
}

function request(body?: BodyInit): Request {
  return new Request("https://example.test/sync-subscription", {
    method: "POST",
    headers: { authorization: "Bearer token" },
    body,
  });
}

Deno.test("strict empty-body contract rejects all payload bytes", async () => {
  for (const body of ["{}", "null", " "]) {
    const fixture = dependencies();
    const response = await createSyncSubscriptionHandler(fixture.value)(
      request(body),
    );
    assertEquals(response.status, 400);
    assertEquals(await response.json(), { error: "unexpected_request_body" });
    assertEquals(fixture.calls, []);
  }
});

Deno.test("empty authenticated request reconciles and returns readback", async () => {
  const fixture = dependencies({ now: () => SERVER_NOW_MS });
  const response = await createSyncSubscriptionHandler(fixture.value)(
    request(),
  );
  assertEquals(response.status, 200);
  assertEquals(await response.json(), {
    subscription: { user_id: USER, is_pro: false },
    outcome: "applied",
    server_now_ms: SERVER_NOW_MS,
  });
  assertEquals(fixture.calls, [
    "authenticate",
    "admit",
    "fetch",
    "parse",
    "apply",
    "read",
  ]);
});

Deno.test("purchase-proof success carries the injected server time", async () => {
  const fixture = dependencies({
    now: () => SERVER_NOW_MS,
    fetchCustomerInfo: () =>
      Promise.resolve({
        request_date_ms: SERVER_NOW_MS,
        subscriber: {
          original_app_user_id: USER,
          entitlements: {},
          subscriptions: {},
        },
      }),
  });
  const response = await createSyncSubscriptionHandler(fixture.value)(
    request(JSON.stringify({
      product_id: "pro_subscription:monthly-plan",
      store_transaction_id: "device-purchase",
      source_app_user_id: "$RCAnonymousID:device",
    })),
  );
  assertEquals(response.status, 200);
  const body = await response.json();
  assertEquals(body.server_now_ms, SERVER_NOW_MS);
  assertEquals(body.ownership.state, "pending");
});

Deno.test("success without an injected clock carries the real server time", async () => {
  const before = Date.now();
  const response = await createSyncSubscriptionHandler(dependencies().value)(
    request(),
  );
  const after = Date.now();
  assertEquals(response.status, 200);
  const body = await response.json();
  assertEquals(Number.isInteger(body.server_now_ms), true);
  assertEquals(
    body.server_now_ms >= before && body.server_now_ms <= after,
    true,
  );
});

Deno.test("error answers never carry the server time", async () => {
  const cases: Array<{
    overrides: Partial<SyncSubscriptionHandlerDependencies>;
    incoming?: Request;
    status: number;
  }> = [
    {
      overrides: {},
      incoming: new Request("https://example.test", { method: "GET" }),
      status: 405,
    },
    { overrides: {}, incoming: request("{}"), status: 400 },
    { overrides: { configured: false }, status: 503 },
    { overrides: { authenticate: () => Promise.resolve(null) }, status: 401 },
    {
      overrides: {
        admitRefresh: () =>
          Promise.resolve({ admitted: false, retryAfterSeconds: 17 }),
      },
      status: 429,
    },
    {
      overrides: { fetchCustomerInfo: () => Promise.reject(new Error("x")) },
      status: 502,
    },
    {
      overrides: { applySnapshot: () => Promise.reject(new Error("db")) },
      status: 500,
    },
    {
      overrides: { applySnapshot: () => Promise.resolve("account_retired") },
      status: 401,
    },
    {
      overrides: { readSubscription: () => Promise.reject(new Error("db")) },
      status: 500,
    },
  ];
  for (const testCase of cases) {
    const fixture = dependencies({
      now: () => SERVER_NOW_MS,
      ...testCase.overrides,
    });
    const response = await createSyncSubscriptionHandler(fixture.value)(
      testCase.incoming ?? request(),
    );
    assertEquals(response.status, testCase.status);
    assertEquals("server_now_ms" in await response.json(), false);
  }
});

Deno.test("account retired during refresh refuses readback of former entitlement", async () => {
  const fixture = dependencies({
    applySnapshot: () => Promise.resolve("account_retired"),
    readSubscription: () => {
      throw new Error("retired account must not read subscription");
    },
  });
  const response = await createSyncSubscriptionHandler(fixture.value)(
    request(),
  );
  assertEquals(response.status, 401);
  assertEquals(await response.json(), { error: "unauthorized" });
});

Deno.test("confirmed missing customer replaces former paid state with free", async () => {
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
    readSubscription: () => Promise.resolve(stored),
  });

  const response = await createSyncSubscriptionHandler(fixture.value)(
    request(),
  );

  assertEquals(response.status, 200);
  const body = await response.json();
  assertEquals(body.outcome, "applied");
  assertEquals(body.subscription.is_pro, false);
  assertEquals(body.subscription.plan_id, "free");
});

Deno.test("configuration and authentication fail before RevenueCat", async () => {
  const unconfigured = dependencies({ configured: false });
  assertEquals(
    (await createSyncSubscriptionHandler(unconfigured.value)(request())).status,
    503,
  );
  assertEquals(unconfigured.calls, []);

  const unauthorized = dependencies({
    authenticate: () => Promise.resolve(null),
  });
  assertEquals(
    (await createSyncSubscriptionHandler(unauthorized.value)(request())).status,
    401,
  );
  assertEquals(unauthorized.calls, []);
});

Deno.test("each reconciliation failure has a stable fail-closed status", async () => {
  const cases: Array<{
    overrides: Partial<SyncSubscriptionHandlerDependencies>;
    status: number;
    error: string;
  }> = [
    {
      overrides: { authenticate: () => Promise.reject(new Error("offline")) },
      status: 503,
      error: "authentication_unavailable",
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
    {
      overrides: { readSubscription: () => Promise.reject(new Error("db")) },
      status: 500,
      error: "subscription_readback_failed",
    },
  ];

  for (const testCase of cases) {
    const fixture = dependencies(testCase.overrides);
    const response = await createSyncSubscriptionHandler(fixture.value)(
      request(),
    );
    assertEquals(response.status, testCase.status);
    assertEquals(await response.json(), { error: testCase.error });
  }
});

for (const mode of ["denied", "unknown", "thrown"]) {
  Deno.test(`admission ${mode} stops all provider and snapshot work`, async () => {
    const fixture = dependencies();
    const logged: unknown[][] = [];
    const value = {
      ...fixture.value,
      admitRefresh: () => {
        fixture.calls.push("admit");
        if (mode === "thrown") return Promise.reject(new Error("private"));
        return Promise.resolve(
          mode === "denied" ? { admitted: false, retryAfterSeconds: 17 } : null,
        );
      },
      onError: (...args: unknown[]) => {
        logged.push(args);
      },
    };
    const response = await createSyncSubscriptionHandler(value)(request());
    assertEquals(response.status, mode === "denied" ? 429 : 503);
    assertEquals(await response.json(), {
      error: mode === "denied"
        ? "subscription_refresh_rate_limited"
        : "subscription_refresh_unavailable",
    });
    assertEquals(
      response.headers.get("Retry-After"),
      mode === "denied" ? "17" : null,
    );
    assertEquals(response.headers.get("Cache-Control"), "no-store");
    assertEquals(response.headers.get("Access-Control-Allow-Origin"), null);
    assertEquals(fixture.calls, ["authenticate", "admit"]);
    assertEquals(logged, mode === "denied" ? [] : [["admit_refresh"]]);
  });
}

Deno.test("preflight, wrong method, and invalid auth spend no allowance", async () => {
  for (const method of ["OPTIONS", "GET"]) {
    const fixture = dependencies();
    const response = await createSyncSubscriptionHandler(fixture.value)(
      new Request("https://example.test", { method }),
    );
    assertEquals(response.status, method === "OPTIONS" ? 204 : 405);
    assertEquals(fixture.calls, []);
  }
  for (const identity of [null, "not-a-uuid"]) {
    const fixture = dependencies({
      authenticate: () => Promise.resolve(identity),
    });
    const response = await createSyncSubscriptionHandler(fixture.value)(
      request(),
    );
    assertEquals(response.status, 401);
    assertEquals(fixture.calls, []);
  }
  const fixture = dependencies();
  assertEquals(
    (await createSyncSubscriptionHandler(fixture.value)(
      new Request("https://example.test", { method: "POST" }),
    )).status,
    401,
  );
  assertEquals(fixture.calls, []);
});

Deno.test("malformed admission never permits provider work", async () => {
  for (
    const result of [{}, { admitted: true }, {
      admitted: false,
      retryAfterSeconds: 0,
    }]
  ) {
    const fixture = dependencies();
    const value = {
      ...fixture.value,
      // Exercise an untrusted runtime result without changing production types.
      admitRefresh: () =>
        Promise.resolve(result) as ReturnType<
          SyncSubscriptionHandlerDependencies["admitRefresh"]
        >,
    };
    const response = await createSyncSubscriptionHandler(value)(request());
    assertEquals(response.status, 503);
    assertEquals(fixture.calls, ["authenticate"]);
  }
});

Deno.test("native/server callers need no CORS for success, errors or OPTIONS", async () => {
  // No browser origins are allowed, including our own website.
  for (
    const origin of [null, "https://foreign.invalid", "https://unboundchat.net"]
  ) {
    for (const method of ["POST", "GET", "OPTIONS"]) {
      const handler = createSyncSubscriptionHandler(dependencies().value);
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
