// SPDX-License-Identifier: MIT
import type { WorkBudgetProfile } from "./contracts";
import { monotonicClock } from "../shared/clock";

type Reason = "wake" | "fallback" | "catchup" | "more";
/** Scheduling only: the transport's persisted WorkBudget admits every fetch. */
export class HostedMailboxPump {
  private negotiated = false;
  private generation = 0;
  private senders = new Set<string>();
  private readonly dirty = new Map<string, Reason>();
  private readonly inFlight = new Set<string>();
  private readonly fetched = new Map<string, number>();
  private fallbackAt = 0;
  private deferredUntil = 0;
  private leading: ReturnType<typeof setTimeout> | undefined;
  private retry: ReturnType<typeof setTimeout> | undefined;
  private closed = false;
  constructor(private readonly schedule: () => void, private readonly log: (code: string, count?: number) => void,
    private readonly now: () => number = () => monotonicClock.now()) {}

  get foregroundPending(): boolean { return !this.closed && this.dirty.size > 0 && this.now() >= this.deferredUntil; }

  reset(negotiated: boolean, senders: string[]): void {
    this.generation++;
    this.cancelTimers(); this.closed = false;
    this.negotiated = negotiated; this.senders = new Set(senders); this.dirty.clear(); this.fetched.clear(); this.deferredUntil = 0;
    this.fallbackAt = this.now() + (negotiated ? 60000 : 15000);
    for (const sender of senders) this.dirty.set(sender, negotiated ? "catchup" : "fallback");
    this.log(negotiated ? "mailbox_wake_negotiated" : "mailbox_wake_unsupported", 1);
    this.log(negotiated ? "mailbox_work_budget_connected_connector" : "mailbox_work_budget_default", 1);
  }
  wake(sender: string): void {
    if (this.closed) return;
    this.log("mailbox_wake_received", 1);
    // Already dirty: the pending fetch covers it. In flight: the relay may have
    // read that batch before this envelope committed, so exactly one follow-up
    // fetch is required (run() clears dirty before awaiting the poll).
    if (!this.senders.has(sender) || this.dirty.has(sender)) return;
    this.dirty.set(sender, "wake");
    // Leading edge: later wakes never push the deadline out.
    if (!this.leading) {
      this.leading = setTimeout(() => { this.leading = undefined; if (!this.closed) this.schedule(); }, 25);
      this.leading.unref();
    }
  }
  async run(senders: string[], poll: (sender: string, profile: WorkBudgetProfile) => Promise<boolean>, retryDelay: (profile: WorkBudgetProfile) => number): Promise<void> {
    if (this.closed) return;
    const generation = this.generation;
    const profile: WorkBudgetProfile = this.negotiated ? "connected_connector" : "default";
    const allowed = new Set(senders), now = this.now();
    for (const sender of this.dirty.keys()) if (!allowed.has(sender)) this.dirty.delete(sender);
    if (now >= this.fallbackAt) {
      this.fallbackAt = now + (this.negotiated ? 60000 : 15000);
      for (const sender of senders) {
        if (this.negotiated && now - (this.fetched.get(sender) ?? -Infinity) < 60000) continue;
        if (!this.dirty.has(sender)) this.dirty.set(sender, "fallback");
      }
    }
    if (now < this.deferredUntil) return;
    while (this.dirty.size && !this.closed) {
      // Round-robin passes keep a paginated sender from starving its peers.
      for (const [sender, reason] of [...this.dirty]) {
        const delay = retryDelay(profile);
        if (delay > 0) { this.defer(delay); return; }
        // Delete before the await: a wake during this fetch stays dirty and gets
        // one coalesced follow-up; a burst of wakes still causes only one.
        this.dirty.delete(sender); this.inFlight.add(sender);
        this.log(`mailbox_fetch_${reason}`, 1);
        try {
          const more = await poll(sender, profile);
          if (this.closed) return;
          // Membership activation resets the pump inside poll(). Old batch
          // cursors and revoked senders cannot enter the replacement session.
          if (generation !== this.generation) { this.log("mailbox_epoch_poll_superseded", 1); return; }
          this.fetched.set(sender, this.now());
          if (more && !this.dirty.has(sender)) this.dirty.set(sender, "more");
        } catch (error) {
          if (generation !== this.generation) { this.log("mailbox_epoch_poll_failed_superseded", 1); return; }
          if (!this.dirty.has(sender)) this.dirty.set(sender, reason);
          if (error instanceof Error && ["work_budget_exhausted", "work_busy"].includes(error.message)) {
            this.defer(Math.max(1000, retryDelay(profile))); return;
          }
          this.log("mailbox_wake_fetch_failed", 1);
          throw error;
        } finally { this.inFlight.delete(sender); }
      }
    }
  }
  private defer(delay: number): void {
    this.deferredUntil = this.now() + delay;
    clearTimeout(this.retry);
    this.log("mailbox_wake_budget_deferred", this.dirty.size);
    this.retry = setTimeout(() => { this.retry = undefined; if (!this.closed) this.schedule(); }, delay);
    this.retry.unref();
  }
  private cancelTimers(): void { clearTimeout(this.leading); clearTimeout(this.retry); this.leading = this.retry = undefined; }
  close(): void { this.generation++; this.closed = true; this.cancelTimers(); this.dirty.clear(); }
}
