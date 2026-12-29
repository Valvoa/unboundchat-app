// SPDX-License-Identifier: MIT
import { expect, test } from "bun:test";
import { Database } from "bun:sqlite";
import { join } from "node:path";
import { child } from "./process.fixture";
import { Hermes } from "../core/helpers";
import { E2EAppTransport } from "../../src/e2e/transport";
import { buildEnvelope, newHeader, openEnvelope } from "../../src/e2e/wire";
import { CANARIES, fixture } from "./fixtures";


test("F_connector_kill_receive_before_ack: saved receive survives SIGKILL and duplicate delivery", async () => {
  const f = await fixture(); let owned: ReturnType<typeof child> | undefined;
  try {
    const e = f.envelope("protocol", { maxVersion: 3, accept: [] });
    await f.closeEndpoint(); owned = child(f, "receive", e);
    await owned.next("receive_committed"); await owned.kill(); owned = undefined;
    await f.reopen();
    expect(f.store.through(f.binding, 1, f.phone.device.id)).toBe(1);
    expect(f.store.entries(f.binding, "inbox")).toHaveLength(1);
    expect(f.store.outgoing(f.binding, f.self.device.id)).toHaveLength(1); // Only the enrolled scope; no ACK escaped.
    await f.transport.receive(e); await f.transport.drain();
    const payload = openEnvelope(e, f.self.device.id, f.self.encryption, f.list);
    expect(f.result(payload.request_id)?.operation).toBe("protocol_result");
    expect(f.store.entries<any>(f.binding, "inbox")[0]!.value.state).toBe("complete");
    const pending = f.store.get<any>(f.binding, "ack_pending", f.phone.device.id);
    expect(pending.ack.envelope_id).toBe(e.header.id);
    expect(pending.ack.through).toBe(1);
    expect(f.store.entries(f.binding, "inbox")).toHaveLength(1);
    expect(f.store.outgoing(f.binding, f.self.device.id).filter(o => openEnvelope(o, f.phone.device.id, f.phone.encryption, f.list).request_id === payload.request_id)).toHaveLength(1);
    await f.transport.flush(); f.privacy();
  } finally { await owned?.kill(); await f.close(); }
});

for (const [id, mode, boundary] of [
  ["F_connector_kill_reply_before_enqueue", "reply", "reply_committed"],
  ["F_connector_kill_enqueue_before_mailbox", "enqueue", "outbound_enqueued"],
] as const) {
  test(`${id}: restart replays the same accepted event once`, async () => {
    const f = await fixture(); let owned: ReturnType<typeof child> | undefined;
    try {
      await f.closeEndpoint(); owned = child(f, mode);
      const ready = await owned.next("ready"), hermes = new Hermes(ready.url, f.binding, f.credentials.secret);
      await hermes.next();
      const requestId = crypto.randomUUID();
      const action = { op: "send", chat_id: f.channel, content: CANARIES[0], metadata: {} };
      hermes.send({ type: "outbound", requestId, action });
      await owned.next(boundary); await owned.kill(); owned = undefined;
      await f.reopen();
      const before = f.store.outgoing(f.binding, f.self.device.id);
      const saved = f.core.db.query<{ event_id: string }, []>("SELECT json_extract(json, '$.eventId') AS event_id FROM events").all();
      expect(saved).toHaveLength(1);
      expect(before).toHaveLength(mode === "reply" ? 1 : 2);
      expect(f.mailboxDb.query("SELECT COUNT(*) AS n FROM mb_envelopes").get()).toEqual({ n: 0 });
      await f.closeEndpoint(); owned = child(f, "running");
      const restarted = await owned.next("ready"); await owned.next("mailbox_accepted");
      const retry = new Hermes(restarted.url, f.binding, f.credentials.secret); await retry.next();
      expect(await retry.action(action, requestId)).toEqual({ success: true, message_id: requestId });
      await owned.kill(); owned = undefined; await f.reopen();
      const outgoing = f.store.outgoing(f.binding, f.self.device.id);
      expect(outgoing.map(e => e.header.seq)).toEqual([1, 2]);
      if (mode === "enqueue") expect(outgoing).toEqual(before);
      expect(f.core.db.query("SELECT json_extract(json, '$.eventId') AS event_id FROM events").all()).toEqual(saved);
      const replies = outgoing.map(e => openEnvelope(e, f.phone.device.id, f.phone.encryption, f.list)).filter(p => p.operation === "event");
      expect(replies.map(p => p.body.eventId)).toEqual([saved[0]!.event_id]);
      expect(replies[0].body.content).toBe(CANARIES[0]);
      await f.transport.flush(); // Includes an exact resend after a lost Stored reply.
      expect(f.mailboxDb.query("SELECT COUNT(*) AS n FROM mb_envelopes").get()).toEqual({ n: 2 });
      f.privacy();
    } finally { await owned?.kill(); await f.close(); }
  });
}

for (const namespace of ["clientMessageId", "answerId"] as const) {
  test(`M02_duplicate_action_${namespace}: counting tool executes once through duplicate, restart and epoch change`, async () => {
    const f = await fixture();
    try {
      const identity = { binding: f.binding, root: f.channel, namespace, id: crypto.randomUUID() }, operation = { tool: "count", input: CANARIES[0] };
      let admissions = 0, effects = 0;
      const accept = () => f.ledger.accept(identity, operation, () => { admissions++; return { bufferId: crypto.randomUUID() }; });
      const receipt = accept(); expect(accept()).toEqual(receipt);
      expect(await f.ledger.beginDispatch(identity)).toBe(true); effects++;
      f.ledger.transition(identity, "acknowledged"); await f.ledger.mirror();
      await f.reopen();
      f.rotate();
      expect(accept()).toEqual(receipt);
      if (await f.ledger.beginDispatch(identity)) effects++;
      expect(admissions).toBe(1); expect(effects).toBe(1);
      expect(f.ledger.state(identity)).toBe("acknowledged");
      expect(() => f.ledger.accept(identity, { ...operation, input: "changed" }, () => { effects++; })).toThrow("idempotency_conflict");
      expect(effects).toBe(1); f.privacy();
    } finally { await f.close(); }
  });
}

test("F_connector_kill_unclear_action: effect before crash stays UNKNOWN and never runs again", async () => {
  const f = await fixture();
  try {
    const identity = { binding: f.binding, root: f.channel, namespace: "answerId" as const, id: crypto.randomUUID() };
    let effects = 0;
    f.ledger.accept(identity, { tool: "count" }, () => ({ queued: true }));
    expect(await f.ledger.beginDispatch(identity)).toBe(true); effects++;
    await f.reopen();
    if (await f.ledger.beginDispatch(identity)) effects++;
    expect(f.ledger.state(identity)).toBe("outcome_unknown"); expect(effects).toBe(1);
    if (await f.ledger.beginDispatch(identity)) effects++;
    expect(effects).toBe(1); f.privacy();
  } finally { await f.close(); }
});

test("M02_secure_action_redelivery: encrypted action delivered twice and resealed after rotation has one counting-tool effect", async () => {
  const f = await fixture();
  try {
    const action = { type: "send_text", channelId: f.channel, conversationId: f.channel, clientMessageId: crypto.randomUUID(), text: CANARIES[0] };
    const first = f.envelope("actions", action);
    const request = openEnvelope(first, f.self.device.id, f.self.encryption, f.list);
    await f.transport.receive(first); const receipt = f.result(request.request_id);
    expect(receipt.operation).toBe("actions_result");
    await f.transport.receive(first);
    expect(f.result(request.request_id)).toEqual(receipt);
    const identity = { binding: f.binding, root: f.channel, namespace: "clientMessageId" as const, id: action.clientMessageId };
    let effects = 0;
    const countingTool = async () => { effects++; return { effect_count: effects }; };
    expect(await f.ledger.dispatch(identity, countingTool)).toEqual({ effect_count: 1 });
    await f.reopen(); f.rotate();
    const retry = await f.send("actions", action);
    expect(retry.body).toEqual(receipt.body);
    await expect(f.ledger.dispatch(identity, countingTool)).rejects.toThrow("outcome_unknown");
    expect(effects).toBe(1); expect(f.core.count("queue", f.binding)).toBe(1);
    expect(f.core.count("events", f.binding)).toBe(1); expect(f.store.entries(f.binding, "ledger_action")).toHaveLength(1);
    f.privacy();
  } finally { await f.close(); }
});

test("F_connector_restart_paging: pinned membership, list pages and saved page ACKs survive reopen", async () => {
  const f = await fixture();
  try {
    for (let i = 0; i < 23; i++) {
      const action = { type: "send_text" as const, channelId: f.channel, conversationId: crypto.randomUUID(), clientMessageId: crypto.randomUUID(), text: CANARIES[0]! };
      await f.app.submitSecure(f.binding, f.queryScope, action, { operation: action, beforeAccept() {} });
    }
    const first = f.app.conversations(f.binding, f.queryScope, 0, 7), page = f.app.events(f.binding, f.queryScope, 0, 9);
    expect(first.nextAfter).toBe(7); expect(page.events).toHaveLength(9);
    await f.reopen();
    expect(f.store.list(f.binding)).toEqual(f.list);
    expect(f.app.conversations(f.binding, f.queryScope, 0, 7)).toEqual(first);
    expect(f.app.events(f.binding, f.queryScope, 0, 9)).toEqual(page);
    f.app.ack(f.binding, f.queryScope, { throughCursor: page.nextCursor });
    const conversations = [...first.conversations]; let after = first.nextAfter;
    while (after !== null) {
      const next = f.app.conversations(f.binding, f.queryScope, after, 7, first.topologyRevision);
      conversations.push(...next.conversations); after = next.nextAfter;
    }
    expect(conversations).toHaveLength(24);
    expect(new Set(conversations.map(c => c.conversationId)).size).toBe(24);
    const events = [...page.events]; let cursor = page.nextCursor;
    for (;;) { const next = f.app.events(f.binding, f.queryScope, cursor, 9); if (next.nextCursor === cursor) break; events.push(...next.events); cursor = next.nextCursor; }
    expect(events).toHaveLength(23); expect(new Set(events.map(e => e.eventId)).size).toBe(23);
    f.privacy();
  } finally { await f.close(); }
});

function sqliteFailure(run: () => unknown, code: string) {
  const started = performance.now(); let caught: unknown;
  try { run(); } catch (error) { caught = error; }
  expect(caught).toMatchObject({ code }); expect(performance.now() - started).toBeLessThan(1500);
}

test("F_disk_full: real SQLite growth refusal rolls back receive and send; recovery has no sequence hole", async () => {
  const f = await fixture();
  try {
    const first = f.store.enqueue(f.binding, f.self, { text: CANARIES[0] }), before = f.store.outgoing(f.binding, f.self.device.id);
    const large = { kind: "app_v3", padding: CANARIES[1]!.repeat(5000) };
    const e = buildEnvelope(newHeader(f.list, f.phone.device.id, 1, large), large, f.list, f.phone.signing);
    const pages = f.core.db.query<{ page_count: number }, []>("PRAGMA page_count").get()!.page_count;
    f.core.db.exec(`PRAGMA max_page_count=${pages}`);
    sqliteFailure(() => f.store.receive(e, f.self), "SQLITE_FULL");
    expect(f.store.through(f.binding, 1, f.phone.device.id)).toBe(0);
    expect(f.store.entries(f.binding, "inbox")).toHaveLength(0);
    expect(f.store.entries(f.binding, "ack_pending")).toHaveLength(0);
    sqliteFailure(() => f.store.enqueue(f.binding, f.self, large), "SQLITE_FULL");
    expect(f.store.outgoing(f.binding, f.self.device.id)).toEqual(before);
    await f.reopen(); f.core.db.exec("PRAGMA max_page_count=1073741823");
    expect(f.store.outgoing(f.binding, f.self.device.id)).toEqual(before);
    expect(f.store.enqueue(f.binding, f.self, { text: "recovered" }).header.seq).toBe(first.header.seq + 1);
    expect(f.store.receive(e, f.self).duplicate).toBe(false);
    expect(f.store.receive(e, f.self).duplicate).toBe(true); f.privacy();
  } finally { await f.close(); }
});

test("F_sqlite_busy: competing writer refuses in bounded time without losing receipts or ACKing", async () => {
  const f = await fixture(), locker = new Database(join(f.dir, "delivery.sqlite"));
  try {
    const e = f.envelope("protocol", { maxVersion: 3, accept: [] });
    const identity = { binding: f.binding, root: f.channel, namespace: "answerId" as const, id: crypto.randomUUID() };
    f.ledger.accept(identity, { tool: "count" }, () => ({ saved: true }));
    f.core.db.exec("PRAGMA busy_timeout=30"); locker.exec("BEGIN IMMEDIATE");
    sqliteFailure(() => f.store.receive(e, f.self), "SQLITE_BUSY");
    sqliteFailure(() => f.ledger.accept({ ...identity, id: "second" }, {}, () => { throw Error("must_not_dispatch"); }), "SQLITE_BUSY");
    expect(f.frames).toHaveLength(0); expect(f.store.through(f.binding, 1, f.phone.device.id)).toBe(0);
    locker.exec("ROLLBACK"); await f.reopen();
    expect(f.ledger.accept(identity, { tool: "count" }, () => { throw Error("must_not_repeat"); })).toEqual({ saved: true });
    expect(f.store.receive(e, f.self).duplicate).toBe(false); f.privacy();
  } finally { if (locker.inTransaction) locker.exec("ROLLBACK"); locker.close(); await f.close(); }
});

test("F_disk_full_action_commit: failed secure admission sends nothing and retains the original action ID for recovery", async () => {
  const f = await fixture();
  try {
    const action = { type: "send_text" as const, channelId: f.channel, conversationId: f.channel, clientMessageId: crypto.randomUUID(), text: CANARIES[0].repeat(100) };
    const before = f.store.outgoing(f.binding, f.self.device.id);
    const pages = f.core.db.query<{ page_count: number }, []>("PRAGMA page_count").get()!.page_count;
    f.core.db.exec(`PRAGMA max_page_count=${pages}`);
    // The core maps the native SQLITE_FULL to its public storage code.
    const started = performance.now();
    await expect(f.app.submitSecure(f.binding, f.queryScope, action, { operation: action, beforeAccept() {} })).rejects.toMatchObject({ code: "storage_overflow", status: 507 });
    expect(performance.now() - started).toBeLessThan(1500);
    expect(f.core.count("queue", f.binding)).toBe(0); expect(f.core.count("events", f.binding)).toBe(0);
    expect(f.store.outgoing(f.binding, f.self.device.id)).toEqual(before); expect(f.frames).toHaveLength(0);
    await f.reopen(); f.core.db.exec("PRAGMA max_page_count=1073741823");
    const result = await f.send("actions", action);
    expect(result.body.messageId).toBe(action.clientMessageId);
    expect((await f.send("actions", action)).body).toEqual(result.body);
    expect(f.core.count("queue", f.binding)).toBe(1); expect(f.core.count("events", f.binding)).toBe(1); f.privacy();
  } finally { await f.close(); }
});

test("F_mailbox_outage: stored bytes do not mean endpoint delivery; exact outbox survives lost acceptance", async () => {
  const f = await fixture();
  try {
    f.store.enqueue(f.binding, f.self, { text: CANARIES[0] });
    const before = f.store.outgoing(f.binding, f.self.device.id), attempts: unknown[] = [];
    const broken = new E2EAppTransport(f.store, f.binding, f.self, {
      async send(frame) { attempts.push(frame); throw Error("mailbox_timeout_unknown"); }, async receive() { throw Error("unused"); }, async close() {},
    }, code => f.codes.push(code));
    await expect(broken.flush()).rejects.toThrow("mailbox_timeout_unknown"); await broken.close();
    expect(attempts).toHaveLength(1);
    expect(f.store.outgoing(f.binding, f.self.device.id)).toEqual(before);
    await f.reopen(); await f.transport.flush();
    expect(f.store.outgoing(f.binding, f.self.device.id)).toEqual(before);
    expect(f.core.db.query("SELECT COUNT(*) AS n FROM e2e_acks").get()).toEqual({ n: 0 });
    f.privacy();
  } finally { await f.close(); }
});

test("F_hermes_disconnect_mid_stream: close commits one final interrupted edit, even across restart", async () => {
  const f = await fixture(); let owned: ReturnType<typeof child> | undefined;
  try {
    await f.closeEndpoint(); owned = child(f, "running"); const ready = await owned.next("ready");
    const hermes = new Hermes(ready.url, f.binding, f.credentials.secret); await hermes.next();
    const requestId = crypto.randomUUID();
    expect((await hermes.action({ op: "send", chat_id: f.channel, content: CANARIES[0], metadata: { streaming: true } }, requestId)).success).toBe(true);
    const closed = new Promise<void>(resolve => { hermes.ws.onclose = () => resolve(); }); hermes.ws.close(); await closed;
    await owned.next("stream_interrupted");
    await owned.kill(); owned = undefined; await f.reopen();
    const page = f.app.events(f.binding, f.queryScope, 0, 100);
    expect(page.events).toHaveLength(2);
    expect(page.events[1]).toMatchObject({ type: "message_edited", messageId: requestId, content: CANARIES[0], metadata: { interrupted: true } });
    expect(f.core.message(f.binding, requestId, f.channel)).toEqual(page.events[1]!);
    const interruptedId = page.events[1]!.eventId;
    await f.closeEndpoint(); owned = child(f, "running");
    const restarted = await owned.next("ready");
    const retry = new Hermes(restarted.url, f.binding, f.credentials.secret); await retry.next();
    expect(await retry.action({ op: "send", chat_id: f.channel, content: CANARIES[0], metadata: { streaming: true } }, requestId)).toEqual({ success: true, message_id: requestId });
    expect(await retry.action({ op: "edit", chat_id: f.channel, message_id: requestId, content: "must not resume", metadata: { streaming: true } })).toMatchObject({ success: false, error: "reply_interrupted" });
    const closedAgain = new Promise<void>(resolve => { retry.ws.onclose = () => resolve(); }); retry.ws.close(); await closedAgain;
    await owned.kill(); owned = undefined; await f.reopen();
    expect(f.app.events(f.binding, f.queryScope, 0, 100).events).toEqual(page.events);
    const delivered = f.store.outgoing(f.binding, f.self.device.id).map(e => openEnvelope(e, f.phone.device.id, f.phone.encryption, f.list)).filter(p => p.operation === "event" && p.body.eventId === interruptedId);
    expect(delivered).toHaveLength(1); f.privacy();
  } finally { await owned?.kill(); await f.close(); }
});

test("F_hermes_stream_restart: SIGKILL without close recovers the final state once", async () => {
  const f = await fixture(); let owned: ReturnType<typeof child> | undefined;
  try {
    await f.closeEndpoint(); owned = child(f, "running");
    const ready = await owned.next("ready"), hermes = new Hermes(ready.url, f.binding, f.credentials.secret); await hermes.next();
    const requestId = crypto.randomUUID();
    expect((await hermes.action({ op: "send", chat_id: f.channel, content: CANARIES[0], metadata: { streaming: true } }, requestId)).success).toBe(true);
    await owned.kill(); owned = undefined;
    owned = child(f, "running"); await owned.next("ready"); await owned.next("mailbox_accepted");
    await owned.kill(); owned = undefined; await f.reopen();
    const page = f.app.events(f.binding, f.queryScope, 0, 100);
    expect(page.events).toHaveLength(2);
    expect(page.events[1]).toMatchObject({ messageId: requestId, metadata: { interrupted: true } });
    await f.closeEndpoint(); owned = child(f, "running"); await owned.next("ready"); await owned.next("mailbox_accepted");
    await owned.kill(); owned = undefined; await f.reopen();
    expect(f.app.events(f.binding, f.queryScope, 0, 100).events).toEqual(page.events);
    const finals = f.store.outgoing(f.binding, f.self.device.id).map(e => openEnvelope(e, f.phone.device.id, f.phone.encryption, f.list)).filter(p => p.operation === "event" && p.body.metadata.interrupted);
    expect(finals).toHaveLength(1); f.privacy();
  } finally { await owned?.kill(); await f.close(); }
});

test("Hermes interruption covers only that socket's open replies and keeps completed text", async () => {
  const f = await fixture();
  try {
    const actions = f.hermes(), ids = [crypto.randomUUID(), crypto.randomUUID(), crypto.randomUUID(), crypto.randomUUID()];
    for (const [index, id] of ids.entries()) actions.handle(f.binding, id!, { op: "send", chat_id: f.channel, content: CANARIES[0], metadata: { streaming: true } }, undefined, index === 3 ? "other" : "closed");
    actions.handle(f.binding, crypto.randomUUID(), { op: "edit", chat_id: f.channel, message_id: ids[0], content: "complete", metadata: { streaming: false } }, undefined, "closed");
    actions.handle(f.binding, crypto.randomUUID(), { op: "edit", chat_id: f.channel, message_id: ids[1], content: "latest partial", metadata: { streaming: true } }, undefined, "closed");
    const deliveries = actions.interrupt(f.binding, "closed");
    expect(deliveries.map(d => d.event.messageId).sort()).toEqual(ids.slice(1, 3).sort());
    expect(actions.interrupt(f.binding, "closed")).toHaveLength(0);
    expect(f.core.message(f.binding, ids[0]!, f.channel).content).toBe("complete");
    expect(f.core.message(f.binding, ids[1]!, f.channel).content).toBe("latest partial");
    expect(f.core.message(f.binding, ids[3]!, f.channel).metadata).not.toHaveProperty("interrupted");
    for (const delivery of deliveries) { f.transport.publish(delivery); f.transport.publish(delivery); }
    expect(() => actions.handle(f.binding, crypto.randomUUID(), { op: "edit", chat_id: f.channel, message_id: ids[1], content: "resume", metadata: {} }, undefined, "new")).toThrow("reply_interrupted");
    expect(actions.handle(f.binding, crypto.randomUUID(), { op: "react", chat_id: f.channel, message_id: ids[1], emoji: "👍", metadata: {} }).result.success).toBe(true);
    await f.reopen();
    expect(f.hermes().interrupt(f.binding, "closed")).toHaveLength(0);
    const finals = f.store.outgoing(f.binding, f.self.device.id).map(e => openEnvelope(e, f.phone.device.id, f.phone.encryption, f.list)).filter(p => p.operation === "event" && p.body.metadata.interrupted);
    expect(finals).toHaveLength(2);
  } finally { await f.close(); }
});
