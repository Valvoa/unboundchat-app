// SPDX-License-Identifier: MIT
import {
  type PurchaseProof,
  purchaseProof,
  resolvePurchaseOwnership,
} from "./ownership.ts";
import { readBoundedBytes } from "../_shared/request_body.ts";
import type { RevenueCatSubscriptionSnapshot } from "../_shared/revenuecat_billing.ts";

import { isRefreshAdmission, type RefreshAdmission } from "./admission.ts";

const UUID_PATTERN =
  /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

export type SyncSubscriptionHandlerDependencies = {
  configured: boolean;
  authenticate(authHeader: string): Promise<string | null>;
  admitRefresh(userId: string): Promise<RefreshAdmission | null>;
  fetchCustomerInfo(userId: string): Promise<unknown>;
  parseCustomerInfo(
    userId: string,
    customerInfo: unknown,
  ): RevenueCatSubscriptionSnapshot;
  applySnapshot(snapshot: RevenueCatSubscriptionSnapshot): Promise<string>;
  readSubscription(userId: string): Promise<unknown>;
  findPurchaseAccounts?(sourceId: string): Promise<string[]>;
  onOwnership?(state: string): void;
  onError?(stage: string, error?: unknown): void;
  /** Server clock in epoch milliseconds; defaults to `Date.now`. */
  now?(): number;
};

function jsonResponse(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: {
      "Content-Type": "application/json",
      "Cache-Control": "no-store",
    },
  });
}

export function createSyncSubscriptionHandler(
  dependencies: SyncSubscriptionHandlerDependencies,
): (request: Request) => Promise<Response> {
  // Success answers carry the server's clock so the app can repair a saved
  // entitlement clock that a wrong device clock pushed into the future.
  const serverNowMs = (): number => (dependencies.now ?? Date.now)();
  return async (request: Request): Promise<Response> => {
    if (request.method === "OPTIONS") {
      return new Response(null, { status: 204 });
    }
    if (request.method !== "POST") {
      return jsonResponse({ error: "method_not_allowed" }, 405);
    }

    let proof: PurchaseProof | null = null;
    try {
      const body = await readBoundedBytes(request, 2048);
      if (body.length > 0) {
        proof = purchaseProof(JSON.parse(new TextDecoder().decode(body)));
        if (!proof) {
          return jsonResponse({ error: "unexpected_request_body" }, 400);
        }
      }
    } catch {
      return jsonResponse({ error: "unexpected_request_body" }, 400);
    }

    if (!dependencies.configured) {
      return jsonResponse({ error: "subscription_sync_not_configured" }, 503);
    }

    const authHeader = request.headers.get("authorization") ?? "";
    if (!/^Bearer [^\s]+$/i.test(authHeader)) {
      return jsonResponse({ error: "unauthorized" }, 401);
    }
    let userId: string | null;
    try {
      userId = await dependencies.authenticate(authHeader);
    } catch (error) {
      dependencies.onError?.("authenticate", error);
      return jsonResponse({ error: "authentication_unavailable" }, 503);
    }
    if (userId === null || !UUID_PATTERN.test(userId)) {
      return jsonResponse({ error: "unauthorized" }, 401);
    }

    let admission: unknown;
    try {
      admission = await dependencies.admitRefresh(userId);
    } catch {
      // Never pass transport errors, tokens, or account data to the logger.
      admission = null;
    }
    if (!isRefreshAdmission(admission)) {
      dependencies.onError?.("admit_refresh");
      return jsonResponse({ error: "subscription_refresh_unavailable" }, 503);
    }
    if (!admission.admitted) {
      const response = jsonResponse(
        { error: "subscription_refresh_rate_limited" },
        429,
      );
      response.headers.set("Retry-After", String(admission.retryAfterSeconds));
      return response;
    }

    let customerInfo: unknown;
    try {
      customerInfo = await dependencies.fetchCustomerInfo(userId);
    } catch (error) {
      dependencies.onError?.("fetch_customer_info", error);
      return jsonResponse({ error: "revenuecat_request_failed" }, 502);
    }

    let snapshot: RevenueCatSubscriptionSnapshot;
    try {
      snapshot = dependencies.parseCustomerInfo(userId, customerInfo);
    } catch (error) {
      dependencies.onError?.("parse_customer_info", error);
      return jsonResponse({ error: "invalid_revenuecat_response" }, 502);
    }

    let outcome: string;
    try {
      outcome = await dependencies.applySnapshot(snapshot);
    } catch (error) {
      dependencies.onError?.("apply_snapshot", error);
      return jsonResponse({ error: "subscription_update_failed" }, 500);
    }
    // Authentication can precede the deletion transaction. Its positively
    // terminal snapshot outcome must not read back former paid authority.
    if (outcome === "account_retired") {
      return jsonResponse({ error: "unauthorized" }, 401);
    }

    let subscription: unknown;
    try {
      subscription = await dependencies.readSubscription(userId);
    } catch (error) {
      dependencies.onError?.("read_subscription", error);
      return jsonResponse({ error: "subscription_readback_failed" }, 500);
    }
    if (proof) {
      try {
        const state = await resolvePurchaseOwnership(
          userId,
          customerInfo,
          subscription,
          proof,
          dependencies.fetchCustomerInfo,
          dependencies.findPurchaseAccounts,
        );
        dependencies.onOwnership?.(state);
        return jsonResponse({
          subscription,
          outcome,
          server_now_ms: serverNowMs(),
          ownership: {
            state,
            account_id: userId,
            store_transaction_id: proof.store_transaction_id,
          },
        });
      } catch (error) {
        dependencies.onError?.("purchase_ownership", error);
        return jsonResponse({ error: "purchase_ownership_unavailable" }, 502);
      }
    }
    return jsonResponse({
      subscription,
      outcome,
      server_now_ms: serverNowMs(),
    });
  };
}
