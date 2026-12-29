// SPDX-License-Identifier: MIT
import { ProtocolClockSkewError } from "../../../protocol/reference/ts/protocol-time";
export type { ProtocolTimestampSource } from "../../../protocol/reference/ts/protocol-time";
export { checkProtocolTime, ProtocolClockSkewError, PROTOCOL_CLOCK_SKEW_TOLERANCE_MS } from "../../../protocol/reference/ts/protocol-time";

/** Existing connector exports have code/count fields: this fixed code names
 * the numeric clockSkewMs sample without changing the ops storage format. */
export function logProtocolClockSkew(error: unknown, log: (code: string, count?: number) => void): void {
  if (error instanceof ProtocolClockSkewError) log("clock_skew_ms", error.clockSkewMs);
}
