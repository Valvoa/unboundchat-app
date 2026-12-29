// SPDX-License-Identifier: MIT
import type { AppTransport } from "./app-transport";
import type { DeliveryStore } from "./store";
import { E2ERuntime } from "../e2e/runtime";
import { E2EAppTransport } from "../e2e/transport";
import type { ActionLedger } from "../e2e/ledger";
import { requireValue } from "../shared/errors";

/** Engines share the exact witnessed ledger used by the stock socket dispatcher.
 * An RPC receipt is the ACK. A lost RPC reply never authorizes a second send.
 */
export function secureEngineTransport(transport: AppTransport): boolean {
  return transport instanceof E2ERuntime || transport instanceof E2EAppTransport || !!transport.dispatchSecure || !!transport.secureLedger;
}

export function engineLedger(transport: AppTransport, binding: string, store: DeliveryStore): ActionLedger {
  const ledger = transport instanceof E2ERuntime
    ? transport.entries.get(binding)?.transport?.services.ledger
    : transport instanceof E2EAppTransport ? transport.services.ledger : transport.secureLedger?.(binding);
  if (!ledger || ledger.binding !== binding) { store.log("openclaw_secure_dispatch_blocked"); store.log("openclaw_error_type_gateway"); }
  requireValue(ledger && ledger.binding === binding, "witness_required", 503);
  if (ledger.store.db !== store.db) { store.log("openclaw_secure_dispatch_blocked"); store.log("openclaw_error_type_gateway"); }
  requireValue(ledger.store.db === store.db, "secure_store_mismatch", 503);
  return ledger;
}

