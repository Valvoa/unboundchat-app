// SPDX-License-Identifier: MIT
import { expect, test } from 'bun:test';
import { redeem, setup, packet, published } from '../support/add-auto-fixture';
import { bootstrapEnvelope, openBootstrap, signList } from '../../src/e2e/wire';
import { createIdentity } from '../../src/e2e/pairing';
import * as r6 from '../../src/e2e/trusted-add-code-wire';
import { hex, random } from '../../src/e2e/crypto';
import { codeHash } from '../../src/e2e/trusted-add-code-wire';
import * as r7 from '../../src/e2e/trusted-add-auto-wire';
const id = () => hex(random(16));
test('terminal erasure removes every chain transport copy but retains the signed archive', async () => {
  const { f, pair, group, request } = await reserved();
  try {
    f.pairing.receive(pair, request());
    expect(f.auto.load(group).chain).toHaveLength(1);
    f.auto.configure(false, false);
    expect(f.auto.load(group).chain).toEqual([]);
    expect(f.store.entries<any>(f.binding, 'auto_authority').filter(r => r.value.group === group && r.value.kind === 'chain')).toEqual([]);
    expect(f.store.get(f.binding, 'list_epoch', '1')).toEqual(f.list);
  } finally { f.db.close(); }
});
async function reserved(epochs = 1) {
  const f = setup();
  for (let epoch = 2; epoch <= epochs; epoch++) {
    const old = f.store.list(f.binding);
    for (const peer of [f.self, f.a]) {
      const fresh = createIdentity(); peer.encryption = fresh.encryption;
      peer.device = { ...peer.device, enc_key: fresh.device.enc_key, key_id: fresh.device.key_id };
    }
    f.store.install(signList({ ...old.body, epoch, previous: codeHash(old), connector: f.self.device, devices: [f.a.device] }, 'owner', f.owner), old.body.owner_key);
  }
  f.auto.configure(true, true); f.accept(); const creation = await f.creation();
  if (epochs > 1) {
    const head = f.store.list(f.binding);
    creation.request = await r7.signMessage('offer-request', { ...creation.request.body, predecessor_epoch: epochs, predecessor_hash: codeHash(head) }, f.owner);
    creation.r6_request = r6.signCodeMessage('offer-request', { ...creation.r6_request.body, epoch: epochs, list_hash: codeHash(head) }, f.owner);
  }
  const bundle = f.auto.offer(f.a.device.id, creation, 'wss://mail.test/e2e/v1'); published(f, creation.group_id);
  redeem(f.auto, creation.group_id, 7, await packet(f, bundle));
  const pair = bundle.offer.body.invitation.body.qr.pair_id;
  const body = { ...r7.MODE, group_id: creation.group_id, binding: f.binding, pair_id: pair, offer_hash: codeHash(bundle.offer),
    invitation_hash: codeHash(bundle.offer.body.invitation), request_id: id(), device: f.b.device, after_epoch: 0 };
  const request = (b = body, headerId = b.request_id) => {
    const payload = { kind: r7.MODE.extension, revision: 7, operation: 'chain_request', body: b };
    return bootstrapEnvelope(f.binding, payload, f.b, f.self.device, headerId);
  };
  return { f, bundle, group: creation.group_id, pair, body, request };
}

test('authenticated chain page is journaled before sending and replays exact seal across restart', async () => {
  const { f, pair, body, group, request } = await reserved();
  try {
    const req = request(), response = f.pairing.receive(pair, req)!;
    const page = openBootstrap(response, f.binding, f.b, f.self.device);
    expect(page.operation).toBe('chain_result'); expect(page.body.request_id).toBe(body.request_id);
    expect(page.body.lists).toEqual([f.list]); expect(page.body.more).toBe(false); expect(page.body.error).toBeNull();
    const saved = f.auto.load(group); expect(saved.hello).toBeNull(); expect(saved.transcript).toBeNull();
    f.restart(); expect(f.pairing.receive(pair, req)).toEqual(response);
    expect(f.auto.load(group).packet_count).toBe(saved.packet_count);
    expect(f.logs).toContain('add_auto.chain.ok');
    expect(f.logs.join()).not.toContain('PRIVATE_NAME_SENTINEL');
  } finally { f.db.close(); }
});

test('runtime serves a 33-epoch archive in deterministic pages through the fixed head', async () => {
  const { f, pair, group, body, request } = await reserved(33);
  try {
    const req = request(), first = f.pairing.receive(pair, req)!;
    const page = openBootstrap(first, f.binding, f.b, f.self.device).body;
    expect(page.lists).toHaveLength(32); expect(page.more).toBe(true);
    const next = f.pairing.receive(pair, request({ ...body, request_id: id(), after_epoch: 32 }))!;
    const last = openBootstrap(next, f.binding, f.b, f.self.device).body;
    expect(last.lists.map((x: any) => x.body.epoch)).toEqual([33]); expect(last.more).toBe(false);
    expect(f.auto.load(group).packet_count).toBe(4); expect(f.auto.load(group).hello).toBeNull();
    expect(f.pairing.receive(pair, req)).toEqual(first);
  } finally { f.db.close(); }
});

test('six refusals consume the shared exchanges and preserve all handshake slots', async () => {
  const { f, pair, group, body, request } = await reserved();
  try {
    f.store.remove(f.binding, 'list_epoch', '1');
    for (let i = 0; i < 6; i++) {
      const response = f.pairing.receive(pair, request({ ...body, request_id: id() }))!;
      expect(openBootstrap(response, f.binding, f.b, f.self.device).body.error).toBe('unavailable');
    }
    const before = f.auto.load(group); expect(before.chain).toHaveLength(6); expect(before.packet_count).toBe(12);
    expect(() => f.pairing.receive(pair, request({ ...body, request_id: id() }))).toThrow('limit_exceeded');
    expect(f.auto.load(group).packet_bytes).toBe(before.packet_bytes); expect(f.auto.load(group).hello).toBeNull();
    expect(f.logs).toContain('add_auto_error_limit_exceeded');
  } finally { f.db.close(); }
});

for (const changed of ['head', 'expiry']) test(`chain serving and exact replay are fenced by authoritative ${changed}`, async () => {
  const { f, pair, group, request } = await reserved();
  try {
    const req = request(); f.pairing.receive(pair, req);
    if (changed === 'expiry') { f.time.wall += 120000; f.time.mono += 120000; }
    else {
      const freshC = createIdentity(), freshA = createIdentity();
      f.store.install(signList({ ...f.list.body, epoch: 2, previous: codeHash(f.list),
        connector: { ...f.self.device, key_id: freshC.device.key_id, enc_key: freshC.device.enc_key },
        devices: [{ ...f.a.device, key_id: freshA.device.key_id, enc_key: freshA.device.enc_key }] }, 'owner', f.owner), f.list.body.owner_key);
    }
    expect(() => f.pairing.receive(pair, req)).toThrow();
    expect(f.auto.load(group).state).toBe(changed === 'expiry' ? 'expired' : 'stale');
    expect(f.auto.load(group).chain).toEqual([]); expect(f.auto.load(group).hello).toBeNull();
    expect(f.logs).toContain('add_auto.cleanup.ok');
  } finally { f.db.close(); }
});

test('changed request ciphertext under an old ID conflicts; storage failure cannot advance the cursor', async () => {
  const { f, pair, group, request } = await reserved();
  try {
    const req = request(), put = f.store.put.bind(f.store);
    f.store.put = (...args) => { put(...args); if (args[1] === 'auto_group') throw Error('injected_storage_failure'); };
    expect(() => f.pairing.receive(pair, req)).toThrow('injected_storage_failure');
    f.store.put = put;
    expect(f.auto.load(group).chain).toEqual([]); expect(f.auto.load(group).packet_count).toBe(0);
    const response = f.pairing.receive(pair, req)!;
    expect(() => f.pairing.receive(pair, request())).toThrow('idempotency_conflict');
    expect(f.pairing.receive(pair, req)).toEqual(response);
    expect(f.logs).toContain('add_auto_error_local_store_failed');
  } finally { f.db.close(); }
});

test('hello is blocked until complete fixed-head chain has been served', async () => {
  const { f, pair, group, bundle } = await reserved();
  try {
    const e = bootstrapEnvelope(f.binding, { kind: r7.MODE.extension, revision: 7, operation: 'hello', body: {
      ...r7.MODE, group_id: group, pair_id: pair, offer_hash: codeHash(bundle.offer), device: f.b.device, device_nonce: hex(random(32)),
    } }, f.b, f.self.device);
    expect(() => f.pairing.receive(pair, e)).toThrow('list_rollback');
    expect(f.auto.load(group).hello).toBeNull();
  } finally { f.db.close(); }
});

test('request/header mismatch is rejected and an invalid archive gets an immutable refusal, never a cursor advance', async () => {
  const { f, pair, body, group, request } = await reserved();
  try {
    expect(() => f.pairing.receive(pair, request(body, id()))).toThrow('scope_mismatch');
    f.store.remove(f.binding, 'list_epoch', '1');
    // The current head is the last archive entry; remove its signature validity
    // without changing the separately pinned head used for admission.
    f.store.put(f.binding, 'list_epoch', '1', { ...f.list, signature: '00'.repeat(64) });
    const req = request(), refused = f.pairing.receive(pair, req)!;
    const result = openBootstrap(refused, f.binding, f.b, f.self.device).body;
    expect(result.error).toBe('unavailable'); expect(result.lists).toEqual([]);
    f.store.put(f.binding, 'list_epoch', '1', f.list);
    expect(f.pairing.receive(pair, req)).toEqual(refused);
    const next = f.pairing.receive(pair, request({ ...body, request_id: id() }))!;
    expect(openBootstrap(next, f.binding, f.b, f.self.device).body.error).toBeNull();
    expect(f.auto.load(group).hello).toBeNull();
    expect(f.logs).toContain('add_auto_error_unavailable');
  } finally { f.db.close(); }
});
