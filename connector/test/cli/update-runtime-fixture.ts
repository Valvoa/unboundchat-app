// SPDX-License-Identifier: MIT
import { networkInterfaces, tmpdir } from 'node:os';
import { afterEach, expect } from "bun:test";
import { Database } from "bun:sqlite";
import { LocalMailbox } from "../../src/e2e/mailbox";
import { randomBytes, randomInt, generateKeyPairSync, createHash, sign as releaseSign } from "node:crypto";
import { chmod, chown, copyFile, mkdir, mkdtemp, readFile, readdir, rm, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { existsSync, readFileSync } from "node:fs";
import { createServer } from "node:net";
import type { ConnectorConfig } from "../../src/core/api";
import { DeliveryStore } from "../../src/core/store";
import { E2EStore } from "../../src/e2e/store";
import { createIdentity, saveIdentity, loadIdentity, PairingSessions } from "../../src/e2e/pairing";
import { BootPairingSession } from "../../src/e2e/boot-pairing";
import { bootProofs } from "../../src/e2e/boot-protocol";
import { bootstrapEnvelope, domain, openBootstrap, signList } from "../../src/e2e/wire";
import { codeHash, signCodeMessage } from "../../src/e2e/trusted-add-code-wire";
import { C, cat, hex, sha, sign, unhex } from "../../src/e2e/crypto";
import { execute, renderUnit, type Execute } from "../../src/cli/install";
import { updateInstalled } from "../../src/cli/update";

const cleanups = new Set<() => Promise<void>>();
afterEach(async () => { for (const cleanup of cleanups) { await cleanup(); cleanups.delete(cleanup); } }, 30000);

const pickedPorts = new Set<number>();

/** Up to 50 new random numbers which the system never assigns by itself. */
function* randomPorts() {
  const path = "/proc/sys/net/ipv4/ip_local_port_range";
  const [low, high] = (existsSync(path) ? readFileSync(path, "utf8") : "32768 65535").trim().split(/\s+/).map(Number);
  for (let attempt = 0; attempt < 50; attempt++) {
    const port = randomInt(10000, 32768);
    if ((port >= low! && port <= high!) || pickedPorts.has(port)) continue;
    pickedPorts.add(port);
    yield port;
  }
}

/** False when the number is in use; a wildcard host covers every address of its family. */
function canListen(options: { host: string; port: number; ipv6Only?: boolean }) {
  return new Promise<boolean>((resolve, reject) => {
    const server = createServer();
    server.once("error", (error: NodeJS.ErrnoException) => error.code === "EADDRINUSE" ? resolve(false) : reject(error));
    server.listen({ ...options, exclusive: true }, () => server.close(error => error ? reject(error) : resolve(true)));
  });
}

/**
 * Doctor fails on a listener with the same number on any address. Another
 * process that asks the system for any port can get such a number even while
 * this one is held on loopback, so the number must come from outside that range.
 */
export async function freePort(candidates: Iterable<number> = randomPorts()) {
  const ipv6 = Object.values(networkInterfaces()).some(addresses => addresses?.some(address => address.family === "IPv6"));
  for (const port of candidates)
    if (await canListen({ host: "0.0.0.0", port }) && (!ipv6 || await canListen({ host: "::", port, ipv6Only: true }))) return port;
  throw Error("test_port_unavailable");
}

/** The real entrypoint and runtime, bundled with only the release version changed. */
export async function binary(version: string, interpreter = process.execPath, fault?: { boundary: string; marker: string }) {
  const result = await Bun.build({ entrypoints: [join(import.meta.dir, "../../src/cli/main.ts")], target: "bun", plugins: [{ name: "test-release-version", setup(build) {
    if (fault) build.onLoad({ filter: /\/src\/(core\/store|e2e\/store|e2e\/transport|e2e\/mailbox|e2e\/runtime)\.ts$/ }, async args => {
      let contents = await readFile(args.path, "utf8");
      // A source change must fail the bundle, never silently remove a fault.
      const replace = (target: string, replacement: string) => {
        const first = contents.indexOf(target);
        if (first < 0 || contents.indexOf(target, first + target.length) >= 0)
          throw Error(`test_fault_target_not_unique: ${fault.boundary}: ${args.path}: ${JSON.stringify(target)}`);
        contents = contents.replace(target, replacement);
      };
      const barrier = `if (require("node:fs").existsSync(${JSON.stringify(fault.marker + ".armed")})) { require("node:fs").writeFileSync(${JSON.stringify(fault.marker)}, "ready"); Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0); }`;
      // The embedded production adapter normally calls its mailbox in-process.
      // Route this one case over its real TLS listener so a write can finish
      // while the server's admission callback is still queued on the same loop.
      if (args.path.endsWith("/e2e/runtime.ts") && fault.boundary === "socket_after_send") {
        replace('import { LocalMailbox, type MailboxClient }', 'import { LocalMailbox, WssMailboxClient, type MailboxClient }');
        replace("      const client = await this.mailbox.connect(binding, entry.self);", '      const client = await WssMailboxClient.connect(this.url, binding, entry.self, undefined, readFileSync(this.config.e2e!.tlsCert!, "utf8"));');
        // The serve banner and stock handshake can precede transport creation.
        // Hold the first flush asynchronously so the test can publish through
        // the initialized transport before or after startup admission.
        replace("await transport.flush();", `require("node:fs").writeFileSync(${JSON.stringify(fault.marker + ".startup-ready")}, "ready"); while (!require("node:fs").existsSync(${JSON.stringify(fault.marker + ".startup-release")})) await Bun.sleep(10); await transport.flush(); require("node:fs").writeFileSync(${JSON.stringify(fault.marker + ".startup")}, "ready");`);
      }
      // Startup snapshots also occupy sequences > 1. Only the synthetic final
      // answer is the delivery whose socket write this fault must interrupt.
      if (args.path.endsWith("/e2e/mailbox.ts") && fault.boundary === "socket_after_send")
        replace("this.#socket.send(canonical(frame));", `this.#socket.send(canonical(frame)); if (frame.type === "publish" && (frame.envelope as Envelope).header.notify_class === "answer") { ${barrier} }`);
      if (args.path.endsWith("/core/store.ts") && fault.boundary === "log_before_commit")
        replace("addEvent(event: DurableEvent, delivery: unknown = null): void {", `addEvent(event: DurableEvent, delivery: unknown = null): void { ${barrier}`);
      if (args.path.endsWith("/core/store.ts") && ["log_during_commit", "log_after_commit"].includes(fault.boundary)) {
        const test = `this.db.query("SELECT COUNT(*) AS n FROM events").get().n > 0`;
        replace("return this.db.transaction(fn).immediate();", fault.boundary === "log_during_commit"
          ? `return this.db.transaction(() => { const result = fn(); if (${test}) { ${barrier} } return result; }).immediate();`
          : `const result = this.db.transaction(fn).immediate(); if (${test}) { ${barrier} } return result;`);
      }
      if (args.path.endsWith("/e2e/store.ts") && fault.boundary === "enqueue_during_commit") {
        // Keep quota seeding and transaction ownership intact. Stop after the
        // caller writes its envelopes, while the current callback is uncommitted.
        const call = "      return fn();\n    }).immediate(); }";
        replace(call, `      const result = fn(); if (this.db.query("SELECT COUNT(*) AS n FROM e2e_envelopes WHERE outgoing=1").get().n > 1 && this.db.query("SELECT COUNT(*) AS n FROM events").get().n > 0) { ${barrier} } return result;\n    }).immediate(); }`);
      }
      if (args.path.endsWith("/e2e/store.ts") && fault.boundary === "receive_during_commit")
        replace("this.advance(h, digest, wire, false);", `this.advance(h, digest, wire, false); { ${barrier} }`);
      if (args.path.endsWith("/e2e/transport.ts") && ["receive_before_commit", "receive_after_commit"].includes(fault.boundary)) {
        const call = "const result = this.store.receive(envelope, this.self);";
        replace(call, fault.boundary === "receive_before_commit" ? `{ ${barrier} } ${call}` : `${call} { ${barrier} }`);
      }
      if (args.path.endsWith("/e2e/mailbox.ts") && fault.boundary === "mailbox_during_commit") {
        const call = 'this.db.query("INSERT INTO mb_envelopes VALUES(?,?,?,?,?,?,?,?)").run(session.binding, session.endpoint, e.header.id, e.header.epoch, e.header.seq, hash, wire, expires);';
        replace(call, `${call} if (e.header.seq > 1) { ${barrier} }`);
      }
      if (args.path.endsWith("/e2e/mailbox.ts") && fault.boundary === "mailbox_after_commit")
        replace("if (response)\n      this.messages.push", `if (frame.type === "publish" && (frame.envelope as Envelope).header.seq > 1) { ${barrier} } if (response)\n      this.messages.push`);
      if (args.path.endsWith("/e2e/transport.ts") && ["socket_before_send", "stored_after_reply"].includes(fault.boundary)) {
        const call = '          await this.mailbox.send({ type: "publish", envelope });';
        replace(call, fault.boundary === "socket_before_send" ? `if (this.store.db.query("SELECT COUNT(*) AS n FROM events").get().n > 0) { ${barrier} } ${call}` : `${call} if (this.store.db.query("SELECT COUNT(*) AS n FROM events").get().n > 0) { ${barrier} }`);
      }
      if (args.path.endsWith("/e2e/transport.ts") && fault.boundary === "receive_after_ack") {
        contents = `const testAckIds = new Set<string>();\n${contents}`;
        // Keep real ACK bookkeeping and stop after each possible socket write.
        // Each source injection must still match exactly once.
        const enqueue = "const envelope = this.store.enqueue(this.binding,this.self,row.value.ack);";
        replace(enqueue, `${enqueue} testAckIds.add(envelope.header.id);`);
        const stopAfterAck = `if (testAckIds.has(envelope.header.id)) { ${barrier} }`;
        const publish = '          await this.mailbox.send({ type: "publish", envelope });';
        replace(publish, `${publish} ${stopAfterAck}`);
        const publishWindow = 'for (const envelope of envelopes) await this.mailbox.send({ type: "publish", envelope });';
        replace(publishWindow, `for (const envelope of envelopes) { await this.mailbox.send({ type: "publish", envelope }); ${stopAfterAck} }`);
        const bufferedAck = 'await this.mailbox.sendBufferedAcknowledgement(envelope, this.onError, this.services.receiptTimeoutMs);';
        replace(bufferedAck, `${bufferedAck} ${stopAfterAck}`);
      }
      return { contents, loader: "ts" };
    });
    build.onLoad({ filter: /\/src\/version\.ts$/ }, () => ({ contents: `export const VERSION = ${JSON.stringify(version)};`, loader: "ts" }));
  } }] });
  if (!result.success) throw Error(`test_bundle_failed: ${result.logs.map(log => log.message).join("\n")}`);
  return Buffer.from(`#!${interpreter}\n${await result.outputs[0]!.text()}`);
}

/** Fixed setup operation names a caller may report when the fixture never returns. */
export type RuntimeSetupOperation =
  "temp_root" | "build_binaries" | "write_install" | "release_server" | "load_vector" | "pair_identity" |
  "free_ports" | "provision_mailbox" | "tls_certificate" | "write_config" | "service_account" | "start_daemon";

export async function runtimeFixture({ hosted, system = false, version = "0.2.20", dollarPath = false, faultBoundary, setupStep = () => {} }: { hosted: boolean; system?: boolean; version?: string; dollarPath?: boolean; faultBoundary?: string; setupStep?: (operation: RuntimeSetupOperation) => void }) {
  setupStep("temp_root");
  const root = await mkdtemp(join(tmpdir(), dollarPath ? "connector-runtime-$vault-" : "connector-runtime-update-"));
  let service: ReturnType<typeof Bun.spawn> | undefined;
  let releaseServer: ReturnType<typeof Bun.serve> | undefined;
  const updates = new Set<Promise<void>>(), closeCallbacks = new Set<() => void>();
  let closing: Promise<void> | undefined;
  function trackUpdate(action: () => Promise<void>) {
    if (closing) throw Error("test_fixture_closing");
    const update = action();
    updates.add(update);
    // Keep the original rejection for the caller while also observing updates
    // whose test has timed out before cleanup begins.
    void update.then(() => { updates.delete(update); }, () => { updates.delete(update); });
    return update;
  }
  const cleanup = () => closing ??= (async () => {
    // Bun can enter afterEach while the timed-out test is still awaiting work.
    // Its servers, daemon and files must survive until that work settles.
    await Promise.allSettled(updates);
    if (service) { service.kill("SIGKILL"); await service.exited; service = undefined; }
    for (const callback of closeCallbacks) callback();
    releaseServer?.stop(true);
    await rm(root, { recursive: true, force: true });
  })();
  cleanups.add(cleanup);
  const target = join(root, "unbound-connector"), config = join(root, "config.json"), unit = join(root, "unit.service"), dataDir = join(root, "data");
  await chmod(root, 0o755); await mkdir(dataDir, { mode: 0o700 });
  const keys = generateKeyPairSync("ed25519"), pem = keys.publicKey.export({ type: "spki", format: "pem" }).toString();
  // Private checkout ancestors need not be traversable by the service user.
  // /proc/self/cwd addresses only this fixture after the manager sets cwd,
  // without changing checkout/home permissions or writing outside the tree.
  if (system) { await copyFile(process.execPath, join(root, "bun")); await chmod(join(root, "bun"), 0o755); }
  const interpreter = system ? "/proc/self/cwd/bun" : process.execPath;
  setupStep("build_binaries");
  const oldBinary = await binary("0.2.19", interpreter, faultBoundary ? { boundary: faultBoundary, marker: join(root, "fault-boundary") } : undefined), newBinary = await binary(version, interpreter);
  // writeFile's mode is filtered by the caller's umask; installs are 0755.
  setupStep("write_install");
  await writeFile(target, oldBinary); await chmod(target, 0o755);
  await writeFile(target + ".release-public.pem", pem); await chmod(target + ".release-public.pem", 0o644);
  setupStep("release_server");
  const releases = releaseServer = Bun.serve({ hostname: "127.0.0.1", port: 0, fetch(request) {
    const path = new URL(request.url).pathname;
    const pointer = Buffer.from(JSON.stringify({ version: "0.2.20", issuedAt: "2026-10-29T00:00:00.000Z" }));
    const manifest = Buffer.from('{\n  "version": "0.2.20",\n  "hermesMinVersion": "0.22.2",\n  "createdAt": "2026-10-29T00:00:00Z",\n  "artifacts": [\n' + ["x64", "arm64"].map(arch => `    {"name":"unbound-connector-linux-${arch}","sha256":"${createHash("sha256").update(newBinary).digest("hex")}","size":${newBinary.length}}`).join(",\n") + '\n  ]\n}\n');
    if (path === "/latest.json") return new Response(pointer);
    if (path === "/latest.json.sig") return new Response(releaseSign(null, pointer, keys.privateKey));
    if (path.endsWith("manifest.json.sig")) return new Response(releaseSign(null, manifest, keys.privateKey));
    if (path.endsWith("manifest.json")) return new Response(manifest);
    if (path.includes("unbound-connector-linux-")) return new Response(newBinary);
    // Hosted mailbox probes stay on loopback and cannot contact external hosts.
    return new Response(null, { status: 503 });
  } });
  setupStep("load_vector");
  const vector = await Bun.file(new URL("../../../protocol/vectors/boot-pairing-v1.json", import.meta.url)).json();
  const binding = `gw-byoc-${vector.commit.transcript.setup.operation_id}`, self = createIdentity();
  const phone = { device: vector.commit.transcript.setup.device, signing: unhex(vector.fixture_seeds.device), encryption: unhex(vector.fixture_seeds.device) };
  const issued = Date.now();
  const setup = { ...structuredClone(vector.commit.transcript.setup), provider: "manual", binding, url: `wss://127.0.0.1:${releases.port}/e2e/v1`, issued, expires: issued + 600000 };
  setupStep("pair_identity");
  const core = new DeliveryStore(dataDir), wrappingKey = randomBytes(32);
  await writeFile(join(dataDir, "e2e-wrapping.key"), wrappingKey, { mode: 0o600 });
  const store = new E2EStore(core.db, wrappingKey); wrappingKey.fill(0);
  const input = { setup, secret: vector.secret, candidate_token: "33".repeat(32), setup_signature: hex(sign(phone.signing, cat(domain("boot-setup"), C(setup)))) };
  let credentials: ReturnType<DeliveryStore["redeem"]>;
  try {
    const created = core.createBinding("default", binding); credentials = core.redeem(created.enrollmentToken, binding); saveIdentity(store, binding, self);
    const session = new BootPairingSession(store, self, binding, code => core.log(code));
    session.import(input);
    const body = { setup_hash: hex(sha(C(setup))), server_id: `manual-${setup.operation_id}` };
    const announcement = session.announce({ ...body, signature: hex(sign(phone.signing, cat(domain("boot-server"), C(body)))) });
    const proof = openBootstrap(announcement, binding, phone, self.device).body;
    const list = signList({ v: 1, binding, epoch: 1, previous: "00".repeat(32), owner_key: setup.owner_key, connector: self.device, devices: [phone.device] }, "owner", unhex(vector.fixture_seeds.owner));
    session.receive(bootstrapEnvelope(binding, { kind: "boot_pairing_v1", operation: "commit", body: { ...proof, device_proof: bootProofs(proof.transcript, unhex(input.secret), Date.now()).device_proof, device_signature: hex(sign(phone.signing, cat(domain("boot-transcript"), C(proof.transcript)))), list } }, phone, self.device));
    store.put(binding, "boot_enrollment", "current", { state: "ok", token: null });
  } finally { store.destroy(); core.close(); }
  setupStep("free_ports");
  const configData: ConnectorConfig = { dataDir, listen: { host: "127.0.0.1", port: await freePort() }, e2e: hosted ? { hosted: { url: setup.url, binding, profile: "default" } } : { port: await freePort(), tlsKey: join(root, "key.pem"), tlsCert: join(root, "cert.pem") } };
  if (!hosted) {
    setupStep("provision_mailbox");
    const path = join(dataDir, "mailbox.sqlite");
    await writeFile(path, "", { mode: 0o600 });
    const db = new Database(path), mailbox = new LocalMailbox(db, `https://127.0.0.1:${configData.e2e!.port}`);
    try {
      mailbox.provision({ binding, connector: self.device, expires: Date.now() + 600000 });
      const client = await mailbox.connect(binding, self);
      const endpoint = new DeliveryStore(dataDir), sealed = new E2EStore(endpoint.db, await readFile(join(dataDir, "e2e-wrapping.key")));
      try { await client.send({ type: "register", list: sealed.list(binding) }); await client.receive(); }
      finally { await client.close(); sealed.destroy(); endpoint.close(); }
    } finally { db.close(); }
  }
  if (!hosted) {
    setupStep("tls_certificate");
    const result = await execute(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", join(root, "key.pem"), "-out", join(root, "cert.pem"), "-subj", "/CN=localhost", "-addext", "subjectAltName=IP:127.0.0.1", "-days", "1"]);
    expect(result.code).toBe(0);
  }
  setupStep("write_config");
  const runtimeConfig = system ? { ...configData, dataDir: "/proc/self/cwd/data", e2e: hosted ? configData.e2e : { port: configData.e2e!.port, tlsKey: "/proc/self/cwd/key.pem", tlsCert: "/proc/self/cwd/cert.pem" } } : configData;
  await writeFile(config, JSON.stringify(runtimeConfig), { mode: 0o600 });
  await writeFile(unit, renderUnit(configData, config, target, system, false), { mode: 0o644 });
  if (system) {
    setupStep("service_account");
    const uid = await execute(["id", "-u", "unbound-connector"]), gid = await execute(["id", "-g", "unbound-connector"]);
    expect(uid.code, "root runtime cases require the installed dedicated service account").toBe(0); expect(gid.code).toBe(0);
    for (const file of [config, ...hosted ? [] : [join(root, "key.pem"), join(root, "cert.pem")], dataDir, ...(await readdir(dataDir)).map(name => join(dataDir, name))]) await chown(file, Number(uid.stdout.trim()), Number(gid.stdout.trim()));
  }
  const owner = (args: string[]) => system ? ["runuser", "-u", "unbound-connector", "--", target, ...args] : [target, ...args];
  const lines: string[] = [], calls: string[][] = [];
  const command = (argv: readonly string[]) => {
    const mapped = argv.map(arg => system && arg.startsWith(root + "/") ? "/proc/self/cwd" + arg.slice(root.length) : arg);
    if (system && mapped[0] === "runuser") mapped.splice(3, 0, "--preserve-environment");
    return mapped;
  };
  const environment = { ...process.env, HOME: system ? "/proc/self/cwd" : root };
  const invoke: Execute = async argv => {
    const child = Bun.spawn(command(argv), { cwd: root, env: environment, stdout: "pipe", stderr: "ignore", stdin: "ignore" });
    const timer = setTimeout(() => child.kill(), 15000);
    try { const [code, stdout] = await Promise.all([child.exited, new Response(child.stdout).text()]); return { code, stdout }; }
    finally { clearTimeout(timer); }
  };
  let restarts = 0, starts = 0, readyAfter = 0;
  async function stop(signal: "SIGTERM" | "SIGKILL" = "SIGTERM") {
    if (!service) return;
    const child = service, timer = setTimeout(() => child.kill("SIGKILL"), 3000);
    try {
      child.kill(signal); await child.exited; clearTimeout(timer); service = undefined;
      // These IPC paths belong to the joined child, not the durable state under
      // test. A SIGKILL cannot unlink them; the fixture owns that OS cleanup.
      await rm(join(dataDir, "control.sock"), { force: true });
      await rm(join(dataDir, "pairing.sock"), { force: true });
    } finally { clearTimeout(timer); }
  }
  async function waitReady() {
    const db = new Database(join(dataDir, "delivery.sqlite"), { readonly: true });
    const deadline = performance.now() + 60_000;
    try {
      const ready = db.query<{ count: number }, [number]>("SELECT count FROM ops WHERE sequence>? AND code='encrypted_runtime_ready' ORDER BY sequence DESC LIMIT 1");
      for (;;) {
        const event = ready.get(readyAfter);
        if (event) { expect(event.count).toBe(1); return; }
        if (!service || service.exitCode !== null) throw Error("test_daemon_exited_before_recovery_ready");
        if (performance.now() >= deadline) throw Error("test_daemon_recovery_readiness_timed_out");
        await Bun.sleep(10);
      }
    } finally { db.close(); }
  }
  async function start() {
    await stop();
    const db = new Database(join(dataDir, "delivery.sqlite"), { readonly: true });
    try { readyAfter = (db.query<{ n: number }, []>("SELECT COALESCE(MAX(sequence),0) AS n FROM ops").get()!).n; }
    finally { db.close(); }
    const child = Bun.spawn(command(owner(["serve", "--config", config])), { cwd: root, env: environment, stdout: "pipe", stderr: "pipe" });
    service = child;
    const errors = new Response(child.stderr).text();
    // Startup is signalled by the real serve entrypoint only after runtime open.
    const output = child.stdout.getReader(), decoder = new TextDecoder();
    let pending = "";
    try {
      for (;;) {
        const part = await output.read();
        if (part.done) throw Error(`test_daemon_start_failed: exit=${await child.exited}: ${await errors}`);
        pending += decoder.decode(part.value, { stream: true });
        if (pending.split("\n").includes("Connector started. Press Ctrl+C to stop.")) break;
        if (pending.length > 65536) throw Error("test_daemon_start_output_limit");
      }
    } finally { output.releaseLock(); }
    // The socket fault intentionally holds the first flush until the caller
    // releases it. Its test owns that readiness barrier instead.
    const heldStartup = faultBoundary === "socket_after_send" && starts === 0;
    starts++;
    if (!hosted && !heldStartup) await waitReady();
    return { code: 0, stdout: "" };
  }
  const run: Execute = async argv => {
    calls.push([...argv]);
    if (argv[0] !== "systemctl") return invoke(argv);
    if (argv.includes("--property=FragmentPath")) return { code: 0, stdout: unit };
    if (argv.includes("--property=NeedDaemonReload")) return { code: 0, stdout: "no" };
    if (argv.includes("restart")) { restarts++; return start(); }
    if (argv.includes("is-active")) return { code: service && service.exitCode === null ? 0 : 1, stdout: "" };
    return { code: 0, stdout: "" };
  };
  async function status() {
    const result = await run(owner(["status", "--json", "--config", config]));
    expect(result.code).toBe(0); return JSON.parse(result.stdout);
  }
  setupStep("start_daemon");
  expect((await start()).code, "real serve must start with the committed pairing store").toBe(0);
  return { root, target, config, unit, configData, oldBinary, newBinary, lines, calls, stop, start, run, binding, self, phone, credentials: credentials!, restarts: () => restarts,
    trackUpdate, waitReady,
    onClose(callback: () => void) { closeCallbacks.add(callback); },
    update(extra = {}) { return trackUpdate(() => updateInstalled({ target, config, unit, system, out: line => lines.push(line), run, base: `http://127.0.0.1:${releases.port}`, healthAttempts: 1, ...extra })); },
    async codeOffer() {
      // Write a real rev-6 offer into the daemon's shared sealed store. The
      // daemon's ordinary hosted status must discover it without a restart.
      const mutate = <T>(fn: (pairing: PairingSessions, sealed: E2EStore) => T): T => {
        const db = new DeliveryStore(dataDir), key = readFileSync(join(dataDir, "e2e-wrapping.key"));
        const sealed = new E2EStore(db.db, key); key.fill(0);
        try { return fn(new PairingSessions(sealed, binding, loadIdentity(sealed, binding)), sealed); }
        finally { sealed.destroy(); db.close(); }
      };
      const clientActionId = randomBytes(16).toString("hex");
      const pairId = mutate((pairing, sealed) => {
        const list = sealed.list(binding), id = () => randomBytes(16).toString("hex");
        const request = { extension: "trusted_add_code_v1", revision: 6, origin: new URL(setup.url).origin.replace(/^wss:/, "https:"), locator: "AB", record_id: id(), record_salt: id(), binding, requester: phone.device.id, clientActionId, epoch: list.body.epoch, list_hash: codeHash(list), owner_key: list.body.owner_key, admin: false };
        return pairing.code.offer(phone.device.id, { request, owner_signature: signCodeMessage("offer-request", request, unhex(vector.fixture_seeds.owner)).signature }, setup.url).pair_id;
      });
      return { end: () => mutate(pairing => pairing.code.cancel(phone.device.id, { pair_id: pairId, clientActionId, reason: "user_cancelled" })) };
    },
    status,
    async preserved() {
      expect(await readFile(config, "utf8")).toBe(JSON.stringify(runtimeConfig));
      const state = await status();
      const installed = await run(owner(["version"]));
      expect(installed.stdout.trim()).toBe(`unbound-connector ${state.version}`);
      expect(state.bindings[0].id).toBe(binding);
      expect(state.bindings[0].pairing.state).toBe("paired");
      expect(state.bindings[0].pairing.devices).toEqual([`SHA256:${hex(sha(unhex(phone.device.sign_key)))}`]);
      // Independently reopen the sealed identity using the retained on-disk key.
      const reopened = new DeliveryStore(dataDir), key = await readFile(join(dataDir, "e2e-wrapping.key"));
      const sealed = new E2EStore(reopened.db, key); key.fill(0);
      try { expect(loadIdentity(sealed, binding).device).toEqual(self.device); expect(sealed.list(binding).body.devices).toEqual([phone.device]); }
      finally { sealed.destroy(); reopened.close(); }
      if (system) expect(calls.filter(argv => argv.includes("status") || argv.includes("doctor")).every(argv => argv.slice(0, 4).join(" ") === "runuser -u unbound-connector --")).toBe(true);
    },
    async close() { await cleanup(); cleanups.delete(cleanup); },
  };
}
