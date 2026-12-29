// SPDX-License-Identifier: MIT
import { cloudLog } from "../grants/cloud-plan";
import type { MailboxStorage } from "./storage";
import { C, ZERO, MailboxError, boundedBody, canonical, decode, digest, exact, gateway, hex, hexField, requireThat, signingBytes, uint, unhex, verify, type SignedList } from "./wire";

interface Head { through: number; hash: string }
export interface WitnessCheckpoint {
  body: { v: 1; binding: string; ledgerThrough: number; ledgerHash: string; list_hash: string; epoch: number };
  signature: string;
}
const PREFIX = "witness:v1:";
const SKEW = 300000;
const RATE = 600;
const MAX_NONCES = 8192;
const MAX_ADMISSIONS = 64;
const BODY_TIMEOUT_MS = 5000;

/** A binding's independent off-connector rollback pin. Never stores action content. */
export class HostedLedgerWitness {
  private pending: Promise<unknown> = Promise.resolve();
  private verifying: Promise<unknown> = Promise.resolve();
  private admissions = 0;
  constructor(private readonly storage: MailboxStorage, private readonly currentList: () => SignedList | undefined,
    private readonly secret: () => string | undefined, private readonly now: () => number = Date.now) {}

  fetch(request: Request, binding: string): Promise<Response> {
    return this.handle(request, binding);
  }

  /** Only bounded, authenticated requests join the append/checkpoint queue. */
  private serialize<T>(work: () => Promise<T>): Promise<T> {
    const result = this.pending.then(work);
    // handle() awaits the original result and owns its diagnostic/HTTP outcome.
    // Recover only the queue tail so a refused append cannot poison later work.
    this.pending = result.then(() => undefined, () => undefined);
    return result;
  }

  clear(): void {
    for (const row of this.storage.scan(PREFIX, MAX_NONCES + 2)) this.storage.delete(row.key);
  }

  private async signingKey(): Promise<CryptoKey> {
    try {
      const pem = this.secret();
      requireThat(typeof pem === "string" && pem.length <= 4096, "witness_unavailable", 503);
      const match = /^-----BEGIN PRIVATE KEY-----\s+([A-Za-z0-9+/=\s]+)\s+-----END PRIVATE KEY-----\s*$/.exec(pem);
      requireThat(match, "witness_unavailable", 503);
      const der = Uint8Array.from(atob(match[1]!.replace(/\s/g, "")), ch => ch.charCodeAt(0));
      return await crypto.subtle.importKey("pkcs8", der, "Ed25519", false, ["sign"]);
    } catch (error) { throw new MailboxError("witness_unavailable", 503); }
  }

  private rate(now: number): void {
    this.storage.transaction(() => {
      const key = PREFIX + "rate", old = this.storage.get<{ start: number; count: number }>(key);
      const window = old && now >= old.start && now < old.start + 60000 ? old : { start: now, count: 0 };
      requireThat(window.count < RATE, "witness_rate_limited", 429);
      this.storage.put(key, { ...window, count: window.count + 1 });
    });
  }

  private async handle(request: Request, binding: string): Promise<Response> {
    cloudLog("witness", "started", { count: 1 });
    let admitted = false;
    try {
      requireThat(this.admissions < MAX_ADMISSIONS, "witness_rate_limited", 429);
      this.admissions++; admitted = true;
      requireThat(request.method === "POST", "method_not_allowed", 405);
      gateway(binding);
      requireThat(!this.storage.get("deleted"), "witness_not_ready", 409);
      const now = this.now(); this.rate(now);
      const list = this.currentList();
      requireThat(list, "witness_not_ready", 409);
      requireThat(list.body.binding === binding, "forbidden", 403);
      const input = decode(await boundedBody(request, 16384, BODY_TIMEOUT_MS), 16384);
      exact(input, ["body", "signature"]); hexField(input.signature, 64);
      const b = input.body;
      requireThat(b && typeof b === "object", "invalid_shape");
      const operation = (b as Record<string, unknown>).operation;
      exact(b, operation === "mirror" ? ["operation", "binding", "record", "previousHash", "hash", "endpoint", "nonce", "time"] : ["operation", "binding", "endpoint", "nonce", "time"]);
      requireThat(operation === "mirror" || operation === "latest");
      hexField(b.endpoint, 16); hexField(b.nonce, 32); uint(b.time);
      requireThat(b.binding === binding && b.endpoint === list.body.connector.id, "forbidden", 403);
      requireThat(Math.abs(now - b.time) <= SKEW, "witness_stale", 401);
      if (operation === "mirror") {
        exact(b.record, ["seq", "identity", "fingerprint", "state"]);
        const r = b.record; uint(r.seq, 1); hexField(r.fingerprint, 32);
        exact(r.identity, ["binding", "root", "namespace", "id"]);
        requireThat(r.identity.binding === binding, "forbidden", 403);
        for (const value of [r.identity.root, r.identity.id]) requireThat(typeof value === "string" && value.length > 0 && C(value).length <= 2048);
        requireThat(["clientMessageId", "clientActionId", "answerId", "mediaActionId", "stockRequestId"].includes(r.identity.namespace as string));
        requireThat(["accepted", "dispatching", "acknowledged", "outcome_unknown"].includes(r.state as string));
        hexField(b.previousHash, 32); hexField(b.hash, 32);
      }
      // Order complete bodies before crypto awaits. This bounded stage reads no
      // client streams, so a slow upload cannot block it; variable verification
      // latency cannot let a later append overtake an earlier complete request.
      const requestSignature = input.signature;
      const authentication = this.verifying.then(async () => {
        await verify(list.body.connector.sign_key, "ledger-witness-request", b, requestSignature);
        return { listHash: await digest(C(list)), key: await this.signingKey() };
      });
      // handle() owns reporting for the original authentication promise.
      this.verifying = authentication.then(() => undefined, () => undefined);
      const { listHash, key } = await authentication;
      const requestTime = b.time;
      return await this.serialize(async () => {
        requireThat(!this.storage.get("deleted"), "witness_not_ready", 409);
        const admittedList = this.currentList();
        requireThat(admittedList && canonical(admittedList) === canonical(list), "stale_epoch", 409);
        const admittedAt = this.now();
        requireThat(Math.abs(admittedAt - requestTime) <= SKEW, "witness_stale", 401);
        // Purge explicitly: storage adapters do not hide expired rows on reads.
        for (const row of this.storage.scan<number>(PREFIX + "nonce:", MAX_NONCES + 1)) {
          if (row.value <= admittedAt) this.storage.delete(row.key);
        }
        const nonceKey = PREFIX + "nonce:" + b.nonce;
        requireThat(!this.storage.get(nonceKey), "witness_replay", 409);
        requireThat(this.storage.scan(PREFIX + "nonce:", MAX_NONCES).length < MAX_NONCES, "witness_rate_limited", 429);
        // Consume authenticated requests even on conflict, so a rejected envelope cannot be replayed later.
        this.storage.put(nonceKey, requestTime + SKEW + 1, requestTime + SKEW + 1);
        const before = this.storage.get<Head>(PREFIX + "head") ?? { through: 0, hash: ZERO };
        let head = before;
        if (operation === "mirror") {
          const r = b.record as { seq: number }, previous = unhex(b.previousHash as string), encoded = C(b.record);
          const joined = new Uint8Array(previous.length + encoded.length); joined.set(previous); joined.set(encoded, previous.length);
          requireThat(await digest(joined) === b.hash, "witness_conflict", 409);
          const retry = r.seq === before.through && b.hash === before.hash;
          requireThat(retry || (r.seq === before.through + 1 && b.previousHash === before.hash), "witness_conflict", 409);
          head = { through: r.seq, hash: b.hash as string };
        }
        const body: WitnessCheckpoint["body"] = { v: 1, binding, ledgerThrough: head.through, ledgerHash: head.hash, list_hash: listHash, epoch: list.body.epoch };
        const checkpoint = { body, signature: hex(new Uint8Array(await crypto.subtle.sign("Ed25519", key, signingBytes("ledger-checkpoint", body)))) };
        this.storage.transaction(() => {
          requireThat(!this.storage.get("deleted"), "witness_not_ready", 409);
          const current = this.currentList();
          requireThat(current && canonical(current) === canonical(list), "stale_epoch", 409);
          const saved = this.storage.get<Head>(PREFIX + "head") ?? { through: 0, hash: ZERO };
          requireThat(saved.through === before.through && saved.hash === before.hash, "witness_conflict", 409);
          this.storage.put(PREFIX + "head", head);
        });
        cloudLog("witness", "ok", { count: head.through });
        return new Response(C(checkpoint), { headers: { "content-type": "application/json", "cache-control": "no-store" } });
      });
    } catch (error) {
      const failure = error instanceof MailboxError ? error : new MailboxError("witness_unavailable", 503);
      cloudLog("witness", failure.status === 408 ? "timedOut" : failure.status === 503 ? "failed" : "blocked", { errorType: "WitnessError", errorCode: failure.code, count: 1 });
      return Response.json({ error: failure.code }, { status: failure.status, headers: { "cache-control": "no-store" } });
    } finally { if (admitted) this.admissions--; }
  }
}
