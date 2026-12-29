// SPDX-License-Identifier: MIT
import {
  createSupabaseUserClient,
  requireSupabasePublishableKey,
} from "../_shared/supabase_publishable.ts";
import {
  createSupabaseSecretClient,
  requireSupabaseSecretKey,
} from "../_shared/supabase_secret.ts";
import { liveSessionUser } from "../_shared/live_session.ts";
// Supabase Edge Function: sync-subscription
// Refreshes the authenticated caller's subscription from RevenueCat Customer
// Info. Clients never submit authoritative entitlement fields.

import { type SupabaseClient } from "@supabase/supabase-js";
import {
  fetchRevenueCatCustomerInfo,
  isRevenueCatSnapshotWriteOutcome,
  parseRevenueCatCustomerInfo,
  type RevenueCatSnapshotWriteOutcome,
  type RevenueCatSubscriptionSnapshot,
} from "../_shared/revenuecat_billing.ts";
import { createRefreshAdmission } from "./admission.ts";
import { createSyncSubscriptionHandler } from "./handler.ts";

function getRequiredEnv(name: string): string {
  const value = Deno.env.get(name)?.trim();
  if (!value) throw new Error(`${name} is not configured`);
  return value;
}

const SUPABASE_URL = getRequiredEnv("SUPABASE_URL");
const SUPABASE_PUBLIC_KEY = requireSupabasePublishableKey({
  allowLegacy: true,
});
const SUPABASE_SECRET_KEY = requireSupabaseSecretKey({ allowLegacy: true });
const REVENUECAT_API_KEY = Deno.env.get("REVENUECAT_SECRET_API_KEY")?.trim() ??
  Deno.env.get("REVENUECAT_REST_API_KEY")?.trim() ??
  "";

const serviceClient = createSupabaseSecretClient(
  SUPABASE_URL,
  SUPABASE_SECRET_KEY,
);

function fetchCustomerInfo(userId: string): Promise<unknown> {
  return fetchRevenueCatCustomerInfo(userId, REVENUECAT_API_KEY, {
    onRequestFailure(status) {
      console.error("sync-subscription: RevenueCat request failed", {
        status,
      });
    },
  });
}

async function applySnapshot(
  serviceClient: SupabaseClient,
  snapshot: RevenueCatSubscriptionSnapshot,
): Promise<RevenueCatSnapshotWriteOutcome> {
  const { data, error } = await serviceClient.rpc(
    "apply_revenuecat_subscription_snapshot",
    {
      p_user_id: snapshot.user_id,
      p_revenuecat_app_user_id: snapshot.revenuecat_app_user_id,
      p_plan_id: snapshot.plan_id,
      p_is_pro: snapshot.is_pro,
      p_status: snapshot.status,
      p_started_at: snapshot.subscription_started_at,
      p_expires_at: snapshot.subscription_expires_at,
      p_auto_renew: snapshot.auto_renew_enabled,
      p_store: snapshot.current_store,
      p_verified_at: snapshot.billing_verified_at,
      p_product_id: snapshot.revenuecat_product_id,
      p_entitlement_id: snapshot.revenuecat_entitlement_id,
      p_environment: snapshot.revenuecat_environment,
      p_app_id: null,
      p_observed_at_ms: snapshot.revenuecat_observed_at_ms,
      p_event_id: null,
      p_event_timestamp_ms: null,
      p_event_type: null,
    },
  );
  if (error) {
    console.error("sync-subscription: ordered snapshot write failed", {
      code: error.code,
    });
    throw new Error("subscription_update_failed");
  }
  if (!isRevenueCatSnapshotWriteOutcome(data)) {
    console.error("sync-subscription: invalid snapshot write outcome");
    throw new Error("subscription_update_failed");
  }
  return data;
}

async function authenticate(authHeader: string): Promise<string | null> {
  const authedClient = createSupabaseUserClient(
    SUPABASE_URL,
    SUPABASE_PUBLIC_KEY,
    authHeader,
  );
  return liveSessionUser(authedClient);
}

async function readSubscription(userId: string): Promise<unknown> {
  const { data: subscription, error: selectError } = await serviceClient
    .from("user_subscriptions")
    .select()
    .eq("user_id", userId)
    .single();
  if (selectError) {
    console.error("sync-subscription: subscription readback failed", {
      code: selectError.code,
    });
    throw new Error("subscription_readback_failed");
  }
  return subscription;
}

const handler = createSyncSubscriptionHandler({
  configured: REVENUECAT_API_KEY.length > 0,
  authenticate,
  admitRefresh: createRefreshAdmission(serviceClient),
  fetchCustomerInfo,
  parseCustomerInfo: parseRevenueCatCustomerInfo,
  applySnapshot: (snapshot) => applySnapshot(serviceClient, snapshot),
  readSubscription,
  async findPurchaseAccounts(sourceId) {
    const { data, error } = await serviceClient.from("user_subscriptions")
      .select("user_id").eq("revenuecat_app_user_id", sourceId)
      .eq("billing_source", "revenuecat").eq("is_pro", true).limit(2);
    if (error) throw new Error("purchase_owner_read_failed");
    return (data ?? []).map((row) => row.user_id);
  },
  onOwnership(state) {
    console.log(JSON.stringify({
      event: `billing.purchase_ownership.${
        state === "confirmed"
          ? "ok"
          : state === "other_account"
          ? "blocked"
          : "observed"
      }`,
      code: state === "other_account"
        ? "subscription_purchase_other_account"
        : state === "confirmed"
        ? "subscription_purchase_confirmed"
        : "subscription_purchase_ownership_unknown",
      error_type: "none",
    }));
  },
  onError(stage) {
    console.error(JSON.stringify({
      event: "billing.subscription_sync.failed",
      code: stage === "purchase_ownership"
        ? "subscription_purchase_link_failed"
        : "subscription_server_refresh_failed",
      error_type: "BillingError",
      stage,
    }));
  },
});

Deno.serve(handler);
