// SPDX-License-Identifier: MIT
import { expect, test } from 'bun:test';
import * as r7 from './trusted-add-auto';
import * as adapter from './trusted-add-auto-adapter';
import { C, hex } from './crypto';

const contract = await Bun.file(new URL('../../extensions/trusted_add_auto_v1_r7_adapter.md', import.meta.url)).text();
const recoverySubscribe = { ...r7.RELAY_SUBSCRIBE, type: 'add_auto_recovery_subscribe' };
const recoveryReady = { ...r7.RELAY_READY, type: 'add_auto_recovery_ready' };
const vectors = await Bun.file(new URL('../../vectors/trusted-add-auto-v1-r7-adapter.json', import.meta.url)).json();
const crypto = await Bun.file(new URL('../../vectors/trusted-add-auto-v1-r7.json', import.meta.url)).json();
const frame = (type: string) => structuredClone(vectors.frames.find((f: any) => f.value.type === type).value);
const workId = '51'.repeat(16);
function recovered(enabled: boolean, ack = recoveryReady) {
  const socket = new adapter.ConnectorReadiness(enabled);
  socket.subscribe(); socket.accept(ack);
  const work = socket.subscribeWork(workId);
  socket.acceptWork({ type: 'add_auto_work_ready', request_id: work.request_id });
  return socket;
}

test('round 5 regression: flag-off reconnect has closed recovery readiness before work RPCs', () => {
  // Round 4 rejects both frames and refuses negotiation when the relay flag is off.
  adapter.checkFrame(recoverySubscribe);
  adapter.checkFrame(recoveryReady);
  expect(contract).not.toContain('False stops new\nnegotiation');
  expect(contract).toContain('### 2.1. Recovery-only readiness');
  expect(contract).toContain('Every C command uses Rpc after WorkReady in either readiness mode');
});

test('both flags and no saved work use deterministic readiness; only full two-ACK readiness creates', () => {
  for (const item of vectors.recovery.negotiation) {
    expect(adapter.relayReadiness(item.request, item.relay_enabled, item.compatibility_enabled ?? true)).toEqual(item.response);
    const socket = new adapter.ConnectorReadiness(item.request.type === 'add_auto_subscribe');
    expect(socket.subscribe()).toEqual(item.request);
    expect(() => socket.requireRpc()).toThrow('forbidden');
    expect(() => socket.subscribeWork(workId)).toThrow('forbidden');
    expect(socket.permitsCreation).toBe(false);
    socket.accept(item.response);
    expect(socket.permitsCreation).toBe(false);
    expect(() => socket.requireRpc()).toThrow('forbidden');
    socket.subscribeWork(workId);
    expect(() => socket.acceptWork({ type: 'add_auto_work_ready', request_id: '52'.repeat(16) })).toThrow('receipt_mismatch');
    expect(() => socket.requireRpc()).toThrow('forbidden');
    socket.acceptWork({ type: 'add_auto_work_ready', request_id: workId });
    expect(() => socket.requireRpc()).not.toThrow();
    expect(socket.permitsCreation).toBe(item.creates);
  }
  expect(() => adapter.relayReadiness(frame('add_auto_work_subscribe'), false)).toThrow('unknown_operation');
});

test('recovery ACK is distinct and closed; frozen ACKs gain no optional mode/flag keys', () => {
  for (const ack of [r7.RELAY_READY, recoveryReady]) {
    for (const key of ['recovery', 'enabled', 'mode', 'group_id', 'request_id']) {
      expect(() => adapter.checkFrame({ ...ack, [key]: true })).toThrow();
    }
    expect(() => adapter.checkFrame({ ...ack, channels: [...ack.channels].reverse() })).toThrow();
    expect(() => adapter.checkFrame({ ...ack, grouped: false })).toThrow();
  }
  expect(() => adapter.checkFrame({ ...recoverySubscribe, group_id: vectors.route.group_id })).toThrow();
  expect(() => recovered(false, r7.RELAY_READY)).toThrow('receipt_mismatch');
});

test('recovery socket cannot promote; retirement fences late ACKs and reconnect needs both handshakes', () => {
  const old = recovered(true);
  expect(old.permitsCreation).toBe(false);
  expect(() => old.accept(r7.RELAY_READY)).toThrow('receipt_mismatch');
  old.retire();
  expect(() => old.requireRpc()).toThrow('forbidden');
  expect(() => old.accept(recoveryReady)).toThrow('unavailable');
  expect(() => old.acceptWork({ type: 'add_auto_work_ready', request_id: workId })).toThrow('forbidden');
  const next = new adapter.ConnectorReadiness(true);
  expect(() => next.acceptWork({ type: 'add_auto_work_ready', request_id: workId })).toThrow('forbidden');
  expect(next.permitsCreation).toBe(false);
  next.accept(adapter.relayReadiness(next.subscribe(), true));
  next.subscribeWork('53'.repeat(16));
  next.acceptWork({ type: 'add_auto_work_ready', request_id: '53'.repeat(16) });
  expect(next.permitsCreation).toBe(true);
});

test('recovery command vectors permit saved work and refuse new allocation, result selection and authority', () => {
  for (const item of vectors.recovery.operations) {
    const value = frame(item.type), before = hex(C(value));
    const check = () => adapter.checkRecoveryCommand(value, item.saved);
    if (item.error) expect(check).toThrow(item.error); else expect(check).not.toThrow();
    expect(hex(C(value))).toBe(before);
    if (item.type !== 'add_auto_read_poll') expect(() => adapter.checkRecoveryCommand(value, { ...item.saved, group: false })).toThrow('unavailable');
  }
  for (const type of ['add_auto_group_put', 'add_auto_evidence_fetch', 'add_auto_rpc']) {
    expect(() => adapter.checkRecoveryCommand(frame(type), { group: true, exactAck: true })).toThrow('unknown_operation');
  }
  expect(contract).toContain('without writes or republishing');
  expect(contract).toContain('never initial plan registration/new proposal acceptance');
  expect(contract).toContain('R MUST NOT open its Pair/ticket');
});

test('all grouped-r6 recovery requests are closed, correlated and inaccessible to ungrouped work', () => {
  const pairs = vectors.recovery.legacy_pairs;
  expect(pairs.map((p: any) => p.request.frame.type)).toEqual(adapter.legacyRecoveryTypes);
  for (const { request, reply } of pairs) {
    adapter.checkLegacyReply(request, reply);
    const facts = { group: true, selectedR6: true, snapshotRepair: true, admittedPacket: true, existingPlan: true,
      savedResult: true, authorizedJob: true, authorizedNotice: true };
    expect(() => adapter.checkRecoveryCommand(request, facts)).not.toThrow();
    expect(() => adapter.checkRecoveryCommand(request, { ...facts, selectedR6: false })).toThrow('unavailable');
    expect(() => adapter.checkLegacyReply(request, { ...reply, group_id: 'ab'.repeat(16) })).toThrow('scope_mismatch');
    expect(() => adapter.checkFrame({ ...request, frame: { ...request.frame, extra: true } })).toThrow('invalid_shape');
    expect(() => adapter.checkFrame({ ...reply, response: { ...reply.response, extra: true } })).toThrow('invalid_shape');
    const wrongReply = pairs.find((p: any) => p.reply.response.type !== reply.response.type).reply;
    expect(() => adapter.checkLegacyReply(request, wrongReply)).toThrow('receipt_mismatch');
    adapter.checkLegacyReply(request, { ...reply, response: { type: 'error', code: 'unavailable' } });
  }
  for (const type of ['add_code_put', 'add_code_ticket_register', 'add_code_offer_publish', 'add_auto_rpc', 'add_auto_legacy_recover']) {
    expect(() => adapter.checkFrame({ ...pairs[0].request, frame: { type } })).toThrow('unknown_operation');
  }
  const read = structuredClone(pairs.find((p: any) => p.reply.response.type === 'add_code_read_requests'));
  read.reply.response.requests[0].request.request.body.enc_key = 'ab'.repeat(32);
  expect(() => adapter.checkFrame(read.reply)).toThrow('invalid_shape');
});

test('flag-off readiness still serves secret-free historical outcomes across an erased-state reconnect', async () => {
  const socket = recovered(false);
  socket.requireRpc();
  const reconnect = recovered(true); // R still off although C was restarted with creation on.
  reconnect.requireRpc();
  for (const item of vectors.historical) {
    const saved = JSON.parse(JSON.stringify({ route: vectors.route, context: item.context, plan: item.plan }));
    expect(JSON.stringify(saved)).not.toContain('ticket_key');
    expect(await adapter.authorizeEvidence(saved.route, saved.context, saved.plan, item.request, item.now, item.current)).toBe(item.key);
    const bad = structuredClone(item.request); bad.signature = '00'.repeat(64);
    await expect(adapter.authorizeEvidence(saved.route, saved.context, saved.plan, bad, item.now, item.current)).rejects.toThrow('unavailable');
  }
  const reserved = vectors.historical.find((h: any) => h.id === 'b_before_challenge_in_grace');
  await expect(adapter.authorizeEvidence(vectors.route, reserved.context, null, reserved.request, vectors.route.expires + 600000)).rejects.toThrow('unavailable');
});

test('creation-disabled C preserves committed DeviceAdded gate using independent decoder acceptances', async () => {
  const socket = recovered(false), delivery = vectors.device_added_delivery;
  expect(socket.permitsCreation).toBe(false);
  await adapter.checkDeviceAddedApp(delivery.app, delivery.envelope.header, crypto.successor, delivery.accepted);
  await expect(adapter.checkDeviceAddedApp(delivery.app, delivery.envelope.header, crypto.successor, delivery.accepted.slice(1))).rejects.toThrow();
  expect(contract).toContain('that acceptance proves decoder');
  expect(contract).toContain('An incompatible binary MUST NOT resume');
  expect(contract).toContain('### 14.1. Flag/rollback/downgrade/reconnect closure scan (Round 5)');
});
