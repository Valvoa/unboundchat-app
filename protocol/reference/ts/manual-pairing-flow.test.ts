// SPDX-License-Identifier: MIT
import { expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, existsSync } from "node:fs";
import { timingSafeEqual } from "node:crypto";
import { join } from "node:path";
import { Database } from "bun:sqlite";
import { BootPairingMailbox } from "../../../relay/src/mailbox/boot-pairing";
import { BootAllocationGrants } from "../../../relay/src/mailbox/boot-grants";
import { MemoryMailboxStorage } from "../../../relay/src/mailbox/storage";
import { Mailbox } from "../../../relay/src/mailbox/mailbox";
import { DeviceKeyAuthProvider } from "../../../relay/src/mailbox/auth";
import { encodeManualPairingCode } from "./manual-pairing";
import { bootProofs, verifyBootProof, verifyBootCommit } from "./boot-pairing";
import { createIdentity, loadIdentity } from "../../../connector/src/e2e/pairing";
import { HostedE2ERuntime } from "../../../connector/src/e2e/hosted-runtime";
import { DeliveryStore } from "../../../connector/src/core/store";
import { E2EStore } from "../../../connector/src/e2e/store";
import { BootPairingSession } from "../../../connector/src/e2e/boot-pairing";
import { runCli } from "../../../connector/src/cli/main";
import { C, cat, hex, sha, sign, random, unhex } from "../../../connector/src/e2e/crypto";
import { bootstrapEnvelope, domain, openBootstrap } from "../../../connector/src/e2e/wire";

test("manual reference phone reserve → installer config → hosted import → real relay genesis → verified phone pin", async () => {
  // Workerd exposes this constant-time primitive on SubtleCrypto; Bun exposes
  // the same primitive through node:crypto. Keep the shim local to this test.
  const original = Object.getOwnPropertyDescriptor(crypto.subtle, "timingSafeEqual");
  Object.defineProperty(crypto.subtle, "timingSafeEqual", { configurable: true, value: timingSafeEqual });
  const now = Date.now(), operation = hex(random(16)), binding = `gw-byoc-${operation}`;
  const phone = createIdentity(), owner = createIdentity(); phone.device.admin = true;
  const secret = random(32), relayState = new MemoryMailboxStorage(), grants = new BootAllocationGrants(new MemoryMailboxStorage());
  const relay = new BootPairingMailbox(relayState);
  const setup = { extension: "boot_pairing_v1" as const, mode: "e2e_v1" as const, url: "wss://mailbox.example/e2e/v1", operation_id: operation, binding, pair_id: hex(random(16)), issued: now, expires: now + 600000, owner_key: owner.device.sign_key, device: phone.device, device_nonce: hex(random(32)), provider: "manual" as const };
  const signature = (label: string, value: unknown, self = phone) => hex(sign(self.signing, cat(domain(label), C(value))));
  const setupSignature = signature("boot-setup", setup);
  const request = async (operation: string, body: unknown) => await relay.request({ extension: "boot_pairing_v1", operation, body }, "https://mailbox.example", async (scope, grant) => {
    const account = "synthetic-manual-account";
    return grant === undefined ? { account, candidateHash: "", ...grants.mint({ ...scope, account }) } : { account, candidateHash: await grants.consume({ ...scope, account }, grant) };
  }) as any;
  const grant = await request("grant", { setup, setup_signature: setupSignature });
  await request("reserve", { setup, setup_signature: setupSignature, grant: grant.grant });
  const server = { setup_hash: hex(sha(C(setup))), server_id: `manual-${operation}` };
  await request("server", { ...server, signature: signature("boot-server", server) });
  const code = await encodeManualPairingCode({ origin: "https://mailbox.example", operationId: operation, setupHash: server.setup_hash, secret: hex(secret), candidateToken: grant.candidate_token, expires: setup.expires }, now);
  const base = new URL("../../../build/manual-pairing-tests/", import.meta.url).pathname;
  mkdirSync(base, { recursive: true });
  const home = mkdtempSync(join(base, "flow-"));
  const logs: string[] = [];
  let core: DeliveryStore | undefined, db: Database | undefined, store: E2EStore | undefined;
  try {
    const http = (async (url, init) => {
      expect(String(url)).toBe(`https://mailbox.example/e2e/v1?binding=${binding}`);
      const frame = JSON.parse(Buffer.from(init!.body as Uint8Array).toString("utf8"));
      return Response.json(await request(frame.operation, frame.body));
    }) as typeof fetch;
    // Same install implementation used after install.sh verifies its binary.
    expect(await runCli(["install", "--user", "--code", code], { home, request: http, execute: async () => ({ code: 0, stdout: "" }), stdout: s => logs.push(s), stderr: s => logs.push(s) })).toBe(0);
    const config = JSON.parse(readFileSync(join(home, ".config/unbound-connector/config.json"), "utf8"));
    const bootPairFile = join(config.dataDir, "boot-pair.json");
    core = new DeliveryStore(config.dataDir);
    const runtime = await HostedE2ERuntime.start({ ...config, bootPairFile }, core);
    expect(runtime.pairingStatus(binding).state).toBe("pending");
    await runtime.close();
    expect(existsSync(bootPairFile)).toBe(false);
    // Drive the same protected session with deterministic in-process delivery.
    db = new Database(join(config.dataDir, "delivery.sqlite"));
    store = new E2EStore(db, readFileSync(join(config.dataDir, "e2e-wrapping.key")));
    const self = loadIdentity(store, binding);
    const session = new BootPairingSession(store, self, binding, event => logs.push(event));
    const announcement = session.announce({ ...server, signature: signature("boot-server", server) });
    await request("announce", { connector: self.device, envelope: announcement, candidate_token: grant.candidate_token });
    const poll = { endpoint: phone.device.id, expires: Date.now() + 60000 };
    const candidate = (await request("poll", { ...poll, signature: signature("boot-poll", poll) })).candidates[0];
    const proof = openBootstrap(candidate.envelope, binding, phone, self.device).body;
    await verifyBootProof(proof, secret, Date.now());
    expect(proof.transcript.setup).toEqual(setup);
    expect(proof.transcript.server_id).toBe(server.server_id);
    const listBody = { v: 1, binding, epoch: 1, previous: "00".repeat(32), owner_key: setup.owner_key, connector: self.device, devices: [phone.device] };
    const list = { body: listBody, signer: "owner", signature: signature("device-list", { body: listBody, signer: "owner" }, owner) };
    const derived = await bootProofs(proof.transcript, secret, Date.now());
    const commit = { ...proof, device_proof: derived.device_proof, device_signature: signature("boot-transcript", proof.transcript), list };
    await verifyBootCommit(commit, secret, Date.now());
    const selection = { connector: self.device, transcript_hash: derived.hash, envelope: bootstrapEnvelope(binding, { kind: "boot_pairing_v1", operation: "commit", body: commit }, phone, self.device) };
    await request("select", { ...selection, signature: signature("boot-select", selection) });
    const receipt = session.receive(selection.envelope);
    const provider = new DeviceKeyAuthProvider(relayState), mailbox = new Mailbox(relayState);
    const challenge = await provider.challenge("https://mailbox.example", binding, self.device.id);
    const authenticated = await mailbox.authenticate({ type: "auth", provider: "device-key", challenge, token: null, signature: signature("transport-auth", challenge, self) }, hex(random(16)), "https://mailbox.example", provider);
    await mailbox.register(authenticated.id, list as any);
    await request("result", { envelope: receipt });
    const result = await request("poll", { ...poll, signature: signature("boot-poll", poll) });
    const pin = openBootstrap(result.receipt, binding, phone, self.device).body;
    expect(pin.transcript_hash).toBe(derived.hash);
    expect(pin.list).toEqual(list);
    // The reference phone pins only after exact receipt and signature checks.
    await verifyBootCommit({ ...commit, list: pin.list }, secret, Date.now());
    expect(session.state().secret).toBeNull();
    expect(() => session.import({ setup, setup_signature: setupSignature, secret: hex(secret), candidate_token: grant.candidate_token })).toThrow("pair_used");
    for (const value of [code, hex(secret), grant.candidate_token]) {
      expect(logs.join()).not.toContain(value);
      expect(JSON.stringify(relayState.scan("", 100))).not.toContain(value);
    }
  } finally {
    if (original) Object.defineProperty(crypto.subtle, "timingSafeEqual", original);
    else Reflect.deleteProperty(crypto.subtle, "timingSafeEqual");
    store?.destroy(); db?.close(); core?.close(); rmSync(home, { recursive: true, force: true });
    secret.fill(0); phone.signing.fill(0); phone.encryption.fill(0); owner.signing.fill(0); owner.encryption.fill(0);
  }
});

test("manual routes keep account limits, cancellation, candidate auth and original expiry", async () => {
  let now = Date.now();
  const original = Object.getOwnPropertyDescriptor(crypto.subtle, "timingSafeEqual");
  Object.defineProperty(crypto.subtle, "timingSafeEqual", { configurable: true, value: timingSafeEqual });
  const ledger = new BootAllocationGrants(new MemoryMailboxStorage(), () => now);
  const phone = createIdentity(true), owner = createIdentity();
  try {
    for (let index = 0; index <= 8; index++) {
      const state = new MemoryMailboxStorage(), box = new BootPairingMailbox(state, () => now);
      const operation = hex(random(16)), binding = `gw-byoc-${operation}`;
      const setup = { extension: "boot_pairing_v1", mode: "e2e_v1", url: "wss://mailbox.example/e2e/v1", operation_id: operation, binding, pair_id: hex(random(16)), issued: now, expires: now + 600000, owner_key: owner.device.sign_key, device: phone.device, device_nonce: hex(random(32)), provider: "manual" };
      const signature = (label: string, value: unknown) => hex(sign(phone.signing, cat(domain(label), C(value))));
      const reservation = { setup, setup_signature: signature("boot-setup", setup) };
      const request = async (operation: string, body: unknown, authenticated = true) => await box.request({ extension: "boot_pairing_v1", operation, body }, "https://mailbox.example", async (scope, grant) => {
        if (!authenticated) return null;
        const account = "synthetic-limits-account";
        return grant === undefined ? { account, candidateHash: "", ...ledger.mint({ ...scope, account }) } : { account, candidateHash: await ledger.consume({ ...scope, account }, grant) };
      }) as any;
      await expect(request("grant", reservation, false)).rejects.toThrow("unauthenticated");
      if (index === 8) {
        await expect(request("grant", reservation)).rejects.toThrow("quota_exceeded");
        expect(state.scan("", 100)).toEqual([]);
        continue;
      }
      const grant = await request("grant", reservation);
      await request("reserve", { ...reservation, grant: grant.grant });
      await expect(request("announce", { connector: createIdentity().device, envelope: {}, candidate_token: "00".repeat(32) })).rejects.toThrow("unauthenticated");
      expect(state.scan("boot:candidate:", 9)).toEqual([]);
      if (index === 7) {
        now += 600000;
        await expect(request("grant", reservation)).rejects.toThrow("pair_expired");
        await expect(request("announce", { connector: createIdentity().device, envelope: {}, candidate_token: grant.candidate_token })).rejects.toThrow("pair_expired");
      } else {
        await request("cancel", { signature: signature("boot-cancel", { pair_id: setup.pair_id }) });
        await expect(request("reserve", { ...reservation, grant: grant.grant })).rejects.toThrow("pair_used");
      }
    }
  } finally {
    if (original) Object.defineProperty(crypto.subtle, "timingSafeEqual", original);
    else Reflect.deleteProperty(crypto.subtle, "timingSafeEqual");
    phone.signing.fill(0); phone.encryption.fill(0); owner.signing.fill(0); owner.encryption.fill(0);
  }
});
