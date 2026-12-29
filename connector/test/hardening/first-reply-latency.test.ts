// SPDX-License-Identifier: MIT
import { expect, spyOn, test } from "bun:test";
import { readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { createConnectorCore } from "../../src/core";
import { OUTBOUND_REPLAY_INTERVAL_MS, pendingOutbound } from "../../src/core/outbound-replay";
import type { RunningConnector } from "../../src/core/api";
import { E2ERuntime } from "../../src/e2e/runtime";
import { HostedE2ERuntime } from "../../src/e2e/hosted-runtime";
import { WssMailboxClient } from "../../src/e2e/mailbox";
import type { Envelope } from "../../src/e2e/wire";
import { openEnvelope } from "../../src/e2e/wire";
import { Hermes } from "../core/helpers";
import { fixture, type Fixture } from "./fixtures";
import { child } from "./process.fixture";
import { hostedMailbox } from "../support/hosted-mailbox";

const deliveryBudgetMs = OUTBOUND_REPLAY_INTERVAL_MS / 10;

function signal<T = void>() {
  let resolve!: (value: T) => void;
  const promise = new Promise<T>(done => { resolve = done; });
  return { promise, resolve };
}

async function within<T>(promise: Promise<T>): Promise<T> {
  let timer: ReturnType<typeof setTimeout> | undefined;
  try {
    return await Promise.race([promise, new Promise<never>((_, reject) => {
      timer = setTimeout(() => reject(Error("first_reply_waited_for_durable_replay")), deliveryBudgetMs);
    })]);
  } finally { clearTimeout(timer); }
}

async function start(f: Fixture, holdSetup = false) {
  await f.closeEndpoint();
  writeFileSync(join(f.dir, "e2e-wrapping.key"), f.key, { mode: 0o600 });
  const tlsKey = join(f.dir, "key.pem"), tlsCert = join(f.dir, "cert.pem");
  const generated = Bun.spawnSync(["openssl", "req", "-new", "-x509", "-newkey", "rsa:2048", "-nodes", "-config", "/dev/null", "-keyout", tlsKey, "-out", tlsCert, "-days", "1", "-subj", "/CN=127.0.0.1", "-addext", "subjectAltName=IP:127.0.0.1"], { stdout: "ignore", stderr: "ignore" });
  expect(generated.exitCode).toBe(0);
  const config = { dataDir: f.dir, listen: { host: "127.0.0.1", port: 0 }, e2e: { port: 0, tlsKey, tlsCert } };
  const connecting = signal(), release = signal(), replayScanned = signal();
  const setupConnecting = signal(), finishSetup = signal();
  const sent: Envelope[] = [], admitted: Envelope[] = [];
  let runtime!: E2ERuntime, running: RunningConnector | undefined;
  const core = createConnectorCore({
    homeTarget: async () => {},
    transport: async store => {
      runtime = await E2ERuntime.start(config, store);
      // Observe the existing startup replay completing its query. Releasing
      // before this boundary could let that replay mask the readiness bug.
      const query = store.db.query.bind(store.db);
      store.db.query = ((sql: string) => {
        const statement = query(sql);
        if (sql.startsWith("SELECT sequence,delivery FROM events")) {
          const all = statement.all.bind(statement);
          statement.all = (...values: any[]) => { const rows = all(...values); replayScanned.resolve(); return rows; };
        }
        return statement;
      }) as typeof store.db.query;
      let connections = 0;
      runtime.mailbox.connect = async (binding, self) => {
        connecting.resolve(); await release.promise;
        if (++connections === 2 && holdSetup) { setupConnecting.resolve(); await finishSetup.promise; }
        const client = await WssMailboxClient.connect(runtime.url, binding, self, undefined, readFileSync(tlsCert, "utf8"));
        const send = client.send.bind(client);
        client.send = async frame => {
          if (frame.type === "publish") sent.push(structuredClone(frame.envelope as Envelope));
          await send(frame);
        };
        return client;
      };
      return runtime;
    },
  });
  try {
    running = await core.startConnector(config);
    await within(Promise.all([connecting.promise, replayScanned.promise]));
    expect(runtime.entries.get(f.binding)!.transport).toBeUndefined();
    const answers = signal();
    let expected = 0;
    const unsubscribe = runtime.mailbox.subscribe(f.binding, f.phone.device.id, envelope => {
      admitted.push(envelope);
      if (expected > 0 && admitted.filter(e => e.header.notify_class === "answer").length === expected) answers.resolve();
    });
    const hermes = new Hermes(running.listenUrl, f.binding, f.credentials.secret); await hermes.next();
    return {
      runtime, sent, admitted, hermes, release: () => release.resolve(),
      setupConnecting: setupConnecting.promise, finishSetup: () => finishSetup.resolve(),
      answers: (count: number) => { expected = count; return answers.promise; },
      async settle() {
        // Await the runtime's actual serialized pump, then flush again to catch
        // duplicate sends without an arbitrary quiet-period sleep.
        await Reflect.get(runtime, "chain");
        await runtime.entries.get(f.binding)!.transport!.flush();
      },
      async close() { unsubscribe(); hermes.ws.close(); release.resolve(); finishSetup.resolve(); await running!.stop(); },
    };
  } catch (error) { release.resolve(); finishSetup.resolve(); await running?.stop(); throw error; }
}

function answerIds(f: Fixture, envelopes: Envelope[]) {
  return envelopes.filter(e => e.header.notify_class === "answer")
    .map(e => openEnvelope(e, f.phone.device.id, f.phone.encryption, f.list).body.messageId);
}

test("first Hermes replies accepted before transport creation flush immediately, once and in order", async () => {
  const f = await fixture(); let s: Awaited<ReturnType<typeof start>> | undefined;
  try {
    s = await start(f);
    const ids = Array.from({ length: 3 }, () => crypto.randomUUID());
    for (const id of ids) expect(await s.hermes.action({ op: "send", chat_id: f.channel, content: "private-latency-canary", metadata: {} }, id)).toEqual({ success: true, message_id: id });
    expect(s.runtime.entries.get(f.binding)!.transport).toBeUndefined();
    expect(s.sent).toHaveLength(0);
    expect(s.runtime.core.db.query("SELECT COUNT(*) AS n FROM events").get()).toEqual({ n: 3 });
    const delivered = s.answers(ids.length), started = performance.now(); s.release();
    await within(delivered);
    expect(performance.now() - started).toBeLessThan(deliveryBudgetMs);
    await s.settle();
    // Reoffer through the timer's durable query while the ready transport is
    // alive. Neither a second seal nor a second socket write may result.
    for (const row of pendingOutbound(s.runtime.core, f.binding, 0)) s.runtime.publish(JSON.parse(row.delivery));
    await s.settle();
    expect(answerIds(f, s.sent)).toEqual(ids);
    expect(answerIds(f, s.admitted)).toEqual(ids);
    expect(s.sent.map(e => e.header.seq)).toEqual(s.sent.map((_, i) => i + 1));
    const logs = s.runtime.core.logs(1000).map(line => JSON.parse(line));
    expect(logs.filter(row => row.code === "outbound_ready_flushed").map(row => row.count)).toEqual([3]);
    expect(logs.find(row => row.code === "outbound_ready_flush_elapsed_ms")?.count).toBeGreaterThanOrEqual(0);
    expect(JSON.stringify(logs)).not.toContain("private-latency-canary");
  } finally { await s?.close(); await f.close(); }
}, 10000);

test("a reply during asynchronous activation cannot overtake earlier pending replies", async () => {
  const f = await fixture(); let s: Awaited<ReturnType<typeof start>> | undefined;
  try {
    s = await start(f, true);
    const ids = Array.from({ length: 3 }, () => crypto.randomUUID());
    const send = (id: (typeof ids)[number]) => s!.hermes.action({ op: "send", chat_id: f.channel, content: "activation-reply", metadata: {} }, id);
    for (const id of ids.slice(0, 2)) expect(await send(id)).toEqual({ success: true, message_id: id });
    s.release(); await within(s.setupConnecting);
    expect(s.runtime.entries.get(f.binding)!.transport).toBeDefined();
    expect(s.runtime.entries.get(f.binding)!.outboundReady).toBe(false);
    expect(await send(ids[2]!)).toEqual({ success: true, message_id: ids[2] });
    const delivered = s.answers(3); s.finishSetup(); await within(delivered); await s.settle();
    expect(answerIds(f, s.sent)).toEqual(ids);
    expect(answerIds(f, s.admitted)).toEqual(ids);
  } finally { await s?.close(); await f.close(); }
}, 10000);

test("Hermes reply after transport ready keeps its normal single publication", async () => {
  const f = await fixture(); let s: Awaited<ReturnType<typeof start>> | undefined;
  try {
    s = await start(f); s.release(); await s.settle();
    const id = crypto.randomUUID(), delivered = s.answers(1);
    expect(await s.hermes.action({ op: "send", chat_id: f.channel, content: "ready-reply", metadata: {} }, id)).toEqual({ success: true, message_id: id });
    await within(delivered); await s.settle();
    expect(answerIds(f, s.sent)).toEqual([id]);
    expect(answerIds(f, s.admitted)).toEqual([id]);
  } finally { await s?.close(); await f.close(); }
}, 10000);

for (const mode of ["reply", "enqueue"] as const) test(`SIGKILL after ${mode} commit still replays the durable reply on transport ready`, async () => {
  const f = await fixture(); let owned: ReturnType<typeof child> | undefined, s: Awaited<ReturnType<typeof start>> | undefined;
  try {
    await f.closeEndpoint(); owned = child(f, mode);
    const ready = await owned.next("ready"), hermes = new Hermes(ready.url, f.binding, f.credentials.secret); await hermes.next();
    const id = crypto.randomUUID(); hermes.send({ type: "outbound", requestId: id, action: { op: "send", chat_id: f.channel, content: "crash-reply", metadata: {} } });
    await owned.next(mode === "reply" ? "reply_committed" : "outbound_enqueued"); await owned.kill(); owned = undefined; hermes.ws.close();
    s = await start(f);
    expect(s.sent).toHaveLength(0);
    const delivered = s.answers(1); s.release(); await within(delivered); await s.settle();
    expect(answerIds(f, s.sent)).toEqual([id]);
    expect(answerIds(f, s.admitted)).toEqual([id]);
    expect(s.runtime.core.db.query("SELECT COUNT(*) AS n FROM events").get()).toEqual({ n: 1 });
  } finally { await owned?.kill(); await s?.close(); await f.close(); }
}, 10000);

test("hosted transport sends pending Hermes replies before polling, once and in order", async () => {
  const f = await fixture(), host = hostedMailbox();
  let running: RunningConnector | undefined, runtime!: HostedE2ERuntime, hermes: Hermes | undefined;
  const release = signal(), connecting = signal(), replayScanned = signal(), delivered = signal();
  const sent: Envelope[] = [], admitted: Envelope[] = [];
  const realConnect = WssMailboxClient.connect;
  let connect: ReturnType<typeof spyOn> | undefined;
  const publish = host.box.publish.bind(host.box);
  host.box.publish = async (...args: any[]) => {
    const result = await publish(...args);
    admitted.push(structuredClone(args[1]));
    if (admitted.filter(e => e.header.notify_class === "answer").length === 3) delivered.resolve();
    return result;
  };
  try {
    f.store.put(f.binding, "boot_pair", "current", { state: "paired", secret: null, setup: {} });
    f.store.put(f.binding, "boot_registered", "current", true);
    f.store.put(f.binding, "hosted_registered_epoch", "current", 1);
    await f.closeEndpoint();
    writeFileSync(join(f.dir, "e2e-wrapping.key"), f.key, { mode: 0o600 });
    host.box.provision({ binding: f.binding, connector: f.self.device, expires: Date.now() + 600000 });
    const registration = await realConnect(host.url, f.binding, f.self, undefined, host.cert, "hosted");
    try { await registration.send({ type: "register", list: f.list }); await registration.receive(); }
    finally { await registration.close(); }
    connect = spyOn(WssMailboxClient, "connect").mockImplementation(async (url, binding, self, abort, ca, routing) => {
      expect(url).toBe(host.url);
      connecting.resolve(); await release.promise;
      const client = await realConnect(url, binding, self, abort, host.cert, routing);
      const send = client.send.bind(client);
      client.send = async frame => {
        if (frame.type === "publish") sent.push(structuredClone(frame.envelope as Envelope));
        await send(frame);
      };
      return client;
    });
    const config = { dataDir: f.dir, listen: { host: "127.0.0.1", port: 0 }, e2e: { hosted: { url: host.url, binding: f.binding, profile: "hardening" } } };
    const core = createConnectorCore({ homeTarget: async () => {}, transport: async store => {
      runtime = await HostedE2ERuntime.start(config, store);
      const query = store.db.query.bind(store.db);
      store.db.query = ((sql: string) => {
        const statement = query(sql);
        if (sql.startsWith("SELECT sequence,delivery FROM events")) {
          const all = statement.all.bind(statement);
          statement.all = (...values: any[]) => { const rows = all(...values); replayScanned.resolve(); return rows; };
        }
        return statement;
      }) as typeof store.db.query;
      return runtime;
    } });
    running = await core.startConnector(config);
    await within(Promise.all([connecting.promise, replayScanned.promise]));
    hermes = new Hermes(running.listenUrl, f.binding, f.credentials.secret); await hermes.next();
    const ids = Array.from({ length: 3 }, () => crypto.randomUUID());
    for (const id of ids) expect(await hermes.action({ op: "send", chat_id: f.channel, content: "hosted-private-canary", metadata: {} }, id)).toEqual({ success: true, message_id: id });
    expect(Reflect.get(runtime, "transport")).toBeUndefined();
    expect(sent).toHaveLength(0);
    const started = performance.now(); release.resolve(); await within(delivered.promise);
    expect(performance.now() - started).toBeLessThan(deliveryBudgetMs);
    await Reflect.get(runtime, "chain");
    await Reflect.get(runtime, "transport").flush();
    expect(answerIds(f, sent)).toEqual(ids);
    expect(answerIds(f, admitted)).toEqual(ids);
    expect(sent.map(e => e.header.seq)).toEqual(sent.map((_, i) => i + 1));
    const logs = runtime.core.logs(1000).map(line => JSON.parse(line));
    expect(logs.filter(row => row.code === "outbound_ready_flushed").map(row => row.count)).toEqual([3]);
    expect(logs.find(row => row.code === "outbound_ready_flush_elapsed_ms")?.count).toBeGreaterThanOrEqual(0);
    expect(JSON.stringify(logs)).not.toContain("hosted-private-canary");
  } finally {
    release.resolve(); hermes?.ws.close(); await running?.stop(); connect?.mockRestore(); await host.close(); await f.close();
  }
}, 10000);
