// SPDX-License-Identifier: MIT
import { afterEach, expect, test } from "bun:test";
import { Database } from "bun:sqlite";
import { readFileSync, statSync } from "node:fs";
import { join } from "node:path";
import { harness } from "./helpers";
const cleanups: (() => Promise<void>)[] = [];
afterEach(async () => {
  for (const cleanup of cleanups.splice(0))
    await cleanup();
});
test("single-use enrollment persists a hash only, with private files and no content in log", async () => {
  const h = await harness("privacy");
  cleanups.push(() => h.cleanup());
  await h.register();
  const root = await h.root();
  expect((await fetch(h.running.listenUrl + "/relay/enroll", { method: "POST", body: JSON.stringify({ enrollmentToken: h.created.enrollmentToken, gatewayId: h.credentials.gatewayId }) })).status).toBe(403);
  const canary = "CANARY_CONTENT_NEVER_LOG_6482";
  await h.request("/actions", "POST", {
    type: "send_text", channelId: root.channelId, conversationId: root.conversationId, clientMessageId: crypto.randomUUID(), text: canary
  });
  const hermes = await h.connect();
  const inbound = await hermes.next();
  hermes.send({ type: "inbound_ack", bufferId: inbound.bufferId });
  await hermes.action({
    op: "send", chat_id: root.channelId, content: canary, metadata: {}
  });
  expect((await h.core.readLog(h.dir, 1000)).join("\n")).not.toContain(canary);
  expect((await h.core.readLog(h.dir, 1000)).join("\n")).not.toContain(h.credentials.secret);
  for (const name of ["delivery.sqlite", "delivery.sqlite-wal", "delivery.sqlite-shm", "dev-transport.token"]) {
    expect(statSync(join(h.dir, name)).mode & 0o777).toBe(0o600);
    expect(readFileSync(join(h.dir, name)).includes(Buffer.from(h.created.enrollmentToken))).toBe(false);
  }
  expect(statSync(h.dir).mode & 0o777).toBe(0o700);
});
test("enrollment pending row stores the hash, never the one-time token", async () => {
  const h = await harness("enroll-hash");
  cleanups.push(() => h.cleanup());
  const second = await h.core.createBinding(h.config, "other");
  expect(second.hermesEnrollArgs.slice(0, 2)).toEqual(["--profile", "other"]);
  const db = new Database(join(h.dir, "delivery.sqlite"), { readonly: true });
  try {
    const row = db.query("SELECT enrollment_hash FROM bindings WHERE id=?").get(second.binding.id) as {
      enrollment_hash: string;
    };
    expect(row.enrollment_hash).toMatch(/^[a-f0-9]{64}$/);
    expect(row.enrollment_hash).not.toBe(second.enrollmentToken);
  }
  finally {
    db.close();
  }
  const bytes = readFileSync(join(h.dir, "delivery.sqlite-wal"));
  expect(bytes.includes(Buffer.from(second.enrollmentToken))).toBe(false);
});
test("overflow refuses new work and keeps the first saved receipt", async () => {
  const h = await harness("overflow", { limits: { maxQueue: 1 } });
  cleanups.push(() => h.cleanup());
  await h.register();
  const root = await h.root();
  const action = {
    type: "send_text", channelId: root.channelId, conversationId: root.conversationId, clientMessageId: crypto.randomUUID(), text: "first"
  };
  const first = await (await h.request("/actions", "POST", action)).json();
  const refused = await h.request("/actions", "POST", { ...action, clientMessageId: crypto.randomUUID(), conversationId: crypto.randomUUID() });
  expect(refused.status).toBe(429);
  expect(await refused.json()).toEqual({ error: "queue_overflow" });
  expect(h.running.status().bindings[0]).toMatchObject({ queuedToHermes: 1, conversations: 1 });
  expect(await (await h.request("/actions", "POST", action)).json()).toEqual(first);
});
test("event storage overflow is explicit and atomic", async () => {
  const h = await harness("event-overflow", { limits: { maxEvents: 1 } });
  cleanups.push(() => h.cleanup());
  await h.register();
  const root = await h.root(), hermes = await h.connect();
  expect((await hermes.action({ op: "send", chat_id: root.channelId, content: "one" })).success).toBe(true);
  expect(await hermes.action({ op: "send", chat_id: root.channelId, content: "two" })).toEqual({ success: false, error: "storage_overflow" });
  expect((await (await h.request("/events?after=0")).json() as any).events).toHaveLength(1);
});
test("public listener addresses are refused before serving", async () => {
  const h = await harness("host-refusal");
  cleanups.push(() => h.cleanup());
  await expect(h.core.startConnector({ ...h.config, listen: { host: "0.0.0.0", port: 0 } })).rejects.toThrow("loopback_required");
});
