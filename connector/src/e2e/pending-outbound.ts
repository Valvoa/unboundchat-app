// SPDX-License-Identifier: MIT
import type { DeliveryStore } from "../core/store";
import { pendingOutbound } from "../core/outbound-replay";
import type { OutboundDelivery } from "../core/app-transport";
import type { E2EAppTransport } from "./transport";

/** Seal synchronously before enabling live publication so replies accepted
 * during activation cannot overtake saved events. The durable published marker
 * makes timer/ready overlap safe. */
export function queuePendingOutbound(core: DeliveryStore, binding: string, transport: E2EAppTransport): () => void {
  const started = performance.now();
  let after = 0, count = 0;
  for (;;) {
    const rows = pendingOutbound(core, binding, after);
    for (const row of rows) {
      const delivery: OutboundDelivery = JSON.parse(row.delivery);
      if (!transport.store.get(binding, "published", delivery.event.eventId)) {
        transport.publish(delivery);
        count++;
      }
      after = row.sequence;
    }
    if (rows.length < 100) break;
  }
  // The runtime calls this only after its initial authenticated flush. Ops
  // records deliberately allow one numeric field, so duration has its own code.
  return () => {
    if (!count) return;
    core.log("outbound_ready_flushed", count);
    core.log("outbound_ready_flush_elapsed_ms", Math.max(0, Math.round(performance.now() - started)));
  };
}
