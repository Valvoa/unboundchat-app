// SPDX-License-Identifier: MIT
import { cat } from '../e2e/crypto';
/** Bounded streaming parser. Clipboard is drained, never sent to the phone.
 * Raw/CopyRect are deliberately the initial encoding subset; unknown formats reconnect.
 */
export class DesktopOutputGate {
  #buffer: Uint8Array = new Uint8Array();
  #state = 'version';
  #remaining = 0;
  #rectangles = 0;
  #skip = false;
  feed(chunk: Uint8Array): Uint8Array {
    if (chunk.length > 65536) throw Error('rfb_limit');
    this.#buffer = cat(this.#buffer, chunk);
    const out: Uint8Array[] = [];
    const take = (n: number, emit = true) => {
      const bytes = this.#buffer.slice(0, n); this.#buffer = this.#buffer.slice(n);
      if (emit) out.push(bytes);
      return bytes;
    };
    for (;;) {
      if (this.#remaining) {
        const n = Math.min(this.#remaining, this.#buffer.length);
        if (!n) break;
        take(n, !this.#skip); this.#remaining -= n;
        if (this.#remaining) break;
        this.#skip = false;
        continue;
      }
      const b = this.#buffer, view = new DataView(b.buffer, b.byteOffset, b.byteLength);
      if (this.#state === 'version') {
        if (b.length < 12) break;
        if (new TextDecoder().decode(b.subarray(0, 12)) !== 'RFB 003.008\n') throw Error('rfb_version');
        take(12); this.#state = 'security';
      } else if (this.#state === 'security') {
        if (!b.length) break;
        const n = b[0]!;
        if (!n || n > 16) throw Error('rfb_security');
        if (b.length < n + 1) break;
        if (!b.subarray(1, n + 1).includes(1)) throw Error('rfb_security');
        take(n + 1); this.#state = 'result';
      } else if (this.#state === 'result') {
        if (b.length < 4) break;
        if (view.getUint32(0) !== 0) throw Error('rfb_security');
        take(4); this.#state = 'init';
      } else if (this.#state === 'init') {
        if (b.length < 24) break;
        if (b[4] !== 32 || view.getUint32(20) > 4096) throw Error('rfb_format');
        if (!view.getUint16(0) || !view.getUint16(2) || view.getUint16(0) > 4096 || view.getUint16(2) > 4096) throw Error('rfb_resolution');
        this.#remaining = view.getUint32(20); take(24); this.#state = 'message';
      } else if (this.#state === 'rectangle') {
        if (!this.#rectangles) { this.#state = 'message'; continue; }
        if (b.length < 12) break;
        const width = view.getUint16(4), height = view.getUint16(6), encoding = view.getInt32(8);
        if (width > 4096 || height > 4096) throw Error('rfb_resolution');
        if (encoding === 0) this.#remaining = width * height * 4;
        else if (encoding === 1) this.#remaining = 4;
        else if (encoding === -224) this.#rectangles = 1;
        else if (encoding !== -223) throw Error('rfb_encoding');
        take(12); this.#rectangles--;
      } else {
        if (!b.length) break;
        if (b[0] === 0) {
          if (b.length < 4) break;
          this.#rectangles = view.getUint16(2); take(4); this.#state = 'rectangle';
        } else if (b[0] === 2 || b[0] === 150) take(1);
        else if (b[0] === 3) {
          if (b.length < 8) break;
          const length = Math.abs(view.getInt32(4));
          if (length > 262144) throw Error('rfb_clipboard_limit');
          take(8, false); this.#remaining = length; this.#skip = length > 0;
        } else if (b[0] === 248) {
          if (b.length < 9) break;
          const n = 9 + b[8]!; if (b.length < n) break; take(n);
        } else throw Error('rfb_unknown_message');
      }
    }
    return cat(...out);
  }
  destroy(): void { this.#buffer.fill(0); this.#buffer = new Uint8Array(); }
}
