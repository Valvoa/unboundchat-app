// SPDX-License-Identifier: MIT
import { expect, spyOn, test } from "bun:test";
import { mkdirSync, mkdtempSync, rmSync } from "node:fs";
import { join, resolve } from "node:path";
import { DeliveryStore } from "../../src/core/store";
import { Application } from "../../src/core/application";
import { HermesActions, offerInOneCommit } from "../../src/core/hermes-actions";
import { MediaService } from "../../src/core/media";
import { hex, publicKey, random } from "../../src/e2e/crypto";
import { transportProof } from "../../src/e2e/mailbox";
import { buildEnvelope, newHeader, openEnvelope, signList, type Envelope } from "../../src/e2e/wire";
import { approvalTransport } from "../helpers/approval-harness";
import { fencedLines, longAnswer } from "../core/long-text-fixtures";

// Dynamic imports keep Worker ambient declarations outside the connector's TS program.
const { Mailbox } = await import(new URL("../../../relay/src/mailbox/mailbox.ts", import.meta.url).href);
const { MemoryMailboxStorage } = await import(new URL("../../../relay/src/mailbox/storage.ts", import.meta.url).href);
const { DeviceKeyAuthProvider } = await import(new URL("../../../relay/src/mailbox/auth.ts", import.meta.url).href);

async function fixture() {
  const scratch = resolve(import.meta.dir, "../../build/long-text"); mkdirSync(scratch, { recursive: true });
  const dir = mkdtempSync(join(scratch, "mailbox-")), core = new DeliveryStore(dir);
  const binding = core.createBinding("main").binding.id, h = await approvalTransport(core);
  h.transport.attach(new Application(core, h.transport, new MediaService(core), () => {}));
  const actions = new HermesActions(core, new MediaService(core), h.transport);
  const route = core.conversation(binding, core.binding(binding).root_id);
  // Top-level SQLite transactions: the connector and E2E stores share this connection.
  let commits = 0;
  const begin = core.db.transaction.bind(core.db);
  (core.db as any).transaction = (fn: any) => {
    const tx = begin(fn), counted = (run: (...args: any[]) => any) => (...args: any[]) => { if (!core.db.inTransaction) commits++; return run(...args); };
    return Object.assign(counted(tx), { immediate: counted(tx.immediate), deferred: counted(tx.deferred), exclusive: counted(tx.exclusive) });
  };
  return { ...h, core, binding, actions, route,
    answer(content: string) { return actions.handle(binding, crypto.randomUUID(), { op: "send", chat_id: route.channelId, content, metadata: {} }); },
    commitsDuring(run: () => void): number { const before = commits; run(); return commits - before; },
    /** Connector envelopes in sequence order, with the event each one carries. */
    sent(): { envelope: Envelope; messageId?: string }[] {
      return h.encrypted.outgoing(binding, h.self.device.id).sort((a, b) => a.header.seq - b.header.seq).map(envelope => {
        const opened: any = openEnvelope(envelope, h.device.device.id, h.device.encryption, h.list);
        return { envelope, ...(opened.operation === "event" ? { messageId: opened.body.messageId } : {}) };
      });
    },
    async close() { await h.close(); core.close(); rmSync(dir, { recursive: true, force: true }); },
  };
}

/** The production relay mailbox (admission, quota and drain reserve), in memory. */
async function relayMailbox(f: Awaited<ReturnType<typeof fixture>>, options: { phoneIsAdmin?: boolean } = {}) {
  // The relay sees the signed list. For a non-admin phone it registers a list of its own
  // in which the same phone device is not marked admin; envelopes carry no list hash.
  const owner = random(32), list = options.phoneIsAdmin === false
    ? signList({ ...f.list.body, owner_key: hex(publicKey("Ed25519", owner)), devices: [{ ...f.device.device, admin: false }] }, "owner", owner) : f.list;
  const storage = new MemoryMailboxStorage(), box = new Mailbox(storage), auth = new DeviceKeyAuthProvider(storage);
  box.provision({ binding: f.binding, connector: f.self.device, expires: Date.now() + 600000 });
  const login = async (who: typeof f.self): Promise<{ id: string }> => box.authenticate(transportProof(await auth.challenge("https://relay.test", f.binding, who.device.id), who, "wss://relay.test", f.binding),
    hex(random(16)), "https://relay.test", auth);
  await box.register((await login(f.self)).id, list);
  // Sessions are bound to the registered list: log in again after registering.
  const connector = await login(f.self), phone = await login(f.device);
  return { storage, box, connector, phone,
    fill(envelopes: number) { storage.put("usage", { ...(storage.get("usage") ?? { bytes: 0, reserved: 0, receipts: 0, files: 0, fileReceipts: 0 }), envelopes }); },
    publish(e: Envelope) { return box.publish(connector.id, e); },
    /** A phone message the connector has not erased yet. From an admin it opens the admin reserve; from any other phone it backs the reply reserve. */
    async phoneBacklog() {
      const payload = { kind: "app_v3", operation: "actions", request_id: hex(random(16)), scope: null, body: {}, preview: null };
      await box.publish(phone.id, buildEnvelope(newHeader(list, f.device.device.id, 1, payload), payload, list, f.device.signing));
    },
  };
}

test("all parts of one answer are queued in one commit, with one wake on the head", async () => {
  const f = await fixture();
  try {
    const out = f.answer(longAnswer(20070)), n = out.deliveries.length;
    expect(n).toBeGreaterThan(3);
    expect(f.commitsDuring(() => offerInOneCommit(f.core, d => f.transport.publish(d), out.deliveries))).toBe(1);
    // The counter is real: one publish per part is one commit per part.
    const other = f.answer(longAnswer(20070));
    expect(f.commitsDuring(() => { for (const d of other.deliveries) f.transport.publish(d); })).toBe(n);
    const parts = f.sent().filter(s => s.messageId?.startsWith(out.result.message_id as string));
    expect(parts.map(s => s.messageId)).toEqual(out.deliveries.map(d => d.event.messageId));
    expect(parts.map(s => s.envelope.header.notify_class)).toEqual(parts.map((_, k) => k === 0 ? "answer" : "silent"));
    // The relay keeps one wake per device; its cursor is the head, so the preview shows the answer's start.
    const mailbox = await relayMailbox(f);
    for (const { envelope } of f.sent().filter(s => !s.messageId || s.messageId.startsWith(out.result.message_id as string))) await mailbox.publish(envelope);
    expect(mailbox.storage.get(`wake:${f.device.device.id}`).payload.cursor).toBe(parts[0]!.envelope.header.seq);
  } finally { await f.close(); }
});

test("a 64-part answer measures the E2E quota once in its one commit", async () => {
  const f = await fixture();
  try {
    // Each measurement is a full scan of the E2E tables: on a store near its
    // 384 MiB cap, one per part cost about 3 s inside stock's 30 s wait.
    const encrypted = f.encrypted as unknown as { quotaBytes(): number }, measure = encrypted.quotaBytes;
    let scans = 0;
    encrypted.quotaBytes = function (this: unknown) { scans++; return measure.call(this); };
    // The store's first write compacts settled ciphertext once.
    offerInOneCommit(f.core, d => f.transport.publish(d), f.answer("warm up").deliveries);
    const out = f.answer(fencedLines(64));
    expect(out.deliveries).toHaveLength(64);
    scans = 0;
    expect(f.commitsDuring(() => offerInOneCommit(f.core, d => f.transport.publish(d), out.deliveries))).toBe(1);
    expect(scans).toBe(1);
    expect(f.sent().filter(s => s.messageId?.startsWith(out.result.message_id as string))).toHaveLength(64);
    // The counter is real: publishing the parts one by one measures once per part.
    const other = f.answer(fencedLines(64));
    scans = 0;
    for (const d of other.deliveries) f.transport.publish(d);
    expect(scans).toBe(64);
  } finally { await f.close(); }
}, 30000);

test("a full mailbox shows the head and holds the silent parts until space frees", async () => {
  const f = await fixture();
  try {
    const out = f.answer(longAnswer(20070));
    offerInOneCommit(f.core, d => f.transport.publish(d), out.deliveries);
    const sent = f.sent(), head = sent.findIndex(s => s.messageId === out.result.message_id), mailbox = await relayMailbox(f);
    for (const { envelope } of sent.slice(0, head)) await mailbox.publish(envelope);
    mailbox.fill(4095);
    await mailbox.publish(sent[head]!.envelope);
    // No phone backlog: silent parts get no reserve, and the strict sequence holds the rest.
    await expect(mailbox.publish(sent[head + 1]!.envelope)).rejects.toThrow("quota_exceeded");
    await expect(mailbox.publish(sent[head + 2]!.envelope)).rejects.toThrow("sequence_gap");
    expect(mailbox.box.fetch(mailbox.phone.id, 1, f.self.device.id, sent[head]!.envelope.header.seq - 1, 100).envelopes.map((e: Envelope) => e.header.id)).toEqual([sent[head]!.envelope.header.id]);
    // Once the phone's erases free space, the remaining parts are admitted in order.
    mailbox.fill(0);
    for (const { envelope } of sent.slice(head + 1)) await expect(mailbox.publish(envelope)).resolves.toMatchObject({ type: "stored" });
  } finally { await f.close(); }
});

/** The relay's drain log: which reserve admitted each write. */
async function drainRoutes(run: () => Promise<void>): Promise<string[]> {
  const lines: string[] = [], spy = spyOn(console, "log").mockImplementation((line: unknown) => { if (typeof line === "string") lines.push(line); });
  try { await run(); } finally { spy.mockRestore(); }
  return lines.map(l => { try { return JSON.parse(l); } catch { return {}; } }).filter(l => l.code === "cloud.mailbox_drain.ok").map(l => l.route as string);
}

test("while an admin's message waits, a long answer's writes use the admin reserve of 128 envelopes, heads and silent parts alike", async () => {
  const f = await fixture();
  try {
    // Three 64-part answers: more envelopes than the admin reserve holds.
    const first = f.answer(fencedLines(64));
    for (const out of [first, f.answer(fencedLines(64)), f.answer(fencedLines(64))]) {
      expect(out.deliveries).toHaveLength(64);
      offerInOneCommit(f.core, d => f.transport.publish(d), out.deliveries);
    }
    const sent = f.sent(), head = sent.findIndex(s => s.messageId === first.result.message_id), mailbox = await relayMailbox(f);
    for (const { envelope } of sent.slice(0, head)) await mailbox.publish(envelope);
    await mailbox.phoneBacklog();
    mailbox.fill(4095);
    await mailbox.publish(sent[head]!.envelope);
    const rest = sent.slice(head + 1);
    expect(rest.length).toBeGreaterThan(130);
    const routes = await drainRoutes(async () => {
      // These 128 writes include the heads of answers 2 and 3, so not all are silent.
      // Every one is admitted as `admin_reply`; `reply` is never used here.
      for (const { envelope } of rest.slice(0, 128)) await expect(mailbox.publish(envelope)).resolves.toMatchObject({ type: "stored" });
    });
    expect(routes).toEqual(Array(128).fill("admin_reply"));
    const usage: any = mailbox.storage.get(`drain-usage:${f.self.device.id}`);
    expect(usage).toMatchObject({ envelopes: 128 });
    // The envelope count binds first: the parts are small, far below the 2 MiB byte cap.
    expect(usage.bytes).toBeLessThan(2097152);
    const lines: string[] = [], spy = spyOn(console, "log").mockImplementation((line: unknown) => { if (typeof line === "string") lines.push(line); });
    try { await expect(mailbox.publish(rest[128]!.envelope)).rejects.toThrow("mailbox_drain_limit"); } finally { spy.mockRestore(); }
    const blocked = lines.map(l => { try { return JSON.parse(l); } catch { return {}; } }).filter(l => l.code === "cloud.mailbox_write.blocked");
    expect(blocked).toEqual([expect.objectContaining({ reason: "drain_envelopes", route: "admin_reply", errorCode: "mailbox_drain_limit" })]);
  } finally { await f.close(); }
}, 60000);

test("with a non-admin phone's message waiting, silent parts keep the 32-envelope reply reserve", async () => {
  const f = await fixture();
  try {
    const out = f.answer(fencedLines(64));
    expect(out.deliveries).toHaveLength(64);
    offerInOneCommit(f.core, d => f.transport.publish(d), out.deliveries);
    const sent = f.sent(), head = sent.findIndex(s => s.messageId === out.result.message_id), mailbox = await relayMailbox(f, { phoneIsAdmin: false });
    for (const { envelope } of sent.slice(0, head)) await mailbox.publish(envelope);
    await mailbox.phoneBacklog();
    mailbox.fill(4095);
    await mailbox.publish(sent[head]!.envelope);
    const routes = await drainRoutes(async () => {
      for (const { envelope } of sent.slice(head + 1, head + 33)) await mailbox.publish(envelope);
    });
    expect(routes).toEqual(Array(32).fill("reply"));
    expect(mailbox.storage.get(`drain-usage:${f.self.device.id}`)).toMatchObject({ envelopes: 32 });
    // The reserve that ACKs and replies rely on is now spent until the phone erases.
    await expect(mailbox.publish(sent[head + 33]!.envelope)).rejects.toThrow("mailbox_drain_limit");
  } finally { await f.close(); }
}, 30000);
