// SPDX-License-Identifier: MIT
import { expect, test } from "bun:test";
import { createHmac } from "node:crypto";
import { rmSync } from "node:fs";
import { join } from "node:path";
import type { DeliveryStore } from "../../src/core/store";
import type { OutboundDelivery } from "../../src/core/app-transport";
import type { CoreOptions } from "../../src/core/index";
import { LoopbackDevTransport } from "../../src/core/dev-transport";
import { devToken } from "../../src/shared/security";
import { harness } from "./helpers";
import { stockSendFrame } from "./stock-frame";
import { cjk, fencedLines, longAnswer, russian } from "./long-text-fixtures";

/** A stock Hermes socket that writes frames exactly like ws_transport.py. */
async function stock(name: string, options: CoreOptions = {}) {
  let store!: DeliveryStore;
  const published: OutboundDelivery[] = [];
  const h = await harness(name, { ...options, transport(core) {
    store = core;
    const transport = new LoopbackDevTransport(devToken(core.dataDir));
    transport.publish = delivery => { published.push(delivery); };
    return transport;
  } });
  await h.register();
  const root = await h.root(), hermes = await h.connect(), binding = h.credentials.gatewayId;
  const closed = new Promise<{ closed: number }>(resolve => hermes.ws.addEventListener("close", event => resolve({ closed: event.code })));
  return { h, store, published, root, hermes, binding, closed,
    /** Sends one stock frame; resolves with its result or the socket's close code. */
    async send(content: string, requestId = crypto.randomUUID(), metadata: Record<string, unknown> = {}): Promise<{ result?: any; closed?: number; frame: number }> {
      const frame = stockSendFrame(requestId, root.channelId, content, metadata);
      hermes.ws.send(frame);
      const outcome = await Promise.race([hermes.next().then(f => ({ result: f.result })), closed]);
      return { ...outcome, frame: Buffer.byteLength(frame) };
    },
    events(): any[] {
      return store.db.query<{ json: string }, [string]>("SELECT json FROM events WHERE binding_id=? ORDER BY sequence").all(binding).map(r => JSON.parse(r.json));
    },
    logs(): { code: string; count: number }[] { return store.logs(1000).map(line => JSON.parse(line)); },
  };
}

function expectWhole(events: any[], text: string, requestId: string) {
  expect(events.map(e => e.messageId)).toEqual(events.map((_, k) => k === 0 ? requestId : `${requestId}:${k + 1}`));
  expect(new Set(events.map(e => e.createdAt)).size).toBe(1);
  expect(events.map(e => e.sequence)).toEqual(events.map((_, k) => events[0].sequence + k));
  for (const event of events) {
    expect(event.type).toBe("message_created");
    expect(event.content.length).toBeLessThanOrEqual(10000);
    expect(event.content.trim()).not.toBe("");
  }
  // Every cut drops only a separator: all non-whitespace text arrives, in order.
  expect(events.map(e => e.content).join("\n").replace(/\s|```[^\n]*/g, "")).toBe(text.replace(/\s|```[^\n]*/g, ""));
}

test("a 20,070-character stock answer arrives whole as consecutive parts with one notification", async () => {
  const s = await stock("long-answer");
  try {
    const text = longAnswer(20070), requestId = crypto.randomUUID();
    const { result } = await s.send(text, requestId);
    expect(result).toEqual({ success: true, message_id: requestId });
    const events = s.events();
    expect(events.length).toBeGreaterThanOrEqual(5);
    expectWhole(events, text, requestId);
    expect(events.at(-1).content.endsWith("END-20070")).toBe(true);
    expect(s.published.map(d => d.event.messageId)).toEqual(events.map(e => e.messageId));
    expect(s.published.filter(d => d.notify_class !== "silent")).toHaveLength(1);
    expect(s.published[0]!.notify_class).not.toBe("silent");
    expect(text.startsWith(s.published[0]!.preview!.slice(0, 40))).toBe(true);
    expect(s.published.slice(1).every(d => d.preview === null)).toBe(true);
    expect(s.logs()).toContainEqual(expect.objectContaining({ code: "hermes_long_text_split", count: events.length }));
    expect(JSON.stringify(s.logs())).not.toContain("END-20070");
  } finally { await s.h.cleanup(); }
});

test("a CJK answer whose stock frame is over 64 KiB is split instead of closing the socket", async () => {
  const s = await stock("long-cjk");
  try {
    const text = cjk(12000), requestId = crypto.randomUUID();
    const outcome = await s.send(text, requestId);
    expect(outcome.frame).toBeGreaterThan(70000);
    expect(outcome).toEqual({ result: { success: true, message_id: requestId }, frame: outcome.frame });
    const events = s.events();
    expect(events.length).toBeGreaterThanOrEqual(3);
    expectWhole(events, text, requestId);
  } finally { await s.h.cleanup(); }
});

test("a Russian answer of about 11,000 characters in a frame under 64 KiB is split instead of refused", async () => {
  const s = await stock("long-russian");
  try {
    const text = russian(11000), requestId = crypto.randomUUID();
    const outcome = await s.send(text, requestId);
    expect(outcome.frame).toBeLessThan(65536);
    expect(outcome.result).toEqual({ success: true, message_id: requestId });
    const events = s.events();
    expect(events.length).toBeGreaterThanOrEqual(3);
    expectWhole(events, text, requestId);
  } finally { await s.h.cleanup(); }
});

test("every answer size has a defined, visible outcome at each ceiling", async () => {
  const s = await stock("long-bands");
  try {
    const band = async (text: string) => {
      const before = s.events().length, requestId = crypto.randomUUID(), outcome = await s.send(text, requestId);
      return { ...outcome, parts: s.events().length - before, requestId };
    };
    // At most 10,000 UTF-16 units: one bubble, as before.
    expect(await band("a".repeat(10000))).toMatchObject({ result: { success: true }, parts: 1 });
    expect(await band("a ".repeat(5000))).toMatchObject({ result: { success: true }, parts: 1 });
    // Above it: parts.
    expect(await band("a ".repeat(5000) + "b")).toMatchObject({ result: { success: true }, parts: 3 });
    // Up to the 120,000-unit content cap: parts, in every script.
    const atCap = await band(("lorem ipsum dolor. ").repeat(6316).slice(0, 119999) + "z");
    expect(atCap).toMatchObject({ result: { success: true } });
    expect(atCap.parts).toBeGreaterThanOrEqual(30);
    const cyrillicAtCap = await band(russian(120000));
    expect(cyrillicAtCap).toMatchObject({ result: { success: true } });
    expect(cyrillicAtCap.frame).toBeGreaterThan(600000);
    // Over the content cap: a real invalid_content, so stock shows its plain-text fallback.
    expect(await band("a ".repeat(60000) + "b")).toMatchObject({ result: { success: false, error: "invalid_content" }, parts: 0 });
    const cyrillicOver = await band(russian(120001));
    expect(cyrillicOver).toMatchObject({ result: { success: false, error: "invalid_content" }, parts: 0 });
    expect(cyrillicOver.frame).toBeLessThan(1024 * 1024);
    // The part cap: 64 parts are delivered, 65 are refused.
    expect(await band(fencedLines(64))).toMatchObject({ result: { success: true }, parts: 64 });
    expect(await band(fencedLines(65))).toMatchObject({ result: { success: false, error: "invalid_content" }, parts: 0 });
    expect(s.logs().filter(l => l.code === "hermes_long_text_rejected").map(l => l.count)).toEqual([120001, 120001, fencedLines(65).length]);
    // Just under the 1 MiB frame: still a visible refusal, never a dropped socket.
    const underFrame = await band("c".repeat(1024 * 1024 - 300));
    expect(underFrame.frame).toBeLessThanOrEqual(1024 * 1024);
    expect(underFrame).toMatchObject({ result: { success: false, error: "invalid_content" } });
  } finally { await s.h.cleanup(); }
}, 30000);

test("a stock frame over 1 MiB closes the socket and is diagnosed as oversize", async () => {
  const s = await stock("long-frame");
  try {
    const outcome = await s.send("d".repeat(1024 * 1024));
    expect(outcome.frame).toBeGreaterThan(1024 * 1024);
    expect(outcome.closed).toBeDefined();
    const end = performance.now() + 2000;
    while (!s.logs().some(l => l.code.startsWith("hermes_socket_closed"))) { if (performance.now() > end) break; await Bun.sleep(10); }
    expect(s.logs()).toContainEqual(expect.objectContaining({ code: "hermes_socket_closed_oversize", count: outcome.closed }));
    expect(s.events()).toEqual([]);
  } finally { await s.h.cleanup(); }
});

test("frames queued behind a stalled commit are capped at 4 MiB per socket", async () => {
  let release!: () => void, stalled!: () => void;
  const gate = new Promise<void>(resolve => { release = resolve; }), entered = new Promise<void>(resolve => { stalled = resolve; });
  const s = await stock("long-queue", { async afterCommit(direction) { if (direction === "hermes") { stalled(); await gate; } } });
  try {
    s.hermes.ws.send(stockSendFrame(crypto.randomUUID(), s.root.channelId, "first"));
    await entered;
    // Each frame is a splittable answer at the content cap (Cyrillic words
    // and ASCII spaces, escaped like stock: about 628 KB): had any of them
    // been processed, it would show. Six fit the 4 MiB queue; the seventh
    // overflows it.
    const frame = (requestId: string) => stockSendFrame(requestId, s.root.channelId, russian(120000));
    const bytes = Buffer.byteLength(frame(crypto.randomUUID()));
    expect(bytes).toBeGreaterThan(600000);
    expect(6 * bytes).toBeLessThan(4 * 1024 * 1024);
    for (let i = 0; i < 7; i++) s.hermes.ws.send(frame(crypto.randomUUID()));
    const closed = await Promise.race([s.closed, Bun.sleep(3000).then(() => "still open")]);
    release();
    const end = performance.now() + 5000;
    while (s.logs().filter(l => l.code === "hermes_frame_rejected").length < 6) { if (performance.now() > end) break; await Bun.sleep(10); }
    // The six frames queued before the overflow still run after the close,
    // and each fails `hello_required`: none commits. Only the first answer
    // exists; stock fails its frames in flight and redelivers them later.
    expect(s.events().map(e => e.content)).toEqual(["first"]);
    expect(closed).toEqual({ closed: 1008 });
    expect(s.logs().filter(l => l.code === "hermes_frame_rejected")).toHaveLength(6);
    expect(s.logs()).toContainEqual(expect.objectContaining({ code: "hermes_socket_queue_overflow" }));
    expect(s.logs()).toContainEqual(expect.objectContaining({ code: "hermes_socket_closed", count: 1008 }));
  } finally {
    release();
    // Bun 1.3.14: after any server-initiated WebSocket close, server.stop(true)
    // stays pending for minutes (it affects the existing 1008/4000/4001 closes
    // too). Bound the wait so this test reports its own outcome.
    await Promise.race([s.h.cleanup(), Bun.sleep(3000)]);
    rmSync(s.h.dir, { recursive: true, force: true });
  }
}, 20000);

/** Another process (a CLI command, say) takes the database's write lock and
 * holds it for `ms`. Resolves once the lock is held. */
async function holdWriteLock(path: string, ms: number): Promise<void> {
  const child = Bun.spawn([process.execPath, "-e", `
    const { Database } = require("bun:sqlite");
    const db = new Database(process.env.LOCK_DB);
    db.exec("PRAGMA busy_timeout=5000; BEGIN IMMEDIATE");
    console.log("locked");
    setTimeout(() => { db.exec("ROLLBACK"); db.close(); }, Number(process.env.LOCK_MS));`],
  { env: { ...process.env, LOCK_DB: path, LOCK_MS: String(ms) }, stdout: "pipe", stderr: "inherit" });
  const reader = child.stdout.getReader();
  const { value } = await reader.read();
  if (!new TextDecoder().decode(value).includes("locked")) throw Error("lock_not_taken");
  reader.releaseLock();
}

/** The queueing commit after a split answer fails; the answer itself is
 * already committed. Checks what stock and the person would see. */
async function failedQueueing(name: string, fail: (s: Awaited<ReturnType<typeof stock>>) => Promise<void>) {
  let armed = false, s!: Awaited<ReturnType<typeof stock>>;
  s = await stock(name, { async afterCommit(direction) { if (direction === "hermes" && armed) { armed = false; await fail(s); } } });
  try {
    const text = longAnswer(20070), requestId = crypto.randomUUID();
    armed = true;
    const outcome = await s.send(text, requestId);
    // Success: stock shows no "(Response formatting failed…)" fallback line
    // (base.py `_send_plain_fallback` runs only for a failed send) and its
    // ledger never redelivers a second copy (the socket stays open).
    expect(outcome).toEqual({ result: { success: true, message_id: requestId }, frame: outcome.frame });
    const parts = s.events().map(e => e.messageId);
    expect(parts.length).toBeGreaterThanOrEqual(5);
    expectWhole(s.events(), text, requestId);
    expect(s.logs()).toContainEqual(expect.objectContaining({ code: "transport_publish_failed" }));
    expect(s.hermes.ws.readyState).toBe(WebSocket.OPEN);
    expect((await s.send("still connected")).result).toMatchObject({ success: true });
    // Outbound replay (here: the next start) queues every part, exactly once.
    // (This in-memory transport keeps what it was offered before the failed
    // commit; the E2E outbox rolls that back.)
    const answer = (d: OutboundDelivery) => parts.includes(d.event.messageId), before = s.published.length;
    s.hermes.ws.close();
    await s.closed;
    await s.h.restart();
    const end = performance.now() + 3000;
    while (s.published.slice(before).filter(answer).length < parts.length) { if (performance.now() > end) break; await Bun.sleep(10); }
    await Bun.sleep(50);
    expect(s.published.slice(before).filter(answer).map(d => d.event.messageId)).toEqual(parts);
    expect(s.events().filter(e => parts.includes(e.messageId))).toHaveLength(parts.length);
  } finally {
    await Promise.race([s.h.cleanup(), Bun.sleep(3000)]);
    rmSync(s.h.dir, { recursive: true, force: true });
  }
}

test("a busy database when a split answer is queued still answers success, and replay delivers it once", async () => {
  await failedQueueing("long-busy", async s => {
    // The lock outlasts this connection's wait (SQLITE_BUSY at BEGIN), then
    // ends while the failure is logged.
    s.store.db.exec("PRAGMA busy_timeout=400");
    await holdWriteLock(join(s.h.dir, "delivery.sqlite"), 650);
  });
}, 20000);

test("a full disk when a split answer is queued still answers success, and replay delivers it once", async () => {
  await failedQueueing("long-full", async s => {
    const store = s.store, original = store.transaction;
    store.db.exec("CREATE TABLE IF NOT EXISTS test_fill(b BLOB)");
    // The next transaction is the queueing one: after its writes, the disk
    // fills (a real SQLITE_FULL from SQLite's page limit) before it commits.
    store.transaction = function <T>(fn: () => T): T {
      store.transaction = original;
      return original.call(store, (): T => {
        const value = fn(), pages = store.db.query<{ page_count: number }, []>("PRAGMA page_count").get()!.page_count;
        store.db.exec(`PRAGMA max_page_count=${pages}`);
        try { store.db.run("INSERT INTO test_fill VALUES(randomblob(1048576))"); }
        finally { store.db.exec("PRAGMA max_page_count=1073741823"); }
        return value;
      }) as T;
    };
  });
}, 20000);

/** An authenticated peer that writes its own RFC 6455 close frame (Bun's
 * WebSocket client never sends a close reason). */
async function rawPeerClose(listenUrl: string, credentials: { gatewayId: string; secret: string }, code: number, reason: string): Promise<void> {
  const signed = `${credentials.gatewayId}:${Math.floor(Date.now() / 1000) + 300}`;
  const token = Buffer.from(`${signed}:${createHmac("sha256", credentials.secret).update(signed).digest("hex")}`).toString("base64url");
  let upgraded!: () => void, ended!: () => void;
  const ready = new Promise<void>(resolve => { upgraded = resolve; }), gone = new Promise<void>(resolve => { ended = resolve; });
  const { hostname, port } = new URL(listenUrl);
  const socket = await Bun.connect({ hostname, port: Number(port), socket: {
    data(_socket, data) { if (String(data).startsWith("HTTP/1.1 101")) upgraded(); }, close() { ended(); },
  } });
  socket.write(`GET /relay HTTP/1.1\r\nHost: ${hostname}:${port}\r\nAuthorization: Bearer ${token}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n` +
    `Sec-WebSocket-Key: ${Buffer.from(crypto.getRandomValues(new Uint8Array(16))).toString("base64")}\r\nSec-WebSocket-Version: 13\r\n\r\n`);
  await ready;
  const body = Buffer.concat([Buffer.from([code >> 8, code & 255]), Buffer.from(reason)]), mask = crypto.getRandomValues(new Uint8Array(4));
  socket.write(Buffer.concat([Buffer.from([0x88, 0x80 | body.length]), mask, body.map((b, i) => b ^ mask[i % 4]!)]));
  await Promise.race([gone, Bun.sleep(1000)]);
  socket.end();
}

test("a peer's close reason cannot claim the frame limit", async () => {
  const s = await stock("long-spoof");
  try {
    const closes = () => s.logs().filter(l => l.code.startsWith("hermes_socket_closed"));
    const settle = async (n: number) => { const end = performance.now() + 2000; while (closes().length < n && performance.now() < end) await Bun.sleep(10); };
    // The peer chooses its reason: uWS's own oversize text, with its own code.
    await rawPeerClose(s.h.running.listenUrl, s.h.credentials, 4000, "Received too big message");
    await settle(1);
    // A peer cannot send 1006 (reserved): uWS reports it with no reason.
    await rawPeerClose(s.h.running.listenUrl, s.h.credentials, 1006, "Received too big message");
    await settle(2);
    expect(closes()).toEqual([expect.objectContaining({ code: "hermes_socket_closed", count: 4000 }), expect.objectContaining({ code: "hermes_socket_closed", count: 1006 })]);
  } finally { await s.h.cleanup(); }
});

test("a streaming send over one event stays refused, because the open stream is edited by id", async () => {
  const s = await stock("long-streaming");
  try {
    const outcome = await s.send(longAnswer(20070), crypto.randomUUID(), { streaming: true });
    expect(outcome.result).toEqual({ success: false, error: "invalid_content" });
    expect(s.events()).toEqual([]);
  } finally { await s.h.cleanup(); }
});
