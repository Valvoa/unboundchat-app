// SPDX-License-Identifier: MIT
import { expect, spyOn, test } from "bun:test";
import { Database } from "bun:sqlite";
import { writeFileSync } from "node:fs";
import { join } from "node:path";
import { fixture, type Fixture } from "../hardening/fixtures";
import { child } from "../hardening/process.fixture";
import { E2EAppTransport } from "../../src/e2e/transport";
import { buildEnvelope, newHeader, signList, type Envelope } from "../../src/e2e/wire";
import { E2EStore, purgeE2EBinding } from "../../src/e2e/store";
import { hex, publicKey, random } from "../../src/e2e/crypto";
import { MailboxErasure } from "../../src/e2e/mailbox-erasure";
import { type MailboxClient, LocalMailbox } from "../../src/e2e/mailbox";
import { E2ERuntime } from "../../src/e2e/runtime";
import { HostedE2ERuntime } from "../../src/e2e/hosted-runtime";
import { HostedMailboxPump } from "../../src/e2e/hosted-mailbox-pump";
import { createIdentity, PairingSessions } from "../../src/e2e/pairing";
import { WorkBudget, WORK_BUDGET_LIMITS } from "../../src/e2e/contracts";

function reader(f: Pick<Fixture, "store" | "binding" | "self"> & Partial<Pick<Fixture, "app">>, envelopes: Envelope[] = [], receiptTimeoutMs = 20) {
  const frames: any[] = [], logs: { code: string; count?: number }[] = [];
  let now = 0, connections = 0, fault: "none" | "rejected" | "timeout" | "mismatch" | "send_pending" | "publish_rejected" | "held" = "none";
  let inject!: (frame: any) => void;
  const client = (): MailboxClient => {
    connections++;
    let clientClosed = false;
    const replies: any[] = [], waiters: { resolve: (frame: any) => void; reject: (error: Error) => void }[] = [];
    const deliver = (frame: any) => {
      if (clientClosed) return;
      const waiter = waiters.shift();
      if (waiter) waiter.resolve(frame); else replies.push(frame);
    };
    inject = deliver;
    return {
      publishReceipts: true,
      async send(frame) {
        if (clientClosed) throw Error("mailbox_closed");
        frames.push(structuredClone(frame));
        if (frame.type === "fetch") deliver({ type: "batch", envelopes: envelopes.splice(0), more: false });
        else if (frame.type === "erase") {
          // Observe the actual commit boundary, rather than just call order.
          expect(f.store.db.inTransaction).toBe(false);
          expect(frame.through).toBe(f.store.through(f.binding, Number(frame.epoch), String(frame.sender)));
          if (fault === "send_pending") return new Promise<void>(() => {});
          if (fault !== "timeout" && fault !== "held") deliver(fault === "rejected" ? { type: "error", code: "temporarily_unavailable" } : fault === "mismatch" ? { type: "stored" } : { type: "erased" });
        } else if (frame.type === "publish") {
          const envelope = frame.envelope as Envelope;
          deliver(fault === "publish_rejected" ? { type: "error", code: "temporarily_unavailable" }
            : { type: "stored", id: envelope.header.id, hash: f.store.fingerprint(envelope), expires: Date.now() + 60000 });
        } else throw Error("fixture_unexpected_frame");
      },
      async receive() {
        const reply = replies.shift();
        return reply ?? new Promise((resolve, reject) => waiters.push({ resolve, reject }));
      },
      async close() { clientClosed = true; for (const waiter of waiters.splice(0)) waiter.reject(Error("mailbox_closed")); },
    };
  };
  const clock = { id: "erase-test", now: () => now, advance: (ms: number) => { now += ms; } };
  const transport = new E2EAppTransport(f.store, f.binding, f.self, client(), (code, count) => logs.push({ code, ...(count === undefined ? {} : { count }) }), {
    clock, receiptTimeoutMs,
  });
  if (f.app) transport.attach(f.app);
  return { transport, frames, logs, inject: (frame: any) => inject(frame), connections: () => connections, erases: () => frames.filter(frame => frame.type === "erase"),
    fault(value: typeof fault) { fault = value; }, advance(ms: number) { now += ms; },
    enqueue(envelope: Envelope) { envelopes.push(envelope); },
  };
}

// All work in these exchanges is synchronous or promise-based. A held receipt
// cannot complete during these turns, regardless of the host's wall-clock speed.
async function withinSteps(work: Promise<unknown>) {
  let settled = false;
  void work.then(() => { settled = true; }, () => { settled = true; });
  for (let step = 0; step < 256 && !settled; step++) await Promise.resolve();
  expect(settled).toBe(true);
  await work;
}

test("slow erase never adds fetch delay to back-to-back wakes", async () => {
  // Socket scheduling needs a committed cursor, not filesystem setup or an
  // application dispatch. Keep the real encrypted store entirely in memory.
  const db = new Database(":memory:"), store = new E2EStore(db, random(32));
  const self = createIdentity(), phone = createIdentity(true), owner = random(32);
  const binding = "gw-0123456789abcdef0123456789abcdef";
  const ownerKey = hex(publicKey("Ed25519", owner));
  store.install(signList({ v: 1, binding, epoch: 1, previous: "00".repeat(32),
    owner_key: ownerKey, connector: self.device, devices: [phone.device] }, "owner", owner), ownerKey);
  db.query("INSERT INTO e2e_streams VALUES(?,?,?,?)").run(binding, 1, phone.device.id, 1);
  const f = { store, binding, self, phone }, r = reader(f, [], 2000);
  let nextTimer = 100000;
  const timers = new Set<number>();
  const schedule = spyOn(globalThis, "setTimeout").mockImplementation((() => {
    const id = nextTimer++; timers.add(id); return id;
  }) as unknown as typeof setTimeout);
  const unschedule = spyOn(globalThis, "clearTimeout").mockImplementation(((id: number) => {
    timers.delete(id);
  }) as typeof clearTimeout);
  try {
    r.advance(2000); r.fault("held");
    const maintenance = r.transport.maintainMailbox();
    expect(r.erases()).toHaveLength(1);
    for (let wake = 0; wake < 5; wake++) {
      const fetches = r.frames.filter(frame => frame.type === "fetch").length;
      await withinSteps(r.transport.poll(f.phone.device.id, "connected_connector"));
      expect(r.frames.filter(frame => frame.type === "fetch")).toHaveLength(fetches + 1);
      await withinSteps(r.transport.drain()); await withinSteps(r.transport.flush());
      expect(timers.size).toBe(0);
    }
    await withinSteps(maintenance); await withinSteps(r.transport.maintainMailbox());
    expect(r.erases()).toHaveLength(1);
    expect(r.logs.map(row => row.code)).toContain("mailbox_erase_cancelled");
    expect(r.logs.map(row => row.code)).not.toContain("mailbox_erase_backoff");
    expect(f.store.pendingErases(f.binding, f.self.device.id, null)).toHaveLength(1);
    // Deliver the abandoned receipt only after every wake has completed.
    r.inject({ type: "erased" });
    await withinSteps(Promise.resolve());
    r.fault("none"); await idleMaintenance(r.transport);
    expect(f.store.pendingErases(f.binding, f.self.device.id, null)).toHaveLength(0);
  } finally { schedule.mockRestore(); unschedule.mockRestore(); await r.transport.close(); store.destroy(); db.close(); }
});

test("publication preempts erase without a poll and retains its cursor for idle retry", async () => {
  const f = await fixture(), r = reader(f, [], 2000);
  try {
    f.store.receive(f.envelope("protocol", { maxVersion: 3, accept: [] }), f.self);
    await r.transport.drain(); await r.transport.flush();
    r.advance(1000); await r.transport.flush(); r.advance(2000);
    r.fault("held"); await r.transport.flush();
    const maintenance = r.transport.maintainMailbox();
    expect(r.erases()).toHaveLength(1);
    r.transport.transient(f.binding, { type: "synthetic-publication" });
    // Publication must finish before the withheld erase receipt is delivered.
    await withinSteps(r.transport.flush());
    await maintenance;
    expect(r.frames.at(-1).type).toBe("publish");
    expect(r.logs.map(row => row.code)).toContain("mailbox_erase_cancelled");
    expect(r.logs.map(row => row.code)).not.toContain("mailbox_erase_backoff");
    expect(f.store.pendingErases(f.binding, f.self.device.id, null)).toHaveLength(1);
    r.inject({ type: "erased" }); await withinSteps(Promise.resolve());
    r.fault("none"); await idleMaintenance(r.transport);
    expect(f.store.pendingErases(f.binding, f.self.device.id, null)).toHaveLength(0);
  } finally { await r.transport.close(); await f.close(); }
});

test("an uncorrelated refusal during erase overlap cannot hide a publication error", async () => {
  const f = await fixture(), r = reader(f, [], 2000);
  try {
    await r.transport.receive(f.envelope("protocol", { maxVersion: 3, accept: [] }));
    await r.transport.drain(); await r.transport.flush();
    r.advance(1000); await r.transport.flush(); r.advance(2000);
    r.fault("held"); await r.transport.flush();
    const maintenance = r.transport.maintainMailbox();
    expect(r.erases()).toHaveLength(1);
    r.fault("publish_rejected"); r.transport.transient(f.binding, { type: "synthetic-publication" });
    await expect(r.transport.flush()).rejects.toThrow("mailbox_receipt_mismatch");
    await maintenance;
    expect(r.logs.map(row => row.code)).toContain("mailbox_erase_receipt_ambiguous");
    expect(r.logs.map(row => row.code)).toContain("mailbox_receipt_mismatch");
    expect(f.store.pendingErases(f.binding, f.self.device.id, null)).toHaveLength(1);
  } finally { await r.transport.close(); await f.close(); }
});

test.each([false, true])("abandoned erase bounds unsolicited frames and diagnoses close faults=%s", async closeFault => {
  const f = await fixture(), r = reader(f, [], 2000);
  const close = r.transport.mailbox.close.bind(r.transport.mailbox);
  const closing = spyOn(r.transport.mailbox, "close").mockImplementation(async () => {
    await close();
    if (closeFault) throw Error("synthetic-close-fault");
  });
  try {
    await r.transport.receive(f.envelope("protocol", { maxVersion: 3, accept: [] }));
    await r.transport.flush(); r.advance(1000); await r.transport.flush(); r.advance(2000);
    r.fault("timeout"); await r.transport.flush();
    const pending = r.transport.maintainMailbox();
    r.transport.foregroundActivity(); await pending;
    for (let index = 0; index < 129; index++) r.inject({ type: "recovery" });
    const terminal = closeFault ? "mailbox_erase_close_failed" : "mailbox_receipt_frame_limit_exceeded";
    for (let step = 0; step < 1024 && !r.logs.some(row => row.code === terminal); step++) await Promise.resolve();
    expect(r.logs.map(row => row.code)).toContain("mailbox_receipt_frame_limit_exceeded");
    expect(r.logs.map(row => row.code)).toContain("mailbox_erase_error_type_native");
    if (closeFault) expect(r.logs.map(row => row.code)).toContain("mailbox_erase_close_failed");
    expect(f.store.pendingErases(f.binding, f.self.device.id, null)).toHaveLength(1);
    expect(r.connections()).toBe(1);
  } finally { closing.mockRestore(); await r.transport.close(); await f.close(); }
});

test("erase waits for two quiet seconds and a budget-deferred wake keeps it idle", async () => {
  const f = await fixture(), r = reader(f);
  let wakePending = true;
  r.transport.services.maintenanceAllowed = () => !wakePending;
  try {
    await r.transport.receive(f.envelope("protocol", { maxVersion: 3, accept: [] }));
    await r.transport.flush(); r.advance(1000); await r.transport.flush();
    r.advance(1999); await r.transport.flush();
    expect(r.erases()).toHaveLength(0);
    r.advance(1); await r.transport.flush();
    expect(r.erases()).toHaveLength(0);
    wakePending = false;
    await r.transport.flush(); await r.transport.maintainMailbox();
    expect(r.erases()).toHaveLength(1);
  } finally { await r.transport.close(); await f.close(); }
});

test("maintenance admission storage faults are diagnosed without failing flush", async () => {
  const f = await fixture(), r = reader(f);
  try {
    await r.transport.flush(); r.advance(2000);
    r.transport.services.maintenanceAllowed = () => { throw Error("synthetic-storage-fault"); };
    await r.transport.flush();
    expect(r.logs.map(row => row.code)).toContain("mailbox_erase_store_failed");
    expect(r.logs.map(row => row.code)).toContain("mailbox_erase_error_type_native");
  } finally { await r.transport.close(); await f.close(); }
});

test("maintenance never erases ahead of a committed inbox awaiting dispatch", async () => {
  const f = await fixture(), r = reader(f);
  try {
    f.store.receive(f.envelope("protocol", { maxVersion: 3, accept: [] }), f.self);
    r.advance(2000); await r.transport.flush(); await r.transport.maintainMailbox();
    expect(r.erases()).toHaveLength(0);
    await r.transport.drain(); await idleMaintenance(r.transport);
    expect(r.erases()).toHaveLength(1);
  } finally { await r.transport.close(); await f.close(); }
});

test("quiet time starts after a slow publication completes", async () => {
  const f = await fixture(), r = reader(f);
  const send = r.transport.mailbox.send.bind(r.transport.mailbox);
  const slow = spyOn(r.transport.mailbox, "send").mockImplementation(async frame => {
    if (frame.type === "publish") r.advance(2000);
    await send(frame);
  });
  try {
    f.store.receive(f.envelope("protocol", { maxVersion: 3, accept: [] }), f.self);
    await r.transport.drain(); await r.transport.flush();
    await r.transport.maintainMailbox();
    expect(r.erases()).toHaveLength(0);
    slow.mockRestore(); await idleMaintenance(r.transport);
    expect(r.erases()).toHaveLength(1);
  } finally { slow.mockRestore(); await r.transport.close(); await f.close(); }
});

test("erase and foreground traffic use exactly one relay connection", async () => {
  const f = await fixture(), r = reader(f, [], 2000);
  try {
    for (let index = 0; index < 3; index++) {
      r.enqueue(f.envelope("protocol", { maxVersion: 3, accept: [] }));
      await pollAndMaintain(r.transport, f.phone.device.id, "connected_connector");
    }
    expect(r.connections()).toBe(1);
    expect(r.erases()).toHaveLength(3);
    r.enqueue(f.envelope("protocol", { maxVersion: 3, accept: [] }));
    await r.transport.poll(f.phone.device.id, "connected_connector");
    await r.transport.flush(); r.advance(1000); await r.transport.flush(); r.advance(2000);
    r.fault("held"); await r.transport.flush();
    const pending = r.transport.maintainMailbox();
    r.transport.foregroundActivity();
    await r.transport.poll(f.phone.device.id, "connected_connector");
    await pending;
    expect(r.connections()).toBe(1);
    expect(r.logs.map(row => row.code)).toContain("mailbox_erase_cancelled");
    r.inject({ type: "erased" }); await withinSteps(Promise.resolve());
    r.fault("none"); await idleMaintenance(r.transport);
    expect(r.connections()).toBe(1);
    expect(f.store.pendingErases(f.binding, f.self.device.id, null)).toHaveLength(0);
  } finally { await r.transport.close(); await f.close(); }
});

test("received batch reaches engine and reply publication before erase maintenance", async () => {
  const f = await fixture();
  const r = reader(f, [f.envelope("actions", { type: "send_text", channelId: f.channel,
    conversationId: f.channel, clientMessageId: crypto.randomUUID(), text: "synthetic-order-check" })]);
  const dispatched = spyOn(f.app, "dispatch").mockImplementation(() => {
    expect(r.erases()).toHaveLength(0);
  });
  try {
    await r.transport.poll(f.phone.device.id, "connected_connector");
    await r.transport.drain();
    expect(dispatched).toHaveBeenCalledTimes(1);
    expect(r.erases()).toHaveLength(0);
    await idleMaintenance(r.transport);
    expect(r.erases()).toHaveLength(1);
    expect(r.frames.findIndex(frame => frame.type === "publish")).toBeGreaterThanOrEqual(0);
    expect(r.frames.findIndex(frame => frame.type === "publish")).toBeLessThan(r.frames.findIndex(frame => frame.type === "erase"));
  } finally { dispatched.mockRestore(); await r.transport.close(); await f.close(); }
});

test.each(["hosted", "embedded"] as const)("%s production pump erases a no-reply batch and retries on an idle tick", async kind => {
  const f = await fixture();
  const outgoing = f.store.outgoing(f.binding, f.self.device.id).at(-1)!;
  const ack = { kind: "delivery_ack", epoch: 1, sender: f.self.device.id, through: outgoing.header.seq,
    envelope_id: outgoing.header.id, envelope_hash: f.store.fingerprint(outgoing) };
  const envelope = buildEnvelope(newHeader(f.list, f.phone.device.id, 1, ack), ack, f.list, f.phone.signing);
  const r = reader(f, [envelope]);
  r.fault("rejected");
  const pairing = new PairingSessions(f.store, f.binding, f.self);
  const mailboxPump = new HostedMailboxPump(() => {}, () => {}, () => 0);
  mailboxPump.reset(true, [f.phone.device.id]);
  // Exercise the real pump methods with an already active transport. Bootstrap,
  // enrollment and clocks cannot supply an accidental second maintenance call.
  const runtime = kind === "hosted"
    ? Object.assign(Object.create(HostedE2ERuntime.prototype), {
      config: {}, core: f.core, store: f.store, binding: f.binding, port: f.app,
      transport: r.transport, pairing, mailboxPump, pendingMailboxSenders: new Set([f.phone.device.id]), activeEpoch: 1, renewAt: Infinity,
      session: { expire() {}, state: () => ({}) }, enroll: async () => true,
    })
    : Object.assign(Object.create(E2ERuntime.prototype), {
      core: f.core, store: f.store, port: f.app, phones: new Map(),
      entries: new Map([[f.binding, { self: f.self, pairing, transport: r.transport, epoch: 1, reconnectAt: Infinity }]]),
    });
  if (kind === "embedded") f.store.put(f.binding, "sync_needed", f.phone.device.id, 1);
  try {
    await runtime.pump();
    expect(f.store.through(f.binding, 1, f.phone.device.id)).toBe(1);
    expect(r.frames.filter(frame => frame.type === "fetch")).toHaveLength(1);
    expect(r.frames.filter(frame => frame.type === "publish")).toHaveLength(0);
    // ACK ciphertext has no dispatch work. Its completed exact receipt stays
    // available for idempotent retransmission after transport reclamation.
    const receipts = f.store.entries(f.binding, "inbox");
    expect(receipts).toHaveLength(1);
    expect(receipts[0]!.value).toEqual({
      sender: envelope.header.sender, epoch: 1, seq: 1, state: "complete",
      payload: { kind: "delivery_ack" }, receipt: { hash: f.store.fingerprint(envelope) },
    });
    expect(r.erases()).toHaveLength(0);
    r.advance(2000); await runtime.pump(); await r.transport.maintainMailbox();
    expect(r.erases()).toEqual([{ type: "erase", epoch: 1, sender: f.phone.device.id, through: 1 }]);
    expect(r.logs.map(row => row.code)).toContain("mailbox_erase_failed");
    expect(r.logs.map(row => row.code)).toContain("mailbox_erase_backoff");
    expect(f.store.pendingErases(f.binding, f.self.device.id, null)).toHaveLength(1);
    // With no wake, sync-needed row or reply, idle maintenance must retry once
    // the persisted backoff expires, without another fetch driving the work.
    r.fault("none"); r.advance(15000);
    await runtime.pump(); await r.transport.maintainMailbox();
    expect(r.frames.filter(frame => frame.type === "fetch")).toHaveLength(1);
    expect(r.frames.filter(frame => frame.type === "publish")).toHaveLength(0);
    expect(r.erases()).toHaveLength(2);
    expect(f.store.pendingErases(f.binding, f.self.device.id, null)).toHaveLength(0);
    const before = r.logs.slice();
    await runtime.pump();
    expect(r.erases()).toHaveLength(2);
    expect(r.logs).toEqual(before);
  } finally { mailboxPump.close(); await r.transport.close(); await f.close(); }
});

test.each(["timeout", "send_pending"] as const)("close cancels outstanding erase I/O (%s) and restart retries the durable cursor", async fault => {
  const f = await fixture(), r = reader(f, [], 1000);
  try {
    await r.transport.receive(f.envelope("protocol", { maxVersion: 3, accept: [] }));
    await r.transport.flush(); r.advance(1000); await r.transport.flush();
    r.fault(fault);
    r.advance(2000);
    const maintenance = r.transport.maintainMailbox();
    expect(r.erases()).toHaveLength(1);
    // Neither the send nor receipt is released: close must cancel the I/O.
    await withinSteps(r.transport.close());
    await withinSteps(maintenance); await r.transport.maintainMailbox();
    expect(f.store.pendingErases(f.binding, f.self.device.id, null)[0]?.erasedThrough).toBe(0);
    expect(r.logs.map(l => l.code)).toContain("mailbox_erase_cancelled");
    expect(r.logs.map(l => l.code)).not.toContain("mailbox_erase_backoff");
    await f.reopen();
    const restarted = reader(f);
    try {
      await idleMaintenance(restarted.transport);
      expect(restarted.erases()).toEqual(r.erases());
    } finally { await restarted.transport.close(); }
  } finally { await r.transport.close(); await f.close(); }
});

test("embedded startup replays the committed inbox before its first erase", async () => {
  const f = await fixture(), states: string[][] = [];
  let runtime: E2ERuntime | undefined;
  const connect = LocalMailbox.prototype.connect;
  const observe = spyOn(LocalMailbox.prototype, "connect").mockImplementation(async function (this: LocalMailbox, ...args) {
    const client = await connect.apply(this, args), send = client.send.bind(client);
    client.send = async frame => {
      if (frame.type === "erase") states.push(f.store.entries<any>(f.binding, "inbox").map(row => row.value.state));
      await send(frame);
    };
    return client;
  });
  try {
    const envelope = f.envelope("protocol", { maxVersion: 3, accept: [] });
    const phone = await f.mailbox.connect(f.binding, f.phone);
    try { await phone.send({ type: "publish", envelope }); await phone.receive(); }
    finally { await phone.close(); }
    f.store.receive(envelope, f.self);
    const tlsKey = join(f.dir, "key.pem"), tlsCert = join(f.dir, "cert.pem");
    const generated = Bun.spawnSync(["openssl", "req", "-new", "-x509", "-newkey", "rsa:2048", "-nodes", "-config", "/dev/null", "-keyout", tlsKey, "-out", tlsCert, "-days", "1", "-subj", "/CN=127.0.0.1", "-addext", "subjectAltName=IP:127.0.0.1"], { stdout: "ignore", stderr: "ignore" });
    expect(generated.exitCode).toBe(0);
    writeFileSync(join(f.dir, "e2e-wrapping.key"), f.key, { mode: 0o600 });
    runtime = await E2ERuntime.start({ dataDir: f.dir, hermes: { home: f.dir },
      listen: { host: "127.0.0.1", port: 0 }, e2e: { port: 0, tlsKey, tlsCert } }, f.core);
    runtime.attach(f.app);
    await (runtime as unknown as { chain: Promise<void> }).chain;
    const deadline = performance.now() + 4000;
    while (!states.length && performance.now() < deadline) await Bun.sleep(10);
    expect(states).toEqual([["complete"]]);
  } finally { await runtime?.close(); observe.mockRestore(); await f.close(); }
});

test("idle erasure cycles write no ops rows after startup or completed catch-up", async () => {
  const f = await fixture();
  const erasure = new MailboxErasure(f.store, f.binding, f.self.device.id,
    { id: "erase-idle-test", now: () => 0 }, (code, count) => f.core.log(code, count));
  const exchange = async () => {};
  const idleCycles = async () => {
    const before = f.core.logs(1000);
    for (let cycle = 0; cycle < 5; cycle++) await erasure.run(exchange);
    expect(f.core.logs(1000)).toEqual(before);
  };
  try {
    await erasure.run(exchange);
    expect(f.core.logs(1).map(line => JSON.parse(line).code)).toEqual(["mailbox_erase_catchup_ok"]);
    await idleCycles();
    f.store.receive(f.envelope("protocol", { maxVersion: 3, accept: [] }), f.self);
    await erasure.run(exchange);
    expect(f.core.logs(3).map(line => {
      const { code, count } = JSON.parse(line); return { code, count };
    })).toEqual([
      { code: "mailbox_erase_catchup_started", count: 1 },
      { code: "mailbox_erase_envelopes", count: 1 },
      { code: "mailbox_erase_catchup_ok", count: 1 },
    ]);
    await idleCycles();
  } finally { await f.close(); }
});

async function idleMaintenance(transport: E2EAppTransport) {
  await transport.flush();
  const clock = transport.services.clock as unknown as { advance(ms: number): void };
  clock.advance(1000); await transport.flush();
  clock.advance(2000); await transport.flush();
  await transport.maintainMailbox();
}

async function pollAndMaintain(transport: E2EAppTransport, ...args: Parameters<E2EAppTransport["poll"]>) {
  const more = await transport.poll(...args);
  await transport.drain();
  await idleMaintenance(transport);
  return more;
}

test("flush coalesces a received burst into one erase after poll, dispatch and publication", async () => {
  const f = await fixture(), r = reader(f, Array.from({ length: 5 }, () => f.envelope("protocol", { maxVersion: 3, accept: [] })));
  try {
    await pollAndMaintain(r.transport, f.phone.device.id, "connected_connector");
    expect(r.erases()).toEqual([{ type: "erase", epoch: 1, sender: f.phone.device.id, through: 5 }]);
    expect(r.logs).toContainEqual({ code: "mailbox_erase_envelopes", count: 5 });
    expect(r.logs.map(l => l.code)).toContain("mailbox_erase_catchup_started");
    expect(r.logs.map(l => l.code)).toContain("mailbox_erase_catchup_ok");
    await pollAndMaintain(r.transport, f.phone.device.id, "connected_connector");
    expect(r.erases()).toHaveLength(1);
    await r.transport.receive(f.envelope("protocol", { maxVersion: 3, accept: [] }));
    await pollAndMaintain(r.transport, f.phone.device.id, "connected_connector");
    expect(r.erases().map(frame => frame.through)).toEqual([5, 6]);
    expect(r.logs).toContainEqual({ code: "mailbox_erase_envelopes", count: 1 });
    await r.transport.close(); await f.reopen();
    const restarted = reader(f);
    try { await pollAndMaintain(restarted.transport, f.phone.device.id, "connected_connector"); expect(restarted.erases()).toHaveLength(0); }
    finally { await restarted.transport.close(); }
  } finally { await r.transport.close(); await f.close(); }
});

test("a rolled-back receive sends no erase; the committed retry erases exactly once", async () => {
  const f = await fixture(), envelope = f.envelope("protocol", { maxVersion: 3, accept: [] }), r = reader(f, [envelope]);
  const receive = f.store.receive.bind(f.store);
  const failure = spyOn(f.store, "receive").mockImplementation((...args) => f.store.transaction(() => {
    receive(...args); throw Error("fixture_commit_failed");
  }));
  try {
    await expect(pollAndMaintain(r.transport, f.phone.device.id, "connected_connector")).rejects.toThrow("fixture_commit_failed");
    expect(f.store.through(f.binding, 1, f.phone.device.id)).toBe(0);
    expect(r.erases()).toHaveLength(0);
    failure.mockRestore(); r.advance(1000);
    await r.transport.receive(envelope);
    await pollAndMaintain(r.transport, f.phone.device.id, "connected_connector");
    expect(r.erases()).toEqual([{ type: "erase", epoch: 1, sender: f.phone.device.id, through: 1 }]);
  } finally { failure.mockRestore(); await r.transport.close(); await f.close(); }
});

test("restart repairs a crash after commit before erase without refetching the committed envelope", async () => {
  const f = await fixture();
  let owned: ReturnType<typeof child> | undefined;
  try {
    const envelope = f.envelope("protocol", { maxVersion: 3, accept: [] });
    await f.closeEndpoint();
    owned = child(f, "boundary:receive_after_commit", envelope);
    await owned.next("receive_after_commit");
    await owned.kill(); owned = undefined;
    await f.reopen();
    const r = reader(f);
    try {
      await pollAndMaintain(r.transport, f.phone.device.id, "connected_connector");
      expect(r.frames[0]).toMatchObject({ type: "fetch", after: 1 });
      expect(r.erases()).toEqual([{ type: "erase", epoch: 1, sender: f.phone.device.id, through: 1 }]);
    } finally { await r.transport.close(); }
  } finally { await owned?.kill(); await f.close(); }
});

test("catch-up releases old epochs after rotation in bounded cycles, excluding our outgoing stream", async () => {
  const f = await fixture();
  try {
    for (let epoch = 1; epoch <= 10; epoch++) {
      f.store.receive(f.envelope("protocol", { maxVersion: 3, accept: [] }), f.self);
      f.rotate();
    }
    const r = reader(f);
    try {
      await pollAndMaintain(r.transport, f.phone.device.id, "connected_connector");
      expect(r.erases().length).toBeGreaterThan(0);
      expect(r.erases().length).toBeLessThanOrEqual(8);
      expect(r.logs.map(l => l.code)).toContain("mailbox_erase_catchup_progress");
      await pollAndMaintain(r.transport, f.phone.device.id, "connected_connector");
      expect(r.erases().map(frame => frame.epoch)).toEqual(Array.from({ length: 10 }, (_, i) => i + 1));
      expect(r.erases().every(frame => frame.sender === f.phone.device.id && frame.through === 1)).toBe(true);
    } finally { await r.transport.close(); }
  } finally { await f.close(); }
});

test("delivery ACK envelopes are erased too", async () => {
  const f = await fixture();
  try {
    const outgoing = f.store.outgoing(f.binding, f.self.device.id).at(-1)!;
    const ack = { kind: "delivery_ack", epoch: 1, sender: f.self.device.id, through: outgoing.header.seq, envelope_id: outgoing.header.id, envelope_hash: f.store.fingerprint(outgoing) };
    const envelope = buildEnvelope(newHeader(f.list, f.phone.device.id, 1, ack), ack, f.list, f.phone.signing);
    const r = reader(f, [envelope]);
    try { await pollAndMaintain(r.transport, f.phone.device.id, "connected_connector"); expect(r.erases()).toHaveLength(1); }
    finally { await r.transport.close(); }
  } finally { await f.close(); }
});

test("a budget-limited batch erases only the durably processed prefix", async () => {
  const f = await fixture(), r = reader(f, Array.from({ length: 3 }, () => f.envelope("protocol", { maxVersion: 3, accept: [] })));
  try {
    // Spend the real persisted quota up front: only two envelopes fit. This
    // exercises partial-batch admission without 32 durable crypto operations
    // whose disk cost can exceed the test deadline on the shared gate host.
    const budget = new WorkBudget(f.store, f.binding, { id: "erase-test", now: () => 0 });
    expect(budget.take("prior-work", 0, 0, WORK_BUDGET_LIMITS.default.decrypt - 2)).toBe(true);
    expect(await pollAndMaintain(r.transport, f.phone.device.id)).toBe(true);
    expect(f.store.get<{ decrypt: number }>(f.binding, "budget")?.decrypt).toBe(WORK_BUDGET_LIMITS.default.decrypt);
    expect(f.store.through(f.binding, 1, f.phone.device.id)).toBe(2);
    expect(r.erases()).toEqual([{ type: "erase", epoch: 1, sender: f.phone.device.id, through: 2 }]);
  } finally { await r.transport.close(); await f.close(); }
});

test("periodic flush erases durable live deliveries even without a fetch", async () => {
  const f = await fixture(), r = reader(f);
  try {
    await r.transport.receiveLive(f.envelope("protocol", { maxVersion: 3, accept: [] }));
    expect(r.erases()).toHaveLength(0);
    await idleMaintenance(r.transport);
    expect(r.frames.some(frame => frame.type === "fetch")).toBe(false);
    expect(r.erases()).toEqual([{ type: "erase", epoch: 1, sender: f.phone.device.id, through: 1 }]);
  } finally { await r.transport.close(); await f.close(); }
});

test.each(["rejected", "timeout", "mismatch"] as const)("erase %s preserves progress and retries on bounded backoff without blocking receive/send", async fault => {
  const f = await fixture(), first = reader(f, [f.envelope("protocol", { maxVersion: 3, accept: [] })]);
  let r = first;
  try {
    r.fault(fault);
    await pollAndMaintain(r.transport, f.phone.device.id, "connected_connector");
    expect(r.erases()).toHaveLength(1);
    const original = r.erases()[0];
    expect(f.store.through(f.binding, 1, f.phone.device.id)).toBe(1);
    expect(r.logs.map(l => l.code)).toContain(fault === "timeout" ? "mailbox_erase_timed_out" : "mailbox_erase_failed");
    expect(r.logs.map(l => l.code)).toContain("mailbox_erase_backoff");
    if (fault !== "rejected") {
      // Unknown receipt state retires the shared connection. Reconnect exactly
      // as production does, retaining the clock and persisted retry deadline.
      await r.transport.close();
      const clock = r.transport.services.clock!;
      r = reader(f);
      r.transport.services.clock = clock;
    }
    r.fault("none");
    const before = r.erases().length;
    await pollAndMaintain(r.transport, f.phone.device.id, "connected_connector");
    await idleMaintenance(r.transport);
    expect([...r.frames, ...first.frames].some(frame => frame.type === "publish")).toBe(true);
    expect(r.erases()).toHaveLength(before);
    (r.transport.services.clock as unknown as { advance(ms: number): void }).advance(15000);
    await pollAndMaintain(r.transport, f.phone.device.id, "connected_connector");
    expect(r.erases()).toHaveLength(before + 1);
    expect(r.erases().at(-1)).toEqual(original);
    expect(r.logs).toContainEqual({ code: "mailbox_erase_envelopes", count: 1 });
    expect(JSON.stringify(r.logs)).not.toContain(f.phone.device.id);
  } finally { await r.transport.close(); await first.transport.close(); await f.close(); }
});

test("erase retry backoff survives process restart and does not throttle receive or publication", async () => {
  const f = await fixture(), r = reader(f, [f.envelope("protocol", { maxVersion: 3, accept: [] })]);
  try {
    r.fault("rejected"); await pollAndMaintain(r.transport, f.phone.device.id, "connected_connector");
    expect(r.erases()).toHaveLength(1);
    await r.transport.close(); await f.reopen();
    const restarted = reader(f, [f.envelope("protocol", { maxVersion: 3, accept: [] })]);
    try {
      await pollAndMaintain(restarted.transport, f.phone.device.id, "connected_connector");
      expect(f.store.through(f.binding, 1, f.phone.device.id)).toBe(2);
      expect(restarted.erases()).toHaveLength(0);
      await idleMaintenance(restarted.transport);
      expect(restarted.frames.some(frame => frame.type === "publish")).toBe(true);
      restarted.advance(15000); await pollAndMaintain(restarted.transport, f.phone.device.id, "connected_connector");
      expect(restarted.erases()).toEqual([{ type: "erase", epoch: 1, sender: f.phone.device.id, through: 2 }]);
    } finally { await restarted.transport.close(); }
  } finally { await r.transport.close(); await f.close(); }
});

test("a refused old stream cannot starve later catch-up pages", async () => {
  const f = await fixture();
  try {
    for (let epoch = 1; epoch <= 10; epoch++) {
      f.store.receive(f.envelope("protocol", { maxVersion: 3, accept: [] }), f.self); f.rotate();
    }
    const r = reader(f);
    try {
      r.fault("rejected"); await pollAndMaintain(r.transport, f.phone.device.id, "connected_connector");
      expect(r.erases()).toHaveLength(8);
      r.fault("none"); await pollAndMaintain(r.transport, f.phone.device.id, "connected_connector");
      expect(r.erases().slice(8).map(frame => frame.epoch)).toEqual([9, 10]);
      r.advance(15000); await pollAndMaintain(r.transport, f.phone.device.id, "connected_connector");
      expect(r.erases()).toHaveLength(18);
      expect(r.logs.map(l => l.code)).toContain("mailbox_erase_catchup_ok");
    } finally { await r.transport.close(); }
  } finally { await f.close(); }
});

test("erased receipt persistence failure retries without advancing the cursor", async () => {
  const f = await fixture(), r = reader(f, [f.envelope("protocol", { maxVersion: 3, accept: [] })]);
  const failure = spyOn(f.store, "erased").mockImplementation(() => { throw Error("fixture_receipt_commit_failed"); });
  try {
    await pollAndMaintain(r.transport, f.phone.device.id, "connected_connector");
    expect(r.erases()).toHaveLength(1);
    expect(r.logs.map(l => l.code)).toContain("mailbox_erase_failed");
    expect(f.store.pendingErases(f.binding, f.self.device.id, null)[0]?.erasedThrough).toBe(0);
    failure.mockRestore(); r.advance(15000);
    await pollAndMaintain(r.transport, f.phone.device.id, "connected_connector");
    expect(r.erases()).toHaveLength(2);
    expect(r.erases()[1]).toEqual(r.erases()[0]);
    expect(f.store.pendingErases(f.binding, f.self.device.id, null)).toHaveLength(0);
  } finally { failure.mockRestore(); await r.transport.close(); await f.close(); }
});

test("catch-up storage faults are diagnosed without failing the received poll", async () => {
  const f = await fixture(), r = reader(f, [f.envelope("protocol", { maxVersion: 3, accept: [] })]);
  const failure = spyOn(f.store, "pendingErases").mockImplementation(() => { throw Error("content-sentinel-do-not-log"); });
  try {
    await pollAndMaintain(r.transport, f.phone.device.id, "connected_connector");
    expect(f.store.through(f.binding, 1, f.phone.device.id)).toBe(1);
    expect(r.logs.map(l => l.code)).toContain("mailbox_erase_store_failed");
    expect(JSON.stringify(r.logs)).not.toContain("content-sentinel");
    failure.mockRestore(); await pollAndMaintain(r.transport, f.phone.device.id, "connected_connector");
    expect(r.erases()).toHaveLength(1);
  } finally { failure.mockRestore(); await r.transport.close(); await f.close(); }
});

test("v5 upgrade preserves legacy writes, defaults erase to zero, and is idempotent", () => {
  const db = new Database(":memory:"), key = random(32);
  db.exec(`CREATE TABLE e2e_migrations(version INTEGER PRIMARY KEY);
    INSERT INTO e2e_migrations VALUES(1),(2),(3),(4);
    CREATE TABLE e2e_hosted_pair_inbox(ordinal INTEGER PRIMARY KEY AUTOINCREMENT,binding TEXT NOT NULL,id TEXT NOT NULL,UNIQUE(binding,id));
    CREATE TABLE e2e_streams(binding TEXT NOT NULL,epoch INTEGER NOT NULL,sender TEXT NOT NULL,through INTEGER NOT NULL DEFAULT 0,PRIMARY KEY(binding,epoch,sender));
    INSERT INTO e2e_streams VALUES('binding',1,'phone',99),('binding',2,'phone',3),('binding',2,'self',7),('other',1,'phone',8);
    PRAGMA user_version=34;`);
  let store = new E2EStore(db, key);
  try {
    expect(store.pendingErases("binding", "self", null)).toEqual([
      { epoch: 1, sender: "phone", through: 99, erasedThrough: 0 },
      { epoch: 2, sender: "phone", through: 3, erasedThrough: 0 },
    ]);
    expect(() => store.erased("binding", 1, "phone", 100)).toThrow("invalid_erase_progress");
    store.erased("binding", 1, "phone", 99);
    expect(() => store.erased("binding", 1, "phone", 98)).toThrow("invalid_erase_progress");
    store.destroy(); store = new E2EStore(db, key);
    expect(store.pendingErases("binding", "self", null)).toEqual([{ epoch: 2, sender: "phone", through: 3, erasedThrough: 0 }]);
    expect(db.query("PRAGMA user_version").get()).toEqual({ user_version: 34 });
    expect(db.query("SELECT COUNT(*) AS n FROM e2e_migrations WHERE version=5").get()).toEqual({ n: 1 });
    // A signed updater rollback must preserve the old positional INSERT.
    db.query("INSERT INTO e2e_streams VALUES(?,?,?,?)").run("binding", 3, "phone", 2);
    expect(store.through("binding", 3, "phone")).toBe(2);
    purgeE2EBinding(db, "binding");
    expect(db.query("SELECT * FROM e2e_erased WHERE binding='binding'").all()).toHaveLength(0);
  } finally { store.destroy(); db.close(); key.fill(0); }
});
