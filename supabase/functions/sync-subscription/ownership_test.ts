// SPDX-License-Identifier: MIT
import { assertEquals } from "@std/assert";
import { createSyncSubscriptionHandler } from "./handler.ts";
import {
  parseRevenueCatCustomerInfo,
  PRO_ANDROID_YEARLY_PRODUCT_ID as product,
} from "../_shared/revenuecat_billing.ts";

const account = "11111111-1111-4111-8111-111111111111";
const other = "22222222-2222-4222-8222-222222222222";
function customer(
  transaction: string | null,
  options: Record<string, unknown> = {},
) {
  return {
    request_date_ms: Date.now(),
    subscriber: {
      original_app_user_id: account,
      entitlements: transaction
        ? { "UnboundChat Pro": { product_identifier: product } }
        : {},
      subscriptions: transaction
        ? {
          [product]: {
            store_transaction_id: transaction,
            store: "play_store",
            is_sandbox: false,
            expires_date: "2099-10-01T00:00:00Z",
            ...options,
          },
        }
        : {},
    },
  };
}
for (
  const scenario of [
    "confirmed",
    "pending",
    "unrelatedPro",
    "otherAccount",
    "anonymousOwner",
    "unclaimed",
    "sandbox",
    "refunded",
    "readbackDenied",
    "malformed",
    "sourceUnavailable",
  ]
) {
  Deno.test(`purchase ownership: ${scenario}`, async () => {
    const logs: string[] = [];
    const c = customer(
      scenario === "pending" || scenario === "otherAccount" ||
        scenario === "anonymousOwner" ||
        scenario === "unclaimed" || scenario === "sourceUnavailable"
        ? null
        : scenario === "unrelatedPro"
        ? "other-purchase"
        : "device-purchase",
      scenario === "sandbox"
        ? { is_sandbox: true }
        : scenario === "refunded"
        ? { refunded_at: "2026-10-01T00:00:00Z" }
        : {},
    );
    const subscription = parseRevenueCatCustomerInfo(account, c);
    const handler = createSyncSubscriptionHandler({
      configured: true,
      authenticate: async () => account,
      admitRefresh: async () => ({ admitted: true, retryAfterSeconds: 0 }),
      fetchCustomerInfo: async (id) => {
        if (id === account) return c;
        if (scenario === "sourceUnavailable") throw new Error("private-canary");
        return customer("device-purchase");
      },
      findPurchaseAccounts: async () =>
        scenario === "anonymousOwner" ? [other] : [],
      parseCustomerInfo: parseRevenueCatCustomerInfo,
      applySnapshot: async () => "applied",
      readSubscription: async () => ({
        ...subscription,
        ...(scenario === "readbackDenied" ? { is_pro: false } : {}),
      }),
      onError: (stage) => logs.push(stage),
    });
    const response = await handler(
      new Request("https://local.test/sync-subscription", {
        method: "POST",
        headers: { authorization: "Bearer test" },
        body: JSON.stringify(
          scenario === "malformed" ? { is_pro: true } : {
            product_id: product,
            store_transaction_id: "device-purchase",
            source_app_user_id:
              scenario === "otherAccount" || scenario === "sourceUnavailable"
                ? other
                : "$RCAnonymousID:device",
          },
        ),
      }),
    );
    assertEquals(
      response.status,
      scenario === "malformed"
        ? 400
        : scenario === "sourceUnavailable"
        ? 502
        : 200,
    );
    const body = await response.json();
    if (response.status === 200) {
      assertEquals(body.ownership, {
        state: scenario === "confirmed"
          ? "confirmed"
          : scenario === "otherAccount" || scenario === "anonymousOwner"
          ? "other_account"
          : "pending",
        account_id: account,
        store_transaction_id: "device-purchase",
      });
    }
    assertEquals(
      logs,
      scenario === "sourceUnavailable" ? ["purchase_ownership"] : [],
    );
  });
}
