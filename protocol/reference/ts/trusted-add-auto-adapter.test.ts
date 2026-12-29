// SPDX-License-Identifier: MIT
import { expect, test } from 'bun:test';
import { C, hex, unhex, sha } from './crypto';
import * as r7 from './trusted-add-auto';
import * as adapter from './trusted-add-auto-adapter';
import { buildAdapterVectors } from './generate-trusted-add-auto-adapter';

const v = await Bun.file(new URL('../../vectors/trusted-add-auto-v1-r7-adapter.json', import.meta.url)).json();
const crypto = await Bun.file(new URL('../../vectors/trusted-add-auto-v1-r7.json', import.meta.url)).json();
const clone = <T>(value: T): T => structuredClone(value);
const frame = (type: string) => clone(v.frames.find((f: any) => f.value.type === type).value);

test('adapter fixtures regenerate byte-identically without rewriting crypto fixtures', async () => {
  expect(await buildAdapterVectors()).toEqual(v);
  expect(new Set([...v.frames,...v.packet_terminal.frames].map((f: any) => f.value.type))).toEqual(new Set(adapter.frameTypes));
  expect(v.bootstraps.map((f: any) => f.value.operation).sort()).toEqual(adapter.bootstrapOperations.toSorted());
  expect(v.apps.map((f: any) => f.value.operation).sort()).toEqual(Object.keys(adapter.appChecks).sort());
});

test('r6/rev-2 and r7 cryptographic object bytes retain their independent freeze pins', async () => {
  const pins = {
    '../../spec.md': '49c8ee19574fa88ac76fbb6795f58dc68a478cde03432b29d8091fd891a84ca8',
    '../../extensions/trusted_add_code_v1.md': '90505597781b5b623162354fe037b2614e283dd41f012526160887fb55194637',
    '../../vectors/e2e-v1.json': 'aabcbca5b6f4f8fd68eb6cfe5b17ff5276014acfeb2394b0d1792c38d850aa52',
    '../../vectors/trusted-add-code-v1.json': '38ed3a73d82138c7c7fa27ae5eaa6a129fc00d056b001c65330bf6a1e1a35b25',
    '../../vectors/trusted-add-auto-v1-r7.json': '18c69aab9a97acd1c3b04c52b5faa036a71ea5c42e0c28550bd451325fb4f3b7',
  };
  for (const [path, pin] of Object.entries(pins)) {
    let bytes = new Uint8Array(await Bun.file(new URL(path, import.meta.url)).arrayBuffer());
    if (path === '../../spec.md') {
      // Round 3 adds negotiated r7 allow-list rows only. Removing those rows
      // must recover the entire round-2 spec byte-for-byte, with its old pin.
      const text = new TextDecoder().decode(bytes).replace(/^\| `trusted_add_auto_[^\n]*\n/gm, '');
      bytes = new TextEncoder().encode(text);
    }
    expect(hex(await sha(bytes)), path).toBe(pin);
  }
});

for (const [i, item] of [...v.frames,...v.packet_terminal.frames].entries()) test(`adapter frame ${i}: ${item.value.type} exact bytes and closed schema`, async () => {
  expect(hex(C(item.value))).toBe(item.canonical);
  expect(await r7.hash(item.value)).toBe(item.hash);
  expect(adapter.decodeFrame(unhex(item.canonical))).toEqual(item.value);
  expect(() => adapter.checkFrame({ ...item.value, extra: false })).toThrow();
  for (const key of Object.keys(item.value)) {
    const bad = clone(item.value); delete bad[key];
    expect(() => adapter.checkFrame(bad), key).toThrow();
  }
});

for (const item of v.negatives) test(`shared adapter negative: ${item.id}`, () => {
  const bad = frame(item.type);
  let target = bad;
  for (const key of item.path.slice(0, -1)) target = target[key];
  target[item.path.at(-1)] = clone(item.value);
  expect(() => adapter.checkFrame(bad)).toThrow(item.error);
});

for (const [kind, items] of [['bootstrap', v.bootstraps], ['app', v.apps], ['http', v.http]] as const) {
  for (const item of items) test(`adapter ${kind}: ${item.value.operation ?? item.value.kind} closed body`, async () => {
    expect(hex(C(item.value))).toBe(item.canonical); expect(await r7.hash(item.value)).toBe(item.hash);
    const check = (value: any) => kind === 'bootstrap' ? adapter.checkBootstrap(value) : kind === 'app'
      ? adapter.checkAppBody(value.operation, value.body) : adapter.checkHttpBody(value.kind, value.body);
    check(item.value);
    // HTTP bodies can be a raw ticket; all are closed, including nested bodies.
    const bad = clone(item.value);
    bad.body.extra = true;
    expect(() => check(bad)).toThrow();
  });
}

test('canonical ingress rejects duplicate keys, whitespace, wrong bytes and negative zero', () => {
  for (const text of ['{"type":"add_auto_work_ready","request_id":"' + '00'.repeat(16) + '","request_id":"' + '00'.repeat(16) + '"}',
    ' ' + new TextDecoder().decode(C(frame('add_auto_work_ready'))), '{"limit":-0,"type":"add_auto_read_poll","channel":"status"}']) {
    expect(() => adapter.decodeFrame(new TextEncoder().encode(text))).toThrow();
  }
  expect(() => adapter.decodeFrame(Uint8Array.of(0xff))).toThrow();
});

test('group publication binds both original headers and exact route digest', async () => {
  const put = frame('add_auto_group_put');
  expect(await adapter.verifyPut(v.route, put)).toEqual({ r6_record_hash: await r7.hash(put.r6_record), r7_record_hash: await r7.hash(put.r7_record) });
  for (const mutate of [
    (p: any) => p.route_hash = 'aa'.repeat(32),
    (p: any) => p.r6_record.header.expires++,
    (p: any) => p.r7_record.header.record_salt = 'aa'.repeat(16),
    (p: any) => p.group_id = 'aa'.repeat(16),
  ]) { const bad = clone(put); mutate(bad); await expect(adapter.verifyPut(v.route, bad)).rejects.toThrow('scope_mismatch'); }
  for (const mutate of [
    (r: any) => r.r6.pair_id = r.r7.pair_id,
    (r: any) => r.r6.ticket_id = r.r7.ticket_id,
    (r: any) => r.r6.header.expires++,
    (r: any) => r.r6.header.record_salt = r.r7.header.record_salt,
    (r: any) => r.r6.header.locator = 'ZZ',
    (r: any) => r.expires = r.issued + 120001,
    (r: any) => r.requester.admin = false,
  ]) { const bad = clone(v.route); mutate(bad); expect(() => adapter.checkGroupRoute(bad)).toThrow(); }
  const state = frame('add_auto_group_state'); state.r6_record_hash = null;
  expect(() => adapter.checkFrame(state)).toThrow('invalid_shape');
});

test('context and proposal replay is one-way; no packet/key/plan replacement', () => {
  const early = { ...v.context, transcript_hash: null };
  adapter.checkSnapshotReplay('context', early, v.context);
  adapter.checkSnapshotReplay('context', v.context, v.context);
  expect(() => adapter.checkSnapshotReplay('context', v.context, early)).toThrow('idempotency_conflict');
  for (const key of ['packet_hash', 'offer_hash', 'pair_id']) {
    const bad = clone(v.context); bad[key] = 'aa'.repeat(key === 'pair_id' ? 16 : 32);
    expect(() => adapter.checkSnapshotReplay('context', v.context, bad)).toThrow('idempotency_conflict');
  }
  const before = clone(v.plan); before.survivors.forEach((s: any) => s.proposal_key = null);
  adapter.checkSnapshotReplay('plan', before, v.plan);
  expect(() => adapter.checkSnapshotReplay('plan', v.plan, before)).toThrow('idempotency_conflict');
  const swapped = clone(v.plan); swapped.survivors[0].proposal_key = 'aa'.repeat(32);
  expect(() => adapter.checkSnapshotReplay('plan', v.plan, swapped)).toThrow('idempotency_conflict');
});

test('ticket and read bounds reject v6/v7 decoder confusion and larger work pages', () => {
  const wait = frame('add_auto_ticket_wait'); wait.wait_ms = 25001;
  expect(() => adapter.checkFrame(wait)).toThrow();
  wait.wait_ms = 1; wait.packet.header.revision = 6;
  expect(() => adapter.checkFrame(wait)).toThrow();
  const packets = frame('add_auto_ticket_packets'); packets.packets[0].revision = 6;
  expect(() => adapter.checkFrame(packets)).toThrow();
  const poll = frame('add_auto_ticket_poll'); poll.limit = 9;
  expect(() => adapter.checkFrame(poll)).toThrow();
  const result = frame('add_auto_evidence_result'); result.ciphertext += '00';
  expect(() => adapter.checkFrame(result)).toThrow();
  const read = frame('add_auto_read_result'); read.request_id = 'aa'.repeat(16);
  expect(() => adapter.checkFrame(read)).toThrow('scope_mismatch');
  const jobs = frame('add_auto_read_requests'); jobs.requests[0].endpoint = v.route.requester.id;
  expect(() => adapter.checkFrame(jobs)).toThrow('scope_mismatch');
});

test('RPC correlation refuses late/mismatched reply and nested/mutation smuggling', () => {
  const rpc = frame('add_auto_rpc'), reply = frame('add_auto_rpc_result');
  adapter.checkRpcReply(reply, rpc.request_id, 'add_auto_group_registered', { group_id: v.route.group_id, route_hash: reply.response.route_hash });
  expect(() => adapter.checkRpcReply(reply, 'aa'.repeat(16), 'add_auto_group_registered', {})).toThrow('receipt_mismatch');
  expect(() => adapter.checkRpcReply(reply, rpc.request_id, 'add_auto_group_closed', {})).toThrow('receipt_mismatch');
  expect(() => adapter.checkRpcReply(reply, rpc.request_id, 'add_auto_group_registered', { route_hash: 'aa'.repeat(32) })).toThrow('receipt_mismatch');
  for (const inner of [rpc, frame('add_auto_group_put'), frame('add_auto_evidence_fetch'), { type: 'publish', envelope: {} }]) {
    expect(() => adapter.checkFrame({ ...rpc, frame: inner })).toThrow('unknown_operation');
  }
});

for (const item of v.historical) test(`secret-free historical authorization: ${item.id}`, async () => {
  expect(await adapter.authorizeEvidence(v.route, item.context, item.plan, item.request, item.now, item.current)).toBe(item.key);
  expect(JSON.stringify([v.route, item.context, item.plan])).not.toContain('ticket_key');
  const changed = clone(item.request); changed.signature = '00'.repeat(64);
  await expect(adapter.authorizeEvidence(v.route, item.context, item.plan, changed, item.now, item.current)).rejects.toThrow('unavailable');
});

test('historical admission rejects mismatches, missing proposal and B exactly at grace', async () => {
  const b = v.historical.find((h: any) => h.id === 'b_before_challenge_in_grace');
  await expect(adapter.authorizeEvidence(v.route, b.context, null, b.request, v.route.expires + 600000)).rejects.toThrow('unavailable');
  const survivor = v.historical.find((h: any) => h.id === 'survivor_after_grace');
  for (const patch of [{ predecessor_hash: 'aa'.repeat(32) }, { group_id: 'aa'.repeat(16) }, { plan_start_hash: 'aa'.repeat(32) },
    { pair_id: null }, { transcript_hash: null }, { device_id: crypto.device.id }]) {
    // Re-sign with the real saved survivor key: correlation, not just signature,
    // must reject a request attempting to borrow another context's authority.
    const req = await r7.signMessage('evidence-request', { ...survivor.request.body, ...patch }, unhex(crypto.seeds.survivor));
    await expect(adapter.authorizeEvidence(v.route, v.context, v.plan, req, survivor.now)).rejects.toThrow('unavailable');
  }
  const proposal = v.historical.find((h: any) => h.id === 'accepted_proposal_after_grace');
  const noProposal = clone(v.plan); noProposal.survivors.forEach((s: any) => s.proposal_key = null);
  await expect(adapter.authorizeEvidence(v.route, v.context, noProposal, proposal.request, proposal.now)).rejects.toThrow('unavailable');
  const wrongMember = { ...crypto.device, id: v.route.requester.id };
  await expect(adapter.authorizeEvidence(v.route, b.context, null, b.request, b.now, wrongMember)).rejects.toThrow('unavailable');
  const crossGroup = clone(v.plan); crossGroup.group_id = 'aa'.repeat(16);
  await expect(adapter.authorizeEvidence(v.route, v.context, crossGroup, survivor.request, survivor.now)).rejects.toThrow('scope_mismatch');
});

test('new bodies do not introduce SAS, caller-selected encryption keys or unknown error text', () => {
  const req = frame('add_auto_evidence_fetch'); req.request.body.enc_key = 'aa'.repeat(32);
  expect(() => adapter.checkFrame(req)).toThrow('invalid_shape');
  const bootstrap = clone(v.bootstraps.find((f: any) => f.value.operation === 'accept').value);
  bootstrap.body.confirmed = true;
  expect(() => adapter.checkBootstrap(bootstrap)).toThrow('invalid_shape');
  bootstrap.operation = 'comparison';
  expect(() => adapter.checkBootstrap(bootstrap)).toThrow('unknown_operation');
  const error = frame('add_auto_rpc_result'); error.response = { type: 'error', code: 'private_exception_text' };
  expect(() => adapter.checkFrame(error)).toThrow('invalid_shape');
});
