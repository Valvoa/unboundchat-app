// SPDX-License-Identifier: MIT
import { expect, test } from "bun:test";
import { Database } from "bun:sqlite";
import { mkdirSync, mkdtempSync, rmSync } from "node:fs";
import { join } from "node:path";
import { C, cat, hex, publicKey, random, sha, sign } from "../../src/e2e/crypto";
import { MembershipManager } from "../../src/e2e/membership";
import { createIdentity, loadIdentity, PairingSessions } from "../../src/e2e/pairing";
import { E2EStore } from "../../src/e2e/store";
import { bootstrapEnvelope, domain, signList, type DeviceList } from "../../src/e2e/wire";

function fixture() {
  const scratch = join(import.meta.dir, ".scratch");
  mkdirSync(scratch, { recursive: true, mode: 0o700 });
  const dir = mkdtempSync(join(scratch, "retirement-")), path = join(dir, "endpoint.sqlite"), key = random(32);
  let db = new Database(path), store = new E2EStore(db, key);
  const binding = "gw-device-retirement", connector = createIdentity(), admin = createIdentity(true), removed = createIdentity(), owner = random(32);
  const genesis = signList({ v: 1, binding, epoch: 1, previous: "00".repeat(32), owner_key: hex(publicKey("Ed25519", owner)), connector: connector.device, devices: [admin.device, removed.device].sort((a, b) => a.id.localeCompare(b.id)) }, "owner", owner);
  store.install(genesis, genesis.body.owner_key);
  const manager = new MembershipManager(store, binding, connector, new PairingSessions(store, binding, connector));
  const plan = manager.prepare(admin.device.id, { clientActionId: hex(random(16)), expectedEpoch: 1, remove: [removed.device.id], pair_id: null });
  const ownProposal = manager.stageConnector(plan.plan_id);
  const proposalBody = { plan_id: plan.plan_id, binding, next_epoch: 2, previous: plan.previous, endpoint_id: admin.device.id, key_id: hex(random(16)), enc_key: hex(publicKey("X25519", random(32))) };
  manager.propose(admin.device.id, plan.plan_id, { body: proposalBody, signature: hex(sign(admin.signing, cat(domain("key-proposal"), C(proposalBody)))) });
  const current = signList({ ...genesis.body, epoch: 2, previous: plan.previous, connector: { ...connector.device, key_id: ownProposal.body.key_id, enc_key: ownProposal.body.enc_key }, devices: [{ ...admin.device, key_id: proposalBody.key_id, enc_key: proposalBody.enc_key }] }, "owner", owner);
  manager.commit(plan.plan_id, current);
  function nextList(devices: DeviceList["body"]["devices"]): DeviceList {
    const before = store.list(binding);
    return signList({ ...before.body, epoch: before.body.epoch + 1, previous: hex(sha(C(before))), connector: { ...before.body.connector, key_id: hex(random(16)), enc_key: hex(publicKey("X25519", random(32))) }, devices: devices.map(d => ({ ...d, key_id: hex(random(16)), enc_key: hex(publicKey("X25519", random(32))) })).sort((a, b) => a.id.localeCompare(b.id)) }, "owner", owner);
  }
  return {
    binding, removed, current, nextList,
    get store() { return store; },
    restart() { store.destroy(); db.close(); db = new Database(path); store = new E2EStore(db, key); },
    close() { store.destroy(); db.close(); key.fill(0); rmSync(dir, { recursive: true, force: true }); },
  };
}

for (const restart of [false, true]) {
  test(`removed endpoint ID cannot pair again${restart ? " after restart" : ""}, even with fresh keys`, () => {
    const f = fixture();
    try {
      if (restart) f.restart();
      const connector = loadIdentity(f.store, f.binding), sessions = new PairingSessions(f.store, f.binding, connector);
      const fresh = createIdentity(); fresh.device.id = f.removed.device.id;
      for (const identity of [f.removed, fresh]) {
        const qr = sessions.offer("https://127.0.0.1/e2e/v1");
        const hello = bootstrapEnvelope(f.binding, { kind: "pair", operation: "hello", body: { device: identity.device, device_nonce: hex(random(32)), owner_key: f.current.body.owner_key } }, identity, connector.device);
        expect(() => { sessions.receive(qr.pair_id, hello); }).toThrow("untrusted_signer");
      }
      const allowed = createIdentity(), qr = sessions.offer("https://127.0.0.1/e2e/v1");
      const hello = bootstrapEnvelope(f.binding, { kind: "pair", operation: "hello", body: { device: allowed.device, device_nonce: hex(random(32)), owner_key: f.current.body.owner_key } }, allowed, connector.device);
      expect(sessions.receive(qr.pair_id, hello)).not.toBeNull();
      expect(f.store.list(f.binding)).toEqual(f.current);
    } finally { f.close(); }
  });
}

test("owner-signed lists cannot restore a removed ID after later epochs and restart", () => {
  const f = fixture();
  try {
    const later = f.nextList(f.current.body.devices);
    f.store.install(later, later.body.owner_key);
    f.restart();
    const fresh = { ...createIdentity().device, id: f.removed.device.id };
    const revived = f.nextList([...later.body.devices, fresh]);
    expect(() => f.store.install(revived, later.body.owner_key)).toThrow("untrusted_signer");
    expect(f.store.list(f.binding)).toEqual(later);
    expect(() => f.store.install(later, later.body.owner_key)).not.toThrow();
    const allowed = f.nextList([...later.body.devices, createIdentity().device]);
    expect(() => f.store.install(allowed, later.body.owner_key)).not.toThrow();
  } finally { f.close(); }
});

test("pre-upgrade signed history still refuses retired IDs after restart", () => {
  const f = fixture();
  try {
    // Recreate a store written before compact retirement markers existed.
    f.store.remove(f.binding, "retired_device", f.removed.device.id);
    f.restart();
    const revived = f.nextList([...f.current.body.devices, f.removed.device]);
    expect(() => f.store.install(revived, f.current.body.owner_key)).toThrow("untrusted_signer");
    const connector = loadIdentity(f.store, f.binding), sessions = new PairingSessions(f.store, f.binding, connector);
    const qr = sessions.offer("https://127.0.0.1/e2e/v1");
    const hello = bootstrapEnvelope(f.binding, { kind: "pair", operation: "hello", body: { device: f.removed.device, device_nonce: hex(random(32)), owner_key: f.current.body.owner_key } }, f.removed, connector.device);
    expect(() => { sessions.receive(qr.pair_id, hello); }).toThrow("untrusted_signer");
  } finally { f.close(); }
});
