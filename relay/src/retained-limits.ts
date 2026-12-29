// SPDX-License-Identifier: MIT
export const MAX_GAP_BYTES = 4 * 1024 * 1024;
/** Finite historical storage and fair active admission policy. */
export const MAX_RETAINED_EVENTS = 100000;
export const MAX_CHANNEL_RETAINED_EVENTS = 10000;
export const MAX_RETAINED_RECEIPTS = 100000;
export const MAX_CHANNEL_RETAINED_RECEIPTS = 10000;
// SQL plus the reserved KV gap budget stays within the gateway envelope.
export const MAX_RETAINED_BYTES = 256 * 1024 * 1024 - MAX_GAP_BYTES;
export const MAX_CHANNEL_RETAINED_BYTES = 16 * 1024 * 1024;
export const MAX_CHANNEL_ACTIVE_EVENTS = 128;
export const MAX_CHANNEL_ACTIVE_BYTES = 512 * 1024;
export const MAX_CHANNEL_INBOUND_QUEUE = 64;

/** Injectable ceilings keep the production policy and small-cap tests identical. */
export const retainedLimits = {
  events: MAX_RETAINED_EVENTS, channelEvents: MAX_CHANNEL_RETAINED_EVENTS,
  receipts: MAX_RETAINED_RECEIPTS, channelReceipts: MAX_CHANNEL_RETAINED_RECEIPTS,
  bytes: MAX_RETAINED_BYTES, channelBytes: MAX_CHANNEL_RETAINED_BYTES,
};
export type RetainedLimits = typeof retainedLimits;

// Temporary room while a saved ranking is built. These are hard bounds, not
// a larger history target. The slot reserve covers every page of all capped
// event/receipt/message tables; pages advance on each reserved admission.
export const RANK_PAGE_ROWS = 80;
export const CHANNEL_RANK_RESERVE = 2048;
export const GATEWAY_RANK_RESERVE = 4096;
export const CHANNEL_RANK_BYTE_RESERVE = 8 * 1024 * 1024;
export const GATEWAY_RANK_BYTE_RESERVE = 64 * 1024 * 1024;
