// SPDX-License-Identifier: MIT
import { E2EStore, type EraseProgress } from "./store";
import { MailboxRejection } from "./mailbox-receipts";
import { rebaseWait, savedWait, type MonotonicClock, type SavedWait } from "../shared/clock";

export const mailboxRetryDelay = (failures: number): number => failures === 1 ? 15000 : failures === 2 ? 60000 : 300000;
interface EraseRetry { failures: number; wait: SavedWait; }

/** Maintenance of recipient copies is independent of admission and publication.
 * The transport owns serialization and exact receipt validation; this class
 * owns bounded, fair catch-up and durable retry state across process death. */
export class MailboxErasure {
  #after: Pick<EraseProgress, "epoch" | "sender"> | null = null;
  #state = "";
  constructor(readonly store: E2EStore, readonly binding: string, readonly self: string,
    readonly clock: MonotonicClock, readonly log: (code: string, count?: number) => void) {}

  async run(exchange: (progress: EraseProgress) => Promise<void>, signal?: AbortSignal): Promise<void> {
    if (signal?.aborted) return;
    let erased = 0;
    try {
      const rows = this.store.pendingErases(this.binding, this.self, this.#after);
      if (rows.length && this.#state !== "pending") this.transition("pending", "mailbox_erase_catchup_started");
      for (const row of rows) {
        if (signal?.aborted) { this.log("mailbox_erase_cancelled"); return; }
        this.#after = row;
        const id = `${row.epoch}_${row.sender}`;
        const retry = this.store.get<EraseRetry>(this.binding, "erase_retry_at", id);
        if (retry) {
          retry.wait = rebaseWait(retry.wait, this.clock, 300000);
          this.store.put(this.binding, "erase_retry_at", id, retry);
          if (retry.wait.remaining > 0) continue;
        }
        try {
          // No network operation occurs inside a SQLite transaction. A crash
          // before saving the receipt retries this same idempotent erase.
          await exchange(row);
          if (signal?.aborted) { this.log("mailbox_erase_cancelled"); return; }
          this.store.transaction(() => {
            this.store.erased(this.binding, row.epoch, row.sender, row.through);
            this.store.remove(this.binding, "erase_retry_at", id);
          });
          // The wire confirms the sequence range, not physical deletions;
          // retention may already have removed some copies in this range.
          erased += row.through - row.erasedThrough;
        } catch (error) {
          // Preemption or shutdown leaves the receipt unknown. The durable cursor retries on
          // reopen; cancellation must neither add backoff nor touch the store.
          if (signal?.aborted) { this.log("mailbox_erase_cancelled"); return; }
          const failures = Math.min(3, (retry?.failures ?? 0) + 1);
          this.log(error instanceof Error && error.message === "mailbox_receipt_timeout" ? "mailbox_erase_timed_out" : "mailbox_erase_failed");
          this.log(error instanceof MailboxRejection ? "mailbox_erase_error_type_relay" : "mailbox_erase_error_type_native");
          this.store.put(this.binding, "erase_retry_at", id, { failures, wait: savedWait(this.clock, mailboxRetryDelay(failures)) });
          this.log("mailbox_erase_backoff", mailboxRetryDelay(failures));
          // A consumed refusal leaves the reader synchronized. Unknown replies
          // close the socket in the transport; leave later streams for next time.
          if (!(error instanceof MailboxRejection)) break;
        }
      }
      // Idle maintenance must not crowd useful diagnostics out of the ops ring.
      if (rows.length) this.log("mailbox_erase_envelopes", erased);
      if (this.store.pendingErases(this.binding, this.self, null, 1).length) {
        if (rows.length) this.log("mailbox_erase_catchup_progress", rows.length);
      } else this.transition("idle", "mailbox_erase_catchup_ok");
    } catch (error) {
      // Maintenance storage errors cannot change receive or send admission.
      this.log("mailbox_erase_store_failed");
      this.log("mailbox_erase_error_type_native");
      this.log("mailbox_erase_envelopes", erased);
    }
  }
  private transition(state: string, code: string): void {
    if (this.#state !== state) { this.#state = state; this.log(code); }
  }
}
