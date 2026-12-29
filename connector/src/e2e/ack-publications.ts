// SPDX-License-Identifier: MIT
import { C, hex, sha } from './crypto';
import { bytes, exact, integer, type Envelope } from './wire';

type Log = (code: string, count?: number) => void;
interface PendingAck {
  hash: string;
  done: Promise<Error | undefined>;
  settle: (error?: Error) => void;
  timer: ReturnType<typeof setTimeout>;
  log: Log;
}

/** Transport hints only. No Stored receipt settles the durable encrypted outbox. */
export class AckPublications {
  readonly #pending = new Map<string, PendingAck>();
  #error?: Error;
  constructor(readonly send: (frame: Record<string, unknown>) => Promise<void>, readonly retire: (error: Error) => void) {}

  async publish(envelope: Envelope, log: Log, within = 15000): Promise<void> {
    if (this.#error) throw this.#error;
    integer(within, 1);
    if (within > 15000) throw Error('invalid_shape');
    bytes(envelope.header.id, 16);
    const hash = hex(sha(C(envelope)));
    // A capacity waiter can race another waiter for the same immutable id.
    // Recheck correlation after every wake before reserving its slot.
    for (;;) {
      if (this.#error) throw this.#error;
      const existing = this.#pending.get(envelope.header.id);
      if (existing) {
        if (existing.hash !== hash) { this.fence(Error('mailbox_receipt_mismatch')); throw this.#error; }
        return;
      }
      if (this.#pending.size < 8) break;
      const error = await this.#pending.values().next().value!.done;
      if (error) throw error;
    }
    let settle!: PendingAck['settle'];
    const done = new Promise<Error | undefined>(resolve => { settle = resolve; });
    const timer = setTimeout(() => this.fence(Error('mailbox_receipt_timeout')), within);
    timer.unref();
    this.#pending.set(envelope.header.id, { hash, done, settle, timer, log });
    log('mailbox_ack_publish_started', this.#pending.size);
    try { await this.send({ type: 'publish', envelope }); }
    catch (error) { this.fence(error instanceof Error ? error : Error('mailbox_receipt_failed')); throw error; }
  }

  receive(frame: any): boolean {
    if (!this.#pending.size) return false;
    // A named refusal fences like a bare error; the strict path attributes it on replay.
    if (frame.type === 'error' || frame.type === 'publish_refused') { this.fence(Error('mailbox_receipt_failed')); return true; }
    if (frame.type !== 'stored') return false;
    try {
      exact(frame, ['type', 'id', 'hash', 'expires']);
      bytes(frame.id, 16); bytes(frame.hash, 32); integer(frame.expires, 1);
      const pending = this.#pending.get(frame.id);
      if (!pending || pending.hash !== frame.hash) throw Error('mailbox_receipt_mismatch');
      clearTimeout(pending.timer); this.#pending.delete(frame.id);
      pending.log('mailbox_ack_publish_ok', this.#pending.size);
      pending.settle();
      return true;
    } catch (error) {
      this.fence(error instanceof Error ? error : Error('mailbox_receipt_mismatch'));
      throw error;
    }
  }

  async join(): Promise<void> {
    if (this.#error) throw this.#error;
    const outcomes = await Promise.all([...this.#pending.values()].map(pending => pending.done));
    const error = this.#error ?? outcomes.find(outcome => outcome !== undefined);
    if (error) throw error;
  }

  close(error: Error): void {
    this.#error ??= error;
    for (const pending of this.#pending.values()) {
      clearTimeout(pending.timer);
      pending.log('mailbox_ack_error_type_native');
      pending.log(error.message === 'mailbox_receipt_timeout' ? 'mailbox_ack_publish_timed_out' : 'mailbox_ack_publish_unknown');
      pending.settle(this.#error);
    }
    this.#pending.clear();
  }
  private fence(error: Error): void { this.close(error); this.retire(error); }
}
