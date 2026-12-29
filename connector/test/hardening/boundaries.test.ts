// SPDX-License-Identifier: MIT
import { expect, test } from "bun:test";
import { Database } from "bun:sqlite";
import { join } from "node:path";
import { E2EStore } from "../../src/e2e/store";
import { openEnvelope } from "../../src/e2e/wire";
import { fixture, CANARIES } from "./fixtures";
import { faultProxy } from "./fault-proxy.fixture";
import { child } from "./process.fixture";

// This bound is not the property under test because SIGKILL ordering is fixed by child IPC barriers, not elapsed time.
const sendBoundaries = ["log_before_commit", "log_during_commit", "log_after_commit", "enqueue_during_commit", "socket_before_send", "mailbox_during_commit", "mailbox_after_commit", "stored_after_reply"] as const;

for (const boundary of sendBoundaries) {
  test(`F_restart_${boundary}: SIGKILL preserves accepted IDs, exact bytes and one event`, async () => {
    const f = await fixture({ peers: 2 }); let owned: ReturnType<typeof child> | undefined;
    const receivers = f.phones.map((identity, index) => {
      const db = new Database(join(f.dir, `phone-${index}.sqlite`));
      return { identity, db, store: new E2EStore(db, f.key) };
    });
    try {
      for (const receiver of receivers) receiver.store.install(f.list, f.list.body.owner_key);
      const requestId = crypto.randomUUID(), action = { op: "send", chat_id: f.channel, content: CANARIES[0], metadata: {} };
      await f.closeEndpoint(); owned = child(f, `boundary:${boundary}`, { requestId, action });
      await owned.next(boundary); await owned.kill(); owned = undefined; await f.reopen();
      expect(f.core.db.query("PRAGMA integrity_check").get()).toEqual({ integrity_check: "ok" });
      const saved = f.store.outgoing(f.binding, f.self.device.id);
      expect(saved.map(e => e.header.seq)).toEqual(saved.map((_, i) => i + 1));
      expect(f.core.db.query("SELECT COUNT(*) AS n FROM e2e_acks").get()).toEqual({ n: 0 });
      const retry = f.hermes().handle(f.binding, requestId, action);
      expect(retry.result).toEqual({ success: true, message_id: requestId });
      const events = f.app.events(f.binding, f.queryScope, 0, 100).events;
      expect(events).toHaveLength(1);
      for (const event of events) f.transport.publish({ event, notify_class: "final", preview: null, displayText: "", cron: null });
      await f.transport.flush(); await f.reopen(); await f.transport.flush();
      const outgoing = f.store.outgoing(f.binding, f.self.device.id);
      expect(outgoing.slice(0, saved.length)).toEqual(saved);
      expect(outgoing.map(e => e.header.seq)).toEqual([1, 2]);
      for (const receiver of receivers) {
        const localEvents: string[] = [];
        for (let attempt = 0; attempt < 2; attempt++) for (const envelope of outgoing) {
          const received = receiver.store.receive(envelope, receiver.identity);
          if (!received.duplicate && received.payload.operation === "event") localEvents.push(received.payload.body.eventId);
        }
        expect(localEvents).toEqual(events.map(e => e.eventId));
      }
      expect(f.core.db.query("SELECT COUNT(*) AS n FROM receipts WHERE scope='stock'").get()).toEqual({ n: 1 });
      expect(f.mailboxDb.query("SELECT COUNT(*) AS n FROM mb_envelopes").get()).toEqual({ n: 2 });
      f.privacy();
    } finally { await owned?.kill(); for (const receiver of receivers) { receiver.store.destroy(); receiver.db.close(); } await f.close(); }
  }, 120_000);
}

for (const boundary of ["receive_before_commit", "receive_during_commit", "receive_after_commit", "receive_after_ack"]) {
  test(`F_restart_${boundary}: no early ACK, one durable receive and a fresh duplicate ACK`, async () => {
    let tick = 0;
    const f = await fixture({ clock: { id: "receive-restart", now: () => tick } }); let owned: ReturnType<typeof child> | undefined;
    try {
      const envelope = f.envelope("protocol", { maxVersion: 3, accept: [] });
      await f.closeEndpoint(); owned = child(f, `boundary:${boundary}`, envelope);
      await owned.next(boundary); await owned.kill(); owned = undefined; await f.reopen();
      const committed = ["receive_after_commit", "receive_after_ack"].includes(boundary);
      expect(f.store.through(f.binding, 1, f.phone.device.id)).toBe(committed ? 1 : 0);
      expect(f.store.entries(f.binding, "inbox")).toHaveLength(committed ? 1 : 0);
      const acks = () => f.store.outgoing(f.binding, f.self.device.id).map(e => openEnvelope(e, f.phone.device.id, f.phone.encryption, f.list)).filter(p => p.kind === "delivery_ack");
      expect(acks()).toHaveLength(boundary === "receive_after_ack" ? 1 : 0);
      const previousAcks = acks().length;
      await f.transport.receive(envelope);
      // ACK batching may elapse inside receive() on a slow host. Await the
      // durable ACK at a controlled deadline instead of reading ack_pending.
      tick = 1000; await f.transport.receive(envelope); await f.transport.flush();
      expect(acks()).toHaveLength(previousAcks + 1);
      expect(acks().at(-1)).toMatchObject({ through: 1, envelope_id: envelope.header.id });
      const firstAckId = f.store.outgoing(f.binding, f.self.device.id).at(-1)!.header.id;
      await f.transport.receive(envelope);
      tick = 2000; await f.transport.flush();
      expect(acks()).toHaveLength(previousAcks + 2);
      expect(acks().at(-1)).toMatchObject({ through: 1, envelope_id: envelope.header.id });
      expect(f.store.outgoing(f.binding, f.self.device.id).at(-1)!.header.id).not.toBe(firstAckId);
      expect(f.store.entries(f.binding, "inbox")).toHaveLength(1);
      expect(f.store.entries<any>(f.binding, "inbox")[0]!.value.state).toBe("complete");
      expect(f.store.outgoing(f.binding, f.self.device.id).map(e => openEnvelope(e, f.phone.device.id, f.phone.encryption, f.list)).filter(p => p.operation === "protocol_result")).toHaveLength(1);
      f.privacy();
    } finally { await owned?.kill(); await f.close(); }
  }, 120_000);
}

test("F_restart_socket_after_send: SIGKILL after WSS write before mailbox admission retains exact retry bytes", async () => {
  const f = await fixture(), proxy = await faultProxy(f);
  let owned: ReturnType<typeof child> | undefined;
  try {
    await proxy.mode("hold_send");
    const requestId = crypto.randomUUID(), action = { op: "send", chat_id: f.channel, content: CANARIES[0], metadata: {} };
    await f.closeEndpoint(); owned = child(f, "boundary:socket_after_send", { url: proxy.url, cert: proxy.cert, requestId, action });
    await owned.next("socket_after_send"); await owned.kill(); owned = undefined;
    await f.reopen();
    const saved = f.store.outgoing(f.binding, f.self.device.id);
    expect(saved.map(e => e.header.seq)).toEqual([1, 2]);
    expect(f.mailboxDb.query("SELECT COUNT(*) AS n FROM mb_envelopes").get()).toEqual({ n: 0 });
    await proxy.mode("normal"); await f.transport.flush();
    expect(f.store.outgoing(f.binding, f.self.device.id)).toEqual(saved);
    expect(f.mailboxDb.query("SELECT COUNT(*) AS n FROM mb_envelopes").get()).toEqual({ n: 2 });
    expect(f.hermes().handle(f.binding, requestId, action).result).toEqual({ success: true, message_id: requestId });
    expect(f.core.count("events", f.binding)).toBe(1); f.privacy();
  } finally { await owned?.kill(); await proxy.close(); await f.close(); }
}, 120_000);
