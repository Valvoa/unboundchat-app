// SPDX-License-Identifier: MIT
export interface WakePayload {
  eventType: "unbound_relay_event";
  gatewayId: string;
  channelId: string;
  eventId: string;
  cursor: number;
}

export type PushRetryScope = "job" | "provider";

export type PushRetryFloor = "standard" | "quota";

export type PushDeliveryResult = PushDeliveryOutcome & {
  /** Missing evidence is conservatively unknown for alternate trusted senders. */
  messageDispatched?: boolean;
  ioSettlement?: "settled" | "unknown";
  /** Live owner observes exact late transport/body settlement; never persisted. */
  whenSettled?: Promise<void>; observeSettlement?: (observer: () => void) => void;
};

type PushDeliveryOutcome =
  | { outcome: "success" }
  | { outcome: "permanent_invalid_target" }
  | { outcome: "configuration" }
  | {
      outcome: "transient";
      scope?: PushRetryScope;
      floor?: PushRetryFloor;
      providerNotBefore?: number;
    };

export function buildWakePayload(input: {
  gatewayId: string;
  channelId: string;
  eventId: string;
  sequence: number;
}): WakePayload {
  return {
    eventType: "unbound_relay_event",
    gatewayId: input.gatewayId,
    channelId: input.channelId,
    eventId: input.eventId,
    cursor: input.sequence,
  };
}
