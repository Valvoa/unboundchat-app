// SPDX-License-Identifier: MIT
import { afterEach, expect, setDefaultTimeout, spyOn, test } from "bun:test";
import * as fs from "node:fs";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { Database } from "bun:sqlite";
import { DeliveryStore } from "../../src/core/store";
import { MediaService } from "../../src/core/media";
import { Application } from "../../src/core/application";
import { pendingOutbound } from "../../src/core/outbound-replay";
import type { OutboundDelivery } from "../../src/core/app-transport";
import type { OpenClawAdapter, OpenClawClient } from "../../src/openclaw";
import { OpenClawBindings } from "../../src/core/engines";
import { FinalDelivery } from "../../src/openclaw/final-delivery";
import { startServer } from "../../src/core/server";
import { FakeGateway } from "./fake-gateway";
import { E2EStore } from "../../src/e2e/store";
import { createIdentity, saveIdentity } from "../../src/e2e/pairing";
import { E2EAppTransport } from "../../src/e2e/transport";
import { EncryptedMedia } from "../../src/e2e/media";
import { LocalMailbox, transportProof } from "../../src/e2e/mailbox";
import { C, cat, hex, publicKey, random, sha, sign } from "../../src/e2e/crypto";
import { buildEnvelope, domain, newHeader, openEnvelope, signList, type Envelope } from "../../src/e2e/wire";
import { conversationRequiredCapabilities, type DurableEvent } from "../../../relay/src/conversation-protocol";
import { runCli } from "../../src/cli/main";
import { startPairingControl, ControlPairingProvider } from "../../src/e2e/cli-provider";
import { ActionLedger, type Checkpoint } from "../../src/e2e/ledger";
import { hash } from "../../src/shared/security";
import { stableJson } from "../../src/shared/wire";
import { PairingSessions } from "../../src/e2e/pairing";

// This bound is not the property under test because queue and replay outcomes are asserted after the event; witness timeout is injected as an error.
setDefaultTimeout(120_000);

const cleanup: (() => Promise<void>)[] = [];
afterEach(async () => { for (const close of cleanup.splice(0).reverse()) await close(); });
// This bound is not the property under test because connection/state arrival has no test latency requirement.
async function until(check: () => boolean) {
  const end = performance.now() + 90_000;
  while (!check()) { if (performance.now() > end) throw Error("test_wait_timeout"); await Bun.sleep(10); }
}
async function fixture(limits?: ConstructorParameters<typeof DeliveryStore>[1]) {
  const base = join(import.meta.dir, ".tmp"); mkdirSync(base, { recursive: true });
  const dir = mkdtempSync(join(base, "engine-")), gateway = new FakeGateway(), core = new DeliveryStore(dir, limits);
  const binding = core.createBinding("openclaw").binding.id;
  core.db.query("INSERT INTO binding_engines VALUES(?,?)").run(binding, gateway.url);
  core.db.query("DELETE FROM conversations WHERE binding_id=?").run(binding);
  const store = new E2EStore(core.db, random(32)), self = createIdentity(), device = createIdentity(true), owner = random(32);
  // These cases simulate interruption through hooks, never crash a database process.
  // SQLite transactions and encrypted rows stay real; fsync adds no assertion coverage.
  core.db.exec("PRAGMA synchronous=OFF");
  const list = signList({ v: 1, binding, epoch: 1, previous: "00".repeat(32), owner_key: hex(publicKey("Ed25519", owner)), connector: self.device, devices: [device.device] }, "owner", owner);
  saveIdentity(store, binding, self); store.install(list, list.body.owner_key); core.encryptReceipts(store);
  const mailboxDb = new Database(":memory:"), mailbox = new LocalMailbox(mailboxDb);
  mailbox.provision({ binding, connector: self.device, expires: Date.now() + 600000 });
  const registered = await mailbox.connect(binding, self); await registered.send({ type: "register", list }); await registered.close();
  const client = await mailbox.connect(binding, self), codes: string[] = [];
  const witnessSeed = random(32);
  let checkpoint: Checkpoint;
  const ledger = new ActionLedger(store, binding, {
    async mirror(record, previous, hash) {
      const body = { v: 1 as const, binding, ledgerThrough: record.seq, ledgerHash: hash, list_hash: hex(sha(C(store.list(binding)))), epoch: store.list(binding).body.epoch };
      checkpoint = { body, signature: hex(sign(witnessSeed, cat(domain("ledger-checkpoint"), C(body)))) };
      return checkpoint;
    },
    async latest() { return checkpoint; },
  }, hex(publicKey("Ed25519", witnessSeed)));
  const transport = new E2EAppTransport(store, binding, self, client, code => codes.push(code), { ledger, requireWitness: true, ownerId: core.binding(binding).owner_id, media: new EncryptedMedia(store, binding) });
  const media = new MediaService(core);
  let engines!: OpenClawBindings;
  let dispatchTail = Promise.resolve(), dispatchPaused = false;
  const dispatch = () => {
    if (dispatchPaused) return;
    const task = dispatchTail.then(async () => {
      for (;;) { const row = core.firstQueued(binding); if (!row) return; await app.engines!.dispatchQueued(app, binding, row); }
    });
    dispatchTail = task.catch(error => { core.log("test_dispatch_unknown"); });
  };
  const app = new Application(core, transport, media, dispatch);
  engines = new OpenClawBindings(core, media, transport);
  Object.assign(transport, {
    async dispatchSecure(id: string, bufferId: string, send: () => void) {
      const identity = store.get<any>(id, "dispatch", bufferId)!;
      if (!await ledger.beginDispatch(identity)) { core.acknowledgeInbound(id, bufferId); return false; }
      send(); return true;
    },
    async acknowledgeSecure(id: string, bufferId: string) {
      const identity = store.get<any>(id, "dispatch", bufferId)!;
      store.transaction(() => { ledger.transition(identity, "acknowledged"); core.acknowledgeInbound(id, bufferId); });
      await ledger.mirror();
    },
  });
  const preparedMedia = new Map<string, ReturnType<MediaService["descriptor"]>>();
  Object.assign(transport, { outboundMedia: (id: string, mediaId: string) => {
    const old = preparedMedia.get(mediaId); if (old) return old;
    const row = media.get(mediaId, id), descriptor = media.descriptor(row);
    const prepared = transport.services.media!.prepare(readFileSync(row.path), descriptor.filename, descriptor.mime);
    const secure = { ...descriptor, mediaId: prepared.manifest.file_id };
    core.db.query("INSERT INTO media VALUES(?,?,?,?,?,?,?)").run(secure.mediaId, id, JSON.stringify(secure), row.path, row.size, null, null);
    preparedMedia.set(mediaId, secure); return secure;
  } });
  app.engines = engines; transport.attach(app);
  const scope = transport.enrollScope(device.device.id), channel = core.binding(binding).root_id;
  cleanup.push(async () => { await engines.close(); await transport.close(); await gateway.close(); store.destroy(); core.close(); mailboxDb.close(); rmSync(dir, { recursive: true, force: true }); });
  engines.sync(); await until(() => engines.state(binding) === "connected" && core.conversations(binding).length > 0);
  const events = () => core.db.query<{ json: string }, [string]>("SELECT json FROM events WHERE binding_id=? ORDER BY sequence").all(binding).map(r => JSON.parse(r.json));
  const opened = () => store.outgoing(binding, self.device.id).map(e => openEnvelope(e, device.device.id, device.encryption, store.list(binding)));
  let sequence = 0;
  async function send(operation: string, body: unknown) {
    const payload = { kind: "app_v3", operation, request_id: hex(random(16)), scope, body, preview: null };
    await transport.receive(buildEnvelope(newHeader(list, device.device.id, ++sequence, payload), payload, list, device.signing));
    await dispatchTail;
    return opened().find(p => p.request_id === payload.request_id)!;
  }
  async function admit(action: any) {
    // Crash after atomic admission, before dispatch or a public acceptance.
    app.hooks.afterCommit = async () => { throw Error("test_commit_interrupted"); };
    try {
      const response = await send("actions", action);
      expect(response.operation).toBe("error");
      const saved = store.entries<any>(binding, "ledger_action").find(row => row.value.identity.id === action.clientMessageId)!.value;
      return { operation: "actions_result", body: saved.result.value };
    } finally { delete app.hooks.afterCommit; }
  }
  return { send, admit, ledger, codes, pauseDispatch() { dispatchPaused = true; }, resumeDispatch() { dispatchPaused = false; dispatch(); }, drain: () => dispatchTail, dispatch, dir, gateway, core, binding, store, self, device, list, media, app, engines, transport, mailboxDb, scope: { protocolVersion: 3 as const, ...scope, accept: [...conversationRequiredCapabilities, "private_media", "interactive_prompts", "reply_references", "live_stop"].join(",") }, channel, events, opened };
}

// Exercise the production queue and its diagnostics without socket timing.
function drive(engines: OpenClawBindings, binding: string) {
  const entry = (engines as unknown as { entries: Map<string, { adapter: OpenClawAdapter; client: OpenClawClient; task: Promise<void> }> }).entries.get(binding)!;
  const adapter = entry.adapter as unknown as {
    enqueue(work: () => Promise<void>): Promise<void>;
    handle(event: unknown): Promise<void>;
  };
  return {
    adapter: entry.adapter,
    client: entry.client,
    ready: () => entry.task,
    async chat(runId: string, state: string, seq: number, deltaText: string, extra = {}) {
      void adapter.enqueue(() => adapter.handle({ event: "chat", payload: { sessionKey: "agent:main:main", runId, state, seq, deltaText, ...extra } }));
      await entry.adapter.idle();
    },
  };
}
type Journal = { deliveries: OutboundDelivery[]; importedThrough?: number; journalOffsets?: [number, number][]; padding?: string; runs: Record<string, { terminal: boolean }> };
function journal(path: string): Journal { return JSON.parse(readFileSync(path, "utf8")); }
function journalPath(f: Awaited<ReturnType<typeof fixture>>) {
  return join(f.dir, "openclaw", f.binding, "openclaw-state.json");
}
function restart(f: Awaited<ReturnType<typeof fixture>>) {
  const restarted = new OpenClawBindings(f.core, f.media, f.transport);
  f.app.engines = restarted;
  cleanup.push(() => restarted.close());
  return restarted;
}
function replay(f: Awaited<ReturnType<typeof fixture>>) {
  for (const row of pendingOutbound(f.core, f.binding, 0)) f.transport.publish(JSON.parse(row.delivery));
}

async function assertRelayWakes(f: Awaited<ReturnType<typeof fixture>>, expected: Envelope[]) {
  const { Mailbox } = await import(new URL("../../../relay/src/mailbox/mailbox.ts", import.meta.url).href);
  const { MemoryMailboxStorage } = await import(new URL("../../../relay/src/mailbox/storage.ts", import.meta.url).href);
  const { DeviceKeyAuthProvider } = await import(new URL("../../../relay/src/mailbox/auth.ts", import.meta.url).href);
  const storage = new MemoryMailboxStorage(), box = new Mailbox(storage), auth = new DeviceKeyAuthProvider(storage);
  box.provision({ binding: f.binding, connector: f.self.device, expires: Date.now() + 600000 });
  const login = async (who: typeof f.self) => box.authenticate(transportProof(await auth.challenge("https://relay.test", f.binding, who.device.id), who, "wss://relay.test", f.binding), hex(random(16)), "https://relay.test", auth);
  await box.register((await login(f.self)).id, f.list);
  const connector = await login(f.self), phone = await login(f.device);
  const wakeKey = `wake:${f.device.device.id}`;
  for (const envelope of f.store.outgoing(f.binding, f.self.device.id)) {
    await box.publish(connector.id, envelope);
    if (expected.some(answer => answer.header.id === envelope.header.id)) {
      expect(storage.get(wakeKey).payload.cursor).toBe(envelope.header.seq);
      storage.delete(wakeKey);
      // The phone consumed the wake. Retry after losing the publish response.
      await expect(box.publish(connector.id, envelope)).resolves.toMatchObject({ type: "stored", id: envelope.header.id });
    }
    expect(storage.get(wakeKey)).toBeUndefined();
  }
  const fetched = box.fetch(phone.id, 1, f.self.device.id, 0, 100).envelopes as Envelope[];
  expect(fetched.filter(e => e.header.notify_class === "answer").map(e => e.header.id)).toEqual(expected.map(e => e.header.id));
}

test("session import, stream, final and exec approval use the actual E2E event path", async () => {
  const f = await fixture(), c = f.core.conversations(f.binding)[0]!;
  expect(c.channelId).toBe(f.channel);
  f.gateway.chat("agent:main:main", "mapped", "delta", 1, { deltaText: "Hello " });
  f.gateway.chat("agent:main:main", "mapped", "final", 2, { deltaText: "world" });
  await until(() => f.events().length === 2);
  expect(f.events().map(e => [e.type, e.content, e.conversationId])).toEqual([["message_created", "Hello ", c.conversationId], ["message_edited", "Hello world", c.conversationId]]);
  expect(f.opened().filter(m => m.operation === "event").map(m => m.body.content)).toEqual(["Hello ", "Hello world"]);
  const outgoing = f.store.outgoing(f.binding, f.self.device.id);
  expect(outgoing.filter((_, i) => f.opened()[i]?.operation === "event").map(e => e.header.notify_class)).toEqual(["silent", "answer"]);
  expect(JSON.stringify(outgoing)).not.toContain("Hello");
  f.gateway.event("exec.approval.requested", { id: "secure-review", request: { sessionKey: "agent:main:main", command: "echo exact", cwd: "/workspace", allowedDecisions: ["allow-once", "deny"] }, expiresAtMs: Date.now() + 60000 });
  await until(() => f.events().length === 3);
  const prompt = f.opened().find(m => m.operation === "event" && m.body.metadata.contentKind === "prompt").body;
  expect(prompt.metadata.prompt.promptVersion).toMatch(/^[a-f0-9]{64}$/);
  expect(f.store.outgoing(f.binding, f.self.device.id).at(-1)!.header.notify_class).toBe("attention");
  const review = f.store.get<any>(f.binding, "reviewed_prompt", prompt.messageId);
  expect(review.action.request.command).toBe("echo exact"); expect(review.owner).toBe(f.core.binding(f.binding).owner_id);
  await f.transport.flush();
  const saved = f.mailboxDb.query<{ wire: Uint8Array }, []>("SELECT wire FROM mb_envelopes").all();
  expect(saved.length).toBeGreaterThan(0);
  expect(saved.every(row => !Buffer.from(row.wire).includes(Buffer.from("echo exact")) && !Buffer.from(row.wire).includes(Buffer.from("Hello world")))).toBe(true);
  f.engines.sync(); expect(f.events()).toHaveLength(3);
});

test("OpenClaw media uses core private storage, then the E2E media manifest", async () => {
  const f = await fixture(), bytes = Buffer.from("private image fixture");
  f.gateway.chat("agent:main:main", "image", "final", 1, { message: { content: [{ type: "text", text: "Image" }, { type: "image", mimeType: "image/png", fileName: "Слика 🖼.png", data: bytes.toString("base64") }] } });
  await until(() => f.events().length === 2);
  const mediaEvent = f.events()[1]!;
  expect(mediaEvent.metadata.media.kind).toBe("image"); expect(mediaEvent.metadata.media.mediaId).toMatch(/^[a-f0-9]{32}$/);
  expect(mediaEvent.metadata.media.filename).toBe("Слика 🖼.png");
  expect(f.opened().some(m => m.operation === "media_manifest")).toBe(true);
  expect(f.opened().find(m => m.operation === "event" && m.body.metadata.contentKind === "media").body.metadata.media).toEqual(mediaEvent.metadata.media);
  expect(f.core.count("media", f.binding)).toBe(2);
  expect(new Uint8Array(await f.media.response(f.media.get(mediaEvent.metadata.media.mediaId, f.binding)).arrayBuffer())).toEqual(new Uint8Array(bytes));
  expect(f.transport.services.media!.complete(mediaEvent.metadata.media.mediaId)).toEqual(new Uint8Array(bytes));
  await f.transport.flush();
  expect(f.mailboxDb.query("SELECT 1 FROM mb_chunks LIMIT 1").get()).toBeTruthy();
});

test("new app chat retains its requested ID and clearing a title sends null", async () => {
  const f = await fixture(), conversationId = crypto.randomUUID();
  const result = await f.send("actions", { type: "send_text", channelId: f.channel, conversationId, clientMessageId: crypto.randomUUID(), text: "Question" });
  expect(result.operation).toBe("actions_result"); expect(f.core.conversation(f.binding, conversationId).threadId).toBe(conversationId);
  const c = f.core.conversation(f.binding, conversationId);
  expect((await f.app.mutate(f.binding, f.scope, conversationId, { channelId: f.channel, expectedRevision: c.revision, clientActionId: crypto.randomUUID(), title: null }, false)).title).toBeNull();
  await f.drain();
  expect(f.gateway.requests.filter(r => r.method === "sessions.patch").at(-1)!.params.label).toBeNull();
});

test("media history waits for a capable phone without blocking session import", async () => {
  const f = await fixture(), previous = f.app.device(f.binding, f.scope.deviceId).capabilities;
  f.core.db.query("UPDATE devices SET capabilities='[]' WHERE binding_id=?").run(f.binding);
  f.gateway.history.set("agent:main:main", [{ role: "assistant", content: [{ type: "text", text: "Saved image" }, { type: "image", mimeType: "image/png", data: "YQ==" }], __openclaw: { id: "saved-image", runId: "old-image", seq: 1 } }]);
  f.gateway.event("session.message", {});
  await until(() => f.core.logs(100).some(line => line.includes("openclaw_media_recipient_unavailable")));
  expect(f.core.count("media", f.binding)).toBe(0); expect(f.events()).toHaveLength(1);
  f.core.db.query("UPDATE devices SET capabilities=? WHERE binding_id=?").run(previous, f.binding);
  f.engines.sync(); await until(() => f.events().length === 2);
  expect(f.events()[1].metadata.contentKind).toBe("media");
  expect(f.core.count("media", f.binding)).toBe(2);
  expect(f.core.logs(100).some(line => line.includes("transport_publish_failed"))).toBe(false);
});

test.each(["hermes", "openclaw"])("connector pair uses the same private console for %s", async kind => {
  const f = await fixture();
  if (kind === "hermes") f.core.db.query("DELETE FROM binding_engines WHERE binding_id=?").run(f.binding);
  const sessions = new PairingSessions(f.store, f.binding, f.self);
  const stop = await startPairingControl({ dataDir: f.dir, sessions, url: "https://127.0.0.1/e2e/v1", emit: async () => {}, onError: code => f.core.log(code) });
  cleanup.push(stop);
  const configPath = join(f.dir, "config.json");
  writeFileSync(configPath, JSON.stringify({ dataDir: f.dir, listen: { host: "127.0.0.1", port: 8787 } }));
  const provider = new ControlPairingProvider(), out: string[] = [];
  expect(await runCli(["pair", "--config", configPath], { pairing: { payload: dir => provider.payload(dir) }, stdout: s => out.push(s), stderr: () => {} })).toBe(0);
  expect(JSON.parse(out[0]!).binding).toBe(f.binding);
});


test("encrypted OpenClaw actions share approval CAS, witnessed dispatch, and replay receipts", async () => {
  const f = await fixture(), conversationId = f.core.conversations(f.binding)[0]!.conversationId;
  const action = { type: "send_text", channelId: f.channel, conversationId, clientMessageId: crypto.randomUUID(), text: "cross-stack-private-command" };
  const first = await f.send("actions", action);
  expect(first.operation).toBe("actions_result");
  expect((await f.send("actions", action)).body).toEqual(first.body);
  expect(f.gateway.requests.filter(r => r.method === "chat.send")).toHaveLength(1);
  expect((await f.send("actions", { ...action, text: "changed" })).body.code).toBe("idempotency_conflict");
  expect(f.ledger.state({ binding: f.binding, root: f.channel, namespace: "clientMessageId", id: action.clientMessageId })).toBe("acknowledged");

  f.gateway.event("exec.approval.requested", { id: "guarded-exec", request: { sessionKey: "agent:main:main", command: "echo exact", allowedDecisions: ["allow-once", "deny"] }, expiresAtMs: Date.now() + 60000 });
  await until(() => f.events().some(e => e.metadata.contentKind === "prompt"));
  const prompt = f.opened().find(m => m.operation === "event" && m.body.metadata.contentKind === "prompt").body;
  const answer = { type: "answer_prompt", channelId: f.channel, conversationId, answerId: crypto.randomUUID(), promptMessageId: prompt.messageId, promptId: prompt.metadata.prompt.promptId, optionId: "once", promptVersion: prompt.metadata.prompt.promptVersion };
  expect((await f.send("actions", { ...answer, promptVersion: "00".repeat(32) })).operation).toBe("error");
  expect(f.gateway.requests.filter(r => r.method === "exec.approval.resolve")).toHaveLength(0);
  expect((await f.send("actions", answer)).operation).toBe("actions_result");
  expect((await f.send("actions", answer)).operation).toBe("actions_result");
  expect((await f.send("actions", { ...answer, answerId: crypto.randomUUID() })).operation).toBe("error");
  expect(f.gateway.requests.filter(r => r.method === "exec.approval.resolve")).toHaveLength(1);

  const stop = { type: "stop_run", channelId: f.channel, conversationId, clientActionId: crypto.randomUUID() };
  expect((await f.send("actions", stop)).body.type).toBe("stop_requested");
  expect((await f.send("actions", stop)).body.type).toBe("stop_requested");
  expect(f.gateway.requests.filter(r => r.method === "chat.abort")).toHaveLength(1);
  expect(f.core.logs(1000).join()).toContain("openclaw_secure_dispatch_ok");
  expect(f.codes.length).toBeGreaterThan(0);
  expect(f.core.logs(1000).join()).not.toContain(action.text);
});

test("encrypted mutations are witnessed and cannot repeat a remote rename", async () => {
  const f = await fixture(), c = f.core.conversations(f.binding)[0]!;
  const request = { channelId: f.channel, expectedRevision: c.revision, clientActionId: crypto.randomUUID(), title: "private label" };
  const first = await f.send("patch_conversation", { conversationId: c.conversationId, request });
  expect(first.operation).toBe("conversation_result");
  expect((await f.send("patch_conversation", { conversationId: c.conversationId, request })).body).toEqual(first.body);
  expect(f.gateway.requests.filter(r => r.method === "sessions.patch")).toHaveLength(1);
  expect((await f.send("patch_conversation", { conversationId: c.conversationId, request: { ...request, title: "changed" } })).body.code).toBe("idempotency_conflict");
  expect(f.ledger.state({ binding: f.binding, root: f.channel, namespace: "stockRequestId", id: request.clientActionId })).toBe("acknowledged");
});


test("concurrent secure rename retries share one remote command", async () => {
  const f = await fixture(), c = f.core.conversations(f.binding)[0]!;
  const request = { channelId: f.channel, expectedRevision: c.revision, clientActionId: crypto.randomUUID(), title: "same private title" };
  const [first, second] = await Promise.all([
    f.app.mutate(f.binding, f.scope, c.conversationId, request, false),
    f.app.mutate(f.binding, f.scope, c.conversationId, request, false),
  ]);
  expect(second).toEqual(first);
  await f.drain();
  expect(f.gateway.requests.filter(r => r.method === "sessions.patch")).toHaveLength(1);
  expect(f.ledger.state({ binding: f.binding, root: f.channel, namespace: "stockRequestId", id: request.clientActionId })).toBe("acknowledged");
});


test("OpenClaw admission atomically saves its provisional result and one engine work item", async () => {
  const f = await fixture(), conversationId = f.core.conversations(f.binding)[0]!.conversationId;
  f.pauseDispatch();
  const action = { type: "send_text", channelId: f.channel, conversationId, clientMessageId: crypto.randomUUID(), text: "private queue fixture" };
  const result = await f.admit(action);
  expect(result.operation).toBe("actions_result");
  const saved = f.store.entries<any>(f.binding, "ledger_action").find(row => row.value.identity.id === action.clientMessageId)!.value;
  expect(saved.result).toEqual({ status: 201, value: result.body });
  expect(saved.state).toBe("accepted");
  expect(JSON.parse(f.core.firstQueued(f.binding)!.frame).type).toBe("openclaw_action");
  expect(f.gateway.requests.filter(r => r.method === "chat.send")).toHaveLength(0);
  expect((await f.admit(action)).body).toEqual(result.body);
  expect(f.core.count("queue", f.binding)).toBe(1);
  f.resumeDispatch(); await f.drain();
  expect(f.gateway.requests.filter(r => r.method === "chat.send")).toHaveLength(1);
  expect(f.events().filter(e => e.direction === "app_to_hermes")).toHaveLength(1);
  expect(f.core.count("queue", f.binding)).toBe(0);
});

test("a dispatch interrupted before its receipt never repeats an OpenClaw command", async () => {
  const f = await fixture(), conversationId = f.core.conversations(f.binding)[0]!.conversationId;
  f.pauseDispatch();
  const action = { type: "send_text", channelId: f.channel, conversationId, clientMessageId: crypto.randomUUID(), text: "private crash fixture" };
  await f.admit(action);
  const identity = { binding: f.binding, root: f.channel, namespace: "clientMessageId" as const, id: action.clientMessageId };
  await f.ledger.beginDispatch(identity);
  f.resumeDispatch(); await f.drain();
  expect(f.ledger.state(identity)).toBe("outcome_unknown");
  expect(f.gateway.requests.filter(r => r.method === "chat.send")).toHaveLength(0);
  expect((await f.send("actions", action)).body.code).toBe("openclaw_action_unknown");
  expect(f.core.logs(1000).join()).toContain("openclaw_secure_dispatch_unknown");
});

test("a confirmed engine receipt finishes the pre-ACK crash window without another RPC", async () => {
  const f = await fixture(), conversationId = f.core.conversations(f.binding)[0]!.conversationId;
  f.pauseDispatch();
  const action = { type: "send_text", channelId: f.channel, conversationId, clientMessageId: crypto.randomUUID(), text: "private confirmed fixture" };
  await f.admit(action);
  const identity = { binding: f.binding, root: f.channel, namespace: "clientMessageId" as const, id: action.clientMessageId };
  await f.ledger.beginDispatch(identity);
  const frame = JSON.parse(f.core.firstQueued(f.binding)!.frame);
  f.core.saveReceipt(f.binding, `openclaw_rpc:${f.channel}:clientMessageId`, action.clientMessageId, hash(stableJson(frame)), { confirmed: true }, 200);
  f.resumeDispatch(); await f.drain();
  expect(f.ledger.state(identity)).toBe("acknowledged");
  expect(f.gateway.requests.filter(r => r.method === "chat.send")).toHaveLength(0);
  expect(f.core.logs(1000).join()).toContain("openclaw_secure_dispatch_replayed");
});

test("witness timeout leaves an unsent engine item accepted and logs unknown", async () => {
  const f = await fixture(), conversationId = f.core.conversations(f.binding)[0]!.conversationId;
  f.pauseDispatch();
  const action = { type: "send_text", channelId: f.channel, conversationId, clientMessageId: crypto.randomUUID(), text: "private timeout fixture" };
  await f.admit(action);
  f.ledger.witness.latest = async () => { throw Error("witness_timeout_unknown"); };
  f.resumeDispatch(); await f.drain();
  expect(f.core.count("queue", f.binding)).toBe(1);
  expect(f.gateway.requests.filter(r => r.method === "chat.send")).toHaveLength(0);
  expect(f.ledger.state({ binding: f.binding, root: f.channel, namespace: "clientMessageId", id: action.clientMessageId })).toBe("accepted");
  expect(f.core.logs(1000).join()).toContain("openclaw_secure_dispatch_unknown");
});


test("queued title and deletion cannot be overwritten by a stale engine snapshot", async () => {
  const f = await fixture(), c = f.core.conversations(f.binding)[0]!;
  f.pauseDispatch();
  const request = { channelId: f.channel, expectedRevision: c.revision, clientActionId: crypto.randomUUID(), title: "pending private title" };
  const renamed = await f.send("patch_conversation", { conversationId: c.conversationId, request });
  expect(renamed.operation).toBe("conversation_result");
  f.engines.sync();
  expect(f.core.conversation(f.binding, c.conversationId).title).toBe(request.title);
  const deleted = await f.send("delete_conversation", { conversationId: c.conversationId, request: { channelId: f.channel, expectedRevision: renamed.body.revision, clientActionId: crypto.randomUUID() } });
  expect(deleted.operation).toBe("conversation_result");
  f.engines.sync();
  expect(f.core.conversation(f.binding, c.conversationId, false).lifecycle).toBe("deleted");
  expect(f.ledger.state({ binding: f.binding, root: f.channel, namespace: "stockRequestId", id: request.clientActionId })).toBe("outcome_unknown");
  expect(f.core.logs(1000).join()).toContain("openclaw_secure_dispatch_superseded");
});


test("an encrypted engine cannot be submitted through the legacy direct path", async () => {
  const f = await fixture(), conversationId = f.core.conversations(f.binding)[0]!.conversationId;
  await expect(f.app.submit(f.binding, f.scope, { type: "send_text", channelId: f.channel, conversationId, clientMessageId: crypto.randomUUID(), text: "private blocked fixture" })).rejects.toThrow("secure_integration_required");
  expect(f.gateway.requests.filter(r => r.method === "chat.send")).toHaveLength(0);
  expect(f.core.count("queue", f.binding)).toBe(0);
  expect(f.core.logs(1000).join()).toContain("openclaw_secure_dispatch_blocked");
  expect(f.core.logs(1000).join()).toContain("openclaw_error_type_gateway");
});


test("secure mutations respect queue limits and roll back the title and ledger together", async () => {
  const f = await fixture(), c = f.core.conversations(f.binding)[0]!;
  f.pauseDispatch();
  await f.admit({ type: "send_text", channelId: f.channel, conversationId: c.conversationId, clientMessageId: crypto.randomUUID(), text: "private quota fixture" });
  f.core.limits.maxQueue = 1;
  const request = { channelId: f.channel, expectedRevision: c.revision, clientActionId: crypto.randomUUID(), title: "must not commit" };
  expect((await f.send("patch_conversation", { conversationId: c.conversationId, request })).body.code).toBe("queue_overflow");
  expect(f.core.conversation(f.binding, c.conversationId).title).toBe(c.title);
  expect(f.ledger.state({ binding: f.binding, root: f.channel, namespace: "stockRequestId", id: request.clientActionId })).toBeNull();
  expect(f.core.count("queue", f.binding)).toBe(1);
  expect(f.codes).toContain("queue_overflow");
});

test("an incomplete secure transport cannot bypass the queued dispatch guard", async () => {
  const f = await fixture(), c = f.core.conversations(f.binding)[0]!;
  f.pauseDispatch();
  await f.admit({ type: "send_text", channelId: f.channel, conversationId: c.conversationId, clientMessageId: crypto.randomUUID(), text: "private transport fixture" });
  Object.assign(f.transport, { dispatchSecure: undefined });
  await expect(f.engines.dispatchQueued(f.app, f.binding, f.core.firstQueued(f.binding)!)).rejects.toThrow("secure_integration_required");
  expect(f.gateway.requests.filter(r => r.method === "chat.send")).toHaveLength(0);
  expect(f.core.logs(1000).join()).toContain("openclaw_secure_dispatch_blocked");
  expect(f.core.logs(1000).join()).toContain("openclaw_error_type_gateway");
});

test("encrypted approval refusal reaches the app and identical replay stays refused", async () => {
  const f = await fixture(), conversationId = f.core.conversations(f.binding)[0]!.conversationId;
  f.gateway.rejections.set("exec.approval.resolve", { code: "FORBIDDEN", retryable: false });
  f.gateway.event("exec.approval.requested", { id: "refused-exec", request: { sessionKey: "agent:main:main", command: "private refusal fixture", allowedDecisions: ["allow-once", "deny"] }, expiresAtMs: Date.now() + 60000 });
  await until(() => f.events().some(e => e.metadata.contentKind === "prompt"));
  const prompt = f.opened().find(m => m.operation === "event" && m.body.metadata.contentKind === "prompt").body;
  const answer = { type: "answer_prompt", channelId: f.channel, conversationId, answerId: crypto.randomUUID(), promptMessageId: prompt.messageId, promptId: prompt.metadata.prompt.promptId, optionId: "once", promptVersion: prompt.metadata.prompt.promptVersion };
  const refused = await f.send("actions", answer);
  expect(refused.operation).toBe("error");
  expect(refused.body.code).toBe("openclaw_rpc_rejected");
  expect((await f.send("actions", answer)).body.code).toBe("openclaw_rpc_rejected");
  expect(f.gateway.requests.filter(r => r.method === "exec.approval.resolve")).toHaveLength(1);
  expect(f.core.logs(100).join()).toContain("openclaw_approval_resolve_failed");
  expect(f.core.logs(100).join()).toContain("openclaw_rpc_forbidden");
});

test("a card the Gateway fails keeps one E2E prompt version and body, and its denial reaches the phone as a row", async () => {
  const f = await fixture(), conversationId = f.core.conversations(f.binding)[0]!.conversationId;
  f.gateway.event("exec.approval.requested", { id: "failed-exec", request: { sessionKey: "agent:main:main", command: "echo private-failed", toolCallId: "call-failed", allowedDecisions: ["allow-once", "deny"] }, expiresAtMs: Date.now() + 60000 });
  await until(() => f.events().some(e => e.metadata.contentKind === "prompt"));
  const prompt = f.opened().find(m => m.operation === "event" && m.body.metadata.contentKind === "prompt").body;
  const reason = "Exec denied (gateway id=failed-exec, approval-request-failed): approval request failed";
  f.gateway.history.set("agent:main:main", [{ role: "toolResult", toolName: "exec", toolCallId: "call-failed", isError: true, content: [{ type: "text", text: reason }] }]);
  f.gateway.event("session.message", { sessionKey: "agent:main:main" });
  await until(() => f.events().filter(e => e.messageId === prompt.messageId).length >= 2);
  const answer = { type: "answer_prompt", channelId: f.channel, conversationId, answerId: crypto.randomUUID(), promptMessageId: prompt.messageId, promptId: prompt.metadata.prompt.promptId, optionId: "once", promptVersion: prompt.metadata.prompt.promptVersion };
  // The phone's first version is still current, so a tap passes the version
  // check (it used to fail with prompt_outdated) and is refused as closed.
  expect((await f.send("actions", answer)).body.code).toBe("prompt_not_open");
  const shown = f.opened().filter(m => m.operation === "event" && m.body.messageId === prompt.messageId).map(m => m.body);
  expect(shown.length).toBeGreaterThanOrEqual(2);
  expect(shown.map(e => [e.content, e.metadata.prompt.body, e.metadata.prompt.promptVersion])).toEqual(shown.map(() => ["echo private-failed", "echo private-failed", prompt.metadata.prompt.promptVersion]));
  expect(shown.at(-1).metadata.prompt.state).toBe("response_window_closed");
  const rows = f.opened().filter(m => m.operation === "event" && m.body.content === reason).map(m => m.body);
  expect(rows.map(e => [e.type, e.direction, e.metadata])).toEqual([["message_created", "hermes_to_app", { version: 2, contentKind: "text", textFormat: "plain" }]]);
  expect(f.gateway.requests.filter(r => r.method === "exec.approval.resolve")).toHaveLength(0);
  expect(f.core.logs(1000).join()).not.toContain("private-failed");
});

test("lost encrypted approval RPC remains unknown and cannot send again", async () => {
  const f = await fixture(), conversationId = f.core.conversations(f.binding)[0]!.conversationId;
  f.gateway.ignored.add("exec.approval.resolve");
  f.gateway.event("exec.approval.requested", { id: "lost-exec", request: { sessionKey: "agent:main:main", command: "private unknown fixture", allowedDecisions: ["allow-once", "deny"] }, expiresAtMs: Date.now() + 60000 });
  await until(() => f.events().some(e => e.metadata.contentKind === "prompt"));
  const prompt = f.opened().find(m => m.operation === "event" && m.body.metadata.contentKind === "prompt").body;
  const answer = { type: "answer_prompt", channelId: f.channel, conversationId, answerId: crypto.randomUUID(), promptMessageId: prompt.messageId, promptId: prompt.metadata.prompt.promptId, optionId: "once", promptVersion: prompt.metadata.prompt.promptVersion };
  const work = f.send("actions", answer);
  await until(() => f.gateway.requests.some(r => r.method === "exec.approval.resolve"));
  await f.gateway.drop();
  const result = await work;
  expect(result.operation).toBe("error");
  expect(result.body.code).toBe("openclaw_action_unknown");
  expect((await f.send("actions", answer)).body.code).toBe("openclaw_action_unknown");
  expect(f.gateway.requests.filter(r => r.method === "exec.approval.resolve")).toHaveLength(1);
  expect(f.core.logs(100).join()).toContain("openclaw_approval_resolve_unknown");
});

for (const permanent of [false, true]) test(`encrypted PDF placement refusal preserves bytes and reports the Gateway outcome permanent=${permanent}`, async () => {
  const f = await fixture(), conversationId = f.core.conversations(f.binding)[0]!.conversationId;
  const bytes = Buffer.from("%PDF-1.4\nprivate-pdf-canary\n%%EOF"), clientMessageId = crypto.randomUUID(), mediaActionId = hex(random(16));
  const media = f.transport.services.media!, prepared = media.prepare(bytes, "fixture.pdf", "application/pdf"), manifest = prepared.manifest;
  const intent = { accountGeneration: f.scope.deviceGeneration, gatewayGeneration: f.scope.deviceGeneration, deviceId: f.scope.deviceId, deviceGeneration: f.scope.deviceGeneration, channelId: f.channel, conversationId, clientMessageId, direction: "app_to_hermes", mediaKind: "document", mime: manifest.mime, filename: manifest.filename, size: bytes.length, declaredSha256: manifest.sha256 };
  expect((await f.send("media_intent", { mediaActionId, intent, manifest })).operation).toBe("media_result");
  expect((await f.send("media_status", { mediaActionId })).body.state).toBe("ready");
  const refusal = { code: "INVALID_REQUEST", retryable: false, message: "Error: Session fixture-id placement authority changed" };
  (permanent ? f.gateway.rejections : f.gateway.rejectionsOnce).set("chat.send", refusal);
  const action = { type: "send_media", channelId: f.channel, conversationId, clientMessageId, mediaActionId, mediaId: manifest.file_id, mediaKind: "document", caption: "" };
  const response = await f.send("actions", action);
  expect(response.operation).toBe(permanent ? "error" : "actions_result");
  if (permanent) expect(response.body.code).toBe("openclaw_placement_changed");
  const sends = f.gateway.requests.filter(r => r.method === "chat.send");
  expect(sends).toHaveLength(2);
  expect(sends[1]!.params).toEqual(sends[0]!.params);
  expect(sends[0]!.params.attachments[0].content).toBe(bytes.toString("base64"));
  expect(f.events().filter(e => e.direction === "app_to_hermes")).toHaveLength(permanent ? 0 : 1);
  expect((await f.send("actions", action)).body).toEqual(response.body);
  expect(f.gateway.requests.filter(r => r.method === "chat.send")).toHaveLength(2);
  expect(f.core.logs(1000).join()).toContain(permanent ? "openclaw_send_placement_failed" : "openclaw_send_placement_retry");
  expect(f.core.logs(1000).join()).not.toContain("private-pdf-canary");
});

test("a queued new chat cannot invalidate an approval or block its one answer", async () => {
  const f = await fixture(), conversationId = f.core.conversations(f.binding)[0]!.conversationId;
  f.gateway.chat("agent:main:main", "waiting", "status", 1);
  f.gateway.event("exec.approval.requested", { id: "metadata-wait", request: { sessionKey: "agent:main:main", command: "private-command", allowedDecisions: ["allow-once", "deny"] }, expiresAtMs: Date.now() + 60000 });
  await until(() => f.opened().some(m => m.operation === "event" && m.body.metadata.contentKind === "prompt"));
  const prompt = f.opened().find(m => m.operation === "event" && m.body.metadata.contentKind === "prompt").body;
  const action = { type: "send_text", channelId: f.channel, conversationId: crypto.randomUUID(), clientMessageId: crypto.randomUUID(), text: "queued new chat" };
  expect((await f.send("actions", action)).body.code).toBe("openclaw_action_unknown");
  expect(f.gateway.requests.filter(r => r.method === "sessions.create")).toHaveLength(0);
  expect(f.core.count("queue", f.binding)).toBe(1);
  expect((await f.send("actions", { type: "answer_prompt", channelId: f.channel, conversationId, answerId: crypto.randomUUID(), promptMessageId: prompt.messageId, promptId: prompt.metadata.prompt.promptId, promptVersion: prompt.metadata.prompt.promptVersion, optionId: "once" })).operation).toBe("actions_result");
  expect(f.gateway.requests.filter(r => r.method === "sessions.create")).toHaveLength(0);
  f.gateway.chat("agent:main:main", "waiting", "final", 2, { message: { content: "DONE" } });
  await until(() => f.events().some(e => e.content === "DONE"));
  f.dispatch(); await f.drain();
  expect((await f.send("actions", action)).operation).toBe("actions_result");
  expect(f.gateway.requests.filter(r => r.method === "exec.approval.resolve")).toHaveLength(1);
  expect(f.gateway.requests.filter(r => r.method === "sessions.create")).toHaveLength(1);
  expect(f.gateway.requests.filter(r => r.method === "chat.send")).toHaveLength(1);
  expect(f.core.logs(1000).join()).toContain("openclaw_metadata_deferred");
});

test("offline admission retains its unsent ledger item and reconnect dispatches once", async () => {
  const f = await fixture(), conversationId = f.core.conversations(f.binding)[0]!.conversationId;
  f.gateway.paired = false; await f.gateway.drop();
  await until(() => f.engines.state(f.binding) === "pairing_pending");
  const action = { type: "send_text", channelId: f.channel, conversationId, clientMessageId: crypto.randomUUID(), text: "private-reconnect-canary" };
  const result = await f.send("actions", action);
  expect(f.core.count("queue", f.binding)).toBe(1);
  expect(result.body.code).toBe("openclaw_action_unknown");
  expect(f.ledger.state({ binding: f.binding, root: f.channel, namespace: "clientMessageId", id: action.clientMessageId })).toBe("accepted");
  expect(f.gateway.requests.filter(r => r.method === "chat.send")).toHaveLength(0);
  f.gateway.paired = true;
  await until(() => f.engines.state(f.binding) === "connected");
  f.dispatch(); await f.drain();
  expect(f.core.count("queue", f.binding)).toBe(0);
  expect((await f.send("actions", action)).operation).toBe("actions_result");
  expect(f.gateway.requests.filter(r => r.method === "chat.send")).toHaveLength(1);
  expect(f.events().filter(e => e.messageId === action.clientMessageId)).toHaveLength(1);
  expect(f.core.logs(1000).join()).toContain("openclaw_secure_dispatch_deferred");
  expect(f.core.logs(1000).join()).not.toContain("private-reconnect-canary");
});


test("multiple unsent secure work items retain distinct sequences and dispatch each identity once", async () => {
  const f = await fixture(), conversationId = f.core.conversations(f.binding)[0]!.conversationId;
  f.pauseDispatch();
  const actions = [0, 1, 2].map(i => ({ type: "send_text", channelId: f.channel, conversationId, clientMessageId: crypto.randomUUID(), text: `pending ${i}` }));
  f.app.hooks.afterCommit = async () => { throw Error("test_commit_interrupted"); };
  try {
    for (let i = 0; i < actions.length; i++) {
      await f.send("actions", actions[i]);
      expect(f.core.count("queue", f.binding)).toBe(i + 1);
    }
    const queued = f.core.db.query<{ sequence: number; frame: string }, [string]>("SELECT sequence,frame FROM queue WHERE binding_id=? ORDER BY sequence").all(f.binding);
    expect(new Set(queued.map(row => row.sequence)).size).toBe(3);
    expect(queued.map(row => JSON.parse(row.frame).action.clientMessageId)).toEqual(actions.map(a => a.clientMessageId));
    for (const action of actions) await f.send("actions", action);
  } finally { delete f.app.hooks.afterCommit; }
  expect(f.core.count("queue", f.binding)).toBe(3);
  f.resumeDispatch(); await f.drain();
  expect(f.core.count("queue", f.binding)).toBe(0);
  expect(f.gateway.requests.filter(r => r.method === "chat.send").map(r => r.params.idempotencyKey)).toEqual(actions.map(a => a.clientMessageId));
  for (const action of actions) expect((await f.send("actions", action)).operation).toBe("actions_result");
  expect(f.gateway.requests.filter(r => r.method === "chat.send")).toHaveLength(3);
});

function receipt(f: Awaited<ReturnType<typeof fixture>>, event: DurableEvent) {
  return f.core.receipt(f.binding, "openclaw_event", event.eventId, event.eventId);
}
function answers(f: Awaited<ReturnType<typeof fixture>>) {
  return f.store.outgoing(f.binding, f.self.device.id).filter(e => e.header.notify_class === "answer");
}
function remember(f: Awaited<ReturnType<typeof fixture>>, event: DurableEvent) {
  f.core.saveReceipt(f.binding, "openclaw_event", event.eventId, event.eventId, { sequence: event.sequence }, 200);
}

test.each(["before commit", "after commit", "before enqueue", "after enqueue"] as const)(
  "OpenClaw final recovers %s with one event and one relay wake", async boundary => {
    const f = await fixture(), path = journalPath(f), first = drive(f.engines, f.binding);
    await first.ready();
    await first.chat("crash", "delta", 1, "draft");
    const draft = journal(path).deliveries[0]!.event;
    let cut = false, committingFinal = false;
    const add = f.core.addEvent.bind(f.core), tx = f.core.transaction.bind(f.core), publish = f.transport.publish.bind(f.transport);
    let atCut!: Journal;
    const hooks = [
      spyOn(f.core, "addEvent").mockImplementation((event, delivery) => {
        add(event, delivery);
        if (event.content !== "draft final") return;
        committingFinal = true;
        if (boundary === "before commit") {
          atCut = journal(path); cut = true; throw Error("fixture_before_commit");
        }
      }),
      spyOn(f.core, "transaction").mockImplementation(work => {
        const value = tx(work);
        if (!cut && committingFinal && boundary === "after commit") {
          atCut = journal(path); cut = true; throw Error("fixture_after_commit");
        }
        return value;
      }),
      spyOn(f.transport, "publish").mockImplementation(delivery => {
        if (delivery.notify_class !== "final" || boundary === "before commit" || boundary === "after commit") return publish(delivery);
        if (boundary === "after enqueue") publish(delivery);
        atCut = journal(path); cut = true; throw Error("fixture_transport_cut");
      }),
    ];
    try { await first.chat("crash", "final", 2, " final"); }
    finally { for (const hook of hooks) hook.mockRestore(); }
    expect(cut).toBe(true);
    const publicationCut = boundary === "before enqueue" || boundary === "after enqueue";
    const code = publicationCut ? "transport_publish_failed" : "openclaw_delivery_failed";
    expect(f.core.logs(100).join()).toContain(code);
    const final = atCut.deliveries.at(-1)!.event;
    expect(final).toMatchObject({ content: "draft final", messageId: draft.messageId });
    expect(Object.values(atCut.runs).some(run => run.terminal)).toBe(true);
    expect(receipt(f, final) != null).toBe(boundary !== "before commit");
    expect(f.store.get(f.binding, "published", final.eventId) != null).toBe(boundary === "after enqueue");

    await f.engines.close();
    const restarted = restart(f);
    restarted.sync();
    await drive(restarted, f.binding).ready();
    replay(f); replay(f);
    expect(f.events().filter(e => e.eventId === final.eventId)).toHaveLength(1);
    expect(f.core.count("receipts", f.binding)).toBe(2);
    expect(answers(f)).toHaveLength(1);
    await assertRelayWakes(f, answers(f));

    expect(atCut.importedThrough).toBeUndefined();
    expect(atCut.deliveries.map(d => [d.event.sequence, d.event.eventId])).toEqual([[1, draft.eventId], [2, final.eventId]]);
    const disk = journal(path);
    expect(disk.importedThrough).toBe(2);
    expect(disk.journalOffsets).toEqual([[1, 1]]);
    expect(disk.deliveries.map(d => [d.event.sequence, d.event.eventId])).toEqual([[1, final.eventId]]);
  },
);

test("compaction stops at a failed delivery despite a later receipt and tombstone", async () => {
  const f = await fixture(), path = journalPath(f), first = drive(f.engines, f.binding);
  await first.ready();
  const stalled = spyOn(f.core, "admission").mockImplementation(() => { throw Error("fixture_stall"); });
  try {
    await first.chat("a", "delta", 1, "A");
    await first.chat("a", "delta", 2, "B");
    await first.chat("b", "final", 1, "gap");
    await first.chat("c", "final", 1, "receipt");
    await first.chat("d", "delta", 1, "tombstone", { sessionKey: "agent:main:deleted" });
    await first.chat("d", "final", 2, " final", { sessionKey: "agent:main:deleted" });
  } finally { stalled.mockRestore(); }
  await f.engines.close();
  const [obsolete, retained, gap, proven, deletedDraft, deleted] = journal(path).deliveries.map(d => d.event);
  remember(f, proven!);
  f.core.putConversation({ ...deleted!.conversation, lifecycle: "deleted", revision: deleted!.conversation.revision + 1 });
  const restarted = restart(f), add = f.core.addEvent.bind(f.core);
  const fault = spyOn(f.core, "addEvent").mockImplementation((event, delivery) => {
    if (event.eventId === gap!.eventId) throw Error("fixture_import_gap");
    add(event, delivery);
  });
  try { expect(() => restarted.sync()).toThrow("fixture_import_gap"); }
  finally { fault.mockRestore(); }
  const adapter = drive(restarted, f.binding).adapter;
  const stopped = journal(path);
  restarted.sync();
  expect(receipt(f, deleted!)).toBeNull();
  expect(f.events().some(event => event.eventId === deleted!.eventId)).toBe(false);
  expect(stopped.importedThrough).toBe(2);
  expect(stopped.deliveries.map(d => d.event.eventId)).toEqual([retained, gap, proven, deletedDraft, deleted].map(e => e!.eventId));
  expect(stopped.deliveries.slice(1).map(d => d.event.content)).toEqual(["gap", "receipt", "tombstone", "tombstone final"]);
  expect(journal(path).importedThrough).toBe(6);
  expect(adapter.events().map(e => [e.sequence, e.eventId])).toEqual([retained, gap, proven, deleted].map(e => [e!.sequence, e!.eventId]));
  const latest = (adapter as unknown as { latestMessages: Map<string, DurableEvent> }).latestMessages;
  expect([...latest.values()].find(e => e.messageId === obsolete!.messageId)?.eventId).toBe(retained!.eventId);
});

test("a final whose rename failed remains importable by sync with its original ID", async () => {
  const f = await fixture(), path = journalPath(f), first = drive(f.engines, f.binding);
  await first.ready();
  await first.chat("held", "delta", 1, "draft");
  const prior = journal(path).deliveries.at(-1)!.event, rename = fs.renameSync;
  let pending!: DurableEvent;
  const hook = spyOn(fs, "renameSync").mockImplementation((from, to) => {
    if (to === path && !pending) {
      pending = journal(String(from)).deliveries.at(-1)!.event;
      throw Error("fixture_append_before_rename");
    }
    rename(from, to);
  });
  try { await first.chat("held", "final", 2, " final"); }
  finally { hook.mockRestore(); }
  expect(f.core.logs(100).join()).toContain("openclaw_recovery_failed");
  expect(pending.content).toBe("draft final");
  expect(journal(path).deliveries.at(-1)!.event.eventId).toBe(prior.eventId);
  expect(receipt(f, pending)).toBeNull();
  expect(answers(f)).toHaveLength(0);
  const latest = (first.adapter as unknown as { latestMessages: Map<string, DurableEvent> }).latestMessages;
  expect([...latest.values()].find(e => e.messageId === pending.messageId)?.eventId).toBe(prior.eventId);
  f.engines.sync(); f.engines.sync();
  expect(receipt(f, pending)).not.toBeNull();
  expect(answers(f)).toHaveLength(1);
  await assertRelayWakes(f, answers(f));
  expect(journal(path).deliveries.at(-1)!.event.eventId).toBe(pending.eventId);
  expect(fs.readdirSync(join(path, "..")).filter(name => name.endsWith(".tmp"))).toEqual([]);
});

test.each([
  ["directory sync", "visible"],
  ["directory sync", "rolled back"],
  ["directory sync and replacement", "visible"],
  ["directory sync and replacement", "rolled back"],
] as const)("finals survive a %s fault and a %s journal on restart", async (fault, recovery) => {
  const f = await fixture(), path = journalPath(f), first = drive(f.engines, f.binding);
  await first.ready();
  const combined = fault === "directory sync and replacement";
  const runs = combined ? ["first", "second"] : ["first"];
  for (const run of runs) await first.chat(run, "delta", 1, run);
  const durableJournal = readFileSync(path, "utf8");
  const rename = fs.renameSync, sync = fs.fsyncSync, open = fs.openSync;
  let directoryFault = false, replacementFault = false, replacementAttempts = 0;
  const finals: DurableEvent[] = [];
  const hooks = [
    spyOn(fs, "renameSync").mockImplementation((from, to) => {
      rename(from, to);
      if (to === path && !finals.length) {
        finals.push(journal(path).deliveries.at(-1)!.event);
        directoryFault = true;
      }
    }),
    spyOn(fs, "fsyncSync").mockImplementation(fd => {
      if (directoryFault && fs.fstatSync(fd).isDirectory()) throw Error("fixture_directory_sync");
      sync(fd);
    }),
    spyOn(fs, "openSync").mockImplementation((file, flags, mode) => {
      if (replacementFault && typeof file === "string" && file.startsWith(path + ".") && flags === "wx") {
        replacementAttempts++;
        throw Error("fixture_temp_allocation");
      }
      return open(file, flags, mode);
    }),
  ];
  const checkFinals = () => {
    for (const final of finals) {
      const rows = f.events().filter(e => e.eventId === final.eventId);
      expect(rows).toHaveLength(1);
      expect(rows[0]).toMatchObject({ content: final.content, messageId: final.messageId });
      expect(receipt(f, final)?.value).toEqual({ sequence: rows[0].sequence });
      expect(f.core.message(f.binding, final.messageId, final.conversationId).eventId).toBe(final.eventId);
    }
    expect(answers(f)).toHaveLength(runs.length);
  };
  try {
    await first.chat("first", "final", 2, " final");
    const visibleJournal = readFileSync(path, "utf8");
    expect(finals[0]?.content).toBe("first final");
    if (combined) {
      replacementFault = true;
      await first.chat("second", "final", 2, " final");
    }
    expect(f.core.logs(100).join()).toContain("openclaw_recovery_failed");
    expect(receipt(f, finals[0]!)).toBeNull();
    expect(answers(f)).toHaveLength(0);
    expect(() => f.engines.sync()).not.toThrow();
    if (combined) {
      expect(replacementAttempts).toBeGreaterThan(1);
      const second = f.events().find(event => event.content === "second final")!;
      expect(second).toBeDefined();
      finals.push(second);
    }
    expect(f.core.logs(100).join()).toContain("openclaw_delivery_failed");
    checkFinals();
    expect(readFileSync(path, "utf8")).toBe(visibleJournal);

    if (!combined && recovery === "visible") {
      directoryFault = false;
      f.engines.sync();
      expect(journal(path).importedThrough).toBe(2);
      checkFinals();
      directoryFault = true;
    }
    await f.engines.close();
    const restarted = restart(f);
    // A fresh adapter still checks the visible file's directory before import.
    expect(() => restarted.sync()).toThrow("fixture_directory_sync");
    checkFinals();
    directoryFault = replacementFault = false;
    if (recovery === "rolled back") writeFileSync(path, durableJournal);
    // A staged final, or one whose rename rolled back, can be regenerated
    // from full history under a fresh journal ID.
    f.gateway.history.set("agent:main:main", finals.map((final, i) => ({
      role: "assistant", content: final.content, __openclaw: { id: "replayed-" + runs[i], runId: runs[i] },
    })));
    restarted.sync();
    const driver = drive(restarted, f.binding);
    await driver.ready();
    restarted.sync();
    replay(f);
    checkFinals();
    expect(f.events().filter(e => runs.some(run => e.content === run + " final"))).toHaveLength(runs.length);
    for (const final of finals) {
      const recovered = journal(path).deliveries.find(d => d.event.content === final.content)!.event;
      expect(recovered.eventId === final.eventId).toBe(recovery === "visible" && final === finals[0]);
      expect(receipt(f, recovered)?.value).toEqual(receipt(f, final)?.value);
    }
    await assertRelayWakes(f, answers(f));
  } finally { for (const hook of hooks) hook.mockRestore(); }
});

test.each([
  ["different text", "ABCD", true],
  ["no queued envelope", "ABD", false],
] as const)("a regenerated final with %s gets an answer wake", async (_, recoveredText, queued) => {
  const f = await fixture(), path = journalPath(f), first = drive(f.engines, f.binding);
  await first.ready();
  await first.chat("regenerated", "delta", 1, "AB");
  const rename = fs.renameSync;
  const journalFault = spyOn(fs, "renameSync").mockImplementation((from, to) => {
    if (to === path) throw Error("fixture_final_rename");
    rename(from, to);
  });
  const publish = f.transport.publish.bind(f.transport);
  const offer = spyOn(f.transport, "publish").mockImplementation(delivery => {
    if (!queued && delivery.notify_class === "final") throw Error("fixture_transport_offer");
    publish(delivery);
  });
  try {
    await first.chat("regenerated", "final", 2, "D");
    f.engines.sync();
    await f.engines.close();
  } finally { offer.mockRestore(); journalFault.mockRestore(); }
  expect(journal(path).deliveries.at(-1)!.event.content).toBe("AB");
  const original = f.events().at(-1) as DurableEvent;
  expect(original.content).toBe("ABD");
  expect(receipt(f, original)).not.toBeNull();
  expect(answers(f)).toHaveLength(queued ? 1 : 0);

  f.gateway.history.set("agent:main:main", [{
    role: "assistant", content: recoveredText, __openclaw: { id: "recovered", runId: "regenerated" },
  }]);
  const restarted = restart(f);
  restarted.sync();
  await drive(restarted, f.binding).ready();
  const recovered = journal(path).deliveries.at(-1)!.event;
  expect(recovered.messageId).toBe(original.messageId);
  expect(recovered.eventId).not.toBe(original.eventId);
  expect(recovered.metadata).toEqual(original.metadata);
  expect(receipt(f, recovered)).not.toBeNull();
  expect(answers(f)).toHaveLength(queued ? 2 : 1);
  expect(f.opened().some(payload => payload.operation === "event" && payload.body.eventId === recovered.eventId)).toBe(true);
  await assertRelayWakes(f, answers(f));
});

test("startup offers each final before committing the next despite a failed offer and diagnostic", async () => {
  const f = await fixture(), first = drive(f.engines, f.binding);
  await first.ready();
  const stalled = spyOn(f.core, "admission").mockImplementation(() => { throw Error("fixture_stall"); });
  try {
    await first.chat("offer-a", "final", 1, "final A");
    await first.chat("offer-b", "final", 1, "final B");
  } finally { stalled.mockRestore(); }
  await f.engines.close();
  const [a, b] = journal(journalPath(f)).deliveries.map(delivery => delivery.event);
  expect(receipt(f, a!)).toBeNull();
  expect(receipt(f, b!)).toBeNull();
  f.core.db.exec(`CREATE TEMP TRIGGER fail_offer_log
    BEFORE INSERT ON ops WHEN NEW.code = 'transport_publish_failed'
    BEGIN SELECT RAISE(FAIL, 'private offer diagnostic sentinel'); END`);
  const publish = f.transport.publish.bind(f.transport);
  const offers: string[] = [];
  let bCommittedAtFirstOffer: boolean | undefined;
  const offer = spyOn(f.transport, "publish").mockImplementation(delivery => {
    if (delivery.event.eventId === a!.eventId) {
      offers.push("A");
      bCommittedAtFirstOffer ??= receipt(f, b!) !== null;
      throw Error("fixture_transport_offer");
    }
    if (delivery.event.eventId === b!.eventId) offers.push("B");
    publish(delivery);
  });
  const warn = spyOn(console, "warn").mockImplementation(() => {});
  try {
    const running = await startServer({ dataDir: f.dir, devPlaintext: true, listen: { host: "127.0.0.1", port: 0 } }, f.core, { transport: () => f.transport });
    cleanup.push(() => running.stop());
    // The injected diagnostic fault applies to initial sync. The server's
    // independent replay timer can retry A after startup returns.
    f.core.db.exec("DROP TRIGGER fail_offer_log");
    expect(offers).toEqual(["A", "B"]);
    expect(bCommittedAtFirstOffer).toBe(false);
    expect(receipt(f, b!)).not.toBeNull();
    expect(warn.mock.calls.flat()).toContain("transport_publish_failed");
    expect(JSON.stringify(warn.mock.calls)).not.toContain("private offer diagnostic sentinel");
    expect(answers(f)).toHaveLength(1);
    expect(f.opened()).toContainEqual(expect.objectContaining({
      operation: "event", body: expect.objectContaining({ eventId: b!.eventId }),
    }));
    await assertRelayWakes(f, answers(f));
  } finally {
    warn.mockRestore();
    offer.mockRestore();
    f.core.db.exec("DROP TRIGGER IF EXISTS fail_offer_log");
  }
});

test.each([
  ["live", "working"], ["startup", "working"], ["live", "failing"], ["startup", "failing"],
] as const)("a %s checkpoint fault keeps publication and route ACKs with a %s diagnostic writer", async (phase, diagnostic) => {
  const diagnosticFault = diagnostic === "failing";
  const f = await fixture(), path = journalPath(f), first = drive(f.engines, f.binding);
  await first.ready();
  await first.chat("checkpoint", "delta", 1, "draft");
  if (phase === "startup") {
    const stalled = spyOn(f.core, "admission").mockImplementation(() => { throw Error("fixture_stall"); });
    try { await first.chat("checkpoint", "final", 2, " final"); }
    finally { stalled.mockRestore(); }
    await f.engines.close();
  }
  const rename = fs.renameSync;
  let faults = 0;
  const hook = spyOn(fs, "renameSync").mockImplementation((from, to) => {
    if (to === path && journal(String(from)).importedThrough === 2) {
      faults++; throw Error("fixture_checkpoint_failed");
    }
    rename(from, to);
  });
  const engines = phase === "startup" ? restart(f) : f.engines;
  const warn = spyOn(console, "warn").mockImplementation(() => {});
  if (diagnosticFault) f.core.db.exec(`CREATE TEMP TRIGGER fail_checkpoint_log
    BEFORE INSERT ON ops WHEN NEW.code = 'openclaw_compaction_failed'
    BEGIN SELECT RAISE(FAIL, 'private diagnostic sentinel'); END`);
  try {
    if (phase === "startup") expect(() => engines.sync()).not.toThrow();
    else await first.chat("checkpoint", "final", 2, " final");
    const driver = drive(engines, f.binding);
    await driver.ready();
    expect(answers(f)).toHaveLength(1);
    const route = driver.adapter.conversations()[0]!;
    const request = driver.client.request.bind(driver.client);
    let release!: () => void, started!: () => void;
    const holding = new Promise<void>(resolve => { release = resolve; });
    const waiting = new Promise<void>(resolve => { started = resolve; });
    const rpc = spyOn(driver.client, "request").mockImplementation(async (method, params) => {
      if (method === "sessions.patch") { started(); await holding; }
      return request(method, params);
    });
    const rename = driver.adapter.rename(route.conversationId, "saved ACK");
    try {
      await waiting;
      engines.sync();
    } finally { release(); rpc.mockRestore(); }
    expect((await rename).title).toBe("saved ACK");
    engines.sync();
    expect(Object.values(JSON.parse(readFileSync(path, "utf8")).routes)).toContainEqual(expect.objectContaining({
      conversation: expect.objectContaining({ title: "saved ACK" }),
    }));
    if (diagnosticFault) {
      expect(warn).toHaveBeenCalledWith("openclaw_compaction_failed", "openclaw_diagnostic_write_failed", "openclaw_error_type_native");
      expect(JSON.stringify(warn.mock.calls)).not.toContain("private diagnostic sentinel");
    }
    await assertRelayWakes(f, answers(f));
  } finally {
    hook.mockRestore();
    warn.mockRestore();
    if (diagnosticFault) f.core.db.exec("DROP TRIGGER fail_checkpoint_log");
  }
  expect(faults).toBeGreaterThan(0);
  expect(f.core.logs(100).join().includes("openclaw_compaction_failed")).toBe(!diagnosticFault);
  expect(journal(path).importedThrough).toBeUndefined();
  expect(receipt(f, journal(path).deliveries.at(-1)!.event)).not.toBeNull();
  engines.sync();
  expect(journal(path).importedThrough).toBe(2);
  expect(answers(f)).toHaveLength(1);
});

function countJournalWrites(path: string, writes: number[]) {
  const open = fs.openSync, close = fs.closeSync, write = fs.writeFileSync;
  const tempFiles = new Set<number>();
  const hooks = [
    spyOn(fs, "openSync").mockImplementation((file, flags, mode) => {
      const fd = open(file, flags, mode);
      if (typeof file === "string" && file.startsWith(path + ".") && flags === "wx") tempFiles.add(fd);
      return fd;
    }),
    spyOn(fs, "closeSync").mockImplementation(fd => {
      tempFiles.delete(fd);
      close(fd);
    }),
    spyOn(fs, "writeFileSync").mockImplementation((file, value, options) => {
      if (typeof file === "number" && tempFiles.has(file)) {
        writes.push(typeof value === "string" ? Buffer.byteLength(value) : value.byteLength);
      }
      write(file, value, options);
    }),
  ];
  return { mockRestore() { for (const hook of hooks) hook.mockRestore(); } };
}

test.each([false, true])("near-cap startup writes a smaller checkpoint only when pruning is possible (%s)", async prunable => {
  const f = await fixture(), path = journalPath(f), first = drive(f.engines, f.binding);
  await first.ready();
  await first.chat("cap", "delta", 1, "A");
  if (prunable) await first.chat("cap", "delta", 2, "B");
  await f.engines.close();
  const raw = journal(path);
  // Construct a genuine legacy file with all rows already proven by SQLite.
  const firstEvent = f.events()[0] as DurableEvent;
  if (prunable && raw.deliveries.length === 1) {
    raw.deliveries.unshift({ ...raw.deliveries[0]!, event: { ...firstEvent, sequence: 1 } });
    raw.deliveries[1]!.event.sequence = 2;
  }
  delete raw.importedThrough; delete raw.journalOffsets;
  const max = 32 * 1024 * 1024;
  raw.padding = "";
  raw.padding = "x".repeat(max - 1 - Buffer.byteLength(JSON.stringify(raw)));
  const initial = JSON.stringify(raw);
  writeFileSync(path, initial);
  expect(fs.statSync(path).size).toBe(max - 1);
  const writes: number[] = [], hook = countJournalWrites(path, writes), restarted = restart(f);
  try { expect(() => restarted.sync()).not.toThrow(); } finally { hook.mockRestore(); }
  const last = raw.deliveries.at(-1)!;
  const { deliveries: _, ...fields } = raw;
  const expected = prunable ? JSON.stringify({ ...fields, importedThrough: 2, journalOffsets: [[1, 1]], deliveries: [{ ...last, event: { ...last.event, sequence: 1 } }] }) : initial;
  expect(writes).toEqual(prunable ? [Buffer.byteLength(expected)] : []);
  expect(readFileSync(path, "utf8") === expected).toBe(true);
});

test.each(["stalled", "live", "no row"] as const)("measures private replacements for a %s delta", async mode => {
  const f = await fixture(), path = journalPath(f), first = drive(f.engines, f.binding);
  await first.ready();
  await first.chat("writes", "delta", 1, "A");
  const fault = mode === "stalled" ? spyOn(f.core, "admission").mockImplementation(() => { throw Error("fixture_stall"); }) : undefined;
  const writes: number[] = [], hook = countJournalWrites(path, writes);
  try { await first.chat("writes", "delta", 2, mode === "no row" ? "" : "B", { replace: mode === "no row" }); }
  finally { hook.mockRestore(); fault?.mockRestore(); }
  const disk = fs.statSync(path).size;
  console.log(`journal writes ${mode} count=${writes.length} bytes=${writes.join(",")} disk=${disk}`);
  expect(writes.at(-1)).toBe(disk);
  if (mode === "live") {
    expect(writes).toHaveLength(2);
    expect(writes[0]!).toBeGreaterThan(writes[1]!);
  } else expect(writes).toEqual([disk]);
});

test("a standalone final fills the private file exactly and reaches transport", async () => {
  const f = await fixture(), path = journalPath(f), first = drive(f.engines, f.binding);
  await first.ready();
  await first.chat("cap-final", "delta", 1, "A");
  await first.chat("cap-final", "delta", 2, "B");
  const initial = journal(path);
  const rename = fs.renameSync;
  let appendBytes = 0;
  const cut = spyOn(fs, "renameSync").mockImplementation((from, to) => {
    if (to === path && !appendBytes) {
      appendBytes = fs.statSync(from).size;
      throw Error("fixture_measure_final");
    }
    rename(from, to);
  });
  try { await first.chat("cap-final", "final", 3, "C"); }
  finally { cut.mockRestore(); }
  expect(appendBytes).toBeGreaterThan(0);
  await f.engines.close();
  const max = 32 * 1024 * 1024;
  initial.padding = "x".repeat(max - appendBytes - Buffer.byteLength(',"padding":""'));
  writeFileSync(path, JSON.stringify(initial));
  const restarted = restart(f);
  restarted.sync();
  const driver = drive(restarted, f.binding);
  await driver.ready();
  const writes: number[] = [], hook = countJournalWrites(path, writes);
  try { await driver.chat("cap-final", "final", 3, "C"); }
  finally { hook.mockRestore(); }
  expect(writes[0]).toBe(max);
  expect(writes.slice(1).every(bytes => bytes <= max)).toBe(true);
  expect(journal(path).deliveries.at(-1)?.event.content).toBe("ABC");
  expect(answers(f)).toHaveLength(1);
  expect(journal(path).importedThrough).toBe(3);
});

test("downgrade appends after the dense cursor and re-upgrade keeps IDs and silent classification", async () => {
  const f = await fixture(), path = journalPath(f), first = drive(f.engines, f.binding);
  await first.ready();
  await first.chat("silent", "delta", 1, "silent");
  const silent = journal(path).deliveries.at(-1)!.event;
  await first.chat("rollback", "delta", 1, "draft");
  await first.chat("rollback", "final", 2, " answer");
  const final = journal(path).deliveries.at(-1)!.event;
  await f.engines.close();
  const diskBefore = journal(path);
  let legacyCommitted!: DurableEvent, legacyPending!: DurableEvent;
  const pinned = process.env.OPENCLAW_TEST_PINNED_0313;
  if (pinned) {
    // The standalone compatibility run loads the unmodified pinned reader,
    // adapter and importer. Normal CI also exercises the on-disk wire format.
    const pinnedPath = "../../../build/openclaw-pinned-0.3.13/connector/src/core/engines";
    const { OpenClawBindings: Legacy } = await import(pinnedPath) as typeof import("../../src/core/engines");
    const legacy = new Legacy(f.core, f.media, f.transport);
    cleanup.push(() => legacy.close());
    legacy.sync();
    const old = drive(legacy, f.binding);
    await old.ready();
    await old.chat("old-committed", "final", 1, "old committed");
    legacyCommitted = old.adapter.events().at(-1)!;
    const stall = spyOn(f.core, "admission").mockImplementation(() => { throw Error("fixture_stall"); });
    try { await old.chat("old-pending", "final", 1, "old pending"); }
    finally { stall.mockRestore(); }
    legacyPending = old.adapter.events().at(-1)!;
    await legacy.close();
  } else {
    // Model only the old writer's positional allocation and receipt boundary.
    const append = (content: string) => {
      const last = diskBefore.deliveries.at(-1)!;
      const event = { ...last.event, eventId: crypto.randomUUID(), messageId: crypto.randomUUID(),
        type: "message_created" as const, sequence: diskBefore.deliveries.length + 1, content };
      diskBefore.deliveries.push({ ...last, event });
      return event;
    };
    legacyCommitted = append("old committed");
    const imported = f.core.transaction(() => {
      const event = { ...legacyCommitted, sequence: f.core.next(f.binding, "feed") };
      const row = { ...diskBefore.deliveries.at(-1)!, event };
      f.core.addEvent(event, row); remember(f, event);
      return row;
    });
    f.transport.publish(imported);
    legacyPending = append("old pending");
    writeFileSync(path, JSON.stringify(diskBefore));
  }
  expect(receipt(f, legacyCommitted)).not.toBeNull();
  expect(receipt(f, legacyPending)).toBeNull();
  const restarted = restart(f);
  restarted.sync();
  const driver = drive(restarted, f.binding);
  await driver.ready();
  replay(f); replay(f);
  for (const event of [silent, final, legacyCommitted, legacyPending]) {
    expect(f.events().filter(row => row.eventId === event.eventId)).toHaveLength(1);
  }
  expect(answers(f)).toHaveLength(3);
  expect(legacyCommitted.sequence).toBe(3);
  expect(legacyPending.sequence).toBe(4);
  expect(driver.adapter.deliveries().map(d => [d.event.eventId, d.event.sequence, d.notify_class])).toEqual([
    [silent.eventId, 1, "silent"], [final.eventId, 3, "final"],
    [legacyCommitted.eventId, 4, "final"], [legacyPending.eventId, 5, "final"],
  ]);
  expect(journal(path).journalOffsets).toEqual([[2, 1]]);
  expect(journal(path)).not.toHaveProperty("nextSequence");
  await assertRelayWakes(f, answers(f));
});

test("a live final still reaches SQLite if the private journal cannot be replaced", async () => {
  const f = await fixture(), path = journalPath(f), first = drive(f.engines, f.binding);
  await first.ready();
  await first.chat("unwritable", "delta", 1, "draft");
  const initial = readFileSync(path, "utf8");
  const rename = fs.renameSync;
  let final!: DurableEvent;
  const hook = spyOn(fs, "renameSync").mockImplementation((from, to) => {
    if (to === path) {
      final = journal(String(from)).deliveries.at(-1)!.event;
      throw Error("fixture_journal_unwritable");
    }
    rename(from, to);
  });
  try {
    await first.chat("unwritable", "final", 2, " final");
    expect(f.core.logs(100).join()).toContain("openclaw_recovery_failed");
    expect(() => f.engines.sync()).not.toThrow();
    expect(receipt(f, final)).not.toBeNull();
    expect(answers(f)).toHaveLength(1);
    expect(readFileSync(path, "utf8")).toBe(initial);
  } finally { hook.mockRestore(); }
  f.engines.sync();
  replay(f);
  expect(answers(f)).toHaveLength(1);
});

const longFinalText = "  opening\r\n" + "𝄞".repeat(4_999) + "\t\r\n" + "é".repeat(3_000) + "\n  ";

test("a plain long OpenClaw final preserves every source character with one wake", async () => {
  const f = await fixture(), driver = drive(f.engines, f.binding);
  await driver.ready();
  await driver.chat("plain-long", "final", 1, longFinalText);
  const rows = f.events() as DurableEvent[];
  expect(rows.map(event => event.content).join("")).toBe(longFinalText);
  expect(rows.length).toBeGreaterThan(1);
  expect(rows.map(event => event.messageId)).toEqual(rows.map((_, i) => i ? `${rows[0]!.messageId}:${i + 1}` : rows[0]!.messageId));
  expect(rows.every(event => event.type === "message_created" && receipt(f, event)?.status === 200)).toBe(true);
  expect(journal(journalPath(f)).deliveries).toHaveLength(0);
  expect(driver.adapter.updateBusy()).toBe(false);
  expect(answers(f)).toHaveLength(1);
  await assertRelayWakes(f, answers(f));
});

test("an over-quota OpenClaw final preserves the draft, settles, and leaves room for independent work", async () => {
  const f = await fixture({ maxEvents: 3 }), driver = drive(f.engines, f.binding);
  await driver.ready();
  await driver.chat("overflow-long", "delta", 1, "the visible draft");
  const baseline = f.events();
  f.gateway.history.set("agent:main:main", [{
    role: "assistant", content: "x".repeat(25_000), __openclaw: { id: "over-quota-row", runId: "overflow-long" },
  }]);
  f.gateway.deltaCursors.set("agent:main:main", "after-quota-refusal");
  await driver.adapter.refresh();
  const refused = f.events(), busyAfterRefusal = driver.adapter.updateBusy();
  const afterRefusal = journal(journalPath(f));
  await driver.chat("independent", "final", 1, "A later answer", { sessionKey: "agent:main:independent" });
  f.gateway.event("exec.approval.requested", {
    id: "independent-approval", request: { sessionKey: "agent:main:independent", command: "echo later", allowedDecisions: ["allow-once", "deny"] },
    expiresAtMs: Date.now() + 60_000,
  });
  await until(() => f.events().some(event => event.metadata.contentKind === "prompt"));
  expect(refused).toEqual(baseline);
  expect(busyAfterRefusal).toBe(false);
  expect(Object.values(afterRefusal.runs).every(run => run.terminal)).toBe(true);
  expect(afterRefusal.deliveries).toHaveLength(1);
  const routes = JSON.parse(readFileSync(journalPath(f), "utf8")).routes as Record<string, { historyCursor?: string }>;
  expect(Object.values(routes).some(route => route.historyCursor === "after-quota-refusal")).toBe(true);
  expect(f.events().slice(0, 2).map(event => event.content)).toEqual(["the visible draft", "A later answer"]);
  expect(f.events()[1]!.conversationId).not.toBe(f.events()[0]!.conversationId);
  expect(f.events()[2]!.conversationId).toBe(f.events()[1]!.conversationId);
  expect(f.core.logs(100).join()).toContain("storage_overflow");
  expect(answers(f)).toHaveLength(1);
});

test.each(["live", "history"] as const)("earlier journal overflow leaves a long OpenClaw final recoverable from %s", async source => {
  const f = await fixture({ maxEvents: 3 }), driver = drive(f.engines, f.binding);
  const session = "agent:main:main", runId = "pending-long-final";
  const path = journalPath(f);
  await driver.ready();
  const conversationId = f.core.conversations(f.binding)[0]!.conversationId;
  const readState = () => {
    const saved: {
      runs: Record<string, { runId: string; terminal: boolean }>;
      routes: Record<string, { conversation: { conversationId: string }; historyCursor?: string }>;
      skippedMessages?: Record<string, boolean>;
    } = JSON.parse(readFileSync(path, "utf8"));
    return {
      terminal: Object.values(saved.runs).find(run => run.runId === runId)?.terminal,
      cursor: Object.values(saved.routes).find(route => route.conversation.conversationId === conversationId)?.historyCursor,
      skips: Object.keys(saved.skippedMessages ?? {}).length,
      busy: driver.adapter.updateBusy(),
    };
  };
  const lastHistoryCursor = () => f.gateway.requests
    .filter(r => r.method === "chat.history" && r.params.sessionKey === session).at(-1)?.params.cursor;

  f.gateway.deltaCursors.set(session, "before-long-final");
  await driver.adapter.refresh();
  for (let i = 0; i < 3; i++) {
    await driver.chat(`ballast-${i}`, "final", 1, `Retained answer ${i}`, { sessionKey: "agent:main:ballast" });
  }
  const full = f.events() as DurableEvent[];
  expect(full).toHaveLength(3);
  const ballastId = full[0]!.conversationId;
  expect(ballastId).not.toBe(conversationId);
  expect(full.every(event => event.conversationId === ballastId)).toBe(true);

  await driver.chat(runId, "delta", 1, "Pending draft");
  const pending = journal(path).deliveries.at(-1)!;
  expect(pending.event).toMatchObject({ content: "Pending draft", conversationId });
  expect(receipt(f, pending.event)).toBeNull();
  expect(() => f.engines.sync()).toThrow("storage_overflow");
  expect(readState()).toEqual({ terminal: false, cursor: "before-long-final", skips: 0, busy: true });

  const setHistoryFinal = () => {
    f.gateway.history.set(session, [{
      role: "assistant", content: longFinalText, __openclaw: { id: "recoverable-final", runId },
    }]);
    f.gateway.deltaCursors.set(session, "after-long-final");
  };
  const admission = spyOn(f.core, "admission");
  const groupCommit = spyOn(FinalDelivery.prototype, "commit");
  try {
    if (source === "live") {
      await driver.chat(runId, "final", 2, "", { message: { id: "recoverable-final", content: longFinalText } });
    } else {
      setHistoryFinal();
      await driver.adapter.refresh();
      expect(lastHistoryCursor()).toBe("before-long-final");
    }
    expect(admission.mock.calls).toEqual([[f.binding, Buffer.byteLength(JSON.stringify(pending)) * 3 + 1024]]);
    expect(groupCommit).not.toHaveBeenCalled();
  } finally {
    groupCommit.mockRestore();
    admission.mockRestore();
  }
  expect(f.events()).toEqual(full);
  expect(receipt(f, pending.event)).toBeNull();
  const blocked = readState();
  const loggedRecoveryFailure = f.core.logs(100).join().includes("openclaw_recovery_failed");
  const answerCount = answers(f).length;

  // Remove only the ballast rows. The event and message quota stays at three.
  f.core.transaction(() => {
    f.core.db.query("DELETE FROM events WHERE binding_id=? AND conversation_id=?").run(f.binding, ballastId);
    f.core.db.query("DELETE FROM messages WHERE binding_id=? AND conversation_id=?").run(f.binding, ballastId);
  });
  f.engines.sync();
  const imported = f.events() as DurableEvent[];
  expect(imported.map(event => event.eventId)).toEqual([pending.event.eventId]);
  expect(receipt(f, pending.event)?.status).toBe(200);

  if (source === "live") setHistoryFinal();
  await driver.adapter.refresh();
  const retryCursor = lastHistoryCursor();
  const recovered = readState();
  const committed = f.events() as DurableEvent[];
  const parts = committed.slice(imported.length);
  const complete = parts.map(event => event.content).join("");
  const answerDelta = answers(f).length - answerCount;
  await driver.adapter.refresh();
  expect(f.events()).toEqual(committed);
  expect(answers(f)).toHaveLength(answerCount + answerDelta);
  expect(lastHistoryCursor()).toBe("after-long-final");

  expect({ blocked, loggedRecoveryFailure, retryCursor, recovered, exactAnswer: complete === longFinalText, answerDelta }).toEqual({
    blocked: { terminal: false, cursor: "before-long-final", skips: 0, busy: true },
    loggedRecoveryFailure: true,
    retryCursor: "before-long-final",
    recovered: { terminal: true, cursor: "after-long-final", skips: 0, busy: false },
    exactAnswer: true,
    answerDelta: 1,
  });
  expect(parts).toHaveLength(2);
  expect(parts[0]).toMatchObject({ type: "message_edited", messageId: pending.event.messageId });
  expect(parts.every(event => receipt(f, event)?.status === 200)).toBe(true);
});

test("a sealed OpenClaw long final survives a journal rollback and a short edit", async () => {
  const f = await fixture(), path = journalPath(f), driver = drive(f.engines, f.binding);
  await driver.ready();
  await driver.chat("rollback-long", "delta", 1, "draft");
  const draft = f.events()[0] as DurableEvent, rollback = readFileSync(path, "utf8");
  const clock = spyOn(Date, "now").mockReturnValue(draft.createdAt - 3_000);
  try { await driver.chat("rollback-long", "final", 2, longFinalText, { replace: true }); }
  finally { clock.mockRestore(); }
  const committed = f.events() as DurableEvent[];
  await f.engines.close();
  writeFileSync(path, rollback);
  const restarted = restart(f);
  restarted.sync();
  const second = drive(restarted, f.binding);
  await second.ready();
  await second.chat("rollback-long", "final", 3, "a different short edit", { replace: true });
  expect(f.events()).toEqual(committed);
  const parts = committed.slice(1);
  expect(parts[0]).toMatchObject({ type: "message_edited", messageId: draft.messageId });
  expect(parts.slice(1).every(part => part.createdAt >= draft.createdAt)).toBe(true);
  expect(parts.map(event => event.content).join("")).toBe(longFinalText);
  expect(f.core.message(f.binding, draft.messageId, draft.conversationId).eventId).toBe(parts[0]!.eventId);
  expect(f.core.logs(100).join()).toContain("openclaw_app_event_unrepresentable");
  expect(second.adapter.updateBusy()).toBe(false);
  expect(answers(f)).toHaveLength(1);
});

test("a recovered long OpenClaw final keeps the same events and Reply target across regenerated runs", async () => {
  const f = await fixture(), path = journalPath(f), driver = drive(f.engines, f.binding);
  const session = "agent:main:discovered-during-recovery", remoteId = "stable-gateway-message";
  await driver.ready();
  const rollback = readFileSync(path, "utf8");
  f.gateway.sessions.push({ key: session, agentId: "main", sessionId: "history-session" });
  const historyRow = { role: "assistant", content: longFinalText, __openclaw: { id: remoteId, runId: "recovered-long" } };
  f.gateway.history.set(session, [historyRow]);
  f.gateway.deltaCursors.set(session, "after-long");
  await driver.adapter.refresh();
  const committed = f.events() as DurableEvent[];
  expect(committed.map(event => event.content).join("")).toBe(longFinalText);
  const routes = JSON.parse(readFileSync(path, "utf8")).routes as Record<string, { historyCursor?: string }>;
  expect(Object.values(routes).some(route => route.historyCursor === "after-long")).toBe(true);
  await f.engines.close();
  writeFileSync(path, rollback);
  f.gateway.history.set(session, [{ ...historyRow, __openclaw: { id: remoteId, runId: "regenerated-long" } }]);
  const restarted = restart(f);
  restarted.sync();
  await drive(restarted, f.binding).ready();
  expect(f.events()).toEqual(committed);
  expect(answers(f)).toHaveLength(1);
  for (const { messageId, conversationId } of committed) {
    const action = { type: "send_reply", channelId: f.channel, conversationId, clientMessageId: crypto.randomUUID(), text: "A reply", replyToMessageId: messageId };
    expect((await f.send("actions", action)).operation).toBe("actions_result");
  }
  expect(f.gateway.requests.filter(r => r.method === "chat.send").map(r => r.params.replyToId)).toEqual(committed.map(() => remoteId));
});

test("a failed long OpenClaw head offer leaves every part available through encrypted paging", async () => {
  const f = await fixture(), driver = drive(f.engines, f.binding);
  await driver.ready();
  const offer = f.transport.publish.bind(f.transport);
  const attempted: string[] = [];
  const seenAtOffer: string[] = [];
  const fault = spyOn(f.transport, "publish").mockImplementation(delivery => {
    attempted.push(delivery.event.eventId);
    seenAtOffer.push(f.events().map(event => event.content).join(""));
    if (delivery.notify_class === "final") throw Error("fixture_failed_head_offer");
    offer(delivery);
  });
  try { await driver.chat("missed-head", "final", 1, longFinalText); }
  finally { fault.mockRestore(); }
  const committed = f.events() as DurableEvent[];
  expect(attempted).toEqual(committed.map(event => event.eventId));
  expect(committed.length).toBeGreaterThan(1);
  expect(seenAtOffer).toEqual(committed.map(() => longFinalText));
  const paged: DurableEvent[] = [];
  let after = 0;
  for (const event of committed) {
    const packet = await f.send("events", { query: { ...f.scope, after, limit: 1 } });
    expect(packet.operation).toBe("events_result");
    expect(packet.body.events.map((row: DurableEvent) => row.eventId)).toEqual([event.eventId]);
    paged.push(packet.body.events[0]);
    after = event.sequence;
  }
  expect(paged.map(event => event.content).join("")).toBe(longFinalText);
  expect(answers(f)).toHaveLength(0);
  expect(f.core.logs(100).join()).toContain("transport_publish_failed");
});

test("a failed long OpenClaw group write rolls back its partial feed and receipts", async () => {
  const f = await fixture(), driver = drive(f.engines, f.binding);
  await driver.ready();
  const addEvent = f.core.addEvent.bind(f.core), attempted: DurableEvent[] = [];
  const fault = spyOn(f.core, "addEvent").mockImplementation((event, delivery) => {
    addEvent(event, delivery);
    attempted.push(event);
    if (attempted.length === 2) throw Error("storage_overflow");
  });
  try { await driver.chat("mid-transaction", "final", 1, longFinalText); }
  finally { fault.mockRestore(); }
  expect(attempted).toHaveLength(2);
  expect(attempted.every(event => receipt(f, event) === null)).toBe(true);
  expect(f.events()).toHaveLength(0);
  expect(answers(f)).toHaveLength(0);
  expect(driver.adapter.updateBusy()).toBe(false);
  expect(f.core.logs(100).join()).toContain("storage_overflow");
  await driver.chat("after-transaction", "final", 1, "The next answer");
  expect(f.events().map(event => [event.sequence, event.content])).toEqual([[1, "The next answer"]]);
});

test("a long OpenClaw final can gain its Reply target from history after restart", async () => {
  const f = await fixture(), driver = drive(f.engines, f.binding);
  await driver.ready();
  await driver.chat("late-remote", "final", 1, longFinalText);
  const committed = f.events() as DurableEvent[];
  expect(committed.length).toBeGreaterThan(1);
  await f.engines.close();
  f.gateway.history.set("agent:main:main", [{
    role: "assistant", content: longFinalText, __openclaw: { id: "learned-in-history", runId: "unproven-alias" },
  }]);
  const restarted = restart(f);
  restarted.sync();
  const second = drive(restarted, f.binding);
  await second.ready();
  expect(f.events()).toEqual(committed);
  expect(f.core.logs(100).join()).toContain("openclaw_history_message_skipped");
  f.gateway.history.set("agent:main:main", [{
    role: "assistant", content: longFinalText, __openclaw: { id: "learned-in-history", runId: "late-remote" },
  }]);
  await second.adapter.refresh();
  expect(f.events()).toEqual(committed);
  const { messageId, conversationId } = committed.at(-1)!;
  const action = { type: "send_reply", channelId: f.channel, conversationId, clientMessageId: crypto.randomUUID(), text: "A reply", replyToMessageId: messageId };
  expect((await f.send("actions", action)).operation).toBe("actions_result");
  expect(f.gateway.requests.filter(r => r.method === "chat.send").at(-1)?.params.replyToId).toBe("learned-in-history");
  expect(answers(f)).toHaveLength(1);
});

test("recovery settles a rolled-back active run when the sealed final returns under another run ID", async () => {
  const f = await fixture(), path = journalPath(f), driver = drive(f.engines, f.binding);
  const remoteId = "regenerated-gateway-message", originalRun = "original-owner";
  await driver.ready();
  await driver.chat(originalRun, "delta", 1, "draft");
  const rollback = readFileSync(path, "utf8");
  await driver.chat(originalRun, "final", 2, "", { message: { id: remoteId, content: longFinalText } });
  const committed = f.events();
  expect(committed.slice(1).map(event => event.content).join("")).toBe(longFinalText);
  await f.engines.close();
  writeFileSync(path, rollback);
  f.gateway.history.set("agent:main:main", [{
    role: "assistant", content: longFinalText, __openclaw: { id: remoteId, runId: "replacement-owner" },
  }]);
  const restarted = restart(f);
  restarted.sync();
  const second = drive(restarted, f.binding);
  await second.ready();
  expect(f.events()).toEqual(committed);
  expect(second.adapter.updateBusy()).toBe(false);
  expect(answers(f)).toHaveLength(1);
});

test.each([false, true])("an over-budget OpenClaw final retains visible text with draft present %s", async hasDraft => {
  const f = await fixture(), driver = drive(f.engines, f.binding);
  await driver.ready();
  if (hasDraft) await driver.chat("over-budget", "delta", 1, "Existing visible draft");
  const baseline = f.events();
  await driver.chat("over-budget", "final", 2, "a".repeat(120_001), { replace: true });
  const rows = f.events();
  if (hasDraft) {
    expect(rows).toEqual(baseline);
    expect(f.core.logs(100).join()).toContain("openclaw_app_event_unrepresentable");
    expect(answers(f)).toHaveLength(0);
  } else {
    expect(rows).toHaveLength(2);
    expect(rows[0]).toMatchObject({ type: "message_created", content: "a".repeat(10_000) });
    expect(rows[1]).toMatchObject({
      type: "message_edited", messageId: rows[0]!.messageId,
      content: rows[0]!.content, metadata: { interrupted: true },
    });
    expect(answers(f)).toHaveLength(1);
  }
  expect(driver.adapter.updateBusy()).toBe(false);
});

test("long-group byte pressure refuses only the displaced short final and leaves a smaller approval importable", async () => {
  const f = await fixture(), driver = drive(f.engines, f.binding);
  await driver.ready();
  await driver.chat("retained-group", "final", 1, longFinalText);
  const committed = f.events();
  expect(committed.length).toBeGreaterThan(1);
  const { used_bytes } = f.core.db.query<{ used_bytes: number }, [string]>(
    "SELECT used_bytes FROM counters WHERE binding_id=?",
  ).get(f.binding)!;
  f.core.limits.maxBytes = used_bytes + 42_000;
  await driver.chat("displaced-short", "final", 1, "X".repeat(9_000));
  expect(f.events()).toEqual(committed);
  expect(journal(journalPath(f)).deliveries).toHaveLength(0);
  expect(driver.adapter.updateBusy()).toBe(false);
  expect(f.core.logs(100).join()).toContain("storage_overflow");

  f.gateway.event("exec.approval.requested", {
    id: "after-displaced-short", request: { sessionKey: "agent:main:main", command: "echo ready" },
    expiresAtMs: Date.now() + 60_000,
  });
  await until(() => f.events().some(event => event.metadata.contentKind === "prompt"));
  expect(f.events().slice(0, -1)).toEqual(committed);
  expect(answers(f)).toHaveLength(1);
});

test("a pending unknown import in one binding does not keep another binding from syncing", async () => {
  const f = await fixture(), first = drive(f.engines, f.binding);
  await first.ready();
  const other = f.core.createOpenClawBinding("independent-openclaw", f.gateway.url).id;
  f.engines.sync();
  const second = drive(f.engines, other);
  await second.ready();
  expect(f.core.bindings().map(binding => binding.id)).toEqual([f.binding, other]);
  const admission = f.core.admission.bind(f.core);
  let stopSecond = true;
  const fault = spyOn(f.core, "admission").mockImplementation((id, ...args) => {
    if (id === f.binding || stopSecond) throw Error("fixture_import_unknown");
    admission(id, ...args);
  });
  try {
    await first.chat("failed-binding", "final", 1, "Pending in the first binding");
    await second.chat("other-binding", "final", 1, "Ready in the second binding");
    stopSecond = false;
    expect(() => f.engines.sync()).toThrow("fixture_import_unknown");
    expect(f.events()).toHaveLength(0);
    expect(journal(journalPath(f)).deliveries.map(delivery => delivery.event.content)).toEqual(["Pending in the first binding"]);
    expect(f.core.count("events", other)).toBe(1);
  } finally { fault.mockRestore(); }
  f.engines.sync();
  expect(f.events().map(event => event.content)).toEqual(["Pending in the first binding"]);
});

test("regenerated live finals require identity and cannot retarget an existing draft", async () => {
  const f = await fixture(), driver = drive(f.engines, f.binding);
  await driver.ready();
  await driver.chat("original-seal", "final", 1, "", { message: { id: "sealed-remote", content: longFinalText } });
  const sealed = f.events();
  expect(sealed.length).toBeGreaterThan(1);
  await driver.chat("anonymous-regeneration", "final", 1, longFinalText);
  expect(f.events()).toEqual(sealed);
  await driver.chat("visible-draft", "delta", 1, "", { message: { id: "original-draft-remote", content: "Visible draft" } });
  const draft = f.events().at(-1)!;
  await driver.chat("visible-draft", "delta", 2, "", { message: { id: "sealed-remote", content: "Unproven partial alias" } });
  await driver.chat("visible-draft", "final", 3, "", { message: { id: "sealed-remote", content: longFinalText } });
  expect(f.events()).toEqual([...sealed, draft]);
  expect(answers(f)).toHaveLength(1);
  const action = { type: "send_reply", channelId: draft.channelId, conversationId: draft.conversationId,
    clientMessageId: crypto.randomUUID(), text: "Reply to the draft", replyToMessageId: draft.messageId };
  expect((await f.send("actions", action)).operation).toBe("actions_result");
  expect(f.gateway.requests.filter(request => request.method === "chat.send").at(-1)?.params.replyToId).toBe("original-draft-remote");
  await driver.chat("distinct-short", "delta", 1, "", { message: { id: "distinct-remote", content: "Another draft" } });
  const distinct = f.events().at(-1)!;
  await driver.chat("distinct-short", "final", 2, "", { message: { id: "sealed-remote", content: "Distinct short answer" } });
  expect(f.events().at(-1)).toMatchObject({ messageId: distinct.messageId, content: "Distinct short answer" });
  expect(f.core.logs(100).join()).toContain("openclaw_app_event_unrepresentable");
});

test.each([true, false])("late long history respects pre-token terminal authority after Stop %s", async stopped => {
  const f = await fixture(), driver = drive(f.engines, f.binding);
  await driver.ready();
  await driver.chat("no-first-token", "status", 1, "");
  const conversation = f.core.conversations(f.binding)[0]!;
  if (stopped) {
    f.gateway.replies.set("chat.abort", { ok: true, aborted: true, runIds: ["no-first-token"] });
    const result = await f.send("actions", { type: "stop_run", channelId: f.channel,
      conversationId: conversation.conversationId, clientActionId: crypto.randomUUID() });
    expect(result.body.type).toBe("stop_requested");
  } else {
    f.gateway.replies.set("chat.history", { messages: [], sessionInfo: { activeRunIds: [] } });
    await driver.adapter.refresh();
    f.gateway.replies.delete("chat.history");
    expect(f.core.logs(100).join()).toContain("openclaw_run_outcome_unknown");
  }
  expect(f.events()).toHaveLength(0);
  f.gateway.history.set("agent:main:main", [{
    role: "assistant", content: longFinalText, __openclaw: { id: "late-history", runId: "no-first-token" },
  }]);
  await driver.adapter.refresh();
  expect(f.events().map(event => event.content).join("")).toBe(stopped ? "" : longFinalText);
  expect(driver.adapter.updateBusy()).toBe(false);
  expect(answers(f)).toHaveLength(stopped ? 0 : 1);
});

test.each([false, true])("a durable seal settles only the exact restored run and linked approval with an unrelated run present %s", async unrelatedRun => {
  const f = await fixture(), path = journalPath(f), driver = drive(f.engines, f.binding);
  await driver.ready();
  await driver.chat("restored-exact", "status", 1, "");
  f.gateway.event("exec.approval.requested", {
    id: "linked-to-sealed", request: { sessionKey: "agent:main:main", command: "echo pending" },
    expiresAtMs: Date.now() + 60_000,
  });
  await until(() => f.events().some(event => event.metadata.contentKind === "prompt"));
  await driver.adapter.idle();
  if (unrelatedRun) await driver.chat("unproven-owner", "status", 1, "");
  const rollback = readFileSync(path, "utf8");
  await driver.chat("restored-exact", "final", 2, longFinalText, { replace: true });
  const committed = f.events();
  expect(committed.filter(event => event.metadata.contentKind === "text").length).toBeGreaterThan(1);
  await f.engines.close();
  writeFileSync(path, rollback);
  const restarted = restart(f);
  restarted.sync();
  const second = drive(restarted, f.binding);
  await second.ready();
  const recovered = JSON.parse(readFileSync(path, "utf8")) as {
    runs: Record<string, { runId: string; terminal: boolean }>;
    approvals: Record<string, { runId?: string; executionOutcomeKnown?: boolean }>;
  };
  expect(f.events()).toEqual(committed);
  expect(Object.values(recovered.runs)).toContainEqual(expect.objectContaining({ runId: "restored-exact", terminal: true }));
  expect(Object.values(recovered.approvals)).toContainEqual(expect.objectContaining({ runId: "restored-exact", executionOutcomeKnown: true }));
  if (unrelatedRun) expect(Object.values(recovered.runs)).toContainEqual(expect.objectContaining({ runId: "unproven-owner", terminal: false }));
  expect(second.adapter.updateBusy()).toBe(unrelatedRun);
  expect(answers(f)).toHaveLength(1);
});
