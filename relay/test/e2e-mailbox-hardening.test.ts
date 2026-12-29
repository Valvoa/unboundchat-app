// SPDX-License-Identifier: MIT
import { setCloudMode } from "./cloud-mode-fixture";
import { env, SELF, evictDurableObject, runInDurableObject } from "cloudflare:test";
import { afterEach, describe, expect, inject, it, vi, type TestContext } from "vitest";
import { FcmClient } from "../src/fcm";
import { ApnsClient } from "../src/apns";
import { serviceAccountJson, testFid } from "./fcm-test-helpers";
import { Mailbox } from "../src/mailbox/mailbox";
import { SqlMailboxStorage } from "../src/mailbox/storage";
import { C, DAY, canonical, digest, hex, randomHex, unhex, type AuthChallenge, type Envelope } from "../src/mailbox/wire";
import { fixture, signature, type Identity } from "./mailbox-fixture";
import { SocketDriver } from "./helpers";
import { captureRelayClockOwner, pinRelayClock } from "./relay-clock";

// The sidecar only bridges loopback WSS/HTTPS into workerd. It never decides
// admission, parses envelopes, signs, decrypts, or implements mailbox storage.
declare module "vitest" {
  interface ProvidedContext {
    mailboxSqliteEndpoint: string | undefined;
  }
}
function sqliteEndpoint() {
  const endpoint = inject("mailboxSqliteEndpoint");
  if (!endpoint) throw Error("mailbox_sqlite_fixture_endpoint_missing");
  return endpoint;
}
type Backend = "sqlite" | "durable-object";
type Frame = Record<string, any>;
interface Peer { id?: string; socket?: SocketDriver; session: string; origin: string; who: Identity }
const active: World[] = [];
const canaries = ["cross-stack-private-message-canary", "cross-stack-private-title-canary", "cross-stack-private-file-canary"];

async function local(path: string, input: unknown): Promise<any> {
  const response = await fetch(sqliteEndpoint() + path, { method: "POST", body: JSON.stringify(input), signal: AbortSignal.timeout(5000) });
  if (!response.ok) throw Error(`sqlite_fixture_unknown_${response.status}`);
  return response.json();
}
class World {
  readonly peers: Peer[] = [];
  now = Date.now();
  quota = 64 * 1024 * 1024;
  clock?: Awaited<ReturnType<typeof pinRelayClock>>;
  constructor(
    readonly backend: Backend,
    readonly f: Awaited<ReturnType<typeof fixture>>,
    private readonly clockOwner: ReturnType<typeof captureRelayClockOwner>,
  ) {}
  get stub() { return env.GATEWAY_RELAY.getByName(this.f.binding); }
  async initialize(quota?: number) {
    if (quota !== undefined) this.quota = quota;
    const provision = { binding: this.f.binding, connector: this.f.connector.device, expires: this.now + 600000 };
    if (this.backend === "sqlite") {
      const health = await fetch(sqliteEndpoint() + "/health", { signal: AbortSignal.timeout(3000) });
      expect(await health.json()).toEqual({ fixture: "mailbox-hardening-v1" });
      await local("/create", { binding: this.f.binding, provision, now: this.now, quota: this.quota });
    } else {
      await this.stub.initializeMailbox(provision);
      await runInDurableObject(this.stub, (_instance, state) => state.storage.deleteAlarm());
    }
    active.push(this);
    const boot = await this.login(this.f.connector);
    await this.call(boot, { type: "register", list: this.f.list });
    return this;
  }
  async login(who = this.f.connector): Promise<Peer> {
    let challenge: AuthChallenge, peer: Peer;
    if (this.backend === "sqlite") {
      const opened = await local("/open", { binding: this.f.binding, endpoint: who.device.id });
      challenge = opened.challenge.body;
      peer = { id: opened.id, who, session: "", origin: challenge.origin };
    } else {
      // Direct DO routing avoids the unrelated public IP admission budget.
      const response = await this.stub.fetch(new Request(`https://relay.test/e2e/v1?binding=${this.f.binding}&endpoint=${who.device.id}`, { headers: { upgrade: "websocket" } }));
      expect(response.status).toBe(101);
      response.webSocket!.accept();
      const socket = new SocketDriver(response.webSocket!);
      challenge = (await socket.next() as Frame).body;
      peer = { socket, who, session: "", origin: challenge.origin };
    }
    this.peers.push(peer);
    const auth = await this.raw(peer, canonical({ type: "auth", provider: "device-key", challenge, token: null, signature: await signature(who.signing, "transport-auth", challenge) }));
    expect(auth.type).toBe("authenticated");
    peer.session = auth.session;
    return peer;
  }
  async raw(peer: Peer, wire: string): Promise<Frame> {
    if (this.backend === "sqlite") return local("/exchange", { binding: this.f.binding, id: peer.id, wire });
    peer.socket!.socket.send(wire);
    return await peer.socket!.next() as Frame;
  }
  async call(peer: Peer, frame: Frame): Promise<any> {
    if (this.backend === "sqlite") return local("/exchange", { binding: this.f.binding, id: peer.id, wire: canonical(frame), fence: frame.type === "blob_reserve" });
    peer.socket!.socket.send(canonical(frame));
    if (frame.type === "register") { await peer.socket!.closed(); return null; }
    return peer.socket!.next();
  }
  fetch(peer: Peer, sender = this.f.connector.device.id, after = 0, limit = 100) {
    return this.call(peer, { type: "fetch", epoch: 1, sender, after, limit });
  }
  erase(peer: Peer, through: number) {
    return this.call(peer, { type: "erase", epoch: 1, sender: this.f.connector.device.id, through });
  }
  async snapshot(): Promise<Frame> {
    if (this.backend === "sqlite") return local("/snapshot", { binding: this.f.binding });
    return runInDurableObject(this.stub, (_instance, state) => {
      const rows = state.storage.sql.exec<{ key: string; value: string }>("SELECT key,value FROM e2e_mailbox ORDER BY key").toArray();
      const store = new SqlMailboxStorage(state.storage.sql, work => state.storage.transactionSync(work));
      return { rows, usage: store.get("usage"), wakes: store.scan("wake:", 32).map(row => row.value), logs: [] };
    });
  }
  async advance(ms: number) {
    this.now += ms;
    if (this.backend === "sqlite") { await local("/advance", { binding: this.f.binding, ms }); return; }
    if (!this.clock) this.clock = await pinRelayClock(this.clockOwner, this.now, [this.stub]);
    else await this.clock.set(this.now);
    await runInDurableObject(this.stub, (instance, state) => {
      // Mailbox captures its clock on construction; re-open after clock injection.
      Reflect.set(Reflect.get(instance, "mailboxPersonalityValue"), "mailboxTransport", null);
      const store = new SqlMailboxStorage(state.storage.sql, work => state.storage.transactionSync(work));
      const box = new Mailbox(store); while (box.sweep() === 128) { /* Drain bounded expiry pages. */ }
    });
  }
  async restart() {
    if (this.backend === "sqlite") await local("/restart", { binding: this.f.binding, quota: this.quota });
    else await evictDurableObject(this.stub);
  }
  async blob(peer: Peer, method: "PUT" | "GET", file: string, index: number, bytes?: Uint8Array) {
    const body = { v: 1, session: peer.session, origin: peer.origin, binding: this.f.binding, endpoint: peer.who.device.id, epoch: 1, method, file_id: file, index, digest: bytes ? await digest(bytes) : "00".repeat(32), nonce: randomHex(32), expires: this.now + 50000 };
    const encoded = btoa(String.fromCharCode(...C({ body, signature: await signature(peer.who.signing, "blob-auth", body) }))).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
    const path = `/e2e/v1/blobs/${this.f.binding}/${file}/${index}`, headers = { authorization: `UnboundBlob ${encoded}` };
    if (this.backend === "sqlite") return local("/blob", { binding: this.f.binding, path, method, headers, ...(bytes ? { bytes: Array.from(bytes) } : {}) });
    const response = await SELF.fetch(peer.origin + path, { method, headers, ...(bytes ? { body: bytes } : {}) });
    return { status: response.status, bytes: Array.from(new Uint8Array(await response.arrayBuffer())) };
  }
  async close() {
    if (this.backend === "sqlite") await local("/close", { binding: this.f.binding });
    else {
      for (const peer of this.peers) peer.socket!.close();
      await this.clock?.restore();
      await runInDurableObject(this.stub, (_instance, state) => state.storage.deleteAlarm());
    }
  }
}
afterEach(async () => {
  const failures: unknown[] = [];
  for (const world of active.splice(0)) {
    try { await world.close(); } catch (error) { failures.push(error); }
  }
  vi.restoreAllMocks();
  if (failures.length) throw new AggregateError(failures, "mailbox_fixture_cleanup_unknown");
});
async function setup(ctx: TestContext, backend: Backend, quota?: number) {
  const owner = captureRelayClockOwner(ctx);
  return new World(backend, await fixture(), owner).initialize(quota);
}
async function resign(envelope: Envelope, who: Identity) {
  envelope.signature = await signature(who.signing, "envelope", { header: envelope.header, wraps: envelope.wraps, ciphertext: envelope.ciphertext });
  return envelope;
}
async function revoke(world: World, sender: Peer) {
  const next = structuredClone(world.f.list);
  next.body.epoch = 2; next.body.previous = await digest(C(world.f.list));
  next.body.devices = next.body.devices.filter(d => d.id !== world.f.a.device.id);
  for (const device of [next.body.connector, ...next.body.devices]) { device.key_id = randomHex(16); device.enc_key = randomHex(32); }
  next.signature = await signature(world.f.owner.signing, "device-list", { body: next.body, signer: "owner" });
  await world.call(sender, { type: "register", list: next });
  return next;
}
describe.each<Backend>(["sqlite", "durable-object"])("mailbox hardening: %s", backend => {
  it("M02_MB_ACCEPT: exact concurrent retry has one stored row and the same receipt", async (ctx) => {
    const w = await setup(ctx, backend), f = w.f, sender = await w.login(), a = await w.login(f.a), e = await f.envelope();
    const [one, two] = await Promise.all([w.call(sender, { type: "publish", envelope: e }), w.call(sender, { type: "publish", envelope: e })]);
    expect(one).toMatchObject({ type: "stored", id: e.header.id, hash: await digest(C(e)) });
    expect(two).toEqual(one);
    expect((await w.snapshot()).usage.envelopes).toBe(1);
    expect((await w.fetch(a)).envelopes).toEqual([e]);
  });

  it("M02_MB_CONFLICT_CODE: changed bytes keep the row and return idempotency_conflict", async (ctx) => {
    const w = await setup(ctx, backend), sender = await w.login(), envelope = await w.f.envelope();
    await w.call(sender, { type: "publish", envelope });
    const changed = await resign({ ...envelope, ciphertext: "ff".repeat(1040) }, w.f.connector);
    expect(await w.call(sender, { type: "publish", envelope: changed })).toEqual({ type: "error", code: "idempotency_conflict" });
    expect((await w.snapshot()).usage.envelopes).toBe(1);
  });

  it("M04_MB_REDELIVERY: missing ACK redelivers exact bytes; cursors page without loss", async (ctx) => {
    const w = await setup(ctx, backend), sender = await w.login(), a = await w.login(w.f.a);
    const envelopes = [await w.f.envelope(), await w.f.envelope(w.f.connector, 2), await w.f.envelope(w.f.connector, 3)];
    for (const envelope of envelopes) expect((await w.call(sender, { type: "publish", envelope })).type).toBe("stored");
    const first = await w.fetch(a, undefined, 0, 2);
    expect(first).toEqual({ type: "batch", envelopes: envelopes.slice(0, 2), more: true });
    expect(await w.fetch(a, undefined, 0, 2)).toEqual(first);
    expect(await w.fetch(a, undefined, 2, 2)).toEqual({ type: "batch", envelopes: envelopes.slice(2), more: false });
    expect((await w.snapshot()).usage.envelopes).toBe(3);
  });

  it("M10_MB_CURSOR: one device's erase is durable and cannot erase its peer's copy", async (ctx) => {
    const w = await setup(ctx, backend), sender = await w.login(), a = await w.login(w.f.a), b = await w.login(w.f.b), e = await w.f.envelope();
    await w.call(sender, { type: "publish", envelope: e });
    await w.erase(a, 1);
    await w.restart();
    const aAgain = await w.login(w.f.a), bAgain = await w.login(w.f.b);
    expect((await w.fetch(aAgain)).envelopes).toEqual([]);
    expect((await w.fetch(bAgain)).envelopes).toEqual([e]);
    await w.erase(bAgain, 1);
    expect((await w.snapshot()).usage.envelopes).toBe(0);
  });

  it("M10_MB_FUTURE_ACK: future or decreasing erase cannot move the cursor", async (ctx) => {
    const w = await setup(ctx, backend), sender = await w.login(), a = await w.login(w.f.a), b = await w.login(w.f.b);
    await w.call(sender, { type: "publish", envelope: await w.f.envelope() });
    expect(await w.erase(a, 2)).toEqual({ type: "error", code: "replay_rejected" });
    expect((await w.fetch(a)).envelopes).toHaveLength(1);
    await w.erase(a, 1);
    expect(await w.erase(a, 0)).toEqual({ type: "error", code: "replay_rejected" });
    expect((await w.fetch(b)).envelopes).toHaveLength(1);
  });

  it("M02_MB_ERASE_RETRY: retry after every recipient erases keeps the original receipt", async (ctx) => {
    const w = await setup(ctx, backend), sender = await w.login(), a = await w.login(w.f.a), b = await w.login(w.f.b), envelope = await w.f.envelope();
    const receipt = await w.call(sender, { type: "publish", envelope });
    await w.erase(a, 1); await w.erase(b, 1);
    await w.restart();
    const again = await w.login();
    expect(await w.call(again, { type: "publish", envelope })).toEqual(receipt);
    expect((await w.snapshot()).usage.envelopes).toBe(0);
    expect((await w.fetch(await w.login(w.f.a))).envelopes).toEqual([]);
  });

  it("F_MB_RETENTION: seven days survives; retention expiry removes bytes, not cloud receipts", async (ctx) => {
    const w = await setup(ctx, backend), sender = await w.login(), e = await w.f.envelope();
    const receipt = await w.call(sender, { type: "publish", envelope: e });
    await w.advance(7 * DAY);
    const a = await w.login(w.f.a);
    expect((await w.fetch(a)).envelopes).toEqual([e]);
    await w.advance(receipt.expires - w.now - 1);
    expect((await w.fetch(await w.login(w.f.a))).envelopes).toEqual([e]);
    await w.advance(1);
    expect((await w.fetch(await w.login(w.f.a))).envelopes).toEqual([]);
    expect((await w.snapshot()).usage.envelopes).toBe(0);
  });

  it("M13_MB_QUOTA_RACE: parallel uploads cannot spend the last quota twice", async (ctx) => {
    const owner = captureRelayClockOwner(ctx);
    const f = await fixture(), first = await f.envelope(f.a, 1, "silent"), second = await f.envelope(f.b, 1, "silent");
    const bytes = C(first).length;
    expect(C(second).length).toBe(bytes);
    const w = await new World(backend, f, owner).initialize(bytes * 2 - 1), a = await w.login(f.a), b = await w.login(f.b);
    if (backend === "durable-object") await setCloudMode(w.stub, "on");
    if (backend === "durable-object") await runInDurableObject(w.stub, (_instance, state) => {
      // Seed the measured usage boundary without writing 256 MiB on the CI host.
      new SqlMailboxStorage(state.storage.sql, work => state.storage.transactionSync(work)).put("usage", { bytes: 256 * 1024 * 1024 - bytes * 2 + 1, envelopes: 0, receipts: 0, reserved: 0, files: 0, fileReceipts: 0 });
    });
    const before = await w.snapshot();
    const replies = await Promise.all([w.call(a, { type: "publish", envelope: first }), w.call(b, { type: "publish", envelope: second })]);
    expect(replies.filter(r => r.type === "stored")).toHaveLength(1);
    expect(replies.filter(r => r.type === "error")).toEqual([{ type: "error", code: backend === "sqlite" ? "quota_exceeded" : "cloud_storage_quota_exceeded" }]);
    const after = await w.snapshot();
    expect(after.usage.envelopes).toBe(1);
    expect(after.usage.bytes).toBe((before.usage?.bytes ?? 0) + bytes);
    expect(after.usage.bytes).toBeLessThanOrEqual(backend === "sqlite" ? w.quota : 256 * 1024 * 1024);
    const receiver = await w.login(), delivered = [await w.fetch(receiver, f.a.device.id), await w.fetch(receiver, f.b.device.id)];
    expect(delivered.flatMap(r => r.envelopes)).toHaveLength(1);
  });

  it("M13_MB_BLOB_QUOTA_RACE: parallel file reservations cannot overrun storage", async (ctx) => {
    const chunkBytes = 65552, w = await setup(ctx, backend, chunkBytes * 2 - 1);
    const first = await w.login(), second = await w.login(), files = [randomHex(16), randomHex(16)];
    if (backend === "durable-object") await setCloudMode(w.stub, "on");
    if (backend === "durable-object") await runInDurableObject(w.stub, (_instance, state) => {
      new SqlMailboxStorage(state.storage.sql, work => state.storage.transactionSync(work)).put("usage", { bytes: 0, envelopes: 0, receipts: 0, reserved: 256 * 1024 * 1024 - chunkBytes * 2 + 1, files: 0, fileReceipts: 0 });
    });
    const before = await w.snapshot();
    const peers = [first, second], replies = await Promise.all(peers.map((peer, i) => w.call(peer, { type: "blob_reserve", file_id: files[i], chunks: 1, recipients: w.f.list.body.devices.map(d => d.id) })));
    const accepted = replies.map((r, i) => ({ r, i })).filter(({ r }) => r === null || r.type === "blob_reserved");
    expect(accepted).toHaveLength(1);
    expect(replies.filter(r => r?.type === "error")).toEqual([{ type: "error", code: backend === "sqlite" ? "quota_exceeded" : "cloud_storage_quota_exceeded" }]);
    const after = await w.snapshot();
    expect(after.usage.files).toBe(1);
    expect(after.usage.reserved).toBe(before.usage.reserved + chunkBytes);
    expect(after.usage.reserved).toBeLessThanOrEqual(backend === "sqlite" ? w.quota : 256 * 1024 * 1024);
    const index = accepted[0]!.i, sealed = new Uint8Array(chunkBytes).fill(19);
    expect((await w.blob(peers[index]!, "PUT", files[index]!, 0, sealed)).status).toBe(backend === "sqlite" ? 204 : 201);
    expect((await w.blob(await w.login(w.f.a), "GET", files[index]!, 0)).bytes).toEqual(Array.from(sealed));
  });

  it("M11_MB_REVOKE: list commit cuts off a mid-stream blob grant and removed device fetch", async (ctx) => {
    const w = await setup(ctx, backend), sender = await w.login(), a = await w.login(w.f.a), file = randomHex(16), sealed = new Uint8Array(65552).fill(47);
    await w.call(sender, { type: "publish", envelope: await w.f.envelope() });
    await w.call(sender, { type: "blob_reserve", file_id: file, chunks: 2, recipients: w.f.list.body.devices.map(d => d.id) });
    expect((await w.blob(sender, "PUT", file, 0, sealed)).status).toBe(backend === "sqlite" ? 204 : 201);
    expect((await w.blob(a, "GET", file, 0)).bytes).toEqual(Array.from(sealed));
    await revoke(w, sender);
    expect((await w.blob(a, "GET", file, 0)).status).toBe(backend === "sqlite" ? 403 : 401);
    expect((await w.blob(sender, "PUT", file, 1, sealed)).status).toBe(backend === "sqlite" ? 403 : 401);
    if (backend === "sqlite") {
      expect(await w.fetch(a)).toEqual({ type: "error", code: "unauthenticated" });
      expect((await local("/probe", { binding: w.f.binding, endpoint: w.f.a.device.id })).status).toBe(403);
    }
    else {
      expect((await a.socket!.closed()).code).toBe(4401);
      const response = await w.stub.fetch(new Request(`https://relay.test/e2e/v1?binding=${w.f.binding}&endpoint=${w.f.a.device.id}`, { headers: { upgrade: "websocket" } }));
      expect(response.status).toBe(401);
    }
    const next = await w.login();
    expect((await w.call(next, { type: "fetch", epoch: 2, sender: w.f.a.device.id, after: 0, limit: 100 })).envelopes).toEqual([]);
  });

  for (const [id, wire, code] of [
    ["M13_MB_GARBLED", '{"type":"publish","type":"fetch"}', "invalid_encoding"],
    ["M13_MB_DEPTH", '['.repeat(33) + '0' + ']'.repeat(33), "limit_exceeded"],
    ["M13_MB_OVERSIZE", null, "limit_exceeded"],
  ]) it(`${id}: bad envelope is rejected before storage changes`, async (ctx) => {
    const w = await setup(ctx, backend), sender = await w.login(), before = await w.snapshot();
    const oversized = await w.f.envelope(); oversized.header.bucket = 524288;
    expect(await w.raw(sender, wire ?? canonical({ type: "publish", envelope: oversized }))).toEqual({ type: "error", code });
    const after = await w.snapshot();
    expect(after.usage).toEqual(before.usage);
    expect(after.rows).toEqual(before.rows);
  });

  it("F_MB_RESTART: restart between pages preserves exact accepted bytes and retry identity", async (ctx) => {
    const w = await setup(ctx, backend), sender = await w.login(), a = await w.login(w.f.a);
    const envelopes = [await w.f.envelope(), await w.f.envelope(w.f.connector, 2), await w.f.envelope(w.f.connector, 3)];
    const receipts = [];
    for (const envelope of envelopes) receipts.push(await w.call(sender, { type: "publish", envelope }));
    expect((await w.fetch(a, undefined, 0, 1)).envelopes).toEqual(envelopes.slice(0, 1));
    await w.restart();
    const recipient = backend === "sqlite" ? await w.login(w.f.a) : a;
    expect((await w.fetch(recipient, undefined, 1, 2)).envelopes).toEqual(envelopes.slice(1));
    expect((await w.fetch(recipient)).envelopes).toEqual(envelopes);
    expect(await w.call(await w.login(), { type: "publish", envelope: envelopes[0] })).toEqual(receipts[0]);
    expect((await w.snapshot()).usage.envelopes).toBe(3);
    const fourth = await w.f.envelope(w.f.connector, 4);
    expect((await w.call(await w.login(), { type: "publish", envelope: fourth })).type).toBe("stored");
    expect((await w.fetch(recipient, undefined, 3)).envelopes).toEqual([fourth]);
  });

  it("M08_MB_PRIVACY: client-sealed canaries never appear in storage or captured logs", async (ctx) => {
    const w = await setup(ctx, backend), sender = await w.login(), envelope = await w.f.envelope();
    const plain = new Uint8Array(1024), content = new TextEncoder().encode(canaries.join("|")); plain.set(content);
    const key = await crypto.subtle.generateKey({ name: "AES-GCM", length: 256 }, false, ["encrypt", "decrypt"]) as CryptoKey;
    const sealed = await crypto.subtle.encrypt({ name: "AES-GCM", iv: unhex(envelope.header.nonce) }, key, plain);
    envelope.ciphertext = hex(new Uint8Array(sealed)); await resign(envelope, w.f.connector);
    // Prove that the marker really entered the endpoint cipher, rather than
    // checking arbitrary random bytes which never held any content.
    expect(new TextDecoder().decode(await crypto.subtle.decrypt({ name: "AES-GCM", iv: unhex(envelope.header.nonce) }, key, sealed))).toContain(canaries[0]);
    const logs: unknown[] = [];
    for (const method of ["log", "info", "warn", "error", "debug"] as const) vi.spyOn(console, method).mockImplementation((...args: unknown[]) => { logs.push(args); });
    expect((await w.call(sender, { type: "publish", envelope })).type).toBe("stored");
    const recipient = await w.login(w.f.a);
    expect((await w.fetch(recipient)).envelopes).toEqual([envelope]);
    const snapshot = await w.snapshot(), captured = JSON.stringify({ snapshot, logs });
    for (const canary of canaries) { expect(captured).not.toContain(canary); expect(captured).not.toContain(hex(new TextEncoder().encode(canary))); }
    if (backend === "durable-object") {
      expect(snapshot.wakes).toHaveLength(2);
      const pushes: unknown[] = [];
      const fcm = new FcmClient({ credentialRevision: "1", serviceAccountJson: await serviceAccountJson(), fetcher: async (input, init) => {
        const request = new Request(input, init);
        if (request.url.includes("oauth2")) return Response.json({ access_token: "synthetic-test-token", expires_in: 3600 });
        pushes.push(await request.json());
        return Response.json({ name: "accepted" });
      } });
      const target = { token: "aa".repeat(32), environment: "sandbox" as const, topic: "net.unboundchat.app" };
      const apns = new ApnsClient({ environment: target.environment, topic: target.topic, configurationHash: "11".repeat(32), isCurrent: () => true,
        issue: async () => ({ token: "head.claims.signature", issuedAt: Date.now(), reuseUntil: Date.now() + 10000, configurationHash: "11".repeat(32) }),
        fetcher: async (_input, init) => { pushes.push(JSON.parse(String(init?.body))); return new Response(null, { status: 200 }); } });
      for (const job of snapshot.wakes) {
        expect(Object.keys(job).sort()).toEqual(["attempt", "due", "expires", "notify", "payload"]);
        expect(Object.keys(job.payload).sort()).toEqual(["binding", "cursor", "device", "epoch", "v"]);
        expect(job.notify).toBe("answer");
        expect(await fcm.sendMailbox(testFid, job.payload, job.notify)).toMatchObject({ outcome: "success" });
        expect(await apns.sendMailbox(target, job.payload, job.notify, { expiresAt: Date.now() + 60000, requestId: crypto.randomUUID() })).toMatchObject({ outcome: "success" });
        const [fcmWire, apnsWire] = pushes.slice(-2) as Frame[];
        expect(Object.keys(fcmWire!).sort()).toEqual(["message"]);
        expect(Object.keys(fcmWire!.message).sort()).toEqual(["android", "data", "fid"]);
        expect(Object.keys(fcmWire!.message.android).sort()).toEqual(["collapse_key", "direct_boot_ok", "priority", "restricted_package_name", "ttl"]);
        expect(fcmWire!.message.android.direct_boot_ok).toBe(true);
        expect(fcmWire!.message.data).toEqual(Object.fromEntries(Object.entries(job.payload).map(([key, value]) => [key, String(value)])));
        expect(apnsWire).toEqual({ aps: { alert: { title: "UnboundChat" }, sound: "default", "content-available": 1 }, ...job.payload });
      }
      await apns.join();
      for (const canary of canaries) expect(JSON.stringify({ pushes, logs })).not.toContain(canary);
    } else expect(snapshot.wakes).toEqual([]); // Self-host delivery has no push provider.
  });
});
