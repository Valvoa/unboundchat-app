// SPDX-License-Identifier: MIT
import type { DeliveryStore } from "./store";

export const OUTBOUND_REPLAY_INTERVAL_MS = 30000;

/** Both transport activation and periodic replay use the durable ACK boundary. */
export function pendingOutbound(store: DeliveryStore, binding: string, after: number) {
  return store.db.query<{ sequence: number; delivery: string }, [string, number]>(`SELECT sequence,delivery FROM events e WHERE binding_id=? AND sequence>? AND delivery IS NOT NULL
    AND (NOT EXISTS(SELECT 1 FROM devices d WHERE d.binding_id=e.binding_id) OR EXISTS(SELECT 1 FROM devices d WHERE d.binding_id=e.binding_id AND d.ack<e.sequence))
    ORDER BY sequence LIMIT 100`).all(binding, after);
}
