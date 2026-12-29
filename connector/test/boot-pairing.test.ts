// SPDX-License-Identifier: MIT
import { afterEach, describe, expect, test } from "bun:test";
import { Database } from "bun:sqlite";
import { existsSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { BootPairingSession, readBootInput, consumeBootInput } from "../src/e2e/boot-pairing";
import { bootProofs, verifyBootCommit } from "../src/e2e/boot-protocol";
import { E2EStore } from "../src/e2e/store";
import { C, cat, hex, sign, unhex } from "../src/e2e/crypto";
import { bootstrapEnvelope, domain, openBootstrap, type Identity } from "../src/e2e/wire";
import { validateConfig } from "../src/cli/config";
import { prepareManualPairing } from "../src/cli/manual-pairing-state";
import { parseArgs } from "../src/cli/args";
const vector = await Bun.file(new URL("../../protocol/vectors/boot-pairing-v1.json", import.meta.url)).json();
const cleanups: (() => void)[] = [];
afterEach(() => { for (const close of cleanups.splice(0)) close(); });
function fixture(lifetime?: number, age = 0) {
  const db = new Database(":memory:"); const store = new E2EStore(db, new Uint8Array(32).fill(7));
  cleanups.push(() => { store.destroy(); db.close(); });
  let now = vector.now + age; const logs: string[] = [];
  const t = structuredClone(vector.commit.transcript);
  if (lifetime !== undefined) t.setup.expires = t.setup.issued + lifetime;
  const connector: Identity = { device: t.connector, signing: unhex(vector.fixture_seeds.connector), encryption: unhex(vector.fixture_seeds.connector) };
  const phone: Identity = { device: t.setup.device, signing: unhex(vector.fixture_seeds.device), encryption: unhex(vector.fixture_seeds.device) };
  const input = { setup: t.setup, secret: vector.secret, candidate_token: "33".repeat(32), setup_signature: hex(sign(phone.signing, cat(domain("boot-setup"), C(t.setup)))) };
  const session = new BootPairingSession(store, connector, t.setup.binding, code => logs.push(code), () => now);
  session.import(input);
  const body = { setup_hash: hex((awaitlessSha(C(t.setup)))), server_id: "42" };
  const server = { ...body, signature: hex(sign(phone.signing, cat(domain("boot-server"), C(body)))) };
  const announcement = session.announce(server);
  const proof = openBootstrap(announcement, t.setup.binding, phone, connector.device).body;
  const derived = bootProofs(proof.transcript, unhex(vector.secret), now);
  const commit = { ...proof, device_proof: derived.device_proof, device_signature: hex(sign(phone.signing, cat(domain("boot-transcript"), C(proof.transcript)))), list: vector.commit.list };
  const envelope = () => bootstrapEnvelope(t.setup.binding, { kind: "boot_pairing_v1", operation: "commit", body: commit }, phone, connector.device);
  return { db, store, session, logs, connector, phone, input, server, announcement, commit, envelope, advance: (ms: number) => now += ms, now: () => now };
}
import { sha as awaitlessSha } from "../src/e2e/crypto";

test("single use installs owner genesis and erases the protected secret atomically", () => {
  const f = fixture(); const result = f.session.receive(f.envelope());
  expect(f.session.state().secret).toBeNull(); expect(f.session.state().state).toBe("paired");
  expect(f.session.state().candidate_token).toBeUndefined();
  expect(f.store.list(f.input.setup.binding)).toEqual(vector.commit.list);
  expect(openBootstrap(result, f.input.setup.binding, f.phone, f.connector.device).body.list).toEqual(vector.commit.list);
  expect(f.logs).toContain("boot_pairing_commit_ok");
  expect(f.logs).toContain("boot_pairing_announce_ok");
});
test("exact commit retry survives reopening and expiry; changed transcript cannot enroll twice", () => {
  const f = fixture(); const result = f.session.receive(f.envelope()); f.advance(600001);
  const reopened = new BootPairingSession(f.store, f.connector, f.input.setup.binding, code => f.logs.push(code), f.now);
  expect(reopened.receive(f.envelope())).toEqual(result);
  f.commit.transcript.server_id = "43";
  expect(() => reopened.receive(f.envelope())).toThrow("pair_used");
  expect(reopened.state().state).toBe("paired");
});
test("a spent secret cannot be imported or announce again after restart", () => {
  const f = fixture();
  const receipt = f.session.receive(f.envelope());
  const reopened = new BootPairingSession(f.store, f.connector, f.input.setup.binding, code => f.logs.push(code), f.now);
  expect(() => reopened.import(f.input)).toThrow("pair_used");
  expect(() => reopened.announce(f.server)).toThrow("pair_used");
  expect(reopened.state().secret).toBeNull();
  expect(reopened.state().candidate_token).toBeUndefined();
  expect(reopened.receive(f.envelope())).toEqual(receipt);
  expect(f.logs).toContain("boot_pairing_import_failed");
  expect(f.logs).toContain("boot_pairing_announce_failed");
  expect(f.logs).toContain("boot_error_pair_used");
  expect(f.logs.join("\n")).not.toContain(f.input.secret);
});
test("expired or cancelled setup cannot commit and clears its secret", () => {
  for (const cancel of [false, true]) {
    const f = fixture(); if (cancel) f.session.cancel(); else f.advance(600000);
    expect(() => f.session.receive(f.envelope())).toThrow("pair_used");
    expect(f.session.state().secret).toBeNull(); expect(f.store.get(f.input.setup.binding, "list")).toBeNull();
    expect(f.session.state().candidate_token).toBeUndefined();
  }
});
test("wrong secret, role swapped proof and untrusted genesis fail with content-free logs", () => {
  for (const kind of ["wrong", "swap", "owner"]) {
    const f = fixture();
    if (kind === "wrong") f.commit.device_proof = "00".repeat(32);
    if (kind === "swap") f.commit.device_proof = f.commit.connector_proof;
    if (kind === "owner") f.commit.list = { ...f.commit.list, signer: f.phone.device.id };
    expect(() => f.session.receive(f.envelope())).toThrow();
    expect(f.logs).toContain("boot_pairing_commit_failed");
    expect(f.session.state().secret).toBeNull();
    expect(f.session.state().candidate_token).toBeUndefined();
    expect(f.logs.join("\n")).not.toContain(vector.secret);
    expect(f.store.get(f.input.setup.binding, "list")).toBeNull();
  }
});

test("protected upload credentials survive restart, reject replacement and stay out of logs", () => {
  const f = fixture();
  const reopened = new BootPairingSession(f.store, f.connector, f.input.setup.binding, code => f.logs.push(code), f.now);
  expect(reopened.state().candidate_token).toBe(f.input.candidate_token);
  expect(() => reopened.import({ ...f.input, candidate_token: "44".repeat(32) })).toThrow("pair_used");
  expect(f.logs).toContain("boot_pairing_import_failed");
  expect(f.logs.join("\n")).not.toContain(f.input.candidate_token);
});
test("normal pairing and trusted additions cannot pass as a boot commit", () => {
  const f = fixture();
  const e = bootstrapEnvelope(f.input.setup.binding, { kind: "pair", operation: "commit", body: f.commit }, f.phone, f.connector.device);
  expect(() => f.session.receive(e)).toThrow("downgrade_refused");
});
test("disk and env input are erased even when parsing fails", () => {
  const base = new URL("./.scratch/p9-checks/", import.meta.url).pathname; mkdirSync(base, { recursive: true });
  const dir = mkdtempSync(join(base, "erase-")); cleanups.push(() => rmSync(dir, { recursive: true, force: true }));
  for (const raw of ["{", JSON.stringify(fixture().input)]) {
    const path = join(dir, "boot.json"); writeFileSync(path, raw, { mode: 0o600 });
    try { readBootInput(path); } catch (error) { expect(error).toBeInstanceOf(SyntaxError); }
    expect(existsSync(path)).toBe(false);
  }
  const env = { UNBOUND_BOOT_PAIR: "{" };
  expect(() => readBootInput(undefined, env)).toThrow(); expect(env.UNBOUND_BOOT_PAIR).toBeUndefined();
});
test("boot CLI flag is explicit, encrypted and serve-only", () => {
  expect(parseArgs(["serve", "--boot-pair", "/private/boot.json"]).bootPair).toBe("/private/boot.json");
  expect(() => parseArgs(["pair", "--boot-pair", "/private/boot.json"])).toThrow();
  expect(() => parseArgs(["serve", "--dev-plaintext", "--boot-pair", "/private/boot.json"])).toThrow();
});


test("cloud-init snapshot uses the real hosted config parser", async () => {
  const snapshot = await Bun.file(new URL("../../test/fixtures/byoc_boot_cloud_init.yaml", import.meta.url)).text();
  const line = snapshot.split("\n").find(line => line.trimStart().startsWith('{"dataDir"'));
  expect(line).toBeDefined();
  const config = validateConfig(JSON.parse(line!.trim()), false);
  expect(config.e2e?.hosted?.binding).toBe("gw-boot-vector");
  expect(config.e2e?.hosted?.profile).toBe("marko-agent");
  expect(config.e2e?.tlsKey).toBeUndefined();
});

test("production source retirement follows the protected import", () => {
  const f = fixture(), base = new URL("./.scratch/p9-checks/", import.meta.url).pathname;
  mkdirSync(base, { recursive: true });
  const dir = mkdtempSync(join(base, "consume-")); cleanups.push(() => rmSync(dir, { recursive: true, force: true }));
  const path = join(dir, "boot.json"); writeFileSync(path, JSON.stringify(f.input), { mode: 0o600 });
  consumeBootInput(path, input => { expect(existsSync(path)).toBe(true); f.session.import(input); });
  expect(existsSync(path)).toBe(false);
  expect(f.session.state().secret).not.toBeNull();
});


test("a forged mailbox server challenge fails with a fixed diagnostic", () => {
  const f = fixture();
  expect(() => f.session.announce({ ...f.server, signature: "00".repeat(64) })).toThrow("invalid_signature");
  expect(f.logs).toContain("boot_pairing_announce_failed");
  expect(f.logs).toContain("boot_error_invalid_signature");
});


test("slow install imports and commits 25 minutes after issuance", () => {
  const f = fixture(30 * 60_000, 25 * 60_000);
  const receipt = f.session.receive(f.envelope());
  expect(f.session.state().state).toBe("paired");
  expect(f.session.state().secret).toBeNull();
  expect(openBootstrap(receipt, f.input.setup.binding, f.phone, f.connector.device).body.list).toEqual(vector.commit.list);
  expect(f.logs).toContain("boot_pairing_commit_ok");
});

test("31-minute-old and oversized boot inputs log pair_expired and cannot import", () => {
  const f = fixture();
  const session = new BootPairingSession(f.store, f.connector, f.input.setup.binding, code => f.logs.push(code), () => f.now() + 31 * 60_000);
  const expired = { ...f.input.setup, expires: f.input.setup.issued + 30 * 60_000 };
  expect(() => session.import({ ...f.input, setup: expired })).toThrow("pair_expired");
  const oversized = { ...f.input.setup, expires: f.input.setup.issued + 31 * 60_000 };
  expect(() => f.session.import({ ...f.input, setup: oversized })).toThrow("pair_expired");
  expect(f.logs).toContain("boot_pairing_import_failed");
  expect(f.logs).toContain("boot_error_pair_expired");
  expect(f.logs.join("\n")).not.toContain(f.input.secret);
});

for (const restart of [false, true]) test(`committed authority refuses a fresh manual binding before receipt publication (restart=${restart})`, () => {
  const f = fixture();
  // receive commits the list and result; no transport has published the receipt.
  const receipt = f.session.receive(f.envelope());
  const base = new URL("./.scratch/p9-checks/", import.meta.url).pathname;
  mkdirSync(base, { recursive: true });
  const dir = mkdtempSync(join(base, "committed-"));
  cleanups.push(() => rmSync(dir, { recursive: true, force: true }));
  writeFileSync(join(dir, "delivery.sqlite"), f.db.serialize(), { mode: 0o600 });
  const disk = new Database(join(dir, "delivery.sqlite"));
  const protectedStore = new E2EStore(disk, new Uint8Array(32).fill(7));
  try {
    const session = restart ? new BootPairingSession(protectedStore, f.connector, f.input.setup.binding, code => f.logs.push(code), f.now) : f.session;
    const config = { dataDir: dir, listen: { host: "127.0.0.1", port: 8787 },
      e2e: { hosted: { url: f.input.setup.url, binding: f.input.setup.binding, profile: "default" } } };
    expect(() => prepareManualPairing(config, { ...f.input, setup: { ...f.input.setup, provider: "manual", binding: "gw-fresh-manual" } }, code => f.logs.push(code))).toThrow("already paired");
    expect(protectedStore.list(f.input.setup.binding)).toEqual(vector.commit.list);
    expect(session.receive(f.envelope())).toEqual(receipt);
    expect(f.logs).toContain("boot_pairing_commit_ok");
  } finally { protectedStore.destroy(); disk.close(); }
});
