// SPDX-License-Identifier: MIT
import { readBoundedBytes, RequestBodyError } from "../_shared/request_body.ts";
import type {
  AcceptedWebhookEvent,
  RevenueCatSnapshotWriteOutcome,
  RevenueCatSubscriptionSnapshot,
  RevenueCatWebhookEventShape,
  WebhookEventValidation,
} from "../_shared/revenuecat_billing.ts";
import {
  describeRevenueCatWebhookEventShape,
  revenueCatWebhookEventIdForUser,
} from "../_shared/revenuecat_billing.ts";

export const MAX_REVENUECAT_WEBHOOK_BYTES = 256 * 1024;

export type RevenueCatWebhookHandlerDependencies = {
  configured: boolean;
  authorize(authHeader: string | null): boolean;
  verifySignature(
    rawBody: Uint8Array,
    signature: string | null,
  ): Promise<boolean>;
  validateEvent(payload: unknown): WebhookEventValidation;
  fetchCustomerInfo(userId: string): Promise<unknown>;
  parseCustomerInfo(
    userId: string,
    customerInfo: unknown,
  ): RevenueCatSubscriptionSnapshot;
  applySnapshot(
    snapshot: RevenueCatSubscriptionSnapshot,
    event: AcceptedWebhookEvent,
  ): Promise<RevenueCatSnapshotWriteOutcome>;
  onIgnored?(reason: string, shape: RevenueCatWebhookEventShape): void;
  onProcessed?(
    event: AcceptedWebhookEvent,
    snapshot: RevenueCatSubscriptionSnapshot,
    outcome: RevenueCatSnapshotWriteOutcome,
    shape: RevenueCatWebhookEventShape,
  ): void;
  onError?(stage: string, error: unknown): void;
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

export function verifyWebhookBearer(
  authHeader: string | null,
  secret: string,
): boolean {
  if (authHeader === null || secret.length === 0) return false;

  const actual = new TextEncoder().encode(authHeader);
  const expected = new TextEncoder().encode(`Bearer ${secret}`);
  let difference = actual.length ^ expected.length;
  const length = Math.max(actual.length, expected.length);

  for (let index = 0; index < length; index += 1) {
    difference |= (actual[index] ?? 0) ^ (expected[index] ?? 0);
  }

  return difference === 0;
}

export function createRevenueCatWebhookHandler(
  dependencies: RevenueCatWebhookHandlerDependencies,
): (request: Request) => Promise<Response> {
  return async (request: Request): Promise<Response> => {
    if (request.method === "OPTIONS") {
      return new Response(null, { status: 204 });
    }
    if (request.method !== "POST") {
      return jsonResponse({ error: "method_not_allowed" }, 405);
    }
    if (!dependencies.configured) {
      return jsonResponse({ error: "webhook_not_configured" }, 503);
    }
    if (!dependencies.authorize(request.headers.get("authorization"))) {
      return jsonResponse({ error: "unauthorized" }, 401);
    }

    let rawBody: Uint8Array;
    try {
      rawBody = await readBoundedBytes(
        request,
        MAX_REVENUECAT_WEBHOOK_BYTES,
      );
    } catch (error) {
      const tooLarge = error instanceof RequestBodyError &&
        error.code === "REQUEST_TOO_LARGE";
      return jsonResponse(
        { error: tooLarge ? "request_too_large" : "invalid_payload" },
        tooLarge ? 413 : 400,
      );
    }

    let signatureValid: boolean;
    try {
      signatureValid = await dependencies.verifySignature(
        rawBody,
        request.headers.get("x-revenuecat-webhook-signature"),
      );
    } catch (error) {
      dependencies.onError?.("verify_signature", error);
      return jsonResponse({ error: "invalid_signature" }, 401);
    }
    if (!signatureValid) {
      return jsonResponse({ error: "invalid_signature" }, 401);
    }

    let payload: unknown;
    try {
      payload = JSON.parse(
        new TextDecoder("utf-8", { fatal: true }).decode(rawBody),
      );
    } catch {
      return jsonResponse({ error: "invalid_payload" }, 400);
    }

    const validation = dependencies.validateEvent(payload);
    const shape = describeRevenueCatWebhookEventShape(payload);
    if (!validation.accepted) {
      dependencies.onIgnored?.(validation.reason, shape);
      return jsonResponse({ success: true, ignored: validation.reason });
    }

    const { event } = validation;
    const outcomes: RevenueCatSnapshotWriteOutcome[] = [];
    const processedAccounts: Array<{
      event: AcceptedWebhookEvent;
      snapshot: RevenueCatSubscriptionSnapshot;
      outcome: RevenueCatSnapshotWriteOutcome;
    }> = [];
    for (const userId of event.affectedUserIds) {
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

      // The writer dedupes by event ID. A transfer needs one stable key for
      // each account so a retry can skip finished writes and resume the rest.
      const accountEvent = event.transferAccounts === null ? event : {
        ...event,
        eventId: await revenueCatWebhookEventIdForUser(
          event.eventId,
          userId,
        ),
        userId,
      };
      let outcome: RevenueCatSnapshotWriteOutcome;
      try {
        outcome = await dependencies.applySnapshot(snapshot, accountEvent);
      } catch (error) {
        dependencies.onError?.("apply_snapshot", error);
        return jsonResponse({ error: "subscription_update_failed" }, 500);
      }

      outcomes.push(outcome);
      processedAccounts.push({ event: accountEvent, snapshot, outcome });
    }

    const outcome = outcomes.includes("applied")
      ? "applied"
      : outcomes.includes("stale")
      ? "stale"
      : outcomes.every((value) => value === "account_retired")
      ? "account_retired"
      : "duplicate";
    for (const processed of processedAccounts) {
      dependencies.onProcessed?.(
        processed.event,
        processed.snapshot,
        processed.outcome,
        shape,
      );
    }
    return jsonResponse({ success: true, outcome });
  };
}
