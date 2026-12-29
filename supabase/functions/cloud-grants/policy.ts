// SPDX-License-Identifier: MIT
import {
  canonicalProProductId,
  isProProductForStore,
  PRO_ENTITLEMENT_ID,
} from "../_shared/revenuecat_billing.ts";

export const DAY = 86400;
export type CloudPlan = "free" | "personal" | "family" | "legacy_pro";
export interface BillingState {
  plan: CloudPlan;
  paid_until: number;
  revoked_at: number;
}

/** Seven days of service grace, then thirty days of download/delete only.
 * Refunds skip grace. The original cutoff is retained on repeated webhooks.
 */
export function servicePolicy(b: BillingState, now: number) {
  const paid = b.plan !== "free" && b.revoked_at === 0 &&
    now < b.paid_until + 7 * DAY;
  const downloadUntil = b.plan === "free"
    ? 0
    : (b.revoked_at || b.paid_until + 7 * DAY) + 30 * DAY;
  const archived = paid || now < downloadUntil;
  const phase = paid
    ? now < b.paid_until ? "active" : "grace"
    : archived
    ? "download"
    : "free";
  const boundary = paid
    ? b.paid_until + 7 * DAY
    : archived
    ? downloadUntil
    : now + 900;
  return {
    phase,
    exp: Math.min(now + 900, boundary),
    download_until: downloadUntil,
    limits: {
      storage_bytes: archived ? 50_000_000_000 : 268_435_456,
      history_days: archived ? 365 : 7,
      devices: paid ? 10 : 2,
      servers: paid ? 5 : 1,
      members: b.plan === "family" || b.plan === "legacy_pro" ? 6 : 1,
      full_history: archived,
      offline_alerts: paid,
      paid_writes: paid,
    },
  };
}

export interface CatalogEntry {
  product: string;
  entitlement: string;
  store: string;
  plan: "personal" | "family";
}

/** Cloud store ids are deployment config; no guessed SKU can grant service. */
export function planForEvent(
  e: Record<string, unknown>,
  catalog: CatalogEntry[],
): CloudPlan {
  const ids = Array.isArray(e.entitlement_ids) ? e.entitlement_ids : [];
  const store = String(e.store).toLowerCase();
  const product = String(e.product_id);
  const entry = catalog.find((c) =>
    c.product === product && c.store === store && ids.includes(c.entitlement)
  );
  if (entry) return entry.plan;
  const proProduct = canonicalProProductId(
    product,
    typeof e.product_plan_identifier === "string"
      ? e.product_plan_identifier
      : null,
  );
  if (
    ids.includes(PRO_ENTITLEMENT_ID) && isProProductForStore(proProduct, store)
  ) return "legacy_pro";
  throw new Error("cloud_product_rejected");
}
