// SPDX-License-Identifier: MIT
import { parseRevenueCatCustomerInfo } from "../_shared/revenuecat_billing.ts";

export interface PurchaseProof {
  product_id: string;
  store_transaction_id: string;
  source_app_user_id: string;
}
export type PurchaseOwnershipState = "confirmed" | "other_account" | "pending";

export function purchaseProof(value: unknown): PurchaseProof | null {
  if (typeof value !== "object" || value === null || Array.isArray(value)) {
    return null;
  }
  const p = value as Record<string, unknown>;
  if (Object.keys(p).length !== 3) return null;
  for (
    const key of ["product_id", "store_transaction_id", "source_app_user_id"]
  ) {
    if (
      typeof p[key] !== "string" || p[key].length < 1 || p[key].length > 512
    ) return null;
  }
  return p as unknown as PurchaseProof;
}

/** An SDK identity/alias or an unrelated paid product is never purchase proof. */
export function holdsPurchase(
  userId: string,
  customer: unknown,
  proof: PurchaseProof,
): boolean {
  const snapshot = parseRevenueCatCustomerInfo(userId, customer);
  if (!snapshot.is_pro || snapshot.current_store !== "play_store") return false;
  const c = customer as {
    subscriber?: {
      entitlements?: Record<string, { product_identifier?: string }>;
      subscriptions?: Record<string, { store_transaction_id?: unknown }>;
    };
  };
  const rawProduct = c.subscriber?.entitlements?.["UnboundChat Pro"]
    ?.product_identifier;
  return rawProduct != null &&
    c.subscriber?.subscriptions?.[rawProduct]?.store_transaction_id ===
      proof.store_transaction_id &&
    snapshot.revenuecat_product_id === proof.product_id;
}

export async function resolvePurchaseOwnership(
  userId: string,
  customer: unknown,
  subscription: unknown,
  proof: PurchaseProof,
  fetchCustomer: (id: string) => Promise<unknown>,
  findAccounts: (sourceId: string) => Promise<string[]> = async () => [],
): Promise<PurchaseOwnershipState> {
  const row = subscription as Record<string, unknown> | null;
  if (
    holdsPurchase(userId, customer, proof) && row?.user_id === userId &&
    row.is_pro === true && row.billing_source === "revenuecat" &&
    row.revenuecat_product_id === proof.product_id
  ) return "confirmed";
  // RevenueCat may retain the original anonymous ID after an account owns a
  // purchase. The ordered billing ledger supplies candidates, never authority;
  // verify the exact transaction with the provider for each bounded candidate.
  const candidates = new Set(
    (await findAccounts(proof.source_app_user_id)).slice(0, 2),
  );
  if (
    /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(
      proof.source_app_user_id,
    )
  ) {
    candidates.add(proof.source_app_user_id);
  }
  for (const candidate of candidates) {
    if (
      candidate !== userId &&
      holdsPurchase(candidate, await fetchCustomer(candidate), proof)
    ) return "other_account";
  }
  return "pending";
}
