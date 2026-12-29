// SPDX-License-Identifier: MIT
import { expect, spyOn, test } from "bun:test";
import { Database } from "bun:sqlite";
import { createPrivateKey } from "node:crypto";
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { DeliveryStore } from "../src/core/store";
import { Application } from "../src/core/application";
import { MediaService } from "../src/core/media";
import type { ConnectorConfig } from "../src/core/api";
import { HostedE2ERuntime } from "../src/e2e/hosted-runtime";
import { hostedWitness, witnessStatus } from "../src/e2e/hosted-witness";
import { E2EStore } from "../src/e2e/store";
import { createIdentity, saveIdentity } from "../src/e2e/pairing";
import { WssMailboxClient } from "../src/e2e/mailbox";
import type { E2EAppTransport } from "../src/e2e/transport";
import { ActionLedger } from "../src/e2e/ledger";
import { HttpLedgerWitness } from "../src/e2e/witness";
import { C, cat, hex, publicKey, random, sha } from "../src/e2e/crypto";
import { buildEnvelope, newHeader, openEnvelope, signList, type DeviceList } from "../src/e2e/wire";
import bootVector from "../../protocol/vectors/boot-pairing-v1.json";

const configFor = (url: string, witness?: { url: string; publicKey: string }): ConnectorConfig => ({
  dataDir: ".", listen: { host: "127.0.0.1", port: 0 }, e2e: { hosted: { url, binding: "gw-test", profile: "main" }, ...(witness ? { witness } : {}) },
});
// Runtime boundary: Worker ambient types must not become connector process types.
// The actual relay modules execute unchanged under Bun over loopback below.
const { HostedLedgerWitness } = await import(new URL("../../relay/src/mailbox/witness.ts", import.meta.url).href);
const { MemoryMailboxStorage } = await import(new URL("../../relay/src/mailbox/storage.ts", import.meta.url).href);
const { C: relayC, digest } = await import(new URL("../../relay/src/mailbox/wire.ts", import.meta.url).href);

test("hosted pins require the exact trusted origin and explicit witness wins", () => {
  for (const [host, key] of [["hermes.unboundchat.net", "fda3aaec56db86b4fceb488f60485f939366aab607bd4389d9cdde27f7552433"], ["hermes-android-staging.unboundchat.net", "0d2c446adec8000a9842e03cabfb5757685fb37a1ca2ee7c90e9656f2372fdf4"]] as const) {
    expect(hostedWitness(configFor(`wss://${host}/e2e/v1`))).toEqual({ url: `https://${host}/e2e/v1/witness/gw-test`, publicKey: key });
  }
  for (const url of ["wss://constructor/e2e/v1", "wss://unknown.test/e2e/v1", "wss://hermes.unboundchat.net.evil.test/e2e/v1", "wss://hermes.unboundchat.net:444/e2e/v1", "http://hermes.unboundchat.net/e2e/v1", "wss://user@hermes.unboundchat.net/e2e/v1"]) {
    expect(hostedWitness(configFor(url))).toBeUndefined();
    expect(witnessStatus(configFor(url))).toBe("required");
  }
  const witness = { url: "https://override.test/private/path", publicKey: "11".repeat(32) };
  expect(hostedWitness(configFor("wss://hermes.unboundchat.net/e2e/v1", witness))).toEqual(witness);
  expect(witnessStatus(configFor("wss://hermes.unboundchat.net/e2e/v1", witness))).toBe("configured (override.test)");
  expect(hostedWitness({ dataDir: ".", listen: { host: "127.0.0.1", port: 0 }, e2e: { port: 0, tlsKey: "key", tlsCert: "cert" } })).toBeUndefined();
});

async function runtimeFixture(url: string, explicit?: { url: string; publicKey: string }) {
  const base = new URL("../../build/witness-checks/", import.meta.url).pathname; mkdirSync(base, { recursive: true });
  const dir = mkdtempSync(join(base, "runtime-")), core = new DeliveryStore(dir), binding = core.createBinding("main").binding.id;
  const wrapping = random(32); writeFileSync(join(dir, "e2e-wrapping.key"), wrapping, { mode: 0o600 });
  const store = new E2EStore(core.db, wrapping), self = createIdentity(), device = createIdentity(true), owner = random(32);
  const list = signList({ v: 1, binding, epoch: 1, previous: "00".repeat(32), owner_key: hex(publicKey("Ed25519", owner)), connector: self.device, devices: [device.device] }, "owner", owner);
  store.install(list, list.body.owner_key); saveIdentity(store, binding, self);
  store.put(binding, "boot_pair", "current", { state: "paired", secret: null, setup: {} });
  store.put(binding, "boot_registered", "current", true);
  const config: ConnectorConfig = { ...configFor(url, explicit), dataDir: dir, e2e: { hosted: { url, binding, profile: "main" }, ...(explicit ? { witness: explicit } : {}) } };
  const network = spyOn(WssMailboxClient, "connect").mockImplementation(async () => ({ async send() {}, async receive() { return { type: "list_batch", lists: [list], more: false }; }, async close() {} } as unknown as WssMailboxClient));
  let runtime: HostedE2ERuntime | undefined;
  try {
    runtime = await HostedE2ERuntime.start(config, core);
    // Activate deterministically through the production path, without the background timer or network.
    clearInterval(Reflect.get(runtime, "timer"));
    const app = new Application(core, runtime, new MediaService(core), () => {});
    Reflect.set(runtime, "port", app);
    await Reflect.get(runtime, "activate").call(runtime);
    const transport = Reflect.get(runtime, "transport") as E2EAppTransport;
    const scope = transport.enrollScope(device.device.id), channel = core.binding(binding).root_id;
    async function send() {
      const request_id = hex(random(16));
      const payload = { kind: "app_v3", operation: "actions", request_id, scope,
        body: { type: "send_text", channelId: channel, conversationId: channel, clientMessageId: crypto.randomUUID(), text: "private-test-only" }, preview: null };
      await transport.receive(buildEnvelope(newHeader(list, device.device.id, 1, payload), payload, list, device.signing));
      return store.outgoing(binding, self.device.id).map(e => openEnvelope(e, device.device.id, device.encryption, list)).find(m => m.request_id === request_id);
    }
    return { runtime, core, binding, send, async close() { network.mockRestore(); await runtime!.close(); store.destroy(); core.close(); rmSync(dir, { recursive: true, force: true }); } };
  } catch (error) { network.mockRestore(); await runtime?.close(); store.destroy(); core.close(); rmSync(dir, { recursive: true, force: true }); throw error; }
}

test("hosted runtime builds the pinned ledger and an encrypted send passes witness_required", async () => {
  const f = await runtimeFixture("wss://hermes.unboundchat.net/e2e/v1");
  // Never contact production and never forge a receipt for its pinned public key.
  const offline = spyOn(HttpLedgerWitness.prototype, "mirror").mockRejectedValue(Error("witness_unavailable"));
  try {
    const ledger = f.runtime.secureLedger(f.binding);
    expect(ledger).toBeDefined();
    expect(ledger!.witnessPublicKey).toBe("fda3aaec56db86b4fceb488f60485f939366aab607bd4389d9cdde27f7552433");
    expect((ledger!.witness as HttpLedgerWitness).url).toBe(`https://hermes.unboundchat.net/e2e/v1/witness/${f.binding}`);
    expect((await f.send()).body.code).toBe("witness_unavailable");
    expect(f.core.count("queue", f.binding)).toBe(1);
    expect(f.runtime.pairingStatus(f.binding).witness).toBe("hosted (hermes.unboundchat.net)");
    expect(f.core.logs(100).join("\n")).toContain("boot_witness_hosted");
  } finally { offline.mockRestore(); await f.close(); }
});
test("unknown hosted origin keeps actions blocked with a diagnostic event", async () => {
  const f = await runtimeFixture("wss://unknown.test/e2e/v1");
  try {
    expect(f.runtime.secureLedger(f.binding)).toBeUndefined();
    expect((await f.send()).body.code).toBe("witness_required");
    expect(f.core.count("queue", f.binding)).toBe(0);
    expect(f.core.logs(100).join("\n")).toContain("boot_witness_required");
    expect(f.core.logs(100).join("\n")).toContain('"code":"witness_required"');
  } finally { await f.close(); }
});
test("explicit witness overrides the hosted pin in the running ledger and diagnostics", async () => {
  const explicit = { url: "https://override.test/private", publicKey: "11".repeat(32) }, f = await runtimeFixture("wss://hermes.unboundchat.net/e2e/v1", explicit);
  try {
    expect(f.runtime.secureLedger(f.binding)!.witnessPublicKey).toBe(explicit.publicKey);
    expect((f.runtime.secureLedger(f.binding)!.witness as HttpLedgerWitness).url).toBe(explicit.url);
    expect(f.runtime.pairingStatus(f.binding).witness).toBe("configured (override.test)");
    expect(f.core.logs(100).join("\n")).toContain("boot_witness_configured");
  } finally { await f.close(); }
});

test("connector and relay hash the protocol signed-list vector identically", async () => {
  expect(C(bootVector.commit.list)).toEqual(relayC(bootVector.commit.list));
  const hash = "4ea6bdb3949fe97b3dd69d35856d470c01c0da55ce9b04eca6fc4ef02ba41707";
  expect(hex(sha(C(bootVector.commit.list)))).toBe(hash);
  expect(await digest(relayC(bootVector.commit.list))).toBe(hash);
});

test("real ActionLedger and HttpLedgerWitness mirror accept-dispatch-ack; whole-store rollback is blocked", async () => {
  const db = new Database(":memory:"), key = random(32), store = new E2EStore(db, key), binding = "gw-cross-stack";
  const self = createIdentity(), device = createIdentity(true), owner = random(32), seed = random(32);
  const list = signList({ v: 1, binding, epoch: 1, previous: "00".repeat(32), owner_key: hex(publicKey("Ed25519", owner)), connector: self.device, devices: [device.device] }, "owner", owner);
  store.install(list, list.body.owner_key);
  const pkcs8 = createPrivateKey({ key: Buffer.from(cat(Buffer.from("302e020100300506032b657004220420", "hex"), seed)), format: "der", type: "pkcs8" }).export({ type: "pkcs8", format: "pem" }).toString();
  const witnessStore = new MemoryMailboxStorage(), witness = new HostedLedgerWitness(witnessStore, () => list as DeviceList & { signer: "owner" }, () => pkcs8);
  const server = Bun.serve({ hostname: "127.0.0.1", port: 0, fetch: (request: Request) => witness.fetch(request, binding) });
  const ledger = new ActionLedger(store, binding, new HttpLedgerWitness(`http://127.0.0.1:${server.port}/e2e/v1/witness/${binding}`, self), hex(publicKey("Ed25519", seed)));
  const identity = { binding, root: "root", namespace: "clientMessageId" as const, id: "one" };
  // Surviving backup is the complete older encrypted state, not just a changed head pointer.
  const snapshot = db.query("SELECT * FROM e2e_state").all() as { binding: string; kind: string; id: string; revision: number; sealed: Uint8Array }[];
  try {
    await ledger.verifyLive();
    ledger.accept(identity, { text: "content-only-on-connector" }, () => ({ accepted: true }));
    await ledger.mirror(); expect((witnessStore.get("witness:v1:head") as { through: number }).through).toBe(1);
    expect(await ledger.beginDispatch(identity)).toBe(true);
    expect((witnessStore.get("witness:v1:head") as { through: number }).through).toBe(2);
    ledger.transition(identity, "acknowledged"); await ledger.mirror(); await ledger.verifyLive();
    expect((witnessStore.get("witness:v1:head") as { through: number }).through).toBe(3);
    db.transaction(() => {
      db.exec("DELETE FROM e2e_state");
      for (const row of snapshot) db.query("INSERT INTO e2e_state VALUES(?,?,?,?,?)").run(row.binding, row.kind, row.id, row.revision, row.sealed);
    })();
    await expect(ledger.verifyLive()).rejects.toThrow("recovery_blocked");
    expect(store.get(binding, "restore_blocked")).toBe(true);
    expect(() => ledger.accept({ ...identity, id: "new" }, {}, () => true)).toThrow("recovery_blocked");
    expect(JSON.stringify(witnessStore.scan("", 100))).not.toContain("content-only-on-connector");
  } finally { await server.stop(true); store.destroy(); db.close(); }
});
