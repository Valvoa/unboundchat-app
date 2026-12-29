// SPDX-License-Identifier: MIT
import { expect, test } from 'bun:test';
import { C, hex, unhex, publicKey } from './crypto';
import { buildEnvelope, openEnvelope, signList, verifyList } from './protocol';
import * as r7 from './trusted-add-auto';
import * as adapter from './trusted-add-auto-adapter';

const v = await Bun.file(new URL('../../vectors/trusted-add-auto-v1-r7.json', import.meta.url)).json();
const operation = 'trusted_add_auto_device_added';
const body = () => structuredClone({ request: v.request, event: v.event, label: v.label, metadata: v.metadata, receipt: v.receipt });
const app = () => ({ kind: 'app_v3', operation, request_id: 'e1'.repeat(16), scope: null, body: body(), preview: null });
const header = (list = v.successor) => ({ v: 1, mode: 'e2e_v1', binding: list.body.binding, epoch: list.body.epoch,
  sender: list.body.connector.id, seq: 3, id: 'e2'.repeat(16), time: v.now + 2000, notify_class: 'silent',
  bucket: 8192, nonce: 'e3'.repeat(12), recipients: list.body.devices.map((d: any) => ({ id: d.id, key_id: d.key_id })) });
const accepted = async (list = v.successor) => Promise.all(list.body.devices.map(async (d: any) =>
  ({ endpoint: d.id, sign_key: d.sign_key, list_hash: await r7.hash(list), capability: r7.MODE.capability })));

// This test is intentionally added before the spec fix: round-2 text has no
// event operation, and its §13 also omits the adapter's eight existing Apps.
test('round 3 regression: every adapter App and prose operation has an exact normative allow-list entry', async () => {
  const contract = await Bun.file(new URL('../../extensions/trusted_add_auto_v1_r7_adapter.md', import.meta.url)).text();
  const spec = await Bun.file(new URL('../../spec.md', import.meta.url)).text();
  const table = contract.split('| App operation |')[1].split('### 8.1.')[0];
  expect(table).toContain('`trusted_add_auto_device_added`');
  const appNames = [...new Set([...contract.matchAll(/`(trusted_add_auto_(?!v1)[a-z_]+)`/g)].map(m => m[1]))].sort();
  expect(appNames).toEqual(Object.keys(adapter.appChecks).sort());
  const allowList = spec.split('## 13. ')[1].split('ScopedFence uses')[0];
  expect([...allowList.matchAll(/^\| `(trusted_add_auto_[^`]+)` \|/gm)].map(m => m[1]).sort()).toEqual(Object.keys(adapter.appChecks).sort());
  for (const name of Object.keys(adapter.appChecks)) {
    expect(table).toContain('`' + name + '`');
    expect(allowList).toContain('| `' + name + '` |');
  }
  const frameNames = [...new Set([...contract.matchAll(/(?:type:|`)(?:")?(add_auto_[a-z_]+)/g)].map(m => m[1]))];
  for (const name of frameNames) expect(adapter.frameTypes).toContain(name);
  for (const name of adapter.bootstrapOperations) expect(contract).toContain('| `' + name + '` |');
});

test('device-added App has one closed body, including every nested signed field', () => {
  const valid = body();
  adapter.checkAppBody(operation, valid);
  for (const key of Object.keys(valid)) {
    const missing = body(); delete missing[key as keyof typeof missing];
    expect(() => adapter.checkAppBody(operation, missing)).toThrow();
    const extra = body(); (extra as any)[key].body.extra = true;
    expect(() => adapter.checkAppBody(operation, extra)).toThrow();
  }
  for (const bad of [{ ...valid, list: v.successor }, { ...valid, receipt: null },
    { ...valid, request: v.sibling.request }, { ...valid, secret: 'synthetic_private_sentinel' }]) {
    expect(() => adapter.checkAppBody(operation, bad)).toThrow();
  }
  expect(() => adapter.checkBootstrap({ kind: 'trusted_add_auto_v1', revision: 7, operation, body: valid })).toThrow('unknown_operation');
});

test('device-added verifies the exact historical owner list/receipt without erased secrets', async () => {
  await verifyList(v.predecessor, v.predecessor.body.owner_key);
  const result = await adapter.verifyDeviceAdded(body(), v.predecessor, v.successor);
  expect(result).toEqual({ key: { binding: v.receipt.body.binding, group_id: v.ticket.group_id, epoch: v.successor.body.epoch }, event_hash: await r7.hash(v.event), body_hash: await r7.hash(body()) });
  expect(Object.keys(body()).sort()).toEqual(['event', 'label', 'metadata', 'receipt', 'request']);
  expect(JSON.stringify(body())).not.toContain('ticket_key');
  expect(JSON.stringify(body())).not.toContain(v.offer.body.invitation.body.qr.secret);
});

test('device-added rejects invalid signatures on every signed object', async () => {
  for (const key of Object.keys(body())) {
    const bad = body(); (bad as any)[key].signature = '00'.repeat(64);
    await expect(adapter.verifyDeviceAdded(bad, v.predecessor, v.successor)).rejects.toThrow('invalid_signature');
  }
});

test('validly signed wrong context, label, time and hash cannot name a device', async () => {
  const changes: [string, r7.Kind, any, string][] = [
    ['request', 'offer-request', { group_id: 'aa'.repeat(16) }, v.seeds.owner],
    ['request', 'offer-request', { predecessor_hash: 'aa'.repeat(32) }, v.seeds.owner],
    ['request', 'offer-request', { requester: v.device.id }, v.seeds.owner],
    ['event', 'device_added', { metadata_hash: 'aa'.repeat(32) }, v.seeds.connector],
    ['event', 'device_added', { receipt_hash: 'aa'.repeat(32) }, v.seeds.connector],
    ['event', 'device_added', { group_id: 'aa'.repeat(16) }, v.seeds.connector],
    ['event', 'device_added', { epoch: v.successor.body.epoch + 1 }, v.seeds.connector],
    ['metadata', 'device-metadata', { added_by: v.device.id }, v.seeds.connector],
    ['metadata', 'device-metadata', { added_at: v.request.body.expires }, v.seeds.connector],
    ['metadata', 'device-metadata', { added_at: v.request.body.issued - 1 }, v.seeds.connector],
    ['metadata', 'device-metadata', { name: 'Synthetic altered label' }, v.seeds.connector],
    ['receipt', 'commit-receipt', { list_hash: 'aa'.repeat(32) }, v.seeds.connector],
    ['label', 'device-label', { platform: 'ios' }, v.seeds.device],
  ];
  for (const [key, kind, patch, seed] of changes) {
    const bad = body(); (bad as any)[key] = await r7.signMessage(kind, { ...(bad as any)[key].body, ...patch }, unhex(seed));
    await expect(adapter.verifyDeviceAdded(bad, v.predecessor, v.successor)).rejects.toThrow();
  }
  const wrongList = await signList({ ...v.successor.body, devices: v.successor.body.devices.filter((d: any) => d.id !== v.device.id) }, 'owner', unhex(v.seeds.owner));
  await expect(adapter.verifyDeviceAdded(body(), v.predecessor, wrongList)).rejects.toThrow('scope_mismatch');
});

test('every current identity must negotiate against the current head before event broadcast', async () => {
  const records = await accepted();
  await adapter.checkDeviceAddedApp(app(), header() as any, v.successor, records);
  await expect(adapter.checkDeviceAddedApp(app(), { ...header(), bucket: 16384 } as any, v.successor, records)).rejects.toThrow('scope_mismatch');
  for (const bad of [[], records.slice(1), records.map(a => ({ ...a, list_hash: 'aa'.repeat(32) })),
    records.map(a => ({ ...a, sign_key: 'aa'.repeat(32) })),
    records.map(a => ({ ...a, capability: 'trusted_add_code_v1_r6' }))]) {
    await expect(adapter.checkDeviceAddedApp(app(), header() as any, v.successor, bad)).rejects.toThrow('unsupported_operation');
  }
  const upstream = { ...header(), sender: v.device.id,
    recipients: [{ id: v.successor.body.connector.id, key_id: v.successor.body.connector.key_id }] };
  await expect(adapter.checkDeviceAddedApp(app(), upstream as any, v.successor, records)).rejects.toThrow('untrusted_signer');
  for (const bad of [{ ...app(), preview: 'Synthetic preview' }, { ...app(), scope: {} }, { ...app(), extra: 1 }]) {
    await expect(adapter.checkDeviceAddedApp(bad, header() as any, v.successor, records)).rejects.toThrow();
  }
  await expect(adapter.checkDeviceAddedApp(app(), { ...header(), recipients: header().recipients.slice(1) } as any, v.successor, records)).rejects.toThrow('recipient_mismatch');
});

test('shared event dedup survives receipt-first projection and rejects changed logical replay', async () => {
  const receiptFirst = await adapter.verifyDeviceAdded(body(), v.predecessor, v.successor);
  const delivered = await adapter.verifyDeviceAdded(body(), v.predecessor, v.successor);
  expect(adapter.checkDeviceAddedReplay({ ...receiptFirst, body_hash: null }, delivered)).toEqual(delivered);
  adapter.checkDeviceAddedReplay(JSON.parse(JSON.stringify(receiptFirst)), delivered);
  expect(() => adapter.checkDeviceAddedReplay({ ...receiptFirst, body_hash: null, event_hash: 'aa'.repeat(32) }, delivered)).toThrow('idempotency_conflict');
  expect(() => adapter.checkDeviceAddedReplay(receiptFirst, { ...delivered, body_hash: 'aa'.repeat(32) })).toThrow('idempotency_conflict');
  expect(() => adapter.checkDeviceAddedReplay(receiptFirst, { ...delivered, key: { ...delivered.key, epoch: delivered.key.epoch + 1 } })).toThrow('idempotency_conflict');
});

test('event vector is a genuine ordinary encrypted App for every successor recipient', async () => {
  const fixtures = await Bun.file(new URL('../../vectors/trusted-add-auto-v1-r7-adapter.json', import.meta.url)).json();
  const delivery = fixtures.device_added_delivery;
  expect(delivery).toBeDefined();
  expect(delivery.app.body).toEqual(body());
  expect(hex(C(delivery.app))).toBe(delivery.canonical);
  expect(await r7.hash(delivery.app)).toBe(delivery.hash);
  expect(delivery.envelope.header.bucket).toBe(Math.max(1024, 2 ** Math.ceil(Math.log2(C(delivery.app).length + 4))));
  await adapter.checkDeviceAddedApp(delivery.app, delivery.envelope.header, v.successor, delivery.accepted);
  for (const recipient of delivery.recipients) {
    expect(await openEnvelope(delivery.envelope, recipient.id, unhex(recipient.seed), v.successor)).toEqual(delivery.app);
  }
  expect(delivery.recipients.map((r: any) => r.id)).toEqual(v.successor.body.devices.map((d: any) => d.id));
  for (const negative of fixtures.device_added_negatives) {
    const bad = structuredClone(delivery.app);
    let target = bad;
    for (const key of negative.path.slice(0, -1)) target = target[key];
    target[negative.path.at(-1)] = negative.value;
    await expect(adapter.checkDeviceAddedApp(bad, delivery.envelope.header, v.successor, delivery.accepted)).rejects.toThrow();
  }
});

test('offline event repair uses new current keys/envelope and stable logical body after removal', async () => {
  const pk = async (n: number) => hex(await publicKey('X25519', unhex(n.toString(16).padStart(2, '0').repeat(32))));
  const current = await signList({ ...v.successor.body, epoch: v.successor.body.epoch + 1, previous: await r7.hash(v.successor),
    connector: { ...v.successor.body.connector, key_id: 'f0'.repeat(16), enc_key: await pk(240) },
    devices: [{ ...v.successor.body.devices.find((d: any) => d.id === v.requester), key_id: 'f1'.repeat(16), enc_key: await pk(241) }] }, 'owner', unhex(v.seeds.owner));
  await verifyList(current, v.predecessor.body.owner_key, v.successor);
  const before = hex(C(current));
  const saved = app(), h = { ...header(current), id: 'f2'.repeat(16), nonce: 'f3'.repeat(12) };
  await adapter.checkDeviceAddedApp(saved, h as any, current, await accepted(current));
  const envelope = await buildEnvelope(h as any, saved, current, unhex(v.seeds.connector));
  expect(await openEnvelope(envelope, v.requester, unhex('f1'.repeat(32)), current)).toEqual(saved);
  await expect(openEnvelope(envelope, v.device.id, unhex('ca'.repeat(32)), current)).rejects.toThrow('recipient_mismatch');
  const oldReceipt = await adapter.verifyDeviceAdded(saved.body, v.predecessor, v.successor);
  adapter.checkDeviceAddedReplay(oldReceipt, await adapter.verifyDeviceAdded(saved.body, v.predecessor, v.successor));
  expect(hex(C(current))).toBe(before); // historical verification cannot reinstall the removed Device
  await expect(adapter.checkDeviceAddedApp(saved, h as any, current, await accepted())).rejects.toThrow('unsupported_operation');
});

test('normative event failures retain pending history and use existing ACKs without stream bypass', async () => {
  const doc = (await Bun.file(new URL('../../extensions/trusted_add_auto_v1_r7_adapter.md', import.meta.url)).text()).replace(/\s+/g, ' ');
  for (const rule of ['mixed membership **defers the whole broadcast**', 'Never send a subset',
    'Only after that durable transaction schedule the existing DeliveryAck', 'No App event fetch or new ACK operation is needed',
    'same saved DeviceAddedApp', 'at most two logical events per turn', 'removed recipients are retired, not delivered',
    'cannot evict pending event content', 'existing owner-approved recovery',
    'incompatible old binary cannot resume an r7-accepting identity/keys']) expect(doc).toContain(rule);
});
