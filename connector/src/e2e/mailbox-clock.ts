// SPDX-License-Identifier: MIT
import { PROTOCOL_CLOCK_SKEW_TOLERANCE_MS } from "./protocol-time";
import { monotonicClock, type MonotonicClock } from "../shared/clock";

/** The relay enforces nonce age on its clock; clients allow bounded skew. */
export function checkMailboxChallengeTime(issued: number, expires: number, now: number): void {
  if (expires <= issued || expires - issued > 60000) throw Error("challenge_lifetime_invalid");
  if (Math.abs(issued - now) > PROTOCOL_CLOCK_SKEW_TOLERANCE_MS) throw Error("challenge_clock_skew");
  if (expires <= now) throw Error("challenge_expired");
}

/** Socket-local relay time also owns session and HTTPS blob proof deadlines. */
export class MailboxAuthClock {
  private readonly started: number;
  constructor(readonly issued: number, readonly challengeExpires: number, private readonly clock: MonotonicClock = monotonicClock) {
    this.started = clock.now();
  }
  now(): number { return this.issued + Math.max(0, Math.floor(this.clock.now() - this.started)); }
  blobDeadline(sessionExpires: number): number {
    // Integer monotonic and relay wall clocks can tick in different phases,
    // putting this estimate 1 ms ahead. Stay inside the relay's strict 60 s cap.
    return Math.min(sessionExpires, this.now() + 60000 - 1);
  }
  sessionDeadline(expires: number): number {
    if (this.now() >= this.challengeExpires || expires <= this.now() || expires > this.challengeExpires + 600000) throw Error("session_lifetime_invalid");
    // Retire locally by ten minutes from the challenge, before server expiry.
    return Math.min(expires, this.issued + 600000);
  }
}
