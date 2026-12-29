// SPDX-License-Identifier: MIT
import { afterEach, describe, expect, it, vi } from "vitest";
import { env, SELF, runInDurableObject } from "cloudflare:test";
import { boundedBody } from "../src/mailbox/wire";
import { HostedLedgerWitness, type WitnessCheckpoint } from "../src/mailbox/witness";
import { MemoryMailboxStorage, SqlMailboxStorage } from "../src/mailbox/storage";
import { C, ZERO, digest, randomHex, unhex, verify, type SignedList } from "../src/mailbox/wire";
import { fixture, identity, signature } from "./mailbox-fixture";
import bootVector from "../../protocol/vectors/boot-pairing-v1.json";

async function setup() {
  const f = await fixture(), store = new MemoryMailboxStorage(), key = await identity();
  const der = new Uint8Array(await crypto.subtle.exportKey("pkcs8", key.signing) as ArrayBuffer);
  let secret: string | undefined = `-----BEGIN PRIVATE KEY-----\n${btoa(String.fromCharCode(...der))}\n-----END PRIVATE KEY-----`; // gitleaks:allow (PEM built at runtime from a per-test generated key)
  let now = Date.now(), list: SignedList | undefined = f.list;
  const witness = new HostedLedgerWitness(store, () => list, () => secret, () => now);
  const logs = vi.spyOn(console, "log").mockImplementation(() => {});
  const record = (seq = 1, state = "accepted") => ({ seq, identity: { binding: f.binding, root: "root", namespace: "clientMessageId", id: "action-1" }, fingerprint: "ab".repeat(32), state });
  async function hash(r: unknown, previous = ZERO) {
    const encoded = C(r), bytes = new Uint8Array(32 + encoded.length); bytes.set(unhex(previous)); bytes.set(encoded, 32); return digest(bytes);
  }
  async function mirror(seq = 1, previousHash = ZERO, state = "accepted") {
    const r = record(seq, state); return { operation: "mirror", binding: f.binding, record: r, previousHash, hash: await hash(r, previousHash) };
  }
  async function envelope(fields: object, who = f.connector) {
    const body = { endpoint: who.device.id, nonce: randomHex(32), time: now, ...fields };
    return { body, signature: await signature(who.signing, "ledger-witness-request", body) };
  }
  const request = (input: unknown, binding = f.binding) => witness.fetch(new Request(`https://relay.test/e2e/v1/witness/${binding}`, { method: "POST", body: C(input) }), binding);
  const post = async (fields: object, who = f.connector) => request(await envelope(fields, who));
  const latest = () => post({ operation: "latest", binding: f.binding });
  return { ...f, store, witness, key, logs, record, hash, mirror, envelope, request, post, latest,
    now: () => now, advance: (ms: number) => { now += ms; }, secret: () => secret,
    setSecret: (value: string | undefined) => { secret = value; }, setList: (value: SignedList | undefined) => { list = value; } };
}
afterEach(() => vi.restoreAllMocks());

async function checkpoint(response: Response, f: Awaited<ReturnType<typeof setup>>, through: number) {
  expect(response.status).toBe(200);
  const bytes = new Uint8Array(await response.arrayBuffer()); expect(bytes.length).toBeLessThanOrEqual(4096);
  const cp = JSON.parse(new TextDecoder().decode(bytes)) as WitnessCheckpoint;
  expect(cp.body).toMatchObject({ v: 1, binding: f.binding, ledgerThrough: through, list_hash: await digest(C(f.list)), epoch: f.list.body.epoch });
  await verify(f.key.device.sign_key, "ledger-checkpoint", cp.body, cp.signature);
  return cp;
}
async function refused(response: Response, f: Awaited<ReturnType<typeof setup>>, status: number, code: string) {
  expect(response.status).toBe(status); expect(await response.json()).toEqual({ error: code });
  expect(f.logs.mock.calls.some(([line]) => {
    const event = JSON.parse(String(line)); return event.errorCode === code && event.errorType === "WitnessError";
  })).toBe(true);
  expect(f.store.get("witness:v1:head")).toBeUndefined();
}

describe("hosted ledger witness", () => {
  it("mirrors 1..3, signs matching checkpoints, retries the exact head and returns latest", async () => {
    const f = await setup(); let previous = ZERO;
    await checkpoint(await f.latest(), f, 0);
    for (const [index, state] of ["accepted", "dispatching", "acknowledged"].entries()) {
      const body = await f.mirror(index + 1, previous, state);
      const cp = await checkpoint(await f.post(body), f, index + 1);
      expect(cp.body.ledgerHash).toBe(body.hash); previous = body.hash;
      expect(await checkpoint(await f.post(body), f, index + 1)).toEqual(cp);
    }
    expect((await checkpoint(await f.latest(), f, 3)).body.ledgerHash).toBe(previous);
    expect(JSON.stringify(f.store.scan("witness:", 100))).not.toContain("action-1");
  });
  it.each(["gap", "previous", "hash"])("refuses %s without advancing", async kind => {
    const f = await setup();
    const b = await f.mirror(kind === "gap" ? 2 : 1, kind === "previous" ? "11".repeat(32) : ZERO);
    if (kind === "hash") b.hash = "ff".repeat(32);
    await refused(await f.post(b), f, 409, "witness_conflict");
  });
  it("rejects alternate/old records after advancing", async () => {
    const f = await setup(), first = await f.mirror(); await checkpoint(await f.post(first), f, 1);
    const next = await f.mirror(2, first.hash); await checkpoint(await f.post(next), f, 2);
    for (const body of [first, await f.mirror(2, first.hash, "outcome_unknown")]) {
      expect((await f.post(body)).status).toBe(409);
      expect((await checkpoint(await f.latest(), f, 2)).body.ledgerHash).toBe(next.hash);
    }
  });
  it.each(["device", "forged", "binding", "identity", "stale", "future", "extra", "record", "namespace", "state", "empty", "oversize"])("refuses %s with diagnostic code and unchanged head", async kind => {
    const f = await setup(), b: Record<string, any> = await f.mirror();
    let status = 400, code = "invalid_shape";
    if (kind === "device") { await refused(await f.post(b, f.a), f, 403, "forbidden"); return; }
    if (kind === "forged") {
      const input = await f.envelope(b); input.signature = await signature(f.a.signing, "ledger-witness-request", input.body);
      await refused(await f.request(input), f, 400, "invalid_envelope"); return;
    }
    if (kind === "binding") { b.binding = "gw-other"; status = 403; code = "forbidden"; }
    if (kind === "identity") { b.record.identity.binding = "gw-other"; status = 403; code = "forbidden"; }
    if (kind === "stale" || kind === "future") { b.time = f.now() + (kind === "future" ? 1 : -1) * 300001; status = 401; code = "witness_stale"; }
    if (kind === "extra") b.content = "must-not-be-logged";
    if (kind === "record") b.record.extra = 1;
    if (kind === "namespace") b.record.identity.namespace = "arbitrary";
    if (kind === "state") b.record.state = "done";
    if (kind === "empty") b.record.identity.id = "";
    if (kind === "oversize") b.record.identity.id = "x".repeat(2049);
    await refused(await f.post(b), f, status, code);
    expect(JSON.stringify(f.logs.mock.calls)).not.toContain("must-not-be-logged");
  });
  it("consumes a nonce on conflict, expires it safely and bounds admission", async () => {
    const f = await setup(), input = await f.envelope(await f.mirror(2));
    await refused(await f.request(input), f, 409, "witness_conflict");
    await refused(await f.request(input), f, 409, "witness_replay");
    f.advance(300001);
    await checkpoint(await f.latest(), f, 0);
    expect(f.store.scan("witness:v1:nonce:", 10)).toHaveLength(1);
    f.store.put("witness:v1:rate", { start: f.now(), count: 600 });
    expect((await f.latest()).status).toBe(429);
    expect(JSON.stringify(f.logs.mock.calls)).toContain("witness_rate_limited");
  });
  it("rejects replay of a successful request", async () => {
    const f = await setup(), input = await f.envelope(await f.mirror());
    await checkpoint(await f.request(input), f, 1);
    expect(await (await f.request(input)).json()).toEqual({ error: "witness_replay" });
    expect((await checkpoint(await f.latest(), f, 1)).body.ledgerThrough).toBe(1);
  });
  it.each([undefined, "invalid PEM", "-----BEGIN PRIVATE KEY-----\nYWJj\n-----END PRIVATE KEY-----"])("isolates unavailable signing configuration", async secret => {
    const f = await setup(); f.setSecret(secret);
    await refused(await f.post(await f.mirror()), f, 503, "witness_unavailable");
  });
  it("requires a current list; deletion clears all witness state and fences in-flight requests", async () => {
    const f = await setup(); f.setList(undefined);
    await refused(await f.latest(), f, 409, "witness_not_ready");
    f.setList(f.list); await checkpoint(await f.post(await f.mirror()), f, 1);
    f.store.put("deleted", true); f.witness.clear();
    expect(f.store.scan("witness:", 8195)).toEqual([]);
    await refused(await f.latest(), f, 409, "witness_not_ready");
  });
  it("rejects malformed encoding, oversized bytes and wrong methods with logs", async () => {
    const f = await setup();
    for (const [body, code, status] of [["{", "invalid_encoding", 400], ["x".repeat(16385), "limit_exceeded", 413]] as const) {
      await refused(await f.witness.fetch(new Request("https://relay.test", { method: "POST", body }), f.binding), f, status, code);
    }
    await refused(await f.witness.fetch(new Request("https://relay.test"), f.binding), f, 405, "method_not_allowed");
  });
  it("binds latest checkpoints to the current list epoch, including its owner signature", async () => {
    const f = await setup(), first = await f.mirror();
    await checkpoint(await f.post(first), f, 1);
    const list = structuredClone(f.list); list.body.epoch = 2;
    list.body.previous = await digest(C(f.list));
    list.signature = await signature(f.owner.signing, "device-list", { body: list.body, signer: list.signer });
    f.setList(list);
    const response = await f.latest(); expect(response.status).toBe(200);
    const cp = await response.json() as WitnessCheckpoint;
    expect(cp.body).toMatchObject({ epoch: 2, list_hash: await digest(C(list)), ledgerThrough: 1, ledgerHash: first.hash });
    await verify(f.key.device.sign_key, "ledger-checkpoint", cp.body, cp.signature);
  });
  it("fences deletion and list rotation during asynchronous signing", async () => {
    for (const deleted of [false, true]) {
      const f = await setup(), secret = f.secret();
      // Signing-key resolution runs after auth but before the durable CAS.
      const witness = new HostedLedgerWitness(f.store, () => structuredClone(f.list), () => {
        if (deleted) { f.store.put("deleted", true); f.witness.clear(); }
        else f.list.body.epoch++;
        return secret;
      });
      const response = await witness.fetch(new Request("https://relay.test", { method: "POST", body: C(await f.envelope(await f.mirror())) }), f.binding);
      expect(response.status).toBe(409);
      const code = deleted ? "witness_not_ready" : "stale_epoch";
      expect(await response.json()).toEqual({ error: code });
      expect(JSON.stringify(f.logs.mock.calls)).toContain(code);
      expect(f.store.get("witness:v1:head")).toBeUndefined();
      if (deleted) expect(f.store.scan("witness:", 8195)).toEqual([]);
    }
  });
  it("rechecks freshness after asynchronous admission work", async () => {
    const f = await setup(), secret = f.secret();
    const witness = new HostedLedgerWitness(f.store, () => f.list, () => { f.advance(300001); return secret; }, f.now);
    const response = await witness.fetch(new Request("https://relay.test", { method: "POST", body: C(await f.envelope(await f.mirror())) }), f.binding);
    await refused(response, f, 401, "witness_stale");
  });
  it("matches the protocol reference signed-list vector byte for byte", async () => {
    const list = bootVector.commit.list;
    // Independently generated by protocol/reference/ts/crypto.ts; also checked by connector.
    expect(await digest(C(list))).toBe("4ea6bdb3949fe97b3dd69d35856d470c01c0da55ce9b04eca6fc4ef02ba41707");
    // Includes the owner signature: hashing just body must fail this comparison.
    expect(await digest(C(list))).not.toBe(await digest(C(list.body)));
  });
  it("times out a stalled body, cancels it and logs the distinct timeout outcome", async () => {
    const f = await setup(), cancel = vi.fn();
    vi.useFakeTimers();
    try {
      const stream = new ReadableStream<Uint8Array>({ start(c) { c.enqueue(new Uint8Array([123])); }, cancel });
      const result = f.witness.fetch(new Request("https://relay.test", { method: "POST", body: stream }), f.binding);
      await vi.advanceTimersByTimeAsync(5000);
      await refused(await result, f, 408, "body_timed_out");
      expect(cancel).toHaveBeenCalledOnce();
      expect(JSON.stringify(f.logs.mock.calls)).toContain("cloud.witness.timedOut");
    } finally { vi.useRealTimers(); }
    await checkpoint(await f.latest(), f, 0);
  });
  it("bounds pending admissions before reading more unauthenticated bodies", async () => {
    const f = await setup(), controllers: ReadableStreamDefaultController<Uint8Array>[] = [], pending: Promise<Response>[] = [];
    for (let n = 0; n < 64; n++) {
      const stream = new ReadableStream<Uint8Array>({ start(c) { controllers.push(c); } });
      pending.push(f.witness.fetch(new Request("https://relay.test", { method: "POST", body: stream }), f.binding));
    }
    try { await refused(await f.latest(), f, 429, "witness_rate_limited"); }
    finally { for (const c of controllers) c.close(); await Promise.all(pending); }
    await checkpoint(await f.latest(), f, 0);
  });
  it("reports body cancellation failures without delaying the bounded rejection", async () => {
    const f = await setup();
    const stream = new ReadableStream<Uint8Array>({ start(c) { c.enqueue(new Uint8Array(16385)); }, cancel() { throw Error("private-cancel-canary"); } });
    await expect(boundedBody(new Request("https://relay.test", { method: "POST", body: stream }), 16384, 5000)).rejects.toThrow("limit_exceeded");
    expect(JSON.stringify(f.logs.mock.calls)).toContain("mailbox.body_cancel.failed");
    expect(JSON.stringify(f.logs.mock.calls)).not.toContain("private-cancel-canary");
  });
  it("lets authenticated checkpoints pass a stalled unauthenticated body", async () => {
    const f = await setup(); let controller!: ReadableStreamDefaultController<Uint8Array>;
    const stream = new ReadableStream<Uint8Array>({ start(value) { controller = value; value.enqueue(new Uint8Array([123])); } });
    const hostile = f.witness.fetch(new Request("https://relay.test", { method: "POST", body: stream }), f.binding);
    try {
      const result = await Promise.race([f.latest(), new Promise<undefined>(resolve => setTimeout(resolve, 200))]);
      expect(result).toBeDefined();
      await checkpoint(result!, f, 0);
    } finally { controller.close(); await hostile; }
  });

  it("preserves append order when verification of the first complete body is delayed", async () => {
    const f = await setup(), first = await f.mirror(), second = await f.mirror(2, first.hash);
    const a = await f.envelope(first), b = await f.envelope(second);
    let release!: () => void, entered!: () => void;
    const gate = new Promise<void>(resolve => { release = resolve; });
    const ready = new Promise<void>(resolve => { entered = resolve; });
    const original = crypto.subtle.verify.bind(crypto.subtle);
    vi.spyOn(crypto.subtle, "verify").mockImplementationOnce(async (...args) => {
      entered(); await gate; return original(...args);
    });
    const firstResponse = f.request(a); await ready;
    const secondResponse = f.request(b);
    try { await new Promise(resolve => setTimeout(resolve, 50)); }
    finally { release(); }
    await checkpoint(await firstResponse, f, 1);
    await checkpoint(await secondResponse, f, 2);
  });
  it("serializes concurrent appends instead of losing one head update", async () => {
    const f = await setup(), first = await f.mirror(), second = await f.mirror(2, (await f.mirror()).hash);
    const [a, b] = await Promise.all([f.post(first), f.post(second)]);
    await checkpoint(a, f, 1); await checkpoint(b, f, 2);
  });
});

it("routes Worker requests to the binding DO, isolates missing secret and deletes the witness with its binding", async () => {
  const f = await setup(), stub = env.GATEWAY_RELAY.getByName(f.binding);
  await stub.initializeMailbox({ binding: f.binding, connector: f.connector.device, expires: Date.now() + 600000 });
  await runInDurableObject(stub, (_instance, state) => {
    const storage = new SqlMailboxStorage(state.storage.sql, work => state.storage.transactionSync(work));
    storage.put("registry", { provisional: { binding: f.binding, connector: f.connector.device, expires: Date.now() + 600000 }, list: f.list });
  });
  const send = async (fields: object) => SELF.fetch(`https://relay.test/e2e/v1/witness/${f.binding}`, { method: "POST", body: C(await f.envelope(fields)) });
  expect(await (await send(await f.mirror())).json()).toEqual({ error: "witness_unavailable" });
  await runInDurableObject(stub, instance => {
    (instance as unknown as { env: { LEDGER_WITNESS_SIGNING_KEY?: string } }).env.LEDGER_WITNESS_SIGNING_KEY = f.secret();
  });
  await checkpoint(await send(await f.mirror()), f, 1);
  await stub.deleteMailbox();
  await runInDurableObject(stub, (_instance, state) => {
    const storage = new SqlMailboxStorage(state.storage.sql, work => state.storage.transactionSync(work));
    expect(storage.scan("witness:", 8195)).toEqual([]);
  });
});
