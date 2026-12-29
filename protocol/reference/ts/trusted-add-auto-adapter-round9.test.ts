// SPDX-License-Identifier: MIT
import { expect, test } from 'bun:test';
import * as adapter from './trusted-add-auto-adapter';
import * as terminal from './trusted-add-auto-terminal';
import * as r7 from './trusted-add-auto';
import { C, hex, unhex, sha, cat, sign, publicKey, hmac } from './crypto';
import { buildTerminalVectors } from './trusted-add-auto-terminal-vectors';

test('round 9 regression: termination before admission has authenticated group-terminal retrieval', async () => {
  const contract = await Bun.file(new URL('../../extensions/trusted_add_auto_v1_r7_adapter.md', import.meta.url)).text();
  expect(contract.includes('### 5.2. Authenticated group-terminal observation')).toBe(true);
  expect(contract.includes('terminal observation MUST precede positive replay')).toBe(true);
  expect(contract.includes('R12')).toBe(true);
});

test('round 9 regression: an exact nonadmitted packet can request terminal observation after expiry', async () => {
  const v = await Bun.file(new URL('../../vectors/trusted-add-auto-v1-r7.json', import.meta.url)).json();
  const packet = v.hpke.find((h: any) => h.id === 'ticket_request').packet;
  expect(() => adapter.checkFrame({ type: 'add_auto_ticket_terminal_wait', packet, wait_ms: 25000 })).not.toThrow();
});

const vectors = await Bun.file(new URL('../../vectors/trusted-add-auto-v1-r7-adapter.json', import.meta.url)).json();
const frozen = await Bun.file(new URL('../../vectors/trusted-add-auto-v1-r7.json', import.meta.url)).json();
const f = vectors.group_terminal;
const clone = <T>(value: T): T => structuredClone(value);
const verify = (result = f.scenarios[0].response.value, anchor = f.anchor) => terminal.verifyGroupTerminal(result, anchor);

test('round 9: independent terminal vectors regenerate without rewriting any frozen object', async () => {
  expect(await buildTerminalVectors(vectors.route, frozen)).toEqual(f);
  expect(f.hosted_qualified).toBe(false);
  expect(f.admission_count).toBe(0); expect(f.context).toBeNull(); expect(f.reservation).toBeNull();
  expect(hex(await sha(unhex(f.id_input))).slice(0, 32)).toBe(f.ticket.ticket_id);
  expect(f.ticket.ticket_id).not.toBe(frozen.ticket.ticket_id);
  expect(await r7.openRecord(frozen.code, f.record, f.ticket.origin, frozen.now)).toEqual(f.ticket);
  // This is a genuine new request under the unchanged HPKE/MAC/B-signature
  // construction, even though the model never admits it or creates a Context.
  const request = await (await import('./trusted-add-auto-loser')).openAdmittedTicket(f.route,
    { admission: 1, revision: 7, packet_hash: f.anchor.packet_hash, packet: f.anchor.packet },
    f.ticket, unhex('cb'.repeat(32)), frozen.now);
  expect(request).toEqual(f.request);
  for (const scenario of f.scenarios) {
    for (const item of [scenario.notice, scenario.store, scenario.ack, scenario.response]) {
      expect(hex(C(item.value))).toBe(item.canonical);
      expect(await r7.hash(item.value)).toBe(item.hash);
    }
    expect(hex(cat(r7.A7('group-terminal'), C(scenario.notice.value.body)))).toBe(scenario.signature_input);
    await terminal.verifyTerminalNotice(scenario.notice.value);
    await terminal.checkTerminalStore(f.route, scenario.store.value, scenario.now, f.fence.value);
    expect(await verify(scenario.response.value)).toEqual(scenario.notice.value);
    expect(terminal.projectGroupTerminal(await verify(scenario.response.value), 9, 9, 'unresolved')).toEqual(scenario.projection);
    expect(scenario.projection.state).toBe(scenario.state);
    expect(scenario.projection.terminal).toBe(true);
    expect(scenario.projection.member).toBe(false);
  }
});

test('round 9: one group certificate, every nested schema closed, no admitted/winner/loser claim', () => {
  const notice = f.scenarios[0].notice.value;
  terminal.checkTerminalNotice(notice);
  for (const key of ['request_id', 'packet_hash', 'device', 'winner', 'loser', 'selected_revision', 'binding', 'receipt', 'plan', 'offer', 'name']) {
    expect(() => terminal.checkTerminalNotice({ ...notice, body: { ...notice.body, [key]: 'private_sentinel' } })).toThrow('invalid_shape');
  }
  for (const container of ['body', 'notice'] as const) {
    const value = container === 'body' ? notice.body : notice;
    for (const key of Object.keys(value)) {
      const bad = clone(value); delete bad[key];
      expect(() => terminal.checkTerminalNotice(container === 'body' ? { ...notice, body: bad } : bad)).toThrow();
    }
  }
  for (const change of [{ state: 'refused', reason: 'pair_used' }, { state: 'committed' }, { state: 'cancelled', reason: 'pair_expired' },
    { state: 'expired', reason: 'user_cancelled' }, { revision: 6 }, { reason: 'private_sentinel' }]) {
    expect(() => terminal.checkTerminalNotice({ ...notice, body: { ...notice.body, ...change } })).toThrow();
  }
  expect(() => r7.checkBody('ticket-result', notice.body)).toThrow();
  expect(() => r7.checkBody('terminal-receipt', notice.body)).toThrow();
  for (const kind of ['ticket_pending', 'ticket_result']) expect(() => adapter.checkHttpBody(kind as any, f.scenarios[0].response.value)).toThrow();
  expect(() => adapter.checkBootstrap({ kind: 'trusted_add_auto_v1', revision: 7, operation: 'group_terminal', body: notice })).toThrow('unknown_operation');
});

test('round 9: relay or code holder cannot replace the committed signer for an already selected genuine Ticket', async () => {
  const notice = clone(f.scenarios[0].notice.value);
  const otherSeed = unhex('a3'.repeat(32));
  notice.verification_key = hex(await publicKey('Ed25519', otherSeed));
  notice.signature = hex(await sign(otherSeed, cat(r7.A7('group-terminal'), C(notice.body))));
  await expect(verify({ ...f.scenarios[0].response.value, notice })).rejects.toThrow('scope_mismatch');
  notice.body.ticket_id = await terminal.terminalTicketId(notice.body.group_id, notice.body.origin, notice.verification_key);
  notice.signature = hex(await sign(otherSeed, cat(r7.A7('group-terminal'), C(notice.body))));
  // Making the attacker's own commitment valid still cannot match B's saved header.
  await expect(verify({ ...f.scenarios[0].response.value, header: { ...f.anchor.packet.header, ticket_id: notice.body.ticket_id }, notice }))
    .rejects.toThrow('scope_mismatch');
  const mac = clone(f.scenarios[0].notice.value);
  mac.signature = hex(await hmac(unhex(f.ticket.ticket_key), cat(r7.A7('group-terminal'), C(mac.body)))).repeat(2);
  await expect(verify({ ...f.scenarios[0].response.value, notice: mac })).rejects.toThrow('invalid_signature');
});

test('round 9: wrong signature/domain or signed group scope never authenticates terminal projection', async () => {
  const original = f.scenarios[0].notice.value;
  const wrongDomain = { ...original, signature: hex(await sign(unhex(f.seed), cat(r7.A7('ticket-refusal-auth'), C(original.body)))) };
  await expect(verify({ ...f.scenarios[0].response.value, notice: wrongDomain })).rejects.toThrow('invalid_signature');
  for (const change of [{ ticket_hash: 'aa'.repeat(32) }, { issued: original.body.issued + 1 },
    { expires: original.body.expires - 1 }, { group_id: 'ab'.repeat(16) }, { origin: 'https://wrong.example' }]) {
    const body = { ...original.body, ...change };
    const notice = { ...original, body, signature: hex(await sign(unhex(f.seed), cat(r7.A7('group-terminal'), C(body)))) };
    await expect(verify({ ...f.scenarios[0].response.value, notice })).rejects.toThrow();
  }
  const bad = clone(f.scenarios[0].response.value); bad.notice.signature = '00'.repeat(64);
  await expect(verify(bad)).rejects.toThrow('invalid_signature');
});

test('round 9: exact packet PH/header is required; no secret, offer, Device or context recovered from R', async () => {
  for (const change of [{ packet_hash: 'ab'.repeat(32) }, { header: { ...f.anchor.packet.header, request_id: 'ac'.repeat(16) } }]) {
    await expect(verify({ ...f.scenarios[0].response.value, ...change })).rejects.toThrow('scope_mismatch');
  }
  const changedAnchor = clone(f.anchor); changedAnchor.packet.enc = '00'.repeat(32);
  await expect(verify(f.scenarios[0].response.value, changedAnchor)).rejects.toThrow('scope_mismatch');
  for (const key of ['ticket_key', 'code', 'bootstrap_seed', 'device_seed', 'pair_secret', 'context']) {
    expect(Object.hasOwn(f.anchor, key)).toBe(false);
    const bad = { ...f.anchor, [key]: 'secret_sentinel' };
    await expect(verify(f.scenarios[0].response.value, bad)).rejects.toThrow('invalid_shape');
  }
  // Serialize only protected public recovery material. Both private-key stores
  // and the original Ticket are absent from this entire verification call.
  const saved = JSON.parse(new TextDecoder().decode(C(f.anchor)));
  const response = JSON.parse(new TextDecoder().decode(C(f.scenarios[1].response.value)));
  expect((await terminal.verifyGroupTerminal(response, saved)).body.state).toBe('expired');
});

test('round 9: unknown packet may observe same group notice without any reservation/loser allocation', async () => {
  const packet = clone(f.anchor.packet); packet.header.request_id = 'ad'.repeat(16);
  // R performs no HPKE/admission check and makes no plaintext participation
  // claim: even an opaque, shape-valid request receives only group evidence.
  const anchor = await terminal.saveTerminalAnchor(f.ticket, packet);
  const response = await terminal.terminalResponse(f.scenarios[0].notice.value, packet, frozen.now);
  expect((await terminal.verifyGroupTerminal(response, anchor)).body.state).toBe('cancelled');
  await expect(verify(response)).rejects.toThrow('scope_mismatch');
  expect(response.notice).toEqual(f.scenarios[0].notice.value);
  expect(Object.keys(response.notice.body)).not.toContain('packet_hash');
});

test('round 9: cancellation/expiry notice is released only by winner-first generation/scope transaction', async () => {
  const notice = f.scenarios[0].notice.value;
  const live = { generation: 9, state: 'live', notice: null, group_id: f.ticket.group_id, ticket_hash: f.anchor.ticket_hash,
    disposition: 'undecided', admission_count: 0, reservation: null, context: null, packet_work: 0, packet_outcomes: [] };
  expect(await terminal.terminalTransaction(live, notice, 9)).toEqual(f.scenarios[0].journal);
  const restarted = JSON.parse(new TextDecoder().decode(C(f.scenarios[0].journal)));
  expect(await terminal.terminalTransaction(restarted, notice, 9)).toEqual(restarted);
  await expect(terminal.terminalTransaction({ ...live, state: 'committed' }, notice, 9)).rejects.toThrow('outcome_committed');
  await expect(terminal.terminalTransaction(live, notice, 8)).rejects.toThrow('receipt_mismatch');
  await expect(terminal.terminalTransaction({ ...live, group_id: 'aa'.repeat(16) }, notice, 9)).rejects.toThrow('scope_mismatch');
  await expect(terminal.terminalTransaction(restarted, f.scenarios[1].notice.value, 9)).rejects.toThrow('idempotency_conflict');
  expect(live.state).toBe('live'); expect(live.notice).toBeNull();
  await expect(terminal.prepareTerminalNotice(f.ticket, unhex(f.seed), 'expired', f.ticket.expires - 1)).rejects.toThrow('pair_expired');
  await expect(terminal.prepareTerminalNotice(f.ticket, unhex(f.seed), 'cancelled', f.ticket.expires)).rejects.toThrow('pair_expired');
  await expect(terminal.prepareTerminalNotice(frozen.ticket, unhex(f.seed), 'cancelled', frozen.now)).rejects.toThrow('scope_mismatch');
});

test('round 9: exact keyless terminal mirror works after Close, expiry, recovery and lost ACK', async () => {
  const scenario = f.scenarios[0], grace = f.ticket.expires + 600000;
  const cached = terminal.cacheTerminal(null, scenario.notice.value);
  const afterRestart = JSON.parse(new TextDecoder().decode(C(cached)));
  expect(terminal.cacheTerminal(afterRestart, scenario.notice.value)).toEqual(cached);
  expect(() => terminal.cacheTerminal(cached, f.scenarios[1].notice.value)).toThrow('idempotency_conflict');
  for (const now of [scenario.now, f.ticket.expires, grace - 1]) {
    await terminal.checkTerminalStore(f.route, scenario.store.value, now, f.fence.value);
    const response = await terminal.terminalResponse(afterRestart, f.anchor.packet, now);
    expect((await verify(response)).body.state).toBe('cancelled');
  }
  await expect(terminal.checkTerminalStore(f.route, scenario.store.value, grace, f.fence.value)).rejects.toThrow('unavailable');
  await expect(terminal.terminalResponse(afterRestart, f.anchor.packet, grace)).rejects.toThrow('unavailable');
  expect(() => adapter.checkRecoveryCommand(scenario.store.value, { group: true, savedTerminal: true })).not.toThrow();
  expect(() => adapter.checkRecoveryCommand(scenario.store.value, { group: true })).toThrow('not_found');
  expect(() => adapter.checkRecoveryCommand(scenario.store.value, { group: false, savedTerminal: true })).toThrow('unavailable');
  for (const change of [{ route_hash: 'aa'.repeat(32) }, { group_id: 'aa'.repeat(16) }]) {
    await expect(terminal.checkTerminalStore(f.route, { ...scenario.store.value, ...change }, scenario.now, f.fence.value)).rejects.toThrow();
  }
  await expect(terminal.checkTerminalStore(vectors.route, scenario.store.value, scenario.now, f.fence.value)).rejects.toThrow('scope_mismatch');
});

test('round 9: terminal wait uses original grace, unchanged socket caps, closing reservations and one waiter', () => {
  const grace = f.ticket.expires + 600000;
  expect(terminal.terminalWaitDeadline(f.ticket.expires, f.ticket.expires, 25000)).toBe(f.ticket.expires + 25000);
  expect(terminal.terminalWaitDeadline(f.ticket.expires, grace - 1, 25000)).toBe(grace);
  expect(() => terminal.terminalWaitDeadline(f.ticket.expires, grace, 0)).toThrow('unavailable');
  expect(() => terminal.terminalWaitDeadline(f.ticket.expires, frozen.now, 25001)).toThrow('invalid_shape');
  const policy = new adapter.TicketSocketPolicy();
  policy.upgrade('terminal', 'ip', f.ticket.expires);
  policy.beginWait('terminal', f.ticket.expires, 25000, grace);
  expect(() => policy.beginWait('terminal', f.ticket.expires + 1, 25000, grace)).toThrow('request_in_flight');
  for (let i = 1; i < 16; i++) policy.upgrade(`socket${i}`, 'ip', f.ticket.expires);
  expect(() => policy.upgrade('overflow', 'ip', f.ticket.expires)).toThrow('quota_exceeded');
});

test('round 9: positive phase refusal cannot starve observation; rejection never schedules positive work', async () => {
  for (const rejected of [false, true]) {
    expect(terminal.reconciliationAction(true, true, rejected)).toBe('observe_status');
    expect(terminal.reconciliationAction(false, true, rejected)).toBe('observe_terminal');
  }
  expect(terminal.reconciliationAction(false, false, true)).toBe('observe_terminal');
  expect(terminal.reconciliationAction(true, false, true)).toBe('observe_status');
  const verified = await verify();
  expect(terminal.projectGroupTerminal(verified, 9, 9, 'unresolved').state).toBe('cancelled');
  expect(() => terminal.projectGroupTerminal(verified, 10, 9, 'unresolved')).toThrow('receipt_mismatch');
  // A fresh read bound to the rejection generation may settle the immutable
  // older operation without restoring its invalidated positive-work consumer.
  expect(terminal.projectGroupTerminal(verified, 10, 10, 'unresolved').state).toBe('cancelled');
  for (const bare of [{ type: 'error', code: 'pair_used' }, { pending: true }, { state: 'expired' }]) {
    expect(() => terminal.projectGroupTerminal(bare, 9, 9, 'unresolved')).toThrow();
  }
});

test('round 9: stripping only additive notice vectors and frames recovers exact Round 8 bytes', async () => {
  const { group_terminal, packet_terminal, ...old } = clone(vectors);
  const types = new Set(['add_auto_terminal_fence', 'add_auto_terminal_fenced', 'add_auto_group_terminal', 'add_auto_group_terminal_stored', 'add_auto_ticket_terminal_wait', 'add_auto_ticket_terminal', 'add_auto_terminal_probe', 'add_auto_terminal_ready']);
  old.frames = old.frames.filter((v: any) => !types.has(v.value.type));
  old.http = old.http.filter((v: any) => !['terminal_wait', 'terminal_result'].includes(v.value.kind));
  expect(hex(await sha(new TextEncoder().encode(JSON.stringify(old, null, 2) + '\n'))))
    .toBe('f1766cb61c915b6be223dd7d761c19a01ec17627875e419e082b201a2349aa07');
});

test('round 9: old readiness ACKs cannot advertise terminal support; probe is correlated and socket-bound', () => {
  const socket = new adapter.TerminalReadiness(true);
  expect(() => socket.terminalProbe()).toThrow('forbidden');
  socket.accept(r7.RELAY_READY);
  socket.subscribeWork('a5'.repeat(16));
  socket.acceptWork({ type: 'add_auto_work_ready', request_id: 'a5'.repeat(16) });
  expect(socket.permitsAdapterCreation).toBe(false);
  const request = { type: 'add_auto_rpc', request_id: 'a6'.repeat(16), frame: socket.terminalProbe() };
  const ack = { type: 'add_auto_terminal_ready', revision: 7, disposition: 'no_admissions' };
  const reply = { type: 'add_auto_rpc_result', request_id: request.request_id, response: ack };
  adapter.checkRpcReply(reply, request.request_id, ack.type, {});
  expect(() => adapter.checkRpcReply(reply, 'a7'.repeat(16), ack.type, {})).toThrow('receipt_mismatch');
  expect(() => socket.acceptTerminal({ ...ack, revision: 6 })).toThrow('invalid_shape');
  expect(() => socket.acceptTerminal({ ...ack, grouped: true })).toThrow('invalid_shape');
  socket.acceptTerminal(reply.response);
  expect(socket.permitsAdapterCreation).toBe(false); // Round 11 also requires PacketReady.
  socket.retire();
  expect(socket.permitsAdapterCreation).toBe(false);
  expect(() => socket.acceptTerminal(ack)).toThrow('forbidden');
  const recovery = new adapter.TerminalReadiness(false);
  recovery.accept(adapter.RECOVERY_READY);
  recovery.subscribeWork('a8'.repeat(16));
  recovery.acceptWork({ type: 'add_auto_work_ready', request_id: 'a8'.repeat(16) });
  expect(() => adapter.checkRecoveryCommand(recovery.terminalProbe(), { group: false })).not.toThrow();
  recovery.acceptTerminal(ack);
  expect(recovery.permitsAdapterCreation).toBe(false);
  expect(new adapter.TerminalReadiness(true).permitsAdapterCreation).toBe(false);
  for (const code of ['unknown_operation', 'unsupported_operation', 'not_found', 'invalid_shape']) {
    const older = { ...reply, response: { type: 'error', code } };
    adapter.checkRpcReply(older, request.request_id, 'error', {});
    expect(() => recovery.acceptTerminal(older.response)).toThrow('receipt_mismatch');
  }
});
