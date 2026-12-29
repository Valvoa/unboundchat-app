// SPDX-License-Identifier: MIT
// Supabase Edge Function for RevenueCat webhooks.
// Webhook events authenticate and trigger an authoritative Customer Info refresh;
// event type alone never grants entitlement.

import type { SupabaseClient } from "@supabase/supabase-js";
import { requireSupabaseSecretKey } from "../_shared/supabase_secret.ts";
import { createOperatorClient } from "../_shared/operator_client.ts";
import {
  fetchRevenueCatCustomerInfo,
  isRevenueCatSnapshotWriteOutcome,
  parseRevenueCatCustomerInfo,
  type RevenueCatSnapshotWriteOutcome,
  type RevenueCatSubscriptionSnapshot,
  validateRevenueCatWebhookEvent,
  verifyRevenueCatWebhookSignature,
} from "../_shared/revenuecat_billing.ts";
import {
  createRevenueCatWebhookHandler,
  verifyWebhookBearer,
} from "./handler.ts";

const REVENUECAT_WEBHOOK_AUTH =
  Deno.env.get("REVENUECAT_WEBHOOK_AUTH")?.trim() ??
    "";
const REVENUECAT_WEBHOOK_SIGNING_SECRET = Deno.env.get(
  "REVENUECAT_WEBHOOK_SIGNING_SECRET",
)?.trim() ?? "";
const REVENUECAT_API_KEY = Deno.env.get("REVENUECAT_SECRET_API_KEY")?.trim() ??
  Deno.env.get("REVENUECAT_REST_API_KEY")?.trim() ??
  "";
const REVENUECAT_PRO_APP_IDS = new Set(
  (Deno.env.get("REVENUECAT_PRO_APP_IDS") ?? "")
    .split(",")
    .map((value) => value.trim())
    .filter(Boolean),
);
const SUPABASE_URL = Deno.env.get("SUPABASE_URL")?.trim() ?? "";
const SUPABASE_SECRET_KEY = requireSupabaseSecretKey();

const database = createOperatorClient(
  SUPABASE_URL,
  SUPABASE_SECRET_KEY,
  () => {
    console.error(
      JSON.stringify({
        event: "billing.configuration.failed",
        error_type: "ConfigurationError",
        code: "billing_database_key_missing",
      }),
    );
  },
);

function isConfigured(): boolean {
  return Boolean(
    REVENUECAT_WEBHOOK_AUTH &&
      REVENUECAT_WEBHOOK_SIGNING_SECRET &&
      REVENUECAT_API_KEY &&
      REVENUECAT_PRO_APP_IDS.size > 0 &&
      SUPABASE_URL &&
      database,
  );
}

function fetchCustomerInfo(userId: string): Promise<unknown> {
  return fetchRevenueCatCustomerInfo(userId, REVENUECAT_API_KEY, {
    onRequestFailure(status) {
      console.error(
        JSON.stringify({
          event: "billing.customer_info.failed",
          error_type: "ProviderError",
          code: "billing_customer_info_failed",
          status,
        }),
      );
    },
  });
}

async function applySnapshot(
  serviceClient: SupabaseClient,
  snapshot: RevenueCatSubscriptionSnapshot,
  event: {
    eventId: string;
    eventTimestampMs: number;
    eventType: string;
    appId: string;
  },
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
      p_app_id: event.appId,
      p_observed_at_ms: snapshot.revenuecat_observed_at_ms,
      p_event_id: event.eventId,
      p_event_timestamp_ms: event.eventTimestampMs,
      p_event_type: event.eventType,
    },
  );
  if (error) {
    console.error(
      JSON.stringify({
        event: "billing.snapshot.failed",
        error_type: "DatabaseError",
        code: "billing_snapshot_failed",
      }),
    );
    throw new Error("subscription_update_failed");
  }
  if (!isRevenueCatSnapshotWriteOutcome(data)) {
    console.error(
      JSON.stringify({
        event: "billing.snapshot.failed",
        error_type: "DatabaseError",
        code: "billing_snapshot_outcome_invalid",
      }),
    );
    throw new Error("subscription_update_failed");
  }
  return data;
}

export const revenueCatWebhookHandler = createRevenueCatWebhookHandler({
  configured: isConfigured(),
  authorize: (authHeader) =>
    verifyWebhookBearer(authHeader, REVENUECAT_WEBHOOK_AUTH),
  verifySignature: (rawBody, signature) =>
    verifyRevenueCatWebhookSignature(
      rawBody,
      signature,
      REVENUECAT_WEBHOOK_SIGNING_SECRET,
    ),
  validateEvent: (payload) =>
    validateRevenueCatWebhookEvent(payload, REVENUECAT_PRO_APP_IDS),
  fetchCustomerInfo,
  parseCustomerInfo: parseRevenueCatCustomerInfo,
  applySnapshot: (snapshot, event) => applySnapshot(database!, snapshot, event),
  onIgnored(reason, shape) {
    console.log(
      JSON.stringify({
        event: "billing.webhook.observed",
        code: "billing_event_ignored",
        reason,
        shape,
      }),
    );
  },
  onProcessed(event, snapshot, outcome, shape) {
    console.log(
      JSON.stringify({
        event: "billing.webhook.ok",
        code: "billing_event_processed",
        event_type: shape.event_type,
        outcome,
        is_pro: snapshot.is_pro,
        shape,
      }),
    );
  },
  onError(stage) {
    console.error(
      JSON.stringify({
        event: "billing.webhook.failed",
        error_type: "BillingError",
        code: "billing_request_failed",
        stage,
      }),
    );
  },
});
