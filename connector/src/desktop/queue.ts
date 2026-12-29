// SPDX-License-Identifier: MIT
export const DESKTOP_QUEUE_LIMIT = 1048576;
/** A refused chunk stays with the producer. Retrying it preserves the RFB byte stream. */
export class DesktopByteQueue {
  #chunks: Uint8Array[] = [];
  #bytes = 0;
  #closed = false;
  constructor(private readonly throttle: (paused: boolean) => void, readonly limit = DESKTOP_QUEUE_LIMIT) {
    if (!Number.isInteger(limit) || limit < 1 || limit > DESKTOP_QUEUE_LIMIT) throw Error('invalid_queue_limit');
  }
  get bytes(): number { return this.#bytes; }
  offer(chunk: Uint8Array): boolean {
    if (this.#closed) throw Error('stream_closed');
    if (!chunk.length) return true;
    if (chunk.length > this.limit) throw Error('rfb_limit');
    if (this.#bytes + chunk.length > this.limit) { this.throttle(true); return false; }
    this.#chunks.push(chunk.slice()); this.#bytes += chunk.length;
    if (this.#bytes >= this.limit * 3 / 4) this.throttle(true);
    return true;
  }
  peek(): Uint8Array | undefined { return this.#chunks[0]; }
  consume(expected: Uint8Array): void {
    if (this.#chunks[0] !== expected) throw Error('queue_owner_mismatch');
    this.#chunks.shift(); this.#bytes -= expected.length; expected.fill(0);
    if (this.#bytes < this.limit / 2) this.throttle(false);
  }
  destroy(): void { this.#closed = true; for (const b of this.#chunks) b.fill(0); this.#chunks = []; this.#bytes = 0; }
}
