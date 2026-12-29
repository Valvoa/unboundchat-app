// SPDX-License-Identifier: MIT
import { existsSync, readFileSync } from "node:fs";
/** A timebase has one origin. It never uses the system's calendar clock. */
export interface MonotonicClock {
  readonly id: string;
  now(): number;
}
// Linux exposes a boot ID, so live processes can share the same monotonic
// origin without repeatedly rebasing each other's leases. Elsewhere, a new
// process conservatively waits the saved remainder from its new origin.
const bootPath = "/proc/sys/kernel/random/boot_id";
const bootId = process.platform === "linux" && existsSync(bootPath) ? readFileSync(bootPath, "utf8").trim() : null;
export const monotonicClock: MonotonicClock = bootId
  ? { id: bootId, now: () => Number(process.hrtime.bigint() / 1000000n) }
  : { id: crypto.randomUUID(), now: () => performance.now() };
export interface SavedWait { clock: string; sampledAt: number; remaining: number; }
export function savedWait(clock: MonotonicClock, remaining: number): SavedWait {
  return { clock: clock.id, sampledAt: Math.floor(clock.now()), remaining };
}
/** Across restart, wait the saved remainder. Calendar time cannot prove elapsed time. */
export function rebaseWait(wait: SavedWait | undefined, clock: MonotonicClock, maximum: number, legacy = 0): SavedWait {
  if (!wait) return savedWait(clock, legacy);
  const elapsed = wait.clock === clock.id ? Math.max(0, Math.floor(clock.now()) - wait.sampledAt) : 0;
  return savedWait(clock, Math.max(0, Math.min(maximum, wait.remaining) - elapsed));
}
