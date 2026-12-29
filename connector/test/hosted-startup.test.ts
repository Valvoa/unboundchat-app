// SPDX-License-Identifier: MIT
import { HermesCredentialsProcess } from '../src/core/hermes-credentials-process';
import { stockHermesTest } from './helpers/stock-hermes';
import { resolveHermesBinary } from '../src/core/hermes-binary';
import { startServer } from '../src/core/server';
import { expect, spyOn, test } from "bun:test";
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { DeliveryStore } from "../src/core/store";
import { HostedE2ERuntime } from "../src/e2e/hosted-runtime";
import { C, cat, hex, sign, unhex, random, publicKey, sha } from "../src/e2e/crypto";
import { createIdentity, saveIdentity } from "../src/e2e/pairing";
import { Application } from "../src/core/application";
import { MediaService } from "../src/core/media";
import { WssMailboxClient, LocalMailbox, type MailboxClient } from "../src/e2e/mailbox";
import { openEnvelope, signList } from "../src/e2e/wire";
import { domain } from "../src/e2e/wire";
import { Database } from "bun:sqlite";
import { startLocalMailbox } from "../src/e2e/local-server";
import { E2EStore } from "../src/e2e/store";
import { EncryptedMedia } from "../src/e2e/media";
import type { E2EAppTransport } from "../src/e2e/transport";
const v = await Bun.file(new URL("../../protocol/vectors/boot-pairing-v1.json", import.meta.url)).json();
function fixture(valid = true) {
  const base = new URL("../build/p9-checks/", import.meta.url).pathname;
  mkdirSync(base, { recursive: true });
  const dir = mkdtempSync(join(base, "hosted-startup-")), core = new DeliveryStore(dir);
  const issued = Date.now();
  const setup = { ...structuredClone(v.commit.transcript.setup), issued, expires: issued + 600000 };
  const input = { setup, candidate_token: "33".repeat(32), secret: v.secret, setup_signature: valid ? hex(sign(unhex(v.fixture_seeds.device), cat(domain("boot-setup"), C(setup)))) : "00".repeat(64) };
  const path = join(dir, "boot.json"); writeFileSync(path, JSON.stringify(input), { mode: 0o600 });
  return { core, path, issued, config: { dataDir: dir, bootPairFile: path, listen: { host: "127.0.0.1", port: 0 }, e2e: { hosted: { url: setup.url, binding: setup.binding, profile: "main" } } }, close: () => { core.close(); rmSync(dir, { recursive: true, force: true }); } };
}

test("credential recovery starts before hosted pairing or mailbox connectivity", async () => {
  const f = fixture(); let runtime: HostedE2ERuntime | undefined;
  const recover = spyOn(HermesCredentialsProcess.prototype, 'recover').mockResolvedValue(undefined);
  try {
    runtime = await HostedE2ERuntime.start(f.config, f.core, { resolveHermes: () => null });
    await Promise.resolve();
    expect(recover).toHaveBeenCalledTimes(1);
    expect(runtime.pairingStatus(f.config.e2e.hosted.binding).state).not.toBe('paired');
  } finally { await runtime?.close(); recover.mockRestore(); f.close(); }
});

test("invalid boot authority erases its input and creates no enrollment binding", async () => {
  const f = fixture(false);
  try {
    await expect(HostedE2ERuntime.start(f.config, f.core)).rejects.toThrow("invalid_signature");
    expect(existsSync(f.path)).toBe(false); expect(f.core.bindings()).toHaveLength(0);
    expect(f.core.logs(100).some(line => line.includes('boot_error_invalid_signature'))).toBe(true);
  } finally { f.close(); }
});

test("hosted startup rejects a missing upload credential before enrollment and logs only a fixed code", async () => {
  const f = fixture();
  try {
    const input = await Bun.file(f.path).json();
    delete input.candidate_token;
    writeFileSync(f.path, JSON.stringify(input), { mode: 0o600 });
    await expect(HostedE2ERuntime.start(f.config, f.core)).rejects.toThrow("invalid_shape");
    expect(existsSync(f.path)).toBe(false);
    expect(f.core.bindings()).toHaveLength(0);
    const logs = f.core.logs(100).join("\n");
    expect(logs).toContain("boot_pairing_start_failed");
    expect(logs).toContain("boot_error_invalid_shape");
    expect(logs).not.toContain(input.secret);
  } finally { f.close(); }
});
test("failure before protected store construction erases raw boot inputs", async () => {
  const f = fixture();
  try {
    const key = join(f.config.dataDir, "e2e-wrapping.key");
    writeFileSync(key, new Uint8Array(32), { mode: 0o644 });
    chmodSync(key, 0o644);
    process.env.UNBOUND_BOOT_PAIR = "private-startup-canary";
    await expect(HostedE2ERuntime.start(f.config, f.core)).rejects.toThrow("unsafe_wrapping_key");
    expect(existsSync(f.path)).toBe(false);
    expect(process.env.UNBOUND_BOOT_PAIR).toBeUndefined();
    expect(f.core.bindings()).toHaveLength(0);
    const logs = f.core.logs(100);
    expect(logs.some(line => line.includes("boot_pairing_start_failed"))).toBe(true);
    expect(logs.join("\n")).not.toContain("private-startup-canary");
  } finally { delete process.env.UNBOUND_BOOT_PAIR; f.close(); }
});
test("verified startup imports privately and reopens the same binding without network work", async () => {
  const f = fixture();
  try {
    const runtime = await HostedE2ERuntime.start(f.config, f.core);
    expect(existsSync(f.path)).toBe(false);
    expect(f.core.bindings()).toHaveLength(1); expect(f.core.bindings()[0]!.id).toBe(f.config.e2e.hosted.binding);
    await Promise.all([runtime.close(), runtime.close()]);
    await runtime.close();
    const reopened = await HostedE2ERuntime.start(f.config, f.core);
    expect(f.core.bindings()).toHaveLength(1); expect(reopened.pairingStatus(f.config.e2e.hosted.binding).state).toBe("pending");
    await reopened.close();
  } finally { f.close(); }
});

test("deleted hosted binding stops polling durably and logs removal once", async () => {
  const f = fixture(); let runtime: HostedE2ERuntime | undefined;
  try {
    runtime = await HostedE2ERuntime.start(f.config, f.core);
    const r = runtime as any; let attempts = 0;
    r.pump = async () => { attempts++; throw Error("mailbox_deleted"); };
    r.schedule(); await r.chain;
    r.schedule(); await r.chain;
    expect(attempts).toBe(1);
    expect(runtime.pairingStatus(f.config.e2e.hosted.binding).state).toBe("removed");
    expect(f.core.logs(100).filter(line => line.includes("hosted_binding_removed"))).toHaveLength(1);
    await runtime.close();
    runtime = await HostedE2ERuntime.start(f.config, f.core);
    const reopened = runtime as any; reopened.pump = async () => { attempts++; };
    reopened.schedule(); await reopened.chain;
    expect(attempts).toBe(1);
    expect(runtime.pairingStatus(f.config.e2e.hosted.binding).state).toBe("removed");
  } finally { await runtime?.close(); f.close(); }
});


test("expiry cleanup runs before a stalled enrollment and starts no child", async () => {
  const f = fixture(); let runtime: HostedE2ERuntime | undefined, now = f.issued, attempted = 0;
  try {
    runtime = await HostedE2ERuntime.start(f.config, f.core, { now: () => now, spawn: () => { attempted++; throw Error("unexpected_enrollment"); } });
    now += 600000;
    await Bun.sleep(1100);
    expect(runtime.pairingStatus(f.config.e2e.hosted.binding).state).toBe("expired");
    expect(attempted).toBe(0);
    expect(f.core.logs(100).some(line => line.includes("boot_pairing_expired"))).toBe(true);
  } finally { await runtime?.close(); f.close(); }
});

test("OpenClaw hosted startup reserves its binding without Hermes enrollment", async () => {
  const f = fixture(); let runtime: HostedE2ERuntime | undefined, spawned = 0;
  try {
    const config = { ...f.config, engine: { kind: "openclaw" as const, gatewayUrl: "ws://127.0.0.1:18789/" } };
    runtime = await HostedE2ERuntime.start(config, f.core, { spawn: () => { spawned++; throw Error("unexpected_hermes"); } });
    expect(f.core.bindings()[0]).toMatchObject({ id: config.e2e.hosted.binding, kind: "openclaw", gatewayUrl: config.engine.gatewayUrl });
    // Exercise enrollment directly, without network or waiting on the pump.
    await (runtime as any).enroll();
    expect(spawned).toBe(0);
    expect(f.core.db.query("SELECT 1 FROM enrollment_grants").get()).toBeNull();
    expect(f.core.logs(100).join("\n")).toContain("boot_engine_openclaw");
    await runtime.close(); runtime = undefined;
    runtime = await HostedE2ERuntime.start(config, f.core);
    expect(f.core.bindings()).toHaveLength(1);
  } finally { await runtime?.close(); f.close(); }
});

test("OpenClaw publishes the completed E2E receipt without a Hermes connection; Hermes still waits", async () => {
  for (const kind of ["hermes", "openclaw"] as const) {
    const f = fixture(); let runtime: HostedE2ERuntime | undefined;
    try {
      runtime = await HostedE2ERuntime.start({ ...f.config, ...(kind === "openclaw" ? { engine: { kind, gatewayUrl: "ws://127.0.0.1:18789/" } } : {}) }, f.core);
      // Isolate the post-commit pump: signed commit validation has its own
      // protocol tests. This guards the engine-specific publication condition.
      const r = runtime as any, receipt = { fixture: "completed_receipt" };
      r.session.expire = () => {};
      r.session.state = () => ({ receipt });
      r.store.put(f.config.e2e.hosted.binding, "list", "current", v.commit.list);
      r.enroll = async () => true;
      r.port = {}; r.activeEpoch = v.commit.list.body.epoch; r.renewAt = Infinity; r.mailboxPump.reset(false, []);
      let cancelled = false;
      // An open mailbox: the relay has not ended its socket.
      r.transport = {
        mailbox: {}, drain: async () => {}, flush: async () => {}, close: async () => {},
        cancelMaintenance() { cancelled = true; },
      } satisfies Pick<E2EAppTransport, "drain" | "flush" | "close" | "cancelMaintenance"> & { mailbox: Pick<MailboxClient, "ended"> };
      const published: unknown[] = [];
      r.request = async (operation: string, body: unknown) => { expect(operation).toBe("result"); published.push(body); };
      await r.pump(); await r.pump();
      expect(published).toHaveLength(kind === "openclaw" ? 1 : 0);
      if (kind === "hermes") {
        r.hermesConnected = true; await r.pump(); expect(published).toEqual([{ envelope: receipt }]);
      }
      await runtime.close();
      expect(cancelled).toBe(true);
    } finally { await runtime?.close(); f.close(); }
  }
});


test("hosted Hermes profiles follow live state and retain it after transport recreation", async () => {
  const f = fixture(); let runtime: HostedE2ERuntime | undefined;
  const connect = spyOn(WssMailboxClient, "connect");
  try {
    runtime = await HostedE2ERuntime.start(f.config, f.core);
    const r = runtime as any, binding = f.config.e2e.hosted.binding;
    // Drive activation directly, keeping the test entirely offline.
    clearInterval(r.timer); r.schedule = () => {};
    const phone = createIdentity(true), owner = random(32);
    const list = signList({ v: 1, binding, epoch: 1, previous: "00".repeat(32), owner_key: hex(publicKey("Ed25519", owner)), connector: r.self.device, devices: [phone.device] }, "owner", owner);
    r.store.install(list, list.body.owner_key);
    connect.mockImplementation(async () => ({ send: async () => {}, receive: async () => ({ type: "list_batch", lists: [list], more: false }), close: async () => {} }) as any);
    r.port = new Application(f.core, runtime, new MediaService(f.core), () => {});
    r.store.put(binding, "agent_profile_capable", phone.device.id, true);
    runtime.hermesConnection(binding, true);
    await r.activate();
    expect(r.transport.services.agentProfile()).toMatchObject({ state: "ready", capabilities: { modelAccess: true } });
    runtime.hermesConnection("unrelated", false);
    expect(r.transport.services.agentProfile().state).toBe("ready");
    runtime.hermesConnection(binding, false);
    await r.transport.flush();
    const opened = () => r.store.outgoing(binding, r.self.device.id).map((e: any) => openEnvelope(e, phone.device.id, phone.encryption, list));
    expect(opened().at(-1)).toMatchObject({ operation: "agent_profile_v1_result", request_id: null, body: { state: "unreachable" } });
    runtime.hermesConnection(binding, true);
    const previous = r.transport;
    await r.activate(); await r.transport.flush();
    expect(r.transport).not.toBe(previous);
    expect(r.transport.services.agentProfile()).toMatchObject({ state: "ready", capabilities: { modelAccess: true } });
    expect(opened().filter((p: any) => p.request_id === null).at(-1)).toMatchObject({ body: { state: "ready" } });
    r.transport.services.credentials = undefined;
    await r.transport.flush();
    expect(opened().at(-1)).toMatchObject({ body: { capabilities: { modelAccess: false } } });
    const logs = f.core.logs(100).join();
    expect(logs).toContain("agent_profile_state_unreachable");
    expect(logs).toContain("agent_profile_model_access_available");
    expect(logs).toContain("agent_profile_model_access_unavailable");
  } finally { connect.mockRestore(); await runtime?.close(); f.close(); }
});

test("hosted sealed document and PNG reach ready after reconnect and epoch change", async () => {
  const f = fixture(), db = new Database(":memory:"), phoneDb = new Database(":memory:");
  const phoneStore = new E2EStore(phoneDb, random(32)), phone = createIdentity(true), owner = random(32);
  const keyPath = join(f.config.dataDir, "tls.key"), certPath = join(f.config.dataDir, "tls.crt");
  expect(Bun.spawnSync(["openssl", "req", "-new", "-x509", "-newkey", "rsa:2048", "-nodes", "-config", "/dev/null", "-keyout", keyPath, "-out", certPath, "-days", "1", "-subj", "/CN=127.0.0.1", "-addext", "subjectAltName=IP:127.0.0.1"], { stdout: "ignore", stderr: "ignore" }).exitCode).toBe(0);
  const tls = { key: readFileSync(keyPath, "utf8"), cert: readFileSync(certPath, "utf8") };
  let runtime: HostedE2ERuntime | undefined, server: ReturnType<typeof startLocalMailbox> | undefined;
  const originalConnect = WssMailboxClient.connect.bind(WssMailboxClient), connect = spyOn(WssMailboxClient, "connect");
  try {
    runtime = await HostedE2ERuntime.start(f.config, f.core);
    const r = runtime as any, binding = f.config.e2e.hosted.binding;
    clearInterval(r.timer); r.schedule = () => {};
    const options = { mailbox: new LocalMailbox(db), port: 0, tls, route: () => ({ binding, endpoint: r.self.device.id }) };
    server = startLocalMailbox(options);
    options.mailbox = new LocalMailbox(db, `https://127.0.0.1:${server.port}`);
    const url = `wss://127.0.0.1:${server.port}/e2e/v1`;
    options.mailbox.provision({ binding, connector: r.self.device, expires: Date.now() + 600000 });
    const frame = options.mailbox.frame.bind(options.mailbox);
    options.mailbox.frame = (session, input) => ["wake_subscribe", "add_code_subscribe"].includes(input.type) ? { type: "error", code: "unknown_operation" } : frame(session, input);
    connect.mockImplementation(async () => originalConnect(url, binding, r.self, undefined, tls.cert));
    let list = signList({ v: 1, binding, epoch: 1, previous: "00".repeat(32), owner_key: hex(publicKey("Ed25519", owner)), connector: r.self.device, devices: [phone.device] }, "owner", owner);
    r.store.install(list, list.body.owner_key); phoneStore.install(list, list.body.owner_key);
    r.port = new Application(f.core, runtime, new MediaService(f.core), () => {});
    for (const phase of ["activation", "reconnect", "new_epoch"]) {
      if (phase === "new_epoch") {
        const rotatedConnector = { ...r.self, device: { ...r.self.device } };
        for (const identity of [rotatedConnector, phone]) {
          const fresh = createIdentity();
          identity.encryption = fresh.encryption;
          identity.device = { ...identity.device, key_id: fresh.device.key_id, enc_key: fresh.device.enc_key };
        }
        saveIdentity(r.store, binding, rotatedConnector);
        list = signList({ ...list.body, epoch: 2, previous: hex(sha(C(list))), connector: rotatedConnector.device, devices: [phone.device, createIdentity().device].sort((a, b) => a.id.localeCompare(b.id)) }, "owner", owner);
        r.store.install(list, list.body.owner_key); phoneStore.install(list, list.body.owner_key);
        const registration = await options.mailbox.connect(binding, r.self);
        try { await registration.send({ type: "register", list }); await registration.receive(); } finally { await registration.close(); }
        r.enroll = async () => true; r.session.expire = () => {}; r.session.state = () => ({});
        await r.pump();
      } else await r.activate();
      const scope = r.store.get(binding, "scope", phone.device.id).scope;
      const request = async (operation: string, body: unknown) => {
        const id = hex(random(16));
        await r.transport.receive(phoneStore.enqueue(binding, phone, { kind: "app_v3", operation, request_id: id, scope, body, preview: null }));
        return r.store.outgoing(binding, r.self.device.id).map((e: any) => openEnvelope(e, phone.device.id, phone.encryption, list)).find((p: any) => p.request_id === id);
      };
      const uploader = await options.mailbox.connect(binding, phone);
      try {
        for (const [filename, mime, mediaKind, plain] of [
          ["message.txt", "text/plain", "document", new TextEncoder().encode("document fixture")],
          ["image.png", "image/png", "image", Uint8Array.from(Buffer.from("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aWQAAAABJRU5ErkJggg==", "base64"))],
        ] as const) {
          const prepared = new EncryptedMedia(phoneStore, binding).prepare(plain, filename, mime), m = prepared.manifest, mediaActionId = hex(random(16));
          const uuid = "11111111-1111-4111-8111-111111111111";
          const intent = { accountGeneration: uuid, gatewayGeneration: uuid, deviceId: scope.deviceId, deviceGeneration: scope.deviceGeneration, channelId: uuid, conversationId: uuid, clientMessageId: uuid, direction: "app_to_hermes", mediaKind, mime, filename, size: plain.length, declaredSha256: m.sha256 };
          expect(await request("media_intent", { mediaActionId, intent, manifest: m })).toMatchObject({ operation: "media_result" });
          await uploader.send({ type: "blob_reserve", file_id: m.file_id, chunks: m.chunks, recipients: [r.self.device.id] });
          for (let index = 0; index < m.chunks; index++) await uploader.blob!("PUT", m.file_id, index, prepared.chunks[index]);
          expect(await request("media_status", { mediaActionId })).toMatchObject({ operation: "media_result", body: { state: "ready", verifiedSha256: m.sha256 } });
        }
      } finally { await uploader.close(); }
    }
  } finally { connect.mockRestore(); await runtime?.close(); await server?.stop(true); phoneStore.destroy(); phoneDb.close(); db.close(); f.close(); }
}, 20000);

for (const errno of ["ENOENT", "EACCES"]) test(`enrollment spawn ${errno} preserves token, backs off, then recovers`, async () => {
  const f = fixture(); let runtime: HostedE2ERuntime | undefined, tick = 0, attempts = 0, available = false;
  try {
    runtime = await HostedE2ERuntime.start(f.config, f.core, {
      retryNow: () => tick, resolveHermes: () => "/fixture/hermes",
      spawn: (() => {
        attempts++;
        if (!available) throw Object.assign(Error("private-error-canary"), { code: errno });
        return { exited: Promise.resolve(0), kill() {} };
      }) as unknown as typeof Bun.spawn,
    } as any);
    const r = runtime as any, binding = f.config.e2e.hosted.binding;
    clearInterval(r.timer);
    const before = r.store.get(binding, "boot_enrollment");
    await r.enroll();
    expect(r.store.get(binding, "boot_enrollment")).toMatchObject({ state: "pending", token: before.token });
    tick = 999; await r.enroll(); expect(attempts).toBe(1);
    tick = 2000; await r.enroll(); expect(attempts).toBe(2);
    tick = 3000; await r.enroll(); expect(attempts).toBe(2);
    tick = 4000; available = true; await r.enroll(); expect(attempts).toBe(3);
    expect(r.store.get(binding, "boot_enrollment")).toMatchObject({ state: "ok", token: null });
    expect(runtime.pairingStatus(binding).enrollment).toBe("ok");
    const logs = f.core.logs(100).join("\n");
    expect(logs.match(/boot_enrollment_spawn_failed/g)).toHaveLength(2);
    expect(logs).toContain(errno === "ENOENT" ? "hermes_not_found" : "hermes_not_executable");
    expect(logs).not.toContain("enrollment_unknown"); expect(logs).not.toContain("private-error-canary");
    expect(logs).not.toContain(before.token);
  } finally { await runtime?.close(); f.close(); }
});

test("a child that started retains unknown safety and logs once across ticks and restart", async () => {
  const f = fixture(); let runtime: HostedE2ERuntime | undefined, attempts = 0;
  try {
    runtime = await HostedE2ERuntime.start(f.config, f.core, {
      resolveHermes: () => "/fixture/hermes", spawn: (() => {
        attempts++; return { exited: Promise.resolve(1), kill() {} };
      }) as unknown as typeof Bun.spawn,
    });
    const r = runtime as any; clearInterval(r.timer);
    for (let tick = 0; tick < 10; tick++) { r.schedule(); await r.chain; }
    expect(attempts).toBe(1);
    expect(r.store.get(f.config.e2e.hosted.binding, "boot_enrollment")).toMatchObject({ state: "unknown", token: null });
    expect(runtime.pairingStatus(f.config.e2e.hosted.binding)).toMatchObject({ state: "enrollment_unknown", enrollment: "unknown" });
    const logs = f.core.logs(100).join("\n");
    expect(logs.match(/boot_error_enrollment_unknown/g)).toHaveLength(1);
    expect(logs).not.toContain("boot_pairing_transport_failed");
    await runtime.close();
    runtime = await HostedE2ERuntime.start(f.config, f.core);
    expect(runtime.pairingStatus(f.config.e2e.hosted.binding).state).toBe("enrollment_unknown");
    await (runtime as any).enroll(); expect(attempts).toBe(1);
  } finally { await runtime?.close(); f.close(); }
});

stockHermesTest("stock Hermes enrolls from only HOME/.local/bin with a restricted service PATH", async ({ python, upstream }) => {
  const f = fixture(); let runtime: HostedE2ERuntime | undefined, running: Awaited<ReturnType<typeof startServer>> | undefined;
  try {
    const home = join(f.config.dataDir, "home"), binary = join(home, ".local/bin/hermes");
    mkdirSync(join(home, ".local/bin"), { recursive: true });
    writeFileSync(binary, `#!${python}\nimport sys\ndef local_only(event,args):\n    if event == "socket.connect" and (not isinstance(args[1],tuple) or args[1][0] not in ("127.0.0.1","::1")): raise RuntimeError("external_socket_refused")\n    if event == "socket.getaddrinfo" and args[0] not in ("127.0.0.1","::1","localhost"): raise RuntimeError("external_dns_refused")\nsys.addaudithook(local_only)\nfrom types import SimpleNamespace\nfrom hermes_cli.gateway_enroll import cmd_gateway_enroll\ncmd_gateway_enroll(SimpleNamespace(token=None,connector_url=sys.argv[sys.argv.index("--connector-url")+1],gateway_id=sys.argv[sys.argv.index("--gateway-id")+1],wake_url=None))\n`, { mode: 0o755 });
    const env = { HOME: home, HERMES_HOME: join(home, ".hermes"), PATH: "/usr/bin:/bin", PYTHONPATH: upstream, PYTHONDONTWRITEBYTECODE: "1", NO_PROXY: "*" };
    f.config.e2e.hosted.profile = "default";
    runtime = await HostedE2ERuntime.start(f.config, f.core, {
      resolveHermes: () => resolveHermesBinary({ env }),
      // The prepared venv supports stock enrollment; its full interactive CLI
      // dependencies (rich) are absent. The entry shim calls the unchanged
      // stock enrollment command, with its real IdP and grant exchange.
      spawn: ((argv: string[], options: any) => Bun.spawn(argv, { ...options, env: { ...options.env, ...env } })) as typeof Bun.spawn,
    });
    const r = runtime as any; clearInterval(r.timer); r.schedule = () => {};
    running = await startServer(f.config, f.core, { transport: async () => runtime! });
    f.config.listen.port = Number(new URL(running.listenUrl).port);
    expect(resolveHermesBinary({ env })).toBe(binary);
    await r.enroll();
    expect(r.store.get(f.config.e2e.hosted.binding, "boot_enrollment")).toMatchObject({ state: "ok", token: null });
    expect(existsSync(join(home, ".hermes/.env"))).toBe(true);
    const logs = f.core.logs(100).join("\n");
    expect(logs).toContain("boot_enrollment_ok"); expect(logs).toContain("enrollment_redeemed");
    expect(logs).not.toContain(home);
  } finally { await running?.stop(); await runtime?.close(); f.close(); }
}, 30000);

test("missing Hermes retries at most once per exponential backoff step, capped at 60 seconds", async () => {
  const f = fixture(); let runtime: HostedE2ERuntime | undefined, tick = 0, discoveries = 0;
  try {
    runtime = await HostedE2ERuntime.start(f.config, f.core, {
      retryNow: () => tick, resolveHermes: () => { discoveries++; return null; },
      spawn: () => { throw Error("missing_binary_must_not_spawn"); },
    });
    const r = runtime as any, binding = f.config.e2e.hosted.binding; clearInterval(r.timer);
    const token = r.store.get(binding, "boot_enrollment").token;
    const delays = [1, 2, 4, 8, 16, 32, 60, 60];
    for (const [index, delay] of delays.entries()) {
      await r.enroll(); expect(discoveries).toBe(index + 1);
      tick += delay * 1000 - 1;
      await r.enroll(); expect(discoveries).toBe(index + 1); tick++;
      expect(r.store.get(binding, "boot_enrollment")).toMatchObject({ state: "pending", token });
    }
    const failures = f.core.logs(100).map(line => JSON.parse(line)).filter(log => log.code.startsWith("boot_enrollment_spawn_failed"));
    expect(failures.map(log => log.count)).toEqual(delays);
    expect(failures.every(log => log.code === "boot_enrollment_spawn_failed_hermes_not_found")).toBe(true);
    expect(f.core.logs(100).join()).not.toContain("enrollment_unknown");
  } finally { await runtime?.close(); f.close(); }
});

test("an enrollment child still running is pending, not an unknown result", async () => {
  const f = fixture(); let runtime: HostedE2ERuntime | undefined, finish!: (code: number) => void;
  try {
    runtime = await HostedE2ERuntime.start(f.config, f.core, {
      resolveHermes: () => "/fixture/hermes", spawn: (() => ({ exited: new Promise<number>(resolve => { finish = resolve; }), kill() {} })) as unknown as typeof Bun.spawn,
    });
    const r = runtime as any; clearInterval(r.timer);
    const enrolled = r.enroll();
    expect(runtime.pairingStatus(f.config.e2e.hosted.binding)).toMatchObject({ state: "pending", enrollment: "started" });
    finish(0); await enrolled;
    expect(f.core.logs(100).join()).toContain("boot_enrollment_ok");
  } finally { finish?.(0); await runtime?.close(); f.close(); }
});


test("hosted activation provides trusted offers, cancellation and membership services", async () => {
  const f = fixture(); let runtime: HostedE2ERuntime | undefined;
  const connect = spyOn(WssMailboxClient, "connect"), sent: any[] = [];
  let receivePair: (frame: any) => void;
  try {
    runtime = await HostedE2ERuntime.start(f.config, f.core);
    const r = runtime as any, binding = f.config.e2e.hosted.binding;
    clearInterval(r.timer); r.schedule = () => {};
    const phone = createIdentity(true), owner = random(32);
    const list = signList({ v: 1, binding, epoch: 1, previous: "00".repeat(32), owner_key: hex(publicKey("Ed25519", owner)), connector: r.self.device, devices: [phone.device] }, "owner", owner);
    r.store.install(list, list.body.owner_key);
    connect.mockImplementation(async () => ({ send: async (frame: unknown) => { sent.push(frame); }, receive: async () => ({ type: "list_batch", lists: [list], more: false }), close: async () => {}, subscribePairs: (receive: (frame: any) => void) => { receivePair = receive; } }) as any);
    r.port = new Application(f.core, runtime, new MediaService(f.core), () => {});
    await r.activate();
    const services = r.transport.services;
    expect(services.pairing).toBeDefined();
    expect(services.membership).toBeDefined();
    const action = { clientActionId: hex(random(16)), admin: false };
    const offer = services.pairing.requestOffer(phone.device.id, action, f.config.e2e.hosted.url);
    await services.pairOffers.deliver(offer.qr, offer.envelope);
    expect(sent).toContainEqual({ type: "pair", pair_id: offer.qr.pair_id, envelope: offer.envelope });
    const badFrame = { type: "pair", pair_id: hex(random(16)), envelope: offer.envelope };
    receivePair!(badFrame);
    await r.drainPairs();
    expect(f.core.logs(100).join()).toContain("trusted_add_bootstrap_failed");
    expect(f.core.logs(100).join()).toContain("boot_error_pair_used");
    // Commit the full inbox at once before checking the next delivery.
    r.store.transaction(() => {
      for (let i = 0; i < 128; i++) r.store.put(binding, "hosted_pair_inbox", hex(random(16)), badFrame);
    });
    expect(() => receivePair!(badFrame)).toThrow("limit_exceeded");
    expect(f.core.logs(100).join()).toContain("trusted_add_bootstrap_quota_exceeded");
    services.membership.cancel(phone.device.id, action.clientActionId);
    expect(services.membership.plan(action.clientActionId).state).toBe("cancelled");
    expect(() => services.pairing.requestOffer(phone.device.id, action, f.config.e2e.hosted.url)).toThrow("pair_used");
  } finally { connect.mockRestore(); await runtime?.close(); f.close(); }
});
