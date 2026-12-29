// SPDX-License-Identifier: MIT
/** Only peer-issued times receive the mailbox one-minute tolerance. No expiry grace. */
export const PROTOCOL_CLOCK_SKEW_TOLERANCE_MS = 60000;
export class ProtocolClockSkewError extends Error {
  constructor(readonly clockSkewMs: number) { super("clock_skew"); }
}
export type ProtocolTimestampSource = "peer" | "self";
export function checkProtocolTime(issued: number, expires: number, now: number, source: ProtocolTimestampSource, maxWindowMs = 600000, expiredReason = "pair_expired"): void {
  if (expires <= issued || expires - issued > maxWindowMs || now >= expires || source === "self" && now < issued) throw Error(expiredReason);
  if (issued - now > PROTOCOL_CLOCK_SKEW_TOLERANCE_MS) throw new ProtocolClockSkewError(issued - now);
}
