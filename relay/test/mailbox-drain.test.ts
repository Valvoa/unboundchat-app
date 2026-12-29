// SPDX-License-Identifier: MIT
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { Mailbox } from "../src/mailbox/mailbox";
import { SqlMailboxStorage, MemoryMailboxStorage } from "../src/mailbox/storage";
import { DeviceKeyAuthProvider } from "../src/mailbox/auth";
import { CloudBindingPlan, CloudPlanError, CLOUD_FREE_BYTES } from "../src/grants/cloud-plan";
import { MailboxTransport } from "../src/mailbox/transport";
import { env, SELF, runInDurableObject } from "cloudflare:test";
import { setCloudMode } from "./cloud-mode-fixture";
import { SocketDriver } from "./helpers";
import type { AuthChallenge } from "../src/mailbox/wire";
import { canonical, DAY, digest, randomHex } from "../src/mailbox/wire";
import { fixture, signature, transportSocket } from "./mailbox-fixture";

async function setup(options: Parameters<typeof fixture>[0] = {}) {
  const f = await fixture(options), store = new MemoryMailboxStorage(), box = new Mailbox(store);
  box.provision({ binding: f.binding, connector: f.connector.device, expires: Date.now() + 600000 });
  const provider = new DeviceKeyAuthProvider(store);
  async function login(who = f.connector) {
    const challenge = await provider.challenge("https://relay.test", f.binding, who.device.id);
    return box.authenticate({ type: "auth", provider: "device-key", challenge, token: null,
      signature: await signature(who.signing, "transport-auth", challenge) }, randomHex(16), "https://relay.test", provider);
  }
  await box.register((await login()).id, f.list);
  return { ...f, box, store, login, connectorSession: await login(), app: await login(f.a), sibling: await login(f.b) };
}

describe("mailbox quota drain", () => {
  it("cannot turn parallel silent writers without incoming backlog into drain traffic", async () => {
    const f = await setup(), first = await f.envelope(f.a, 1, "silent"), second = await f.envelope(f.b, 1, "silent");
    const bytes = f.C(first).length;
    f.store.put("usage", { bytes: CLOUD_FREE_BYTES - bytes * 2 + 1, reserved: 0, envelopes: 0, receipts: 0, files: 0, fileReceipts: 0 });
    const results = await Promise.allSettled([f.box.publish(f.app.id, first), f.box.publish(f.sibling.id, second)]);
    expect(results.filter(r => r.status === "fulfilled")).toHaveLength(1);
    expect(f.store.scan("drain-usage:", 33)).toEqual([]);
    expect(f.store.get<{ bytes: number }>("usage")!.bytes).toBeLessThanOrEqual(CLOUD_FREE_BYTES);
  });

  it("requires the sender's live ordinary backlog even on a forced shared-pool fallback", async () => {
    const f = await setup(), incoming = await f.envelope(), reply = await f.envelope(f.a, 1, "silent");
    await f.box.publish(f.connectorSession.id, incoming);
    f.box.erase(f.app.id, 1, f.connector.device.id, 1);
    const usage = f.store.get("usage");
    // A sibling still has a copy; it does not grant this endpoint a reserve.
    expect(f.box.fetch(f.sibling.id, 1, f.connector.device.id, 0, 32).envelopes).toEqual([incoming]);
    await expect(f.box.publishWithStatus(f.app.id, reply, true)).rejects.toThrow("quota_exceeded");
    expect(f.store.get("usage")).toEqual(usage);
    expect(f.store.scan("drain-usage:", 33)).toEqual([]);
    expect(f.box.fetch(f.connectorSession.id, 1, f.a.device.id, 0, 32).envelopes).toEqual([]);
  });

  it("rechecks backing delivery inside the commit after a concurrent durable erase", async () => {
    const f = await setup(), reply = await f.envelope(f.a, 1, "silent");
    await f.box.publish(f.connectorSession.id, await f.envelope());
    expect(f.box.drainEligible(reply)).toBe(true);
    const logs = vi.spyOn(console, "log").mockImplementation(() => {});
    try {
      const pending = f.box.publishWithStatus(f.app.id, reply, true);
      // Envelope verification yields before the transaction; preflight is stale.
      f.box.erase(f.app.id, 1, f.connector.device.id, 1);
      await expect(pending).rejects.toThrow("quota_exceeded");
      expect(f.store.scan("drain-usage:", 33)).toEqual([]);
      expect(logs.mock.calls.map(([wire]) => JSON.parse(String(wire)))).toContainEqual({
        code: "cloud.mailbox_write.blocked", errorType: "MailboxError", errorCode: "quota_exceeded", reason: "drain_backlog", count: 0,
      });
    } finally { logs.mockRestore(); }
  });

  it.each(["envelopes", "bytes", "receipts"] as const)("keeps bounded reply capacity at the %s quota and drains 270 envelopes", async quota => {
    const f = await setup();
    for (let seq = 1; seq <= 270; seq++) await f.box.publish(f.connectorSession.id, await f.envelope(f.connector, seq));
    const usage = f.store.get<Record<string, number>>("usage")!;
    // Model older retained history without writing hundreds of MiB on the gate host.
    usage[quota] = quota === "bytes" ? CLOUD_FREE_BYTES : quota === "receipts" ? 100000 : 4096;
    f.store.put("usage", usage);
    await expect(f.box.publish(f.connectorSession.id, await f.envelope(f.connector, 271))).rejects.toThrow("quota_exceeded");
    // 1.5.208 sends its encrypted reply before it asks for the backlog.
    const ack = await f.envelope(f.a, 1, "silent");
    await expect(f.box.publish(f.app.id, ack)).resolves.toMatchObject({ id: ack.header.id });
    let through = 0;
    while (through < 270) {
      const page = f.box.fetch(f.app.id, 1, f.connector.device.id, through, 32);
      expect(page.envelopes.length).toBeGreaterThan(0);
      through = page.envelopes.at(-1)!.header.seq;
      f.box.erase(f.app.id, 1, f.connector.device.id, through);
    }
    // Erasing one recipient must preserve the other's copy.
    expect(f.box.fetch(f.sibling.id, 1, f.connector.device.id, 0, 100).envelopes).toHaveLength(100);
    f.box.erase(f.sibling.id, 1, f.connector.device.id, 270);
    expect(f.box.fetch(f.app.id, 1, f.connector.device.id, 0, 100).envelopes).toEqual([]);
    expect(f.box.fetch(f.connectorSession.id, 1, f.a.device.id, 0, 100).envelopes).toEqual([ack]);
    f.box.erase(f.connectorSession.id, 1, f.a.device.id, 1);
    // Lifetime receipt exhaustion intentionally still refuses new ordinary work.
    if (quota !== "receipts") await expect(f.box.publish(f.connectorSession.id, await f.envelope(f.connector, 271))).resolves.toMatchObject({ type: "stored" });
    expect(await f.box.publish(f.app.id, ack)).toMatchObject({ id: ack.header.id });
  });

  it("retains fetched backlog until each recipient durably erases it", async () => {
    const f = await setup();
    for (let seq = 1; seq <= 280; seq++) await f.box.publish(f.connectorSession.id, await f.envelope(f.connector, seq));
    // Ten already-admitted copies plus 270 unread ones; other retained storage
    // puts the global ledger at its production 4,096-envelope boundary.
    const usage = f.store.get<Record<string, number>>("usage")!;
    f.store.put("usage", { ...usage, envelopes: 4096 });
    const next = await f.envelope(f.connector, 281);
    await expect(f.box.publish(f.connectorSession.id, next)).rejects.toThrow("quota_exceeded");
    expect(f.box.fetch(f.app.id, 1, f.connector.device.id, 10, 32).envelopes[0]!.header.seq).toBe(11);
    // A sibling's copy survives; only its own cursor releases it.
    expect(f.box.fetch(f.sibling.id, 1, f.connector.device.id, 0, 32).envelopes[0]!.header.seq).toBe(1);
    f.box.fetch(f.sibling.id, 1, f.connector.device.id, 10, 32);
    await expect(f.box.publish(f.connectorSession.id, next)).rejects.toThrow("quota_exceeded");
    const restored = new Mailbox(f.store);
    expect(restored.fetch(f.app.id, 1, f.connector.device.id, 0, 32).envelopes[0]!.header.seq).toBe(1);
    f.box.erase(f.app.id, 1, f.connector.device.id, 10);
    f.box.erase(f.sibling.id, 1, f.connector.device.id, 10);
    await expect(f.box.publish(f.connectorSession.id, next)).resolves.toMatchObject({ type: "stored" });
    let through = 10;
    while (through < 280) {
      const page = f.box.fetch(f.app.id, 1, f.connector.device.id, through, 32);
      through = page.envelopes.at(-1)!.header.seq;
    }
    // Fetching every page still leaves exact bytes available after restart.
    f.box.fetch(f.app.id, 1, f.connector.device.id, through, 32);
    expect(new Mailbox(f.store).fetch(f.app.id, 1, f.connector.device.id, 0, 32).envelopes[0]!.header.seq).toBe(11);
    f.box.erase(f.app.id, 1, f.connector.device.id, through);
    expect(f.box.fetch(f.app.id, 1, f.connector.device.id, 0, 32).envelopes.every(e => e.header.seq > through)).toBe(true);
    expect(f.box.fetch(f.sibling.id, 1, f.connector.device.id, 0, 32).envelopes[0]!.header.seq).toBe(11);
  });

  it("recovers pipelined write/fetch at quota after durable erases through Durable Object WebSockets", async () => {
    const f = await setup(), stub = env.GATEWAY_RELAY.getByName(f.binding);
    for (let seq = 1; seq <= 280; seq++) await f.box.publish(f.connectorSession.id, await f.envelope(f.connector, seq));
    f.store.put("usage", { ...f.store.get<Record<string, number>>("usage")!, envelopes: 4096 });
    await stub.initializeMailbox({ binding: f.binding, connector: f.connector.device, expires: Date.now() + 600000 });
    await setCloudMode(stub, "off");
    await runInDurableObject(stub, (_instance, state) => {
      const storage = new SqlMailboxStorage(state.storage.sql, work => state.storage.transactionSync(work));
      for (const row of f.store.scan("", 10000)) if (!row.key.startsWith("session:")) storage.put(row.key, row.value);
    });
    async function connect(who: typeof f.a) {
      const response = await SELF.fetch(`https://relay.test/e2e/v1?binding=${f.binding}&endpoint=${who.device.id}`, { headers: { upgrade: "websocket" } });
      expect(response.status).toBe(101); response.webSocket!.accept();
      const driver = new SocketDriver(response.webSocket!);
      const first = await driver.next() as { body: AuthChallenge };
      driver.socket.send(canonical({ type: "auth", provider: "device-key", challenge: first.body, token: null, signature: await signature(who.signing, "transport-auth", first.body) }));
      expect(await driver.next()).toMatchObject({ type: "authenticated" });
      return driver;
    }
    const app = await connect(f.a), sibling = await connect(f.b), connector = await connect(f.connector);
    try {
      // Paging alone leaves quota occupied. Erase follows durable admission.
      sibling.socket.send(canonical({ type: "fetch", epoch: 1, sender: f.connector.device.id, after: 10, limit: 32 }));
      expect(await sibling.next()).toMatchObject({ type: "batch" });
      sibling.socket.send(canonical({ type: "erase", epoch: 1, sender: f.connector.device.id, through: 10 }));
      expect(await sibling.next()).toEqual({ type: "erased" });
      const ack = await f.envelope(f.a, 1, "silent");
      app.socket.send(canonical({ type: "publish", envelope: ack }));
      app.socket.send(canonical({ type: "fetch", epoch: 1, sender: f.connector.device.id, after: 10, limit: 32 }));
      const replies = [await app.next(), await app.next()] as Record<string, any>[];
      expect(replies.map(r => r.type).sort()).toEqual(["batch", "stored"]);
      let through = replies.find(r => r.type === "batch")!.envelopes.at(-1).header.seq as number;
      app.socket.send(canonical({ type: "erase", epoch: 1, sender: f.connector.device.id, through }));
      expect(await app.next()).toEqual({ type: "erased" });
      while (through < 280) {
        app.socket.send(canonical({ type: "fetch", epoch: 1, sender: f.connector.device.id, after: through, limit: 32 }));
        const page = await app.next() as Record<string, any>;
        expect(page.type).toBe("batch"); through = page.envelopes.at(-1).header.seq;
        app.socket.send(canonical({ type: "erase", epoch: 1, sender: f.connector.device.id, through }));
        expect(await app.next()).toEqual({ type: "erased" });
      }
      connector.socket.send(canonical({ type: "publish", envelope: await f.envelope(f.connector, 281) }));
      expect(await connector.next()).toMatchObject({ type: "stored" });
    } finally {
      for (const socket of [app, sibling, connector]) { socket.close(); await socket.closed(); }
    }
  });

  it("keeps future and unrelated fetch cursors read-only", async () => {
    const f = await setup(), e = await f.envelope();
    await f.box.publish(f.connectorSession.id, e);
    expect(f.box.fetch(f.app.id, 1, f.connector.device.id, 99, 32).envelopes).toEqual([]);
    expect(f.box.fetch(f.app.id, 1, f.a.device.id, 1, 32).envelopes).toEqual([]);
    expect(f.box.fetch(f.app.id, 1, f.connector.device.id, 0, 32).envelopes).toEqual([e]);
  });

  it("erases across the ordinary cap into reserved reply rows before committing the cursor", async () => {
    const f = await setup();
    await f.box.publish(f.connectorSession.id, await f.envelope());
    const epoch = String(1).padStart(16, "0"), prefix = `delivery:${f.app.endpoint}:${epoch}:${f.connector.device.id}:`;
    // Lightweight expired-record indexes exercise the exact scan boundary;
    // no thousands of ciphertext payloads or crypto operations are needed.
    for (let seq = 2; seq <= 4129; seq++) f.store.put(prefix + String(seq).padStart(16, "0"), { envelope: "expired", seq, expires: Date.now() + 60000 });
    f.store.put(`stream:${epoch}:${f.connector.device.id}`, 4129);
    f.box.erase(f.app.id, 1, f.connector.device.id, 4129);
    expect(f.store.scan(prefix, 1)).toEqual([]);
  });

  it("bounds opaque silent writers independently and diagnoses exhausted reserve", async () => {
    const f = await setup(), logs = vi.spyOn(console, "log").mockImplementation(() => {});
    try {
      await f.box.publish(f.connectorSession.id, await f.envelope());
      f.store.put("usage", { bytes: 0, reserved: 0, envelopes: 4096, receipts: 0, files: 0, fileReceipts: 0 });
      for (let seq = 1; seq <= 32; seq++) await f.box.publish(f.app.id, await f.envelope(f.a, seq, "silent"));
      const restored = new Mailbox(f.store);
      await expect(restored.publish(f.app.id, await f.envelope(f.a, 33, "silent"))).rejects.toThrow("mailbox_drain_limit");
      // Neither fetching the reserve nor reconstructing the mailbox frees it.
      restored.fetch(f.connectorSession.id, 1, f.a.device.id, 32, 32);
      await expect(new Mailbox(f.store).publish(f.app.id, await f.envelope(f.a, 33, "silent"))).rejects.toThrow("mailbox_drain_limit");
      await expect(f.box.publish(f.sibling.id, await f.envelope(f.b, 1, "silent"))).resolves.toMatchObject({ type: "stored" });
      f.box.erase(f.connectorSession.id, 1, f.a.device.id, 32);
      await expect(f.box.publish(f.app.id, await f.envelope(f.a, 33, "silent"))).resolves.toMatchObject({ type: "stored" });
      expect(JSON.stringify(logs.mock.calls)).toContain("mailbox_drain_limit");
    } finally { logs.mockRestore(); }
  });
  it("admits a maximum-sized silent reply but bounds its sender's reserved bytes", async () => {
    const f = await setup();
    await f.box.publish(f.connectorSession.id, await f.envelope());
    f.store.put("usage", { bytes: 0, reserved: 0, envelopes: 4096, receipts: 0, files: 0, fileReceipts: 0 });
    async function largeReply(seq: number) {
      const envelope = await f.envelope(f.a, seq, "silent");
      envelope.header.bucket = 262144; envelope.ciphertext = "11".repeat(262160);
      envelope.signature = await signature(f.a.signing, "envelope", { header: envelope.header, wraps: envelope.wraps, ciphertext: envelope.ciphertext });
      return envelope;
    }
    await expect(f.box.publish(f.app.id, await largeReply(1))).resolves.toMatchObject({ type: "stored" });
    await expect(f.box.publish(f.app.id, await largeReply(2))).rejects.toThrow("mailbox_drain_limit");
    await expect(f.box.publish(f.sibling.id, await f.envelope(f.b, 1, "silent"))).resolves.toMatchObject({ type: "stored" });
  });

  it("checks swept retry conflicts before an exhausted shared budget with plan enforcement on", async () => {
    const f = await setup(), sent: Record<string, unknown>[] = [];
    const existing = await f.envelope(f.a, 1, "silent");
    await f.box.publish(f.app.id, existing);
    new Mailbox(f.store, () => Date.now() + 29 * DAY).sweep();
    expect(f.store.scan("receipt:", 10)).toEqual([]);
    expect(f.store.scan("envelope:", 10)).toEqual([]);
    const session = await f.login(f.a);
    const reserve = vi.fn(async () => { throw new CloudPlanError("cloud_storage_quota_exceeded"); });
    const plan = new CloudBindingPlan(f.store, Date.now, "on");
    const transport = new MailboxTransport(f.store, {
      plan, budget: () => ({ reserve } as unknown as import("../src/grants/cloud-budget").CloudBudget),
      accept() {}, sockets: () => [], alarm: async () => {}, sendWake: async () => true,
    }, env);
    const socket = { deserializeAttachment: () => ({ role: "mailbox", session: session.id, connection: session.connection, origin: session.origin }),
      send: (wire: string) => sent.push(JSON.parse(wire)) } as unknown as WebSocket;
    const allocations = () => ["usage", "stream:", "envelope:", "delivery:", "receipt:", "drain-usage:"].flatMap(prefix => f.store.scan(prefix, 1000));
    const before = allocations();
    const logs = vi.spyOn(console, "log").mockImplementation(() => {});
    try {
      await transport.message(socket, canonical({ type: "publish", envelope: existing }));
      expect(sent.at(-1)).toEqual({ type: "error", code: "idempotency_conflict" });
      expect(reserve).not.toHaveBeenCalled();
      expect(allocations()).toEqual(before);
      // A new sequence must still go through admission without allocating data.
      await transport.message(socket, canonical({ type: "publish", envelope: await f.envelope(f.a, 2, "silent") }));
      expect(sent.at(-1)).toEqual({ type: "error", code: "cloud_storage_quota_exceeded" });
      expect(reserve).toHaveBeenCalledTimes(1);
      expect(allocations()).toEqual(before);
      expect(logs.mock.calls.map(([wire]) => JSON.parse(String(wire)))).toEqual(expect.arrayContaining([
        expect.objectContaining({ code: "cloud.mailbox.failed", errorType: "MailboxError", errorCode: "idempotency_conflict" }),
        expect.objectContaining({ code: "cloud.mailbox.failed", errorType: "MailboxError", errorCode: "cloud_storage_quota_exceeded" }),
      ]));
    } finally { logs.mockRestore(); }
  });

  it("keeps fetch, erase and a sealed reply usable when the shared byte pool is full", async () => {
    const f = await setup(), sent: Record<string, unknown>[] = [];
    const reserve = vi.fn(async () => { throw new CloudPlanError("cloud_storage_quota_exceeded"); });
    const plan = new CloudBindingPlan(f.store, Date.now, "on");
    const transport = new MailboxTransport(f.store, {
      plan, budget: () => ({ reserve } as unknown as import("../src/grants/cloud-budget").CloudBudget),
      accept() {}, sockets: () => [], alarm: async () => {}, sendWake: async () => true,
    }, env);
    let attachment = { role: "mailbox", session: f.app.id, connection: f.app.connection, origin: f.app.origin };
    const socket = { deserializeAttachment: () => attachment,
      serializeAttachment: (next: typeof attachment) => { attachment = next; },
      send: (wire: string) => sent.push(JSON.parse(wire)) } as unknown as WebSocket;
    await f.box.publish(f.connectorSession.id, await f.envelope());
    const existing = await f.envelope(f.a, 1, "silent");
    await f.box.publish(f.app.id, existing);
    await transport.message(socket, canonical({ type: "publish", envelope: existing }));
    expect(sent.at(-1)).toMatchObject({ type: "stored", id: existing.header.id });
    expect(reserve).not.toHaveBeenCalled();
    const ack = await f.envelope(f.a, 2, "silent");
    await transport.message(socket, canonical({ type: "publish", envelope: ack }));
    expect(sent.at(-1)).toMatchObject({ type: "stored", id: ack.header.id });
    await transport.message(socket, canonical({ type: "fetch", epoch: 1, sender: f.connector.device.id, after: 0, limit: 32 }));
    expect(sent.at(-1)).toMatchObject({ type: "batch" });
    // A forged silent envelope never acquires reserve, even with backing work.
    const forged = await f.envelope(f.a, 3, "silent"); forged.signature = "00".repeat(64);
    await transport.message(socket, canonical({ type: "publish", envelope: forged }));
    expect(sent.at(-1)).toEqual({ type: "error", code: "invalid_envelope" });
    await transport.message(socket, canonical({ type: "erase", epoch: 1, sender: f.connector.device.id, through: 1 }));
    expect(sent.at(-1)).toEqual({ type: "erased" });
    // The other recipient's backlog cannot extend this sender's reply lane.
    await transport.message(socket, canonical({ type: "publish", envelope: await f.envelope(f.a, 3, "silent") }));
    expect(sent.at(-1)).toEqual({ type: "error", code: "cloud_storage_quota_exceeded" });
    expect(reserve).toHaveBeenCalledTimes(3);
    expect(f.box.fetch(f.connectorSession.id, 1, f.a.device.id, 0, 100).envelopes).toEqual([existing, ack]);
  });

});

type Setup = Awaited<ReturnType<typeof setup>>;
const MiB = 1048576;
// Model a pool pinned by a device that never erases, without 4,096 signatures.
const fullPool = (f: Setup) => f.store.put("usage", { bytes: 0, reserved: 0, envelopes: 4096, receipts: 0, files: 0, fileReceipts: 0 });
const drainUsage = (f: Setup, who: Setup["a"]) => f.store.get(`drain-usage:${who.device.id}`);
async function maxSize(f: Setup, who: Setup["a"], seq: number, notify: "silent" | "answer" = "silent") {
  const envelope = await f.envelope(who, seq, notify);
  envelope.header.bucket = 262144; envelope.ciphertext = "11".repeat(262160);
  envelope.signature = await signature(who.signing, "envelope", { header: envelope.header, wraps: envelope.wraps, ciphertext: envelope.ciphertext });
  return envelope;
}
const refused = (reason: string, count: number, route: string) => ({
  code: "cloud.mailbox_write.blocked", errorType: "MailboxError", errorCode: "mailbox_drain_limit", reason, count, route,
});
type MailboxOptions = ConstructorParameters<typeof Mailbox>[4];
function accountRefusingTransport(f: Setup, options?: MailboxOptions) {
  const reserve = vi.fn(async () => { throw new CloudPlanError("cloud_storage_quota_exceeded"); });
  const plan = new CloudBindingPlan(f.store, Date.now, "on"), budget = () => ({ reserve } as unknown as import("../src/grants/cloud-budget").CloudBudget);
  const transport = new MailboxTransport(f.store, {
    plan, budget, accept() {}, sockets: () => [], alarm: async () => {}, sendWake: async () => true,
  }, env);
  // The production transport never passes the option, so no option is the
  // default. Otherwise swap in a mailbox that differs only by it: same
  // storage, clock, plan and budget.
  if (options) Object.assign(transport, { box: new Mailbox(f.store, Date.now, plan, budget, options) });
  return { transport, reserve, socket: (session: Setup["app"]) => transportSocket(transport, session) };
}
// The binding's own plan byte cap (enforcement on), with the envelope count low.
const enforced = (f: Setup) => new Mailbox(f.store, Date.now, new CloudBindingPlan(f.store, Date.now, "on"));
const fullBytes = (f: Setup) => f.store.put("usage", { bytes: CLOUD_FREE_BYTES, reserved: 0, envelopes: 0, receipts: 0, files: 0, fileReceipts: 0 });
// The connector registers the next signed list; `demote` loses its admin flag.
async function nextList(f: Setup, demote: Setup["a"]) {
  const previous = f.box.currentList()!, list = structuredClone(previous);
  list.body.epoch++; list.body.previous = await digest(f.C(previous));
  for (const d of [list.body.connector, ...list.body.devices]) { d.key_id = randomHex(16); d.enc_key = randomHex(32); }
  list.body.devices.find(d => d.id === demote.device.id)!.admin = false;
  list.signature = await signature(f.owner.signing, "device-list", { body: list.body, signer: "owner" });
  await f.box.register((await f.login()).id, list);
  return list;
}

describe("mailbox admin reserve (chatapp-gw826)", () => {
  const logs: Record<string, unknown>[] = [];
  beforeEach(() => {
    logs.length = 0;
    vi.spyOn(console, "log").mockImplementation(line => logs.push(JSON.parse(String(line))));
  });
  afterEach(() => vi.restoreAllMocks());
  const drained = (route: string) => logs.filter(e => e.code === "cloud.mailbox_drain.ok" && e.route === route).length;

  it("T2: gives a non-admin, and the connector answering one, nothing new at a full pool", async () => {
    const f = await setup();
    await f.box.publish(f.connectorSession.id, await f.envelope());
    f.box.erase(f.app.id, 1, f.connector.device.id, 1);
    // A non-admin's undrained envelope cannot open the connector's admin route.
    await f.box.publish(f.app.id, await f.envelope(f.a, 1, "silent"));
    fullPool(f);
    await expect(f.box.publish(f.app.id, await f.envelope(f.a, 2, "silent"))).rejects.toThrow("quota_exceeded");
    await expect(f.box.publish(f.connectorSession.id, await f.envelope(f.connector, 2, "answer"))).rejects.toThrow("quota_exceeded");
    expect(f.store.scan("drain-usage:", 33)).toEqual([]);
    // B still holds the connector's ordinary envelope: today's reply route.
    await expect(f.box.publish(f.sibling.id, await f.envelope(f.b, 1, "silent"))).resolves.toMatchObject({ type: "stored" });
    await expect(f.box.publish(f.connectorSession.id, await f.envelope(f.connector, 2, "answer"))).rejects.toThrow("quota_exceeded");
    for (let seq = 2; seq <= 33; seq++) await f.box.publish(f.connectorSession.id, await f.envelope(f.connector, seq, "silent"));
    await expect(f.box.publish(f.connectorSession.id, await f.envelope(f.connector, 34, "silent"))).rejects.toThrow("mailbox_drain_limit");
    expect(logs).toContainEqual(refused("drain_envelopes", 32, "reply"));
    expect([drained("reply"), drained("admin_request"), drained("admin_reply")]).toEqual([33, 0, 0]);
  });

  it("T2: admits an admin's silent request to the connector but not a non-admin's", async () => {
    const f = await setup({ admin: ["a"] });
    fullPool(f);
    await expect(f.box.publish(f.sibling.id, await f.envelope(f.b, 1, "silent"))).rejects.toThrow("quota_exceeded");
    const request = await f.envelope(f.a, 1, "silent");
    await expect(f.box.publish(f.app.id, request)).resolves.toMatchObject({ type: "stored" });
    expect(drainUsage(f, f.a)).toEqual({ envelopes: 1, bytes: f.C(request).length, receipts: 1 });
    // A pending admin request lends a non-admin nothing.
    await expect(f.box.publish(f.sibling.id, await f.envelope(f.b, 1, "silent"))).rejects.toThrow("quota_exceeded");
    expect(drainUsage(f, f.b)).toBeUndefined();
    expect(logs).toContainEqual(expect.objectContaining({ code: "cloud.mailbox_drain.ok", reason: "envelopes", route: "admin_request", count: 1 }));
  });

  it("T3: bounds an admin's requests at 32 and refills envelopes and bytes, not receipts, when the connector erases", async () => {
    const f = await setup({ admin: ["a"] });
    fullPool(f);
    let bytes = 0;
    for (let seq = 1; seq <= 32; seq++) {
      const e = await f.envelope(f.a, seq, "silent"); bytes += f.C(e).length;
      await expect(f.box.publish(f.app.id, e)).resolves.toMatchObject({ type: "stored" });
    }
    const next = await f.envelope(f.a, 33, "silent");
    await expect(new Mailbox(f.store).publish(f.app.id, next)).rejects.toThrow("mailbox_drain_limit");
    expect(logs).toContainEqual(refused("drain_envelopes", 32, "admin_request"));
    // Neither a restart nor a connector fetch frees the reserve.
    new Mailbox(f.store).fetch(f.connectorSession.id, 1, f.a.device.id, 0, 32);
    await expect(new Mailbox(f.store).publish(f.app.id, next)).rejects.toThrow("mailbox_drain_limit");
    expect(drainUsage(f, f.a)).toEqual({ envelopes: 32, bytes, receipts: 32 });
    f.box.erase(f.connectorSession.id, 1, f.a.device.id, 32);
    expect(drainUsage(f, f.a)).toEqual({ envelopes: 0, bytes: 0, receipts: 32 });
    await expect(f.box.publish(f.app.id, next)).resolves.toMatchObject({ type: "stored" });
    expect(drainUsage(f, f.a)).toEqual({ envelopes: 1, bytes: f.C(next).length, receipts: 33 });
    expect(drained("admin_request")).toBe(33);
  });

  it("T4: bounds reserved bytes on both admin routes", async () => {
    const f = await setup({ admin: ["a"] });
    fullPool(f);
    const first = await maxSize(f, f.a, 1), second = await maxSize(f, f.a, 2), size = f.C(first).length;
    expect(2 * size).toBeGreaterThan(MiB);
    await expect(f.box.publish(f.app.id, first)).resolves.toMatchObject({ type: "stored" });
    await expect(f.box.publish(f.app.id, second)).rejects.toThrow("mailbox_drain_limit");
    expect(logs).toContainEqual(refused("drain_bytes", 2 * size, "admin_request"));
    f.box.erase(f.connectorSession.id, 1, f.a.device.id, 1);
    await expect(f.box.publish(f.app.id, second)).resolves.toMatchObject({ type: "stored" });
    // `second` is still undrained, so the connector's route is open.
    const replies = await Promise.all([1, 2, 3, 4].map(seq => maxSize(f, f.connector, seq, "answer")));
    const reply = f.C(replies[0]).length, fits = Math.floor(2 * MiB / reply);
    expect(fits).toBe(3);
    for (const e of replies.slice(0, fits)) await expect(f.box.publish(f.connectorSession.id, e)).resolves.toMatchObject({ type: "stored" });
    await expect(f.box.publish(f.connectorSession.id, replies[fits])).rejects.toThrow("mailbox_drain_limit");
    expect(logs).toContainEqual(refused("drain_bytes", (fits + 1) * reply, "admin_reply"));
    expect(drainUsage(f, f.connector)).toEqual({ envelopes: fits, bytes: fits * reply, receipts: fits });
  });

  it("T5: stores reserved writes in today's shape and releases them through the existing paths", async () => {
    const f = await setup({ admin: ["a"] });
    const kinds = (rows: { key: string }[]) => new Set(rows.map(r => r.key.split(":")[0]));
    const known = new Set([...kinds(f.store.scan("", 10000)), "usage", "envelope", "delivery", "receipt", "stream", "drain-usage", "wake"]);
    fullPool(f);
    const request = await f.envelope(f.a, 1, "silent"), reply = await f.envelope(f.connector, 1, "answer");
    await f.box.publish(f.app.id, request);
    await f.box.publish(f.connectorSession.id, reply);
    expect([drained("admin_request"), drained("admin_reply")]).toEqual([1, 1]);
    const rows = f.store.scan<unknown>("", 10000);
    expect([...kinds(rows)].filter(kind => !known.has(kind))).toEqual([]);
    // The route is a log field only; nothing persists it.
    expect(rows.filter(row => JSON.stringify(row.value).includes('"route"'))).toEqual([]);
    for (const e of [request, reply]) {
      const record = f.store.get<Record<string, unknown>>(`envelope:${e.header.sender}:${e.header.id}`)!;
      expect(Object.keys(record).sort()).toEqual(["bytes", "created", "drain", "envelope", "expires", "remaining"]);
      expect(record.drain).toBe(true);
      const receipt = f.store.get<Record<string, unknown>>(`receipt:${e.header.sender}:${e.header.id}`)!;
      expect(Object.keys(receipt).sort()).toEqual(["counted", "created", "drain", "epoch", "expires", "hash", "seq", "stored"]);
      expect(Object.keys(f.store.get<object>(`drain-usage:${e.header.sender}`)!).sort()).toEqual(["bytes", "envelopes", "receipts"]);
    }
    f.box.erase(f.connectorSession.id, 1, f.a.device.id, 1);
    f.box.erase(f.app.id, 1, f.connector.device.id, 1);
    f.box.erase(f.sibling.id, 1, f.connector.device.id, 1);
    expect(drainUsage(f, f.a)).toEqual({ envelopes: 0, bytes: 0, receipts: 1 });
    expect(drainUsage(f, f.connector)).toEqual({ envelopes: 0, bytes: 0, receipts: 1 });
    expect(f.store.scan("envelope:", 10)).toEqual([]);
    expect(f.store.get("usage")).toMatchObject({ envelopes: 4096, bytes: 0 });
  });

  it("P2-3: tries the connector's admin route before its reply route, then falls back to 32", async () => {
    const f = await setup({ admin: ["a"] });
    // B's ordinary envelope backs the reply route; A's opens the admin route.
    await f.box.publish(f.sibling.id, await f.envelope(f.b, 1, "silent"));
    await f.box.publish(f.app.id, await f.envelope(f.a, 1, "silent"));
    fullPool(f);
    for (let seq = 1; seq <= 40; seq++) await expect(f.box.publish(f.connectorSession.id, await f.envelope(f.connector, seq, "silent"))).resolves.toMatchObject({ type: "stored" });
    expect([drained("admin_reply"), drained("reply")]).toEqual([40, 0]);
    expect(drainUsage(f, f.connector)).toMatchObject({ envelopes: 40 });
    f.box.erase(f.connectorSession.id, 1, f.a.device.id, 1);
    fullPool(f);
    await expect(f.box.publish(f.connectorSession.id, await f.envelope(f.connector, 41, "silent"))).rejects.toThrow("mailbox_drain_limit");
    expect(logs).toContainEqual(refused("drain_envelopes", 40, "reply"));
    await expect(f.box.publish(f.connectorSession.id, await f.envelope(f.connector, 41, "answer"))).rejects.toThrow("quota_exceeded");
  });

  it("P3: refuses a malformed preflight envelope instead of throwing", async () => {
    const f = await setup({ admin: ["a"] }), request = await f.envelope(f.a, 1, "silent");
    // The default preflight admits an admin request; pinned off, only `reply` counts.
    const off = new Mailbox(f.store, Date.now, undefined, undefined, { adminReserveAllowsAccountOverflow: false });
    expect(f.box.drainEligible(request)).toBe(true);
    expect(off.drainEligible(request)).toBe(false);
    for (const recipients of [null, "x", {}, [], [null], [5], [{ id: 5 }], [{ id: f.connector.device.id }, { id: f.b.device.id }]]) {
      expect(f.box.drainEligible({ ...request, header: { ...request.header, recipients } })).toBe(false);
    }
    expect(f.box.drainEligible(null)).toBe(false);
    expect(f.box.drainEligible({ header: null })).toBe(false);
  });

  it("P3: pages the admin scan, stops at the first live row and stays bounded", async () => {
    const pad = (n: number) => String(n).padStart(16, "0");
    async function scanned(live: boolean) {
      const f = await setup({ admin: ["a"] }), prefix = `delivery:${f.connector.device.id}:${pad(1)}:${f.a.device.id}:`;
      // Lightweight stale indexes around (or instead of) one live request at 101.
      for (let seq = 1; seq <= (live ? 300 : 4200); seq++) if (seq !== 101) f.store.put(prefix + pad(seq), { envelope: "expired", seq, expires: Date.now() + 60000 });
      if (live) {
        f.store.put(`stream:${pad(1)}:${f.a.device.id}`, 100);
        await f.box.publish(f.app.id, await f.envelope(f.a, 101, "silent"));
      }
      fullPool(f);
      const scan = vi.spyOn(f.store, "scan"), reply = f.box.publish(f.connectorSession.id, await f.envelope(f.connector, 1, "answer"));
      await (live ? expect(reply).resolves.toMatchObject({ type: "stored" }) : expect(reply).rejects.toThrow("quota_exceeded"));
      const pages = scan.mock.calls.map((call, i) => ({ call, rows: scan.mock.results[i]!.value as unknown[] })).filter(({ call }) => call[0] === prefix);
      expect(pages.every(({ call }) => call[1] <= 64)).toBe(true);
      return { pages: pages.length, rows: pages.reduce((sum, page) => sum + page.rows.length, 0) };
    }
    expect(await scanned(true)).toEqual({ pages: 2, rows: 128 });
    expect(await scanned(false)).toEqual({ pages: 65, rows: 4096 + 32 });
  });

  it.each([["reply", 32, "switch pinned off"], ["admin_reply", 128, "the default"]] as const)("T6: an account refusal with a full pool too puts the connector on %s, capped at %i (%s)", async (route, cap, side) => {
    const options = side === "the default" ? undefined : { adminReserveAllowsAccountOverflow: false };
    const f = await setup({ admin: ["a"] }), { socket } = accountRefusingTransport(f, options);
    // Today's reply backing (B) and a waiting admin envelope (A) both exist.
    await f.box.publish(f.sibling.id, await f.envelope(f.b, 1, "silent"));
    await f.box.publish(f.app.id, await f.envelope(f.a, 1, "silent"));
    fullPool(f);
    const connector = socket(f.connectorSession);
    for (let seq = 1; seq <= cap + 1; seq++) await connector.publish(await f.envelope(f.connector, seq, "silent"));
    expect(connector.sent.slice(0, cap).every(r => r.type === "stored")).toBe(true);
    expect(connector.sent[cap]).toEqual({ type: "error", code: "mailbox_drain_limit" });
    expect(logs).toContainEqual(refused("drain_envelopes", cap, route));
    expect([drained("reply"), drained("admin_reply")]).toEqual(route === "reply" ? [cap, 0] : [0, cap]);
  }, 60000);

  it("T6: on an account refusal alone the reserve's own caps stay hard (32 requests, 1 MiB, 2 MiB)", async () => {
    const f = await setup({ admin: ["a", "b"] }), { reserve, socket } = accountRefusingTransport(f), usage = f.store.get("usage");
    const app = socket(f.app), sibling = socket(f.sibling), connector = socket(f.connectorSession);
    // A: 32 small requests fit; the 33rd hits the envelope cap.
    for (let seq = 1; seq <= 33; seq++) await app.publish(await f.envelope(f.a, seq, "silent"));
    expect(app.sent.slice(0, 32).every(r => r.type === "stored")).toBe(true);
    expect(app.sent[32]).toEqual({ type: "error", code: "mailbox_drain_limit" });
    expect(logs).toContainEqual(refused("drain_envelopes", 32, "admin_request"));
    // B: one maximum-size request fits; the second passes 1 MiB.
    const first = await maxSize(f, f.b, 1), size = f.C(first).length;
    await sibling.publish(first);
    await sibling.publish(await maxSize(f, f.b, 2));
    expect(sibling.sent).toEqual([expect.objectContaining({ type: "stored", id: first.header.id }), { type: "error", code: "mailbox_drain_limit" }]);
    expect(logs).toContainEqual(refused("drain_bytes", 2 * size, "admin_request"));
    // The connector answers on `admin_reply`: three maximum-size answers fit in 2 MiB.
    const replies = await Promise.all([1, 2, 3, 4].map(seq => maxSize(f, f.connector, seq, "answer"))), reply = f.C(replies[0]).length;
    for (const e of replies) await connector.publish(e);
    expect(connector.sent.slice(0, 3).every(r => r.type === "stored")).toBe(true);
    expect(connector.sent[3]).toEqual({ type: "error", code: "mailbox_drain_limit" });
    expect(logs).toContainEqual(refused("drain_bytes", 4 * reply, "admin_reply"));
    // Every write asked the account first; none touched the shared pool.
    expect(reserve).toHaveBeenCalledTimes(33 + 2 + 4);
    expect(f.store.get("usage")).toEqual(usage);
    expect([drainUsage(f, f.b), drainUsage(f, f.connector)]).toEqual([
      { envelopes: 1, bytes: size, receipts: 1 }, { envelopes: 3, bytes: 3 * reply, receipts: 3 },
    ]);
    expect(drainUsage(f, f.a)).toMatchObject({ envelopes: 32, receipts: 32 });
    expect(logs.filter(e => e.code === "cloud.mailbox_drain.ok").every(e => e.reason === "shared_storage")).toBe(true);
  }, 60000);

  it.each([false, true])("T6: an admin write refused by the account budget opens the admin routes on the default, never with the switch pinned off (default: %s)", async allowed => {
    // On is the production transport as built; off differs only by the option.
    const f = await setup({ admin: ["a"] }), { reserve, socket } = accountRefusingTransport(f, allowed ? undefined : { adminReserveAllowsAccountOverflow: false });
    const app = socket(f.app), connector = socket(f.connectorSession);
    const request = await f.envelope(f.a, 1, "silent"), reply = await f.envelope(f.connector, 1, "answer");
    await app.publish(request);
    await connector.publish(reply);
    expect(reserve).toHaveBeenCalledTimes(2);
    if (!allowed) {
      expect(app.sent).toEqual([{ type: "error", code: "cloud_storage_quota_exceeded" }]);
      expect(connector.sent).toEqual([{ type: "error", code: "cloud_storage_quota_exceeded" }]);
      expect(f.store.scan("drain-usage:", 33)).toEqual([]);
      expect(f.box.fetch(f.connectorSession.id, 1, f.a.device.id, 0, 10).envelopes).toEqual([]);
    } else {
      expect(app.sent).toEqual([expect.objectContaining({ type: "stored", id: request.header.id })]);
      expect(connector.sent).toEqual([expect.objectContaining({ type: "stored", id: reply.header.id })]);
      expect([drained("admin_request"), drained("admin_reply")]).toEqual([1, 1]);
      expect(drainUsage(f, f.a)).toMatchObject({ envelopes: 1 });
    }
  });

  it("P3-2: the binding's own plan byte cap counts as this mailbox refusing: admin routes open and skip plan.check", async () => {
    const f = await setup({ admin: ["a"] }), box = enforced(f), check = vi.spyOn(box.plan, "check");
    fullBytes(f);
    // A non-admin with no backing still gets the plan's refusal.
    await expect(box.publish(f.sibling.id, await f.envelope(f.b, 1, "silent"))).rejects.toThrow("cloud_storage_quota_exceeded");
    expect(check).toHaveBeenCalledTimes(1);
    const request = await f.envelope(f.a, 1, "silent"), reply = await f.envelope(f.connector, 1, "answer");
    await expect(box.publish(f.app.id, request)).resolves.toMatchObject({ type: "stored", id: request.header.id });
    await expect(box.publish(f.connectorSession.id, reply)).resolves.toMatchObject({ type: "stored", id: reply.header.id });
    expect(check).toHaveBeenCalledTimes(1);
    for (const route of ["admin_request", "admin_reply"]) {
      expect(logs).toContainEqual(expect.objectContaining({ code: "cloud.mailbox_drain.ok", reason: "bytes", route, count: 1 }));
    }
    expect(f.store.get("usage")).toMatchObject({ bytes: CLOUD_FREE_BYTES, envelopes: 0 });
    expect(drainUsage(f, f.b)).toBeUndefined();
  });

  it("P3-2: at the plan byte cap the reserve's own byte caps still refuse past 1 MiB (admin) and 2 MiB (connector)", async () => {
    const f = await setup({ admin: ["a"] }), box = enforced(f);
    fullBytes(f);
    const first = await maxSize(f, f.a, 1), second = await maxSize(f, f.a, 2), size = f.C(first).length;
    await expect(box.publish(f.app.id, first)).resolves.toMatchObject({ type: "stored" });
    await expect(box.publish(f.app.id, second)).rejects.toThrow("mailbox_drain_limit");
    expect(logs).toContainEqual(refused("drain_bytes", 2 * size, "admin_request"));
    // `first` is still undrained, so the connector's route is open.
    const replies = await Promise.all([1, 2, 3, 4].map(seq => maxSize(f, f.connector, seq, "answer")));
    const reply = f.C(replies[0]).length;
    for (const e of replies.slice(0, 3)) await expect(box.publish(f.connectorSession.id, e)).resolves.toMatchObject({ type: "stored" });
    await expect(box.publish(f.connectorSession.id, replies[3])).rejects.toThrow("mailbox_drain_limit");
    expect(logs).toContainEqual(refused("drain_bytes", 4 * reply, "admin_reply"));
    expect([drainUsage(f, f.a), drainUsage(f, f.connector)]).toEqual([
      { envelopes: 1, bytes: size, receipts: 1 }, { envelopes: 3, bytes: 3 * reply, receipts: 3 },
    ]);
  });

  it("P3-3: a device demoted in the next list gets no admin route", async () => {
    const f = await setup({ admin: ["a"] }), usage = f.store.get("usage");
    fullPool(f);
    // Epoch 1: A is admin, so its request uses the reserve.
    await expect(f.box.publish(f.app.id, await f.envelope(f.a, 1, "silent"))).resolves.toMatchObject({ type: "stored" });
    f.box.erase(f.connectorSession.id, 1, f.a.device.id, 1);
    f.store.put("usage", usage);
    const next = await nextList(f, f.a), app = await f.login(f.a), connector = await f.login();
    // Epoch 2: A's ordinary envelope waits for the connector, then the pool fills.
    await expect(f.box.publish(app.id, await f.envelope(f.a, 1, "silent", next))).resolves.toMatchObject({ type: "stored" });
    fullPool(f);
    await expect(f.box.publish(connector.id, await f.envelope(f.connector, 1, "answer", next))).rejects.toThrow("quota_exceeded");
    await expect(f.box.publish(app.id, await f.envelope(f.a, 2, "silent", next))).rejects.toThrow("quota_exceeded");
    expect([drained("admin_request"), drained("admin_reply")]).toEqual([1, 0]);
    expect(drainUsage(f, f.connector)).toBeUndefined();
  });

  it("P3-3: an expired admin envelope does not open the connector's admin route", async () => {
    const f = await setup({ admin: ["a"] }), request = await f.envelope(f.a, 1, "silent");
    await f.box.publish(f.app.id, request);
    const key = `envelope:${f.a.device.id}:${request.header.id}`, record = f.store.get<{ created: number; expires: number }>(key)!;
    // Past its retention but not yet swept: the delivery index still points at it.
    f.store.put(key, { ...record, created: record.created - 30 * DAY, expires: Date.now() - 1 }, Date.now() - 1);
    fullPool(f);
    await expect(f.box.publish(f.connectorSession.id, await f.envelope(f.connector, 1, "answer"))).rejects.toThrow("quota_exceeded");
    expect(f.store.scan(`delivery:${f.connector.device.id}:`, 2)).toHaveLength(1);
    expect(drainUsage(f, f.connector)).toBeUndefined();
    expect(drained("admin_reply")).toBe(0);
  });

  it("P3-3: a second admin's waiting envelope opens the connector's admin route", async () => {
    const f = await setup({ admin: ["a", "b"] });
    // Only the admin listed second has an envelope waiting; the first has none.
    const second = f.list.body.devices[1]!.id === f.a.device.id ? { who: f.a, session: f.app } : { who: f.b, session: f.sibling };
    await f.box.publish(second.session.id, await f.envelope(second.who, 1, "silent"));
    fullPool(f);
    await expect(f.box.publish(f.connectorSession.id, await f.envelope(f.connector, 1, "answer"))).resolves.toMatchObject({ type: "stored" });
    expect(drained("admin_reply")).toBe(1);
    expect(drainUsage(f, f.connector)).toMatchObject({ envelopes: 1 });
  });
});
