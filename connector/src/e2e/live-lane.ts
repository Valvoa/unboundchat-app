// SPDX-License-Identifier: MIT
import type { MailboxClient } from './mailbox';
import { DesktopByteQueue } from '../desktop/queue';
/** Separate physical live writer: it must not share a blocked socket/send lock with chat.
 * No E2EStore, publish, ACK or retry path exists here. Admission/negotiation belongs
 * to the tunnel adapter; this wrapper does not add frames to frozen e2e_v1.
 */
export interface EphemeralWriter {
  send(bytes: Uint8Array, signal: AbortSignal): Promise<void>;
  close(): void;
}
export class LiveMailboxClient implements MailboxClient {
  readonly queue: DesktopByteQueue;
  #controls = 0;
  #draining = false;
  #abort = new AbortController();
  #task: Promise<void> = Promise.resolve();
  constructor(private readonly mailbox: MailboxClient, private readonly live: EphemeralWriter, throttle: (paused: boolean) => void, private readonly onError: (code: 'desktop_link_lost') => void) {
    // Leave room for the stock socket, parser carry and one pending sealed frame.
    this.queue = new DesktopByteQueue(throttle, 262144);
  }
  async send(frame: Record<string, unknown>): Promise<void> {
    this.#controls++;
    try { await this.mailbox.send(frame); }
    finally { this.#controls--; this.drain(); }
  }
  receive(): Promise<any> { return this.mailbox.receive(); }
  blob(method: 'PUT' | 'GET', file: string, index: number, sealed?: Uint8Array): Promise<Uint8Array | null> {
    if (!this.mailbox.blob) throw Error('secure_integration_required');
    return this.mailbox.blob(method, file, index, sealed);
  }
  offerLive(bytes: Uint8Array): boolean {
    const accepted = this.queue.offer(bytes);
    this.drain(); return accepted;
  }
  private drain(): void {
    if (this.#draining || this.#controls || this.#abort.signal.aborted) return;
    this.#draining = true;
    // Yield first so chat/approval work already queued on this turn wins admission.
    this.#task = (async () => {
      await new Promise<void>(resolve => setTimeout(resolve, 0));
      while (!this.#controls && !this.#abort.signal.aborted) {
        const bytes = this.queue.peek(); if (!bytes) break;
        await this.live.send(bytes, this.#abort.signal);
        if (this.#abort.signal.aborted) break;
        this.queue.consume(bytes);
        await new Promise<void>(resolve => setTimeout(resolve, 0));
      }
    })().catch(() => { this.stopLive(); this.onError('desktop_link_lost'); }).finally(() => { this.#draining = false; if (this.queue.bytes) this.drain(); });
  }
  stopLive(): void { this.#abort.abort(); this.live.close(); this.queue.destroy(); }
  async close(): Promise<void> { this.stopLive(); await this.mailbox.close(); await this.#task; }
}
