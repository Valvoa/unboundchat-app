// SPDX-License-Identifier: MIT
import { C, cat, hex, random, sign } from "./crypto";
import { domain, type Identity } from "./wire";
import type { Checkpoint, LedgerRecord, LedgerWitness } from "./ledger";
/** Deployment-owned HTTPS witness. Its private signing key never enters this process. */
export class HttpLedgerWitness implements LedgerWitness {
  constructor(readonly url: string, readonly self: Identity, readonly timeoutMs = 15000) {
    const parsed = new URL(url);
    if (parsed.protocol !== "https:" && !(parsed.protocol === "http:" && ["127.0.0.1", "[::1]"].includes(parsed.hostname))) throw Error("invalid_witness_url");
    if (parsed.username || parsed.password || parsed.search || parsed.hash) throw Error("invalid_witness_url");
  }
  private async request(body: object): Promise<Checkpoint> {
    try { return await this.post(body); }
    catch (error) {
      if (error instanceof Error && ["TimeoutError", "AbortError"].includes(error.name)) throw Error("witness_timeout_unknown");
      throw error;
    }
  }
  private async post(body: object): Promise<Checkpoint> {
    const request = { ...body, endpoint: this.self.device.id, nonce: hex(random(32)), time: Date.now() };
    const response = await fetch(this.url, { method: "POST", redirect: "error", signal: AbortSignal.timeout(this.timeoutMs), headers: { "content-type": "application/json" }, body: C({ body: request, signature: hex(sign(this.self.signing, cat(domain("ledger-witness-request"), C(request)))) }) });
    if (!response.ok) throw Error("witness_unavailable");
    if (Number(response.headers.get("content-length") ?? 0) > 4096) { await response.body?.cancel(); throw Error("invalid_checkpoint"); }
    const reader = response.body?.getReader();
    if (!reader) throw Error("invalid_checkpoint");
    let size = 0; const parts: Uint8Array[] = [];
    try { for (;;) { const next = await reader.read(); if (next.done) break; size += next.value.length; if (size > 4096) { await reader.cancel(); throw Error("invalid_checkpoint"); } parts.push(next.value); } }
    finally { reader.releaseLock(); }
    return JSON.parse(Buffer.concat(parts).toString("utf8")) as Checkpoint;
  }
  mirror(record: LedgerRecord, previousHash: string, hash: string): Promise<Checkpoint> { return this.request({ operation: "mirror", binding: record.identity.binding, record, previousHash, hash }); }
  latest(binding: string): Promise<Checkpoint> { return this.request({ operation: "latest", binding }); }
}
