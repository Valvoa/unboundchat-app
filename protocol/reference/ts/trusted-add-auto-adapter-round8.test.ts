// SPDX-License-Identifier: MIT
import { expect, test } from 'bun:test';
import * as adapter from './trusted-add-auto-adapter';

test('round 8 regression: admitted losers have a closed refusal path independent of winning Context', async () => {
  const contract = await Bun.file(new URL('../../extensions/trusted_add_auto_v1_r7_adapter.md', import.meta.url)).text();
  expect(contract.includes('### 5.1. Authenticated loser refusal')).toBe(true);
  expect(contract.includes('winner cancellation never promotes a loser')).toBe(true);
  expect(contract.includes('R11')).toBe(true);
});

test('round 8 regression: admission fence is a correlated closed operation', () => {
  const frame = { type: 'add_auto_ticket_fence', group_id: 'aa'.repeat(16), route_hash: 'bb'.repeat(32) };
  expect(() => adapter.checkFrame(frame)).not.toThrow();
  expect(() => adapter.checkFrame({ type: 'add_auto_rpc', request_id: 'cc'.repeat(16), frame })).not.toThrow();
  expect(() => adapter.checkFrame({ ...frame, winner: 'private_sentinel' })).toThrow('invalid_shape');
});

import { C, cat, hex, unhex, sha, dh, extract, expand, publicKey, hpkeSeal, hpkeOpen, hmac } from './crypto';
import { padded, unpad } from './protocol';
import * as r7 from './trusted-add-auto';
import * as loser from './trusted-add-auto-loser';

const v = await Bun.file(new URL('../../vectors/trusted-add-auto-v1-r7-adapter.json', import.meta.url)).json();
const frozen = await Bun.file(new URL('../../vectors/trusted-add-auto-v1-r7.json', import.meta.url)).json();
const f = v.loser_refusal;
const clone = <T>(x: T): T => structuredClone(x);
const open = (packet = f.store.value.packet, ticket = frozen.ticket, saved = f.entries[1].packet, request = f.request, seed = f.device_seed) =>
  loser.openTicketRefusal(packet, ticket, saved, request, unhex(seed));
const gate = (context = v.context, store = f.store.value, now = frozen.now, entries = f.entries, fence = f.fence.value) =>
  loser.checkRefusalStore(v.route, context, fence, entries, store, now);

async function reseal(plaintext: any, header = f.entries[1].packet.header) {
  const ctx = r7.ticketHpkeContext('result', await r7.hash(frozen.ticket), header);
  const sealed = await hpkeSeal(unhex(f.request.body.device.enc_key), ctx.info, ctx.aad, padded(plaintext, 32768), unhex('98'.repeat(32)));
  return { header, enc: hex(sealed.enc), ciphertext: hex(sealed.ct) };
}

test('round 8: public vectors authenticate both real requests and refusal, keeping winner crypto frozen', async () => {
  expect(f.hosted_qualified).toBe(false);
  for (const item of [f.fence, f.store, f.plaintext]) {
    expect(hex(C(item.value))).toBe(item.canonical);
    expect(await r7.hash(item.value)).toBe(item.hash);
  }
  expect(f.entries[0].packet).toEqual(frozen.hpke.find((h: any) => h.id === 'ticket_request').packet);
  expect(f.frozen_winner_packet_hash).toBe(v.context.packet_hash);
  for (const entry of f.entries) {
    const request = await loser.openAdmittedTicket(v.route, entry, frozen.ticket, unhex(f.bootstrap_seed), frozen.now);
    expect(request.body.device).toEqual(entry.admission === 1 ? frozen.device : f.request.body.device);
  }
  const replay = await loser.sealTicketRefusal(v.route, f.fence.value, f.entries, f.entries[0].packet_hash,
    f.entries[1].packet_hash, frozen.ticket, unhex(f.bootstrap_seed), frozen.now, unhex(f.result_ephemeral));
  expect(replay.store).toEqual(f.store.value);
  expect(replay.plaintext).toEqual(f.plaintext.value);
  expect(await open()).toEqual(f.plaintext.value);
  const auth = f.authentication;
  const shared = await dh(unhex(f.device_seed), unhex(frozen.ticket.bootstrap_enc));
  expect(hex(shared)).toBe(auth.shared);
  expect(hex(await dh(unhex(f.bootstrap_seed), unhex(f.request.body.device.enc_key)))).toBe(auth.shared);
  expect(hex(await sha(cat(r7.A7('ticket-refusal-salt'), unhex(await r7.hash(frozen.ticket)))))).toBe(auth.salt);
  expect(hex(cat(r7.A7('ticket-refusal-key'), unhex(f.entries[1].packet_hash)))).toBe(auth.info);
  expect(hex(await expand(await extract(unhex(auth.salt), shared), unhex(auth.info), 32))).toBe(auth.key);
  expect(hex(cat(r7.A7('ticket-refusal-auth'), C(f.plaintext.value.body)))).toBe(auth.input);
  expect(hex(await hmac(unhex(auth.key), unhex(auth.input)))).toBe(f.plaintext.value.auth);
  const hpke = r7.ticketHpkeContext('result', await r7.hash(frozen.ticket), f.entries[1].packet.header);
  expect([hex(hpke.info), hex(hpke.aad)]).toEqual([auth.hpke_info, auth.hpke_aad]);
  await gate();
  expect(f.store.value.packet.header).toEqual(f.entries[1].packet.header);
  expect(f.store.value.packet.ciphertext.length / 2).toBe(32784);
});

test('round 8: refusal closed schemas forbid winner metadata, success fields and all unknown states', async () => {
  const plain = f.plaintext.value;
  loser.checkTicketRefusal(plain);
  expect(Object.keys(plain.body).sort()).toEqual([...Object.keys(r7.MODE), 'group_id', 'request_id', 'ticket_hash', 'packet_hash', 'device', 'state', 'reason'].sort());
  for (const key of ['winner', 'name', 'offer', 'offer_request', 'selected_revision', 'plan', 'transcript_hash', 'receipt', 'list']) {
    expect(() => loser.checkTicketRefusal({ ...plain, body: { ...plain.body, [key]: 'private_winner_sentinel' } })).toThrow('invalid_shape');
  }
  for (const key of Object.keys(plain.body)) {
    const bad = clone(plain); delete bad.body[key]; expect(() => loser.checkTicketRefusal(bad)).toThrow();
  }
  for (const change of [{ state: 'committed' }, { state: 'pending' }, { reason: 'user_cancelled' }, { reason: 'arbitrary_private_text' }, { device: frozen.device, winner: frozen.device }]) {
    expect(() => loser.checkTicketRefusal({ ...plain, body: { ...plain.body, ...change } })).toThrow();
  }
  expect(() => loser.checkTicketRefusal({ ...plain, extra: true })).toThrow();
  expect(() => r7.checkBody('ticket-result', plain.body)).toThrow();
  expect(() => r7.checkBody('terminal-receipt', plain.body)).toThrow();
  for (const item of [f.store.value, f.fence.value]) {
    adapter.checkFrame(item);
    for (const key of Object.keys(item)) { const bad = clone(item); delete bad[key]; expect(() => adapter.checkFrame(bad)).toThrow(); }
  }
});

test('round 8: HPKE alone and possession of shared ticket_key cannot forge C bootstrap authentication', async () => {
  const plain = clone(f.plaintext.value);
  plain.auth = hex(await hmac(unhex(frozen.ticket.ticket_key), cat(r7.A7('ticket-refusal-auth'), C(plain.body))));
  await expect(open(await reseal(plain))).rejects.toThrow('invalid_proof');
  plain.auth = '00'.repeat(32);
  await expect(open(await reseal(plain))).rejects.toThrow('invalid_proof');
  // Even another admitted code holder knows no static DH shared with this B.
  const otherBootstrap = { ...frozen.ticket, bootstrap_enc: hex(await publicKey('X25519', unhex('99'.repeat(32)))) };
  await expect(open(f.store.value.packet, otherBootstrap)).rejects.toThrow();
  await expect(open(f.store.value.packet, frozen.ticket, f.entries[1].packet, f.request, '9a'.repeat(32))).rejects.toThrow('scope_mismatch');
  const badTag = clone(f.store.value.packet); badTag.ciphertext = '00' + badTag.ciphertext.slice(2);
  await expect(open(badTag)).rejects.toThrow();
});

test('round 8: request hash, Device, header, ticket and group substitution never project terminal', async () => {
  for (const change of [{ packet_hash: f.entries[0].packet_hash }, { device: frozen.device }, { group_id: 'aa'.repeat(16) },
    { ticket_hash: 'aa'.repeat(32) }, { request_id: 'aa'.repeat(16) }]) {
    await expect(open(await reseal({ ...f.plaintext.value, body: { ...f.plaintext.value.body, ...change } }))).rejects.toThrow('scope_mismatch');
  }
  await expect(open(f.store.value.packet, frozen.ticket, f.entries[0].packet)).rejects.toThrow('scope_mismatch');
  const header = { ...f.store.value.packet.header, request_id: 'aa'.repeat(16) };
  await expect(open({ ...f.store.value.packet, header })).rejects.toThrow('scope_mismatch');
  const ctx = r7.ticketHpkeContext('result', await r7.hash(frozen.ticket), f.store.value.packet.header);
  const clear = unpad(await hpkeOpen(unhex(f.device_seed), unhex(f.store.value.packet.enc), ctx.info, ctx.aad, unhex(f.store.value.packet.ciphertext)));
  expect(clear).toEqual(f.plaintext.value);
});

test('round 8: complete frozen inbox required, partial/reordered/changed/gapped pages cannot authorize selection', async () => {
  await loser.checkTicketFence(v.route, f.fence.value, f.entries);
  for (const entries of [f.entries.slice(0, 1), f.entries.slice(1), f.entries.toReversed(),
    [...f.entries, f.entries[1]], f.entries.map((e: any) => ({ ...e, admission: e.admission + 1 })),
    f.entries.map((e: any) => ({ ...e, packet_hash: 'aa'.repeat(32) }))]) {
    await expect(loser.checkTicketFence(v.route, f.fence.value, entries)).rejects.toThrow();
  }
  for (const change of [{ through: 1 }, { through: 31 }, { inbox_hash: 'aa'.repeat(32) }, { group_id: 'aa'.repeat(16) }]) {
    await expect(loser.checkTicketFence(v.route, { ...f.fence.value, ...change }, f.entries)).rejects.toThrow();
  }
  expect((await loser.ticketFence(v.route, [])).through).toBe(0);
});

test('round 8: one winner plus all valid loser seals prepared before atomic reservation; candidate cannot change', async () => {
  const inputs = await loser.prepareR7TicketSelection(v.route, f.fence.value, f.entries, frozen.ticket,
    unhex(f.bootstrap_seed), frozen.now, f.entries[0].packet_hash);
  expect(inputs.dispositions.map((d: any) => d.state)).toEqual(['winner', 'refused']);
  expect(inputs.refusals).toHaveLength(1);
  expect(await open(inputs.refusals[0].packet)).toEqual(f.plaintext.value);
  await expect(loser.prepareR7TicketSelection(v.route, f.fence.value, f.entries, frozen.ticket,
    unhex(f.bootstrap_seed), frozen.now, f.entries[1].packet_hash)).rejects.toThrow('scope_mismatch');
  await expect(loser.prepareR7TicketSelection(v.route, f.fence.value, f.entries, frozen.ticket,
    unhex(f.bootstrap_seed), v.route.expires, f.entries[0].packet_hash)).rejects.toThrow('pair_expired');
  await expect(loser.sealTicketRefusal(v.route, f.fence.value, f.entries, f.entries[0].packet_hash,
    'aa'.repeat(32), frozen.ticket, unhex(f.bootstrap_seed), frozen.now)).rejects.toThrow('unavailable');
  await expect(loser.sealTicketRefusal(v.route, f.fence.value, f.entries, f.entries[0].packet_hash,
    f.entries[0].packet_hash, frozen.ticket, unhex(f.bootstrap_seed), frozen.now)).rejects.toThrow('pair_used');
});

test('round 8: invalid admitted packet gets neither reservation nor pair_used seal, honest later request wins', async () => {
  const bad = clone(f.entries[0].packet); bad.ciphertext = '00'.repeat(4112);
  const entries = [{ ...f.entries[0], packet: bad, packet_hash: await r7.hash(bad) }, f.entries[1]];
  const fence = await loser.ticketFence(v.route, entries);
  const inputs = await loser.prepareR7TicketSelection(v.route, fence, entries, frozen.ticket,
    unhex(f.bootstrap_seed), frozen.now, f.entries[1].packet_hash);
  expect(inputs.dispositions.map((d: any) => d.state)).toEqual(['invalid', 'winner']);
  expect(inputs.invalid).toEqual([{ packet_hash: entries[0].packet_hash, code: 'invalid_proof' }]);
  expect(inputs.refusals).toEqual([]);
  await expect(loser.sealTicketRefusal(v.route, fence, entries, entries[1].packet_hash, entries[0].packet_hash,
    frozen.ticket, unhex(f.bootstrap_seed), frozen.now)).rejects.toThrow();
});

test('round 8: R rejects unadmitted/winning/wrong-scope stores without granting a second Context', async () => {
  await gate();
  for (const store of [{ ...f.store.value, packet_hash: f.entries[0].packet_hash },
    { ...f.store.value, packet_hash: 'aa'.repeat(32) }, { ...f.store.value, group_id: 'aa'.repeat(16) },
    { ...f.store.value, packet: { ...f.store.value.packet, header: f.entries[0].packet.header } }]) {
    await expect(gate(v.context, store)).rejects.toThrow();
  }
  for (const now of [v.route.expires, v.route.expires + 600000]) await expect(gate(v.context, f.store.value, now)).rejects.toThrow('pair_expired');
  // The selected-r6 Context is a saved validated coordinator input, no new r6
  // body or invented r7 commit; only the admitted r7 losing slot may be stored.
  const r6flow = v.grouped_r6_lifecycle;
  const r6entry = { admission: 1, revision: 6, packet_hash: r6flow.context.packet_hash, packet: r6flow.ticket_request.packet };
  const entries = [r6entry, f.entries[1]];
  const fence = await loser.ticketFence(v.route, entries);
  await gate(r6flow.context, f.store.value, frozen.now, entries, fence);
  expect(f.request.body.device).not.toEqual(v.context.joiner);
});

test('round 8: exact cache/outbox replay survives serialized restart and refuses changed seals', async () => {
  const saved = loser.cacheRefusal(null, f.store.value);
  const restarted = JSON.parse(new TextDecoder().decode(C(saved)));
  expect(loser.cacheRefusal(restarted, f.store.value)).toEqual(saved);
  const changed = clone(saved); changed.packet.enc = 'aa'.repeat(32);
  expect(() => loser.cacheRefusal(saved, changed)).toThrow('idempotency_conflict');
  const changedKind = { ...saved, type: 'add_auto_ticket_result' };
  expect(() => loser.cacheRefusal(saved, changedKind)).toThrow();
  // Erased ticket_key/bootstrap private key is not used by R authorization,
  // immutable-cache replay, or B's independent verification after C's commit.
  await gate(v.context, restarted);
  expect(await open(restarted.packet)).toEqual(f.plaintext.value);
});

test('round 8: verified refusal projects terminal refused only for saved generation/packet', async () => {
  const verified = await open();
  expect(loser.projectTicketRefusal(verified, f.entries[1].packet_hash, 8, 8)).toEqual(f.projection);
  expect(loser.projectTicketRefusal(clone(verified), f.entries[1].packet_hash, 8, 8)).toEqual(f.projection);
  expect(() => loser.projectTicketRefusal(verified, f.entries[0].packet_hash, 8, 8)).toThrow('receipt_mismatch');
  expect(() => loser.projectTicketRefusal(verified, f.entries[1].packet_hash, 9, 8)).toThrow('receipt_mismatch');
  expect(() => loser.projectTicketRefusal({ type: 'error', code: 'pair_used' }, f.entries[1].packet_hash, 8, 8)).toThrow();
  expect(() => loser.projectTicketRefusal({ pending: true }, f.entries[1].packet_hash, 8, 8)).toThrow();
});

test('round 8: recovery only replays saved fence/seals; original admission and generation facts required', () => {
  const fence = { type: 'add_auto_ticket_fence', group_id: v.route.group_id, route_hash: f.fence.value.route_hash };
  expect(() => adapter.checkRecoveryCommand(fence, { group: true, exactAck: true })).not.toThrow();
  expect(() => adapter.checkRecoveryCommand(fence, { group: true })).toThrow('not_found');
  expect(() => adapter.checkRecoveryCommand(f.store.value, { group: true, admittedPacket: true, savedResult: true })).not.toThrow();
  for (const facts of [{ group: false }, { group: true, admittedPacket: true }, { group: true, savedResult: true }]) {
    expect(() => adapter.checkRecoveryCommand(f.store.value, facts)).toThrow();
  }
});

async function entryFor(body: any, signingSeed: string, admission: number, corrupt: 'mac' | 'signature' | null = null) {
  const proof = corrupt === 'mac' ? '00'.repeat(32) : await r7.ticketProof(frozen.ticket.ticket_key, body);
  const request = await r7.signMessage('ticket-request', body, unhex(signingSeed), proof);
  if (corrupt === 'signature') request.signature = '00'.repeat(64);
  const header = { ...f.entries[0].packet.header, request_id: body.request_id };
  const ctx = r7.ticketHpkeContext('request', await r7.hash(frozen.ticket), header);
  const seal = await hpkeSeal(unhex(frozen.ticket.bootstrap_enc), ctx.info, ctx.aad, padded({ ...request, proof }, 4096), unhex('9b'.repeat(32)));
  const packet = { header, enc: hex(seal.enc), ciphertext: hex(seal.ct) };
  return { request, entry: { admission, revision: 7, packet_hash: await r7.hash(packet), packet } };
}

test('round 8: valid new request from same Device loses; exact original retry remains the winning fingerprint', async () => {
  const other = await entryFor({ ...frozen.ticket_request.body, request_id: '9c'.repeat(16) }, frozen.seeds.device, 2);
  const entries = [f.entries[0], other.entry];
  const fence = await loser.ticketFence(v.route, entries);
  const inputs = await loser.prepareR7TicketSelection(v.route, fence, entries, frozen.ticket,
    unhex(f.bootstrap_seed), frozen.now, f.entries[0].packet_hash);
  expect(inputs.dispositions.map((d: any) => d.state)).toEqual(['winner', 'refused']);
  const verified = await loser.openTicketRefusal(inputs.refusals[0].packet, frozen.ticket, other.entry.packet, other.request, unhex('ca'.repeat(32)));
  expect(verified.body.device).toEqual(frozen.device);
  expect(verified.body.packet_hash).toBe(other.entry.packet_hash);
  expect(verified.body.packet_hash).not.toBe(f.entries[0].packet_hash);
});

test('round 8: genuine HPKE with bad ticket MAC or B signature cannot obtain authenticated loser evidence', async () => {
  for (const corrupt of ['mac', 'signature'] as const) {
    const other = await entryFor({ ...f.request.body, request_id: '9d'.repeat(16) }, f.sign_seed, 2, corrupt);
    const entries = [f.entries[0], other.entry], fence = await loser.ticketFence(v.route, entries);
    const inputs = await loser.prepareR7TicketSelection(v.route, fence, entries, frozen.ticket,
      unhex(f.bootstrap_seed), frozen.now, f.entries[0].packet_hash);
    expect(inputs.dispositions.map((d: any) => d.state)).toEqual(['winner', 'invalid']);
    expect(inputs.refusals).toHaveLength(0);
    await expect(loser.sealTicketRefusal(v.route, fence, entries, f.entries[0].packet_hash, other.entry.packet_hash,
      frozen.ticket, unhex(f.bootstrap_seed), frozen.now)).rejects.toThrow();
  }
});

test('round 8: invalid/all-zero recipient DH aborts batch preparation before any reservation', async () => {
  const other = await entryFor({ ...f.request.body, device: { ...f.request.body.device, enc_key: '00'.repeat(32) } }, f.sign_seed, 2);
  const entries = [f.entries[0], other.entry], fence = await loser.ticketFence(v.route, entries);
  await expect(loser.prepareR7TicketSelection(v.route, fence, entries, frozen.ticket,
    unhex(f.bootstrap_seed), frozen.now, f.entries[0].packet_hash)).rejects.toThrow();
});

test('round 8: fence retains group-wide 30 fingerprint bound, including invalid entries and both revisions', async () => {
  const entries = clone(f.entries);
  for (let admission = 3; admission <= 30; admission++) {
    const packet = clone(f.entries[1].packet);
    packet.header.request_id = admission.toString(16).padStart(2, '0').repeat(16);
    entries.push({ admission, revision: 7, packet_hash: await r7.hash(packet), packet });
  }
  const fence = await loser.ticketFence(v.route, entries);
  expect(fence.through).toBe(30);
  await expect(loser.ticketFence(v.route, [...entries, { ...entries[29], admission: 31 }])).rejects.toThrow();
  // The same identity with a changed packet must conflict at admission; a
  // forged frozen snapshot with duplicate request IDs must also fail closed.
  const packet = clone(f.entries[1].packet); packet.enc = 'aa'.repeat(32);
  const duplicateId = [...f.entries, { admission: 3, revision: 7, packet_hash: await r7.hash(packet), packet }];
  await expect(loser.ticketFence(v.route, duplicateId)).rejects.toThrow('idempotency_conflict');
});
