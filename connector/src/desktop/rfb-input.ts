// SPDX-License-Identifier: MIT
import { cat } from '../e2e/crypto';
/** Stock SecurityTypes=None handshake followed by a framed RFB client stream.
 * The stock filter remains the lease authority. This second gate distrusts the phone UI.
 */
export class DesktopInputGate {
  #buffer: Uint8Array = new Uint8Array();
  #handshake = 14;
  #generation: number | undefined;
  constructor(private readonly permit: () => number | undefined) {}
  feed(chunk: Uint8Array): Uint8Array {
    if (chunk.length > 65536 || this.#buffer.length + chunk.length > 1048576) throw Error('rfb_limit');
    if (!this.#buffer.length) this.#generation = this.permit();
    // An incomplete message may span a revocation. It never inherits a later grant.
    if (this.#generation !== this.permit()) this.#generation = undefined;
    this.#buffer = cat(this.#buffer, chunk);
    const output: Uint8Array[] = [];
    if (this.#handshake) {
      const n = Math.min(this.#handshake, this.#buffer.length), head = this.#buffer.slice(0, n);
      this.#handshake -= n; this.#buffer = this.#buffer.slice(n);
      if (!this.#handshake && n) head[n - 1] = 1;
      output.push(head);
    }
    while (!this.#handshake && this.#buffer.length) {
      const length = this.messageLength();
      if (length === undefined || this.#buffer.length < length) break;
      const message = this.#buffer.slice(0, length);
      this.#buffer = this.#buffer.slice(length);
      // Clipboard is always off, including extended clipboard messages.
      const input = [4, 5, 6, 251, 255].includes(message[0]!);
      if (message[0] === 0 && message[4] !== 32) throw Error('rfb_format');
      if (message[0] === 251) {
        const view = new DataView(message.buffer);
        if (view.getUint16(2) > 4096 || view.getUint16(4) > 4096) throw Error('rfb_resolution');
      }
      if (message[0] === 2) {
        // Do not negotiate extended clipboard or variable compressed encodings
        // until the output parser can enforce clipboard policy for those bytes.
        const view = new DataView(message.buffer), encodings: Uint8Array[] = [];
        for (let i = 4; i < message.length; i += 4) if ([0, 1, -223, -224].includes(view.getInt32(i))) encodings.push(message.slice(i, i + 4));
        output.push(cat(Uint8Array.of(2, 0, encodings.length >>> 8, encodings.length & 255), ...encodings));
      } else if (message[0] !== 6 && (!input || this.#generation !== undefined && this.#generation === this.permit())) output.push(message);
      this.#generation = this.permit();
    }
    return cat(...output);
  }
  private messageLength(): number | undefined {
    const b = this.#buffer, t = b[0]!, view = new DataView(b.buffer, b.byteOffset, b.byteLength);
    const fixed: Record<number, number> = { 0: 20, 3: 10, 4: 8, 5: 6, 150: 10, 255: 12 };
    if (fixed[t]) return fixed[t];
    if (t === 2) return b.length < 4 ? undefined : 4 + 4 * view.getUint16(2);
    if (t === 6) {
      if (b.length < 8) return undefined;
      const length = Math.abs(view.getInt32(4));
      if (length > 262144) throw Error('rfb_clipboard_limit');
      return 8 + length;
    }
    if (t === 248) return b.length < 9 ? undefined : 9 + b[8]!;
    if (t === 251) return b.length < 8 ? undefined : 8 + 16 * b[6]!;
    throw Error('rfb_unknown_message');
  }
  destroy(): void { this.#buffer.fill(0); this.#buffer = new Uint8Array(); this.#generation = undefined; }
}
