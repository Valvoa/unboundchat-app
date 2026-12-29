// SPDX-License-Identifier: MIT
import type { ReadableStreamDefaultReader } from "node:stream/web";

/** One reader retains early/coalesced events; filesystem notifications can be lost. */
export class HermesFixtureEvents {
  private readonly reader: ReadableStreamDefaultReader<Uint8Array>;
  private readonly decoder = new TextDecoder();
  private pending = "";
  private closed = false;

  constructor(stream: ReadableStream<Uint8Array>) { this.reader = stream.getReader(); }

  async next(timeoutCode: string, within = 20000): Promise<unknown> {
    let timer: ReturnType<typeof setTimeout> | undefined;
    const read = async () => {
      while (!this.pending.includes("\n")) {
        const part = await this.reader.read();
        if (part.done) throw Error(`stock_fixture_closed:${timeoutCode}`);
        this.pending += this.decoder.decode(part.value, { stream: true });
      }
      const end = this.pending.indexOf("\n"), line = this.pending.slice(0, end);
      this.pending = this.pending.slice(end + 1);
      return JSON.parse(line) as unknown;
    };
    try {
      return await Promise.race([read(), new Promise<never>((_, reject) => {
        timer = setTimeout(() => reject(Error(timeoutCode)), within);
      })]);
    } finally { clearTimeout(timer); }
  }

  async close(): Promise<void> {
    if (this.closed) return;
    this.closed = true;
    try { await this.reader.cancel(); }
    finally { this.reader.releaseLock(); }
  }
}
