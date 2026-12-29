// SPDX-License-Identifier: MIT
import { expect, test } from 'bun:test';
import { C, cat, hex, sha, sign, unhex, utf8, verify } from './crypto';
import { RecoveryStore, recoveryExchange, scopedSender } from './review';
import { domain, signList, verifyList, type DeviceList } from './protocol';
import { buildRemovalVectors } from './generate-membership-removal';
import * as m from './membership-removal';
import { DeviceKeyAuthProvider } from '../../../relay/src/mailbox/auth';
import { MemoryMailboxStorage } from '../../../relay/src/mailbox/storage';
import { Mailbox } from '../../../relay/src/mailbox/mailbox';

const v = await Bun.file(new URL('../../vectors/membership-removal-v1.json', import.meta.url)).json();
const chain: DeviceList[] = v.archive.lists, seed = unhex(v.seeds.device), connectorSeed = unhex(v.seeds.connector);
const clone = <T>(value: T): T => structuredClone(value);
const state = (cursor = chain[0]): m.EvidenceState => ({ anchor: chain[0], cursor, endpoint: v.endpoint, pages: cursor.body.epoch === 1 ? 0 : 1, listBytes: 0 });
function capture() { const events: m.Event[] = []; return { events, emit: (event: m.Event) => { events.push(event); } }; }
const currentArchive = () => ({ ...v.archive, lists: chain.slice(0, 9) });
const authority = () => ({ partition: 'c1'.repeat(16), generation: 'c2'.repeat(16), origin: v.archive.origin, anchor: chain[0], endpoint: v.endpoint, signingSeed: seed, capable: true, owner: false });

test('new public vectors regenerate byte-identically without writing older fixtures', async () => {
  expect(await buildRemovalVectors()).toEqual(v);
});

test('independent signature inputs and every owner chain transition verify', async () => {
  let previous: DeviceList | undefined;
  for (const list of chain) { await verifyList(list, chain[0].body.owner_key, previous); previous = list; }
  for (const item of v.signatures) {
    expect(await verify(unhex(item.public_key), unhex(item.payload), unhex(item.signature)), item.id).toBe(true);
    expect(await verify(unhex(item.public_key), cat(utf8('wrong-domain\0'), unhex(item.payload)), unhex(item.signature))).toBe(false);
  }
  expect(v.signatures[0].payload).toBe(hex(cat(domain('membership-removal/read'), C(v.read1.body))));
  expect(v.signatures[1].payload).toBe(hex(cat(domain('membership-removal/leave'), C(v.leave.body))));
  expect(v.signatures[2].payload).toBe(hex(cat(domain('membership-removal/leave-accepted'), C(v.accepted.receipt.body))));
});

for (const frame of v.frames) test(`closed wire / exact frozen bytes: ${frame.id}`, async () => {
  m.checkWire(frame.value); expect(hex(C(frame.value))).toBe(frame.canonical);
  expect(hex(await sha(C(frame.value)))).toBe(frame.hash);
  expect(() => m.checkWire({ ...frame.value, extra: true })).toThrow('invalid_shape');
  for (const key of Object.keys(frame.value)) { const missing = clone(frame.value); delete missing[key]; expect(() => m.checkWire(missing)).toThrow(); }
});

test('bounded raw ingress rejects BOM, duplicate keys, whitespace, negative zero and lane confusion', () => {
  expect(m.decodeWire(C(v.read1), 'request')).toEqual(v.read1);
  const raw = new TextDecoder().decode(C(v.read1));
  for (const bytes of [cat(Uint8Array.of(239, 187, 191), C(v.read1)), utf8(' ' + raw), utf8(raw.replace('"v":1', '"v":1,"v":1')), utf8(raw.replace('"v":1', '"v":-0'))]) expect(() => m.decodeWire(bytes, 'request')).toThrow();
  expect(() => m.decodeWire(new Uint8Array(2049), 'request')).toThrow('limit_exceeded');
  expect(() => m.decodeWire(new Uint8Array(270337), 'page')).toThrow('limit_exceeded');
  expect(() => m.decodeWire(C(v.read1), 'control')).toThrow();
  expect(() => m.checkWire({ type: 'membership_leave_delivery', request: v.read1 })).toThrow();
  const page = clone(v.page1); page.lists[0].body.devices[0].name = 'sentinel-private-name';
  expect(() => m.checkPage(page)).toThrow('invalid_shape');
  for (const value of [-0, -1, 1.5, 4097, Number.MAX_SAFE_INTEGER + 1]) expect(() => m.checkRequest({ ...v.read1, body: { ...v.read1.body, anchor_epoch: value } })).toThrow();
  expect(() => m.checkRequest({ ...v.read1, body: { ...v.read1.body, origin: 'invalid-url' } })).toThrow('invalid_shape');
  expect(() => m.checkPage({ ...v.page1, lists: Array(9).fill(chain[1]) })).toThrow();
});

test('removed historical key reads two pages, stops at first exclusion and verifies before retirement', async () => {
  const first = await m.serveEvidence(v.archive, v.read1, v.now); expect(first).toEqual(v.page1);
  expect(first.more).toBe(true); expect(first.lists.map(l => l.body.epoch)).toEqual([2, 3, 4, 5, 6, 7, 8, 9]);
  const log = capture(), a = await m.observeEvidence(state(), v.read1, first, log.emit);
  expect(a.verdict).toBe('inconclusive'); expect(a.state.cursor.body.epoch).toBe(9);
  const second = await m.serveEvidence(v.archive, v.read2, v.now); expect(second).toEqual(v.page2);
  expect(second.lists.map(l => l.body.epoch)).toEqual([10]); expect(second.more).toBe(false);
  const b = await m.observeEvidence(a.state, v.read2, second, log.emit);
  expect(b.verdict).toBe('verified_removed'); expect(b.state.cursor.body.epoch).toBe(10);
  expect(log.events.map(e => e.errorCode)).toEqual(['removal_inconclusive', 'removal_inconclusive', 'removal_inconclusive', 'removal_verified']);
  expect(Object.keys(second).sort()).toEqual(['after_epoch', 'after_hash', 'anchor_epoch', 'anchor_hash', 'binding', 'endpoint', 'lists', 'more', 'request_nonce', 'type', 'commitment'].sort());
});

test('old still-member head and withheld suffix never prove still a member or remove', async () => {
  const old = await m.serveEvidence({ ...v.archive, lists: [chain[0]] }, v.read1, v.now);
  expect(old.lists).toEqual([]); expect(old.more).toBe(false);
  const log = capture(); expect((await m.observeEvidence(state(), v.read1, old, log.emit)).verdict).toBe('inconclusive');
  const containing = await m.serveEvidence(currentArchive(), v.read1, v.now);
  expect(containing.more).toBe(false);
  expect((await m.observeEvidence(state(), v.read1, containing, log.emit)).verdict).toBe('inconclusive');
  expect(log.events.at(-1)?.errorCode).toBe('removal_inconclusive');
  expect((await m.verifyEvidence(state(), v.read1, old)).state.pages).toBe(0);
});

test('an endpoint still in the signed connector slot is not absent', async () => {
  const body = { ...chain[9].body, connector: { ...chain[8].body.devices.find(d => d.id === v.endpoint)!,
    admin: false, key_id: chain[9].body.connector.key_id, enc_key: chain[9].body.connector.enc_key } };
  const moved = await signList(body, 'owner', unhex(v.seeds.owner));
  const bodyCommitment: m.CommitmentBody = { v: 1, binding: v.archive.binding, epoch: moved.body.epoch, list_hash: await m.digest(moved), connector_id: chain[0].body.connector.id };
  const commitment = { body: bodyCommitment, signature: hex(await sign(connectorSeed, cat(domain('membership-removal/committed-list'), C(bodyCommitment)))) };
  const page = { ...v.page2, lists: [moved], commitment };
  expect((await m.verifyEvidence(state(chain[8]), v.read2, page)).verdict).toBe('inconclusive');
  expect((await m.serveEvidence({ ...v.archive, lists: [...chain.slice(0, 9), moved], commitments: [commitment] }, v.read2, v.now)).lists).toEqual([moved]);
});

for (const negative of v.negative) test(`removal security negative: ${negative.id} (diagnostic and atomic pins)`, async () => {
  const saved = state(chain[8]), before = clone(saved), log = capture();
  await expect(m.observeEvidence(saved, v.read2, negative.page, log.emit)).rejects.toThrow(negative.error);
  expect(saved).toEqual(before); expect(log.events.at(-1)).toEqual({ event: 'membership.removal.degraded', errorCode: negative.error, count: 1 });
});

test('a late bad signature invalidates the whole page and cannot advance a partial cursor', async () => {
  const page = clone(v.page1); page.lists[7].signature = '00'.repeat(64);
  const saved = state(), log = capture(); await expect(m.observeEvidence(saved, v.read1, page, log.emit)).rejects.toThrow('invalid_signature');
  expect(saved.cursor).toEqual(chain[0]); expect(log.events.at(-1)?.errorCode).toBe('invalid_signature');
});

test('historical admission rejects forged/expired/wrong-scope/connector proofs and unanchored jumps', async () => {
  const cases: [m.Read, string][] = [[{ ...v.read1, signature: '00'.repeat(64) }, 'invalid_signature']];
  for (const [patch, error] of [
    [{ origin: 'https://evil.example' }, 'unavailable'], [{ binding: 'gw-other' }, 'unavailable'],
    [{ anchor_hash: '00'.repeat(32) }, 'unavailable'], [{ anchor_epoch: 200 }, 'invalid_shape'],
    [{ endpoint: chain[0].body.connector.id }, 'unavailable'], [{ after_hash: '00'.repeat(32) }, 'cursor_mismatch'],
    [{ after_epoch: 10, after_hash: await m.digest(chain[9]) }, 'cursor_mismatch'],
  ] as const) {
    // anchor_epoch > after_epoch is a malformed request, not history lookup.
    const body = { ...v.read1.body, ...patch };
    if (error === 'invalid_shape') { expect(() => m.checkRequest({ ...v.read1, body })).toThrow(error); continue; }
    cases.push([await m.makeRead(body, seed), error]);
  }
  for (const [request, error] of cases) await expect(m.serveEvidence(v.archive, request, v.now)).rejects.toThrow(error);
  await expect(m.serveEvidence(v.archive, v.read1, v.now + 60000)).rejects.toThrow('request_expired');
  await expect(m.serveEvidence(v.archive, v.read1, v.now - 60001)).rejects.toThrow('clock_skew');
  expect(await m.serveEvidence(v.archive, v.read1, v.now - 60000)).toEqual(v.page1);
  await expect(m.serveEvidence({ ...v.archive, lists: chain.filter(l => l.body.epoch !== 5) }, v.read1, v.now)).rejects.toThrow('unavailable');
  await expect(m.verifyEvidence({ ...state(), pages: 512 }, v.read1, v.page1)).rejects.toThrow('cursor_mismatch');
  await expect(m.verifyEvidence({ ...state(), listBytes: 134217728 }, v.read1, v.page1)).rejects.toThrow('limit_exceeded');
});

test('self-leave acceptance is durable before a connector-authenticated receipt, not owner removal', async () => {
  const intents: Record<string, m.Intent> = {};
  const commit: m.IntentTransaction = async (endpoint, intent) => { intents[endpoint] ??= intent; };
  const before = clone(currentArchive());
  const result = await m.acceptLeave(before, v.leave, v.now, true, connectorSeed, commit);
  expect(intents).toEqual({ [v.endpoint]: { departure_id: v.leave.body.departure_id, created: v.leave.body.created, deadline: v.leave.body.deadline } });
  expect(result).toEqual(v.accepted); await m.verifyAccepted(chain[0], v.leave, result);
  expect(before).toEqual(currentArchive()); // No owner list mutation by this control operation.
  const fresh = await m.makeLeave({ ...v.leave.body, nonce: 'a4'.repeat(16), issued: v.now + 1000, expires: v.now + 61000 }, unhex(v.seeds.departure), v.delegation);
  const retry = await m.acceptLeave(before, fresh, v.now + 1000, true, connectorSeed, commit);
  expect(Object.keys(intents)).toEqual([v.endpoint]); await m.verifyAccepted(chain[0], fresh, retry);
  await expect(m.verifyAccepted(chain[0], fresh, result)).rejects.toThrow('receipt_invalid');
});

test('endpoint inbox coalesces across restart, rejects changed intent and checks membership at transaction time', async () => {
  let current = chain[8]; const inbox = new m.LeaveInbox(() => current);
  const record = async (endpoint: string, intent: m.Intent) => { inbox.record(endpoint, intent); };
  await m.acceptLeave(currentArchive(), v.leave, v.now, true, connectorSeed, record);
  const restarted = new m.LeaveInbox(() => current, JSON.parse(JSON.stringify(inbox.saved)));
  restarted.record(v.endpoint, { ...inbox.saved[v.endpoint] });
  expect(Object.keys(restarted.saved)).toEqual([v.endpoint]);
  expect(() => restarted.record(v.endpoint, { ...inbox.saved[v.endpoint], created: v.now })).toThrow('cursor_mismatch');
  restarted.record(v.endpoint, { ...inbox.saved[v.endpoint], departure_id: 'bb'.repeat(16) });
  expect(Object.keys(restarted.saved)).toHaveLength(1); expect(restarted.saved[v.endpoint]).toEqual(inbox.saved[v.endpoint]);
  const raced = new m.LeaveInbox(() => current), log = capture();
  await expect(m.observeControl(() => m.acceptLeave(currentArchive(), v.leave, v.now, true, connectorSeed, async (endpoint, intent) => {
    current = chain[9]; raced.record(endpoint, intent);
  }), log.emit)).rejects.toThrow('unavailable');
  expect(raced.saved).toEqual({}); expect(log.events.at(-1)?.errorCode).toBe('unavailable');
});

test('intent transaction failure yields no receipt and retry cannot be acknowledged by relay forgery', async () => {
  let committed = false;
  await expect(m.acceptLeave(currentArchive(), v.leave, v.now, true, connectorSeed, async () => { throw Error('departure_storage'); })).rejects.toThrow('departure_storage');
  expect(committed).toBe(false);
  const result = await m.acceptLeave(currentArchive(), v.leave, v.now, true, connectorSeed, async () => { committed = true; });
  expect(committed).toBe(true); await m.verifyAccepted(chain[0], v.leave, result);
  const forged = clone(result); forged.receipt!.signature = '00'.repeat(64);
  await expect(m.verifyAccepted(chain[0], v.leave, forged)).rejects.toThrow('receipt_invalid');
  for (const key of Object.keys(result.receipt!.body)) {
    const changed: any = clone(result); changed.receipt.body[key] = key === 'v' ? 2 : typeof changed.receipt.body[key] === 'number' ? changed.receipt.body[key] + 1 : '00';
    await expect(m.verifyAccepted(chain[0], v.leave, changed)).rejects.toThrow();
  }
});

test('revoked or unsupported sender cannot create a leave intent; proof is still required', async () => {
  let writes = 0; const commit = async () => { writes++; };
  expect((await m.acceptLeave(v.archive, v.leave, v.now, true, connectorSeed, commit)).status).toBe('evidence_required');
  expect((await m.acceptLeave(currentArchive(), v.leave, v.now, false, connectorSeed, commit)).status).toBe('unsupported');
  expect(writes).toBe(0);
  const other = await m.makeLeave({ ...v.leave.body, endpoint: chain[0].body.devices[0].id }, unhex(v.seeds.departure), v.delegation);
  await expect(m.acceptLeave(currentArchive(), other, v.now, true, connectorSeed, commit)).rejects.toThrow('invalid_signature');
  expect(writes).toBe(0);
  expect(() => m.checkResult({ ...v.accepted, status: 'pending' })).toThrow();
  expect(() => m.checkResult({ ...v.accepted, status: 'accepted', receipt: null })).toThrow();
});

test('leave lifetime and exact shortened final-minute window cannot be renewed', async () => {
  const deadline = v.leave.body.deadline;
  const last = await m.makeLeave({ ...v.leave.body, issued: deadline - 1, expires: deadline }, unhex(v.seeds.departure), v.delegation);
  await m.acceptLeave(currentArchive(), last, deadline - 1, true, connectorSeed, async () => {});
  await expect(m.acceptLeave(currentArchive(), last, deadline, true, connectorSeed, async () => {})).rejects.toThrow('request_expired');
  expect(() => m.checkRequest({ ...v.leave, body: { ...v.leave.body, deadline: deadline + 1 } })).toThrow('request_expired');
  expect(() => m.checkRequest({ ...last, body: { ...last.body, expires: deadline + 1 } })).toThrow('request_expired');
});

test('protected departure allowlist retains scoped departure authority only, cannot be made for owner/old peer', async () => {
  const source = { ...authority(), encryptionSeed: 'sentinel-decrypt-key', ownerSeed: 'sentinel-owner-key', content: 'sentinel-content', token: 'sentinel-token' };
  const record = await m.prepareDeparture(source, v.now, v.leave.body.departure_id);
  expect(Object.keys(record).sort()).toEqual(['generation', 'created', 'deadline', 'attempts', 'next_attempt', 'high_water', 'stage', 'partition', 'origin', 'binding', 'endpoint', 'anchor', 'evidence_cursor', 'departure_seed', 'delegation', 'departure_id', 'capability'].sort());
  expect(JSON.stringify(record)).not.toContain('sentinel'); expect(record).not.toHaveProperty('signing_seed'); expect(record.departure_seed).not.toBe(v.seeds.device);
  await expect(m.prepareDeparture({ ...authority(), owner: true }, v.now, v.leave.body.departure_id)).rejects.toThrow('unsupported_operation');
  await expect(m.prepareDeparture({ ...authority(), capable: false }, v.now, v.leave.body.departure_id)).rejects.toThrow('unsupported_operation');
  await expect(m.prepareDeparture({ ...authority(), signingSeed: connectorSeed }, v.now, v.leave.body.departure_id)).rejects.toThrow('invalid_signature');
});

test('offline delete survives serialized restart; due triggers coalesce and persist attempt before I/O', async () => {
  const log = capture(); let record = await m.prepareDeparture(authority(), v.now, v.leave.body.departure_id);
  const first = m.startAttempt(record, v.now, record.generation, false, true, 0, log.emit); expect(first.action).toBe('send');
  record = { ...record, ...first.state }; expect(record.attempts).toBe(1); expect(record.next_attempt).toBe(v.now + 60000);
  record = { ...record, ...m.finishAttempt(record, 'timed_out', log.emit) };
  const saved = JSON.parse(JSON.stringify(record));
  expect(m.startAttempt(saved, v.now + 1, record.generation, true, true, 0, log.emit).action).toBe('wait');
  const second = m.startAttempt(saved, v.now + 60000, record.generation, true, true, 0, log.emit); expect(second.action).toBe('send');
  expect(second.state.attempts).toBe(2); expect(second.state.next_attempt).toBe(v.now + 360000);
  await m.verifyAccepted(chain[0], v.leave, v.accepted);
  const terminal = m.finishAttempt(second.state, 'accepted', log.emit); expect(terminal.stage).toBe('erasing');
  expect(m.startAttempt(terminal, v.now + 360000, record.generation, true, true, 0, log.emit).action).toBe('erase');
  expect(log.events.map(e => e.errorCode)).toEqual(['departure_pending', 'request_timed_out', 'departure_pending', 'departure_accepted']);
});

test('bounded retries, clock regression, expired deadline and old generation all erase with diagnostics', () => {
  const log = capture(), generation = 'c2'.repeat(16), initial = m.departure(generation, v.now);
  for (const [saved, now, current, code] of [
    [initial, v.now + m.LIFE, generation, 'departure_expired'],
    [{ ...initial, attempts: 32 }, v.now, generation, 'departure_expired'],
    [{ ...initial, high_water: v.now + 1 }, v.now, generation, 'departure_clock'],
    [initial, v.now, 'dd'.repeat(16), 'departure_fenced'],
  ] as const) {
    expect(m.startAttempt(saved, now, current, true, true, 0, log.emit).action).toBe('erase'); expect(log.events.at(-1)?.errorCode).toBe(code);
  }
  expect(m.startAttempt(initial, v.now, generation, true, false, 0, log.emit).action).toBe('erase');
  expect(log.events.at(-1)?.errorCode).toBe('departure_clock');
  let running = initial, now = v.now;
  for (let i = 0; i < 6; i++) {
    const next = m.startAttempt(running, now, generation, false, true, 0.2, log.emit);
    expect(next.action).toBe('send'); expect(next.state.next_attempt - now).toBe(v.departure.delays[i] * 1.2);
    running = next.state; now = running.next_attempt;
  }
  const final = m.finishAttempt({ ...initial, attempts: 32 }, 'pending', log.emit);
  expect(final.stage).toBe('erasing'); expect(log.events.at(-1)?.errorCode).toBe('departure_expired');
  expect(m.finishAttempt({ ...initial, attempts: 32 }, 'accepted', log.emit).stage).toBe('erasing');
  expect(() => m.startAttempt(initial, v.now, generation, false, true, 0.21, log.emit)).toThrow();
});

test('only verified success/removal, unsupported or bounds end a departure; unknown never does', () => {
  const initial = m.departure('c2'.repeat(16), v.now), log = capture();
  for (const outcome of ['pending', 'timed_out', 'invalid', 'storage'] as const) {
    expect(m.finishAttempt(initial, outcome, log.emit).stage, outcome).toBe('departing');
    expect(log.events.at(-1)?.event).toBe(outcome === 'timed_out' ? 'membership.departure.timedOut' : 'membership.departure.degraded');
  }
  for (const outcome of ['accepted', 'removed', 'unsupported'] as const) expect(m.finishAttempt(initial, outcome, log.emit).stage).toBe('erasing');
});

test('late completion is fenced from fresh pairing and expiry; a correlated late receipt can settle the same intent', () => {
  const log = capture(), attempted = { ...m.departure('c2'.repeat(16), v.now), attempts: 1 };
  const replacement = m.departure('d2'.repeat(16), v.now + 1);
  expect(m.settleAttempt(replacement, attempted, 'accepted', v.now + 2, log.emit)).toBe(replacement);
  expect(log.events.at(-1)?.errorCode).toBe('departure_fenced');
  expect(m.settleAttempt(attempted, attempted, 'accepted', attempted.deadline, log.emit).stage).toBe('erasing');
  expect(log.events.at(-1)?.errorCode).toBe('departure_expired');
  const newerAttempt = { ...attempted, attempts: 2 };
  expect(m.settleAttempt(newerAttempt, attempted, 'timed_out', v.now + 2, log.emit)).toBe(newerAttempt);
  expect(log.events.at(-1)?.errorCode).toBe('departure_fenced');
  expect(m.settleAttempt(newerAttempt, attempted, 'accepted', v.now + 2, log.emit).stage).toBe('erasing');
  expect(log.events.at(-1)?.errorCode).toBe('departure_accepted');
});

test('capacity expires the oldest retry record without dropping a newer binding or logging material', async () => {
  const log = capture(), record = await m.prepareDeparture(authority(), v.now, v.leave.body.departure_id);
  const records = Array.from({ length: 32 }, (_, i) => ({ ...record, created: v.now + i, departure_id: i.toString(16).padStart(32, '0') }));
  const bounded = m.boundRecords(records, { ...record, created: v.now + 100 }, log.emit);
  expect(bounded.retained).toHaveLength(32); expect(bounded.erase).toEqual([records[0]]); expect(log.events.at(-1)?.errorCode).toBe('departure_capacity');
  expect(m.safeCode(Error('sentinel-private-url-and-token'))).toBe('removal_unverified');
  for (const code of ['quota_exceeded', 'unavailable', 'temporarily_unavailable', 'removal_unverified', 'departure_storage', 'departure_fenced'] as const) expect(m.safeCode(Error(code))).toBe(code);
  expect(JSON.stringify(log.events)).not.toContain(v.seeds.device); expect(JSON.stringify(log.events)).not.toContain(v.archive.origin);
  expect(log.events.every(e => Object.keys(e).sort().join() === 'count,errorCode,event')).toBe(true);
});

test('reporting boundary logs every refusal code, unknown exception and timeout without content', async () => {
  for (const code of [...m.errorCodes, 'removal_unverified', 'receipt_invalid', 'request_timed_out', 'departure_storage', 'departure_capacity', 'departure_fenced']) {
    const log = capture();
    await expect(m.observeControl(async () => { throw Error(code); }, log.emit)).rejects.toThrow(code);
    expect(log.events.at(-1)?.errorCode).toBe(code);
    expect(log.events.at(-1)?.event).toBe(code === 'request_timed_out' ? 'membership.control.timedOut' : 'membership.control.degraded');
  }
  const log = capture();
  await expect(m.observeControl(async () => { throw Error('sentinel-content-and-secret'); }, log.emit)).rejects.toThrow('sentinel-content-and-secret');
  expect(log.events.at(-1)?.errorCode).toBe('removal_unverified'); expect(JSON.stringify(log.events)).not.toContain('sentinel');
  await expect(m.observeControl(() => m.serveEvidence(v.archive, { ...v.read1, signature: '00'.repeat(64) }, v.now), log.emit)).rejects.toThrow('invalid_signature');
  expect(log.events.at(-1)?.errorCode).toBe('invalid_signature');
});


test('round 2: cancellation wins at C; captured signed exclusion candidate cannot retire', async () => {
  const previous = chain[8], candidate = chain[9], plan_id = 'e1'.repeat(16);
  const recovery = new RecoveryStore(previous);
  const base = { v: 1, binding: v.archive.binding, epoch: 9, list_hash: await m.digest(previous), plan_id };
  const plan = await recoveryExchange({ ...base, sender: previous.body.connector.id, id: 'e2'.repeat(16), kind: 'plan', payload: { clientActionId: 'e3'.repeat(16), next_epoch: 10, previous: base.list_hash, remove: [v.endpoint], added: null } }, connectorSeed);
  expect(await recovery.accept(plan)).toBe('staged');
  const fixture = await Bun.file(new URL('../../vectors/e2e-v1.json', import.meta.url)).json();
  const survivors = [candidate.body.connector, ...candidate.body.devices];
  for (const [index, device] of survivors.entries()) {
    const signingSeed = device.id === previous.body.connector.id ? connectorSeed : unhex(fixture.keys.devices.find(d => d.id === device.id).sign_seed);
    const body = { plan_id, binding: base.binding, next_epoch: 10, previous: base.list_hash, endpoint_id: device.id, key_id: device.key_id, enc_key: device.enc_key };
    const proposal = { body, signature: hex(await sign(signingSeed, cat(domain('key-proposal'), C(body)))) };
    expect(await recovery.accept(await recoveryExchange({ ...base, sender: device.id, id: (index + 1).toString(16).padStart(32, '0'), kind: 'proposal', payload: proposal }, signingSeed))).toBe('staged');
  }
  // R captures this valid owner-signed exchange, delays it, then cancellation wins at C.
  const capturedCommit = await recoveryExchange({ ...base, sender: 'owner', id: 'e4'.repeat(16), kind: 'commit', payload: candidate }, unhex(v.seeds.owner));
  const cancel = await recoveryExchange({ ...base, sender: 'owner', id: 'e5'.repeat(16), kind: 'cancel', payload: {} }, unhex(v.seeds.owner));
  expect(await recovery.accept(cancel)).toBe('cancelled');
  const restarted = new RecoveryStore(previous, recovery.save());
  await expect(restarted.accept(capturedCommit)).rejects.toThrow('revision_conflict');
  expect(restarted.state.committed).toBeNull(); expect(restarted.list).toEqual(previous);
  await expect(m.attestCommitted(currentArchive(), 10, connectorSeed)).rejects.toThrow('unavailable');
  const captured = clone(v.page2);
  if ('commitment' in captured) captured.commitment = null;
  const saved = state(chain[8]), before = clone(saved), log = capture();
  await expect(m.observeEvidence(saved, v.read2, captured, log.emit)).rejects.toThrow('commitment_required');
  expect(saved).toEqual(before);
  expect(log.events.at(-1)?.errorCode).toBe('commitment_required');
});

test('round 3: cancelled containing candidate cannot poison restart retrieval of a different committed successor', async () => {
  const previous = chain[0], other = previous.body.devices.find(d => d.id !== v.endpoint)!.id;
  const candidate = await signList({ ...chain[1].body, devices: chain[1].body.devices.filter(d => d.id !== other) }, 'owner', unhex(v.seeds.owner));
  const successor = await signList({ ...chain[1].body, devices: chain[1].body.devices.filter(d => d.id !== v.endpoint) }, 'owner', unhex(v.seeds.owner));
  const fixture = await Bun.file(new URL('../../vectors/e2e-v1.json', import.meta.url)).json();
  async function staged(list: DeviceList, plan_id: string, removed: string) {
    const recovery = new RecoveryStore(previous);
    const base = { v: 1, binding: v.archive.binding, epoch: 1, list_hash: await m.digest(previous), plan_id };
    expect(await recovery.accept(await recoveryExchange({ ...base, sender: previous.body.connector.id, id: 'e2'.repeat(16), kind: 'plan', payload: { clientActionId: 'e3'.repeat(16), next_epoch: 2, previous: base.list_hash, remove: [removed], added: null } }, connectorSeed))).toBe('staged');
    for (const [index, device] of [list.body.connector, ...list.body.devices].entries()) {
      const signingSeed = device.id === previous.body.connector.id ? connectorSeed : unhex(fixture.keys.devices.find(d => d.id === device.id).sign_seed);
      const body = { plan_id, binding: base.binding, next_epoch: 2, previous: base.list_hash, endpoint_id: device.id, key_id: device.key_id, enc_key: device.enc_key };
      const proposal = { body, signature: hex(await sign(signingSeed, cat(domain('key-proposal'), C(body)))) };
      expect(await recovery.accept(await recoveryExchange({ ...base, sender: device.id, id: (index + 1).toString(16).padStart(32, '0'), kind: 'proposal', payload: proposal }, signingSeed))).toBe('staged');
    }
    return { recovery, base, commit: await recoveryExchange({ ...base, sender: 'owner', id: 'e4'.repeat(16), kind: 'commit', payload: list }, unhex(v.seeds.owner)) };
  }
  const losing = await staged(candidate, 'e1'.repeat(16), other);
  expect(await losing.recovery.accept(await recoveryExchange({ ...losing.base, sender: 'owner', id: 'e5'.repeat(16), kind: 'cancel', payload: {} }, unhex(v.seeds.owner)))).toBe('cancelled');
  await expect(new RecoveryStore(previous, losing.recovery.save()).accept(losing.commit)).rejects.toThrow('revision_conflict');
  const winning = await staged(successor, 'f1'.repeat(16), v.endpoint);
  expect(await winning.recovery.accept(winning.commit)).toBe('committed');
  const committed = new RecoveryStore(previous, winning.recovery.save()).state.committed;
  const archive: m.Archive = { ...v.archive, lists: [previous, committed], commitments: [] };
  archive.commitments.push(await m.attestCommitted(archive, 2, connectorSeed));
  const captured: m.Page = { ...v.page1, lists: [candidate], more: false, commitment: null };
  let durable = state(); const log = capture();
  const [attempt] = await Promise.allSettled([m.observeEvidence(durable, v.read1, captured, log.emit)]);
  if (attempt.status === 'fulfilled') durable = attempt.value.state;
  // Model the actual persistence seam: a successful verifier return replaces protected state.
  const restarted: m.EvidenceState = JSON.parse(JSON.stringify(durable));
  const read = await m.makeRead({ ...v.read1.body, nonce: 'f2'.repeat(16), after_epoch: restarted.cursor.body.epoch, after_hash: await m.digest(restarted.cursor) }, seed);
  const honest = await m.serveEvidence(archive, read, v.now);
  expect((await m.verifyEvidence(restarted, read, honest)).verdict).toBe('verified_removed');
  expect(attempt.status).toBe('rejected'); expect(restarted).toEqual(state());
  expect(log.events.at(-1)?.errorCode).toBe('commitment_required');
});

test('round 3: every scoped App fixture uses the inherited UUID grammar', () => {
  for (const app of v.appFrames) if (app.scope) for (const field of ['deviceId', 'deviceGeneration']) {
    expect(app.scope[field]).toMatch(/^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i);
  }
});

for (const operation of ['membership_leave', 'membership_leaves']) for (const field of ['deviceId', 'deviceGeneration']) test(`round 3: ${operation} rejects malformed UUID scope ${field}`, () => {
  const app = { ...v.appFrames.find(a => a.operation === operation), scope: { deviceId: '44444444-4444-4444-8444-444444444444', deviceGeneration: '33333333-3333-4333-8333-333333333333', capabilityRevision: 1 } };
  const current = chain[8], sender = operation === 'membership_leaves' ? current.body.devices.find(d => d.admin)!.id : v.endpoint;
  for (const value of ['fixture-device', '', '44444444444444448444444444444444', '44444444-4444-6444-8444-444444444444', '44444444-4444-4444-7444-444444444444', '44444444-4444-4444-8444-444444444444\n', null, 42]) {
    expect(() => m.checkLeaveApp({ ...app, scope: { ...app.scope, [field]: value } }, 'app_to_c', { current, sender, capable: true })).toThrow('invalid_shape');
  }
});

for (const negative of v.containingNegative) test(`round 3: containing page ${negative.id} commitment rejects atomically with diagnostics`, async () => {
  const saved = state(), before = clone(saved), log = capture();
  await expect(m.observeEvidence(saved, v.read1, negative.page, log.emit)).rejects.toThrow(negative.error);
  expect(saved).toEqual(before);
  expect(log.events.at(-1)).toEqual({ event: 'membership.removal.degraded', errorCode: negative.error, count: 0 });
});

test('round 3: serving containing pages requires the final commitment; empty pages carry none', async () => {
  await expect(m.serveEvidence({ ...v.archive, commitments: [v.page2.commitment] }, v.read1, v.now)).rejects.toThrow('commitment_required');
  // One final-list certificate authenticates the page prefix through its owner-signed hash chain.
  const first = await m.serveEvidence(v.archive, v.read1, v.now);
  expect(first.commitment.body.epoch).toBe(9);
  const verified = await m.verifyEvidence(state(), v.read1, first);
  const restarted = JSON.parse(JSON.stringify(verified.state));
  expect((await m.verifyEvidence(restarted, v.read2, v.page2)).verdict).toBe('verified_removed');
  const empty = await m.serveEvidence({ ...v.archive, lists: [chain[0]] }, v.read1, v.now);
  expect(empty.commitment).toBeNull();
  await expect(m.verifyEvidence(state(), v.read1, { ...empty, commitment: first.commitment })).rejects.toThrow('commitment_invalid');
});

test('round 3: malformed scope vectors reject both upstream operations with content-free diagnostics', async () => {
  expect(v.appNegative).toHaveLength(40);
  for (const item of v.appNegative) {
    const current = chain[8], sender = item.app.operation === 'membership_leaves' ? current.body.devices.find(d => d.admin)!.id : v.endpoint;
    const log = capture();
    await expect(m.observeControl(async () => m.checkLeaveApp(item.app, 'app_to_c', { current, sender, capable: true }), log.emit), item.id).rejects.toThrow(item.error);
    expect(log.events.at(-1)).toEqual({ event: 'membership.control.degraded', errorCode: item.error, count: 1 });
  }
});

test('round 3: UUID syntax permits versions 1–5 and RFC variants, without replacing transactional mapping checks', async () => {
  const app = clone(v.appFrames[0]), current = chain[8], sender = v.endpoint;
  for (const version of [1, 2, 3, 4, 5]) for (const variant of ['8', '9', 'a', 'b']) {
    app.scope.deviceId = `ABCDEFAB-4444-${version}444-${variant}444-444444444444`;
    app.scope.deviceGeneration = app.scope.deviceId;
    m.checkLeaveApp(app, 'app_to_c', { current, sender, capable: true });
  }
  const mapping = { endpoint: sender, scope: clone(app.scope) };
  expect(scopedSender(sender, app.scope, mapping)).toBe('scoped');
  for (const field of ['deviceId', 'deviceGeneration', 'capabilityRevision']) {
    const changed = { ...app, scope: { ...app.scope, [field]: field === 'capabilityRevision' ? 2 : '55555555-5555-4555-8555-555555555555' } };
    m.checkLeaveApp(changed, 'app_to_c', { current, sender, capable: true });
    expect(() => scopedSender(sender, changed.scope, mapping)).toThrow('forbidden');
  }
  expect(() => scopedSender(current.body.devices[0].id, app.scope, mapping)).toThrow('forbidden');
  await Promise.resolve(); mapping.scope.capabilityRevision++;
  expect(() => scopedSender(sender, app.scope, mapping)).toThrow('forbidden');
});

test('round 2: journal authority cannot authenticate normal sessions, list/ciphertext fetch or key proposals', async () => {
  const record = await m.prepareDeparture(authority(), v.now, v.leave.body.departure_id);
  const retained = unhex(record.departure_seed ?? (record as any).signing_seed);
  const normalKey = unhex(chain[0].body.devices.find(d => d.id === v.endpoint)!.sign_key);
  for (const purpose of ['transport-auth', 'key-proposal']) {
    const payload = cat(domain(purpose), C({ endpoint: v.endpoint, nonce: 'aa'.repeat(32) }));
    expect(await verify(normalKey, payload, await sign(retained, payload)), purpose).toBe(false);
  }
  expect(record).not.toHaveProperty('signing_seed');
  // Normal list/ciphertext routes require the ordinary session proof above.
});


test('round 2: real relay refuses journal session proof and never creates session or serves lists/ciphertext', async () => {
  const record = await m.prepareDeparture(authority(), v.now, v.leave.body.departure_id);
  const storage = new MemoryMailboxStorage();
  storage.put('registry', { provisional: { binding: v.archive.binding, connector: chain[8].body.connector, expires: v.now + 60000 }, list: chain[8], hash: await m.digest(chain[8]) });
  const provider = new DeviceKeyAuthProvider(storage, () => v.now), mailbox = new Mailbox(storage, () => v.now);
  const challenge = await provider.challenge(v.archive.origin, v.archive.binding, v.endpoint);
  const signature = hex(await sign(unhex(record.departure_seed), cat(domain('transport-auth'), C(challenge))));
  await expect(mailbox.authenticate({ type: 'auth', provider: 'device-key', challenge, signature, token: null }, 'aa'.repeat(16), v.archive.origin, provider)).rejects.toThrow();
  expect(storage.scan('session:', 64)).toEqual([]);
  expect(() => mailbox.lists('00'.repeat(32), 0, 8)).toThrow();
  expect(() => mailbox.fetch('00'.repeat(32), 9, chain[8].body.connector.id, 0, 8)).toThrow();
});

test('round 2: delegated reads settle owner-revoked departure; no renewal or target/anchor substitution', async () => {
  const read = await m.makeRead(v.read2.body, unhex(v.seeds.departure), v.delegation);
  const page = await m.serveEvidence(v.archive, read, v.now);
  expect((await m.verifyEvidence(state(chain[8]), read, page)).verdict).toBe('verified_removed');
  for (const [field, value] of [['origin', 'https://evil.example'], ['binding', 'gw-other'], ['endpoint', chain[0].body.devices[0].id], ['anchor_hash', '00'.repeat(32)], ['departure_key', chain[0].body.connector.sign_key], ['departure_id', '00'.repeat(16)], ['created', v.delegation.body.created + 1]] as const) {
    const delegation = clone(v.delegation); delegation.body[field] = value;
    const log = capture();
    await expect(m.observeControl(() => m.acceptLeave(currentArchive(), { ...v.leave, delegation }, v.now, true, connectorSeed, async () => {}), log.emit)).rejects.toThrow();
    expect(log.events.at(-1)?.event).toBe('membership.control.degraded');
  }
  const renewed = await m.makeDelegation({ ...v.delegation.body, created: v.now, deadline: v.now + m.LIFE }, seed);
  // Even an endpoint-signed replacement cannot be spliced into an old immutable intent.
  await expect(m.acceptLeave(currentArchive(), { ...v.leave, delegation: renewed }, v.now, true, connectorSeed, async () => {})).rejects.toThrow('invalid_signature');
  await expect(m.serveEvidence(v.archive, read, v.delegation.body.deadline)).rejects.toThrow('request_expired');
  await expect(m.prepareDeparture(authority(), v.now, v.leave.body.departure_id, seed)).rejects.toThrow('invalid_signature');
  const ordinary = await m.makeLeave(v.leave.body, seed, v.delegation);
  await expect(m.acceptLeave(currentArchive(), ordinary, v.now, true, connectorSeed, async () => {})).rejects.toThrow('invalid_signature');
});

test('round 2: only committed archive can issue exact pinned-C receipt; wrong signer/older receipt cannot certify a candidate', async () => {
  await expect(m.attestCommitted(currentArchive(), 10, connectorSeed)).rejects.toThrow('unavailable');
  await expect(m.attestCommitted(v.archive, 10, seed)).rejects.toThrow('invalid_signature');
  const old = await m.attestCommitted(currentArchive(), 9, connectorSeed);
  await expect(m.verifyEvidence(state(chain[8]), v.read2, { ...v.page2, commitment: old })).rejects.toThrow('commitment_invalid');
  const fake = clone(v.page2.commitment);
  fake.signature = hex(await sign(seed, cat(domain('membership-removal/committed-list'), C(fake.body))));
  await expect(m.verifyEvidence(state(chain[8]), v.read2, { ...v.page2, commitment: fake })).rejects.toThrow('commitment_invalid');
  await expect(m.serveEvidence({ ...v.archive, commitments: [] }, v.read2, v.now)).rejects.toThrow('commitment_required');
});

for (const app of v.appFrames) test(`round 2: additive closed App table ${app.operation}`, () => {
  const upstream = ['membership_leave', 'membership_leaves'].includes(app.operation);
  const sender = app.operation === 'membership_leaves' ? chain[8].body.devices.find(d => d.admin)!.id : upstream ? v.endpoint : chain[8].body.connector.id;
  const direction = upstream ? 'app_to_c' : 'c_to_app', context = { current: chain[8], sender, capable: true, expectedRequest: app.request_id };
  m.checkLeaveApp(app, direction, context);
  expect(() => m.checkLeaveApp({ ...app, extra: true }, direction, context)).toThrow();
  expect(() => m.checkLeaveApp({ ...app, body: { ...app.body, extra: true } }, direction, context)).toThrow();
  expect(() => m.checkLeaveApp(app, upstream ? 'c_to_app' : 'app_to_c', context)).toThrow();
  expect(() => m.checkLeaveApp(app, direction, { ...context, capable: false })).toThrow('unsupported_operation');
  expect(() => m.checkLeaveApp({ ...app, scope: upstream ? null : v.appFrames[0].scope }, direction, context)).toThrow();
  for (const key of Object.keys(app.body)) { const broken = clone(app); delete broken.body[key]; expect(() => m.checkLeaveApp(broken, direction, context)).toThrow(); }
});

test('round 2: owner workflow table is self-only, bounded, correlated and uses existing scoped encrypted App', () => {
  const [leave, result, notice, poll, polled] = v.appFrames;
  const endpoint = v.endpoint, current = chain[8], sender = endpoint;
  expect(() => m.checkLeaveApp({ ...leave, body: { endpoint: current.body.devices[0].id } }, 'app_to_c', { current, sender, capable: true })).toThrow();
  expect(() => m.checkLeaveApp(poll, 'app_to_c', { current, sender, capable: true })).toThrow();
  for (const app of [result, polled]) expect(() => m.checkLeaveApp(app, 'c_to_app', { current, sender: current.body.connector.id, capable: true, expectedRequest: '00'.repeat(16) })).toThrow('cursor_mismatch');
  expect(() => m.checkLeaveApp({ ...polled, body: { endpoints: Array(33).fill(endpoint) } }, 'c_to_app', { current, sender: current.body.connector.id, capable: true })).toThrow();
  expect(() => m.checkLeaveApp({ ...polled, body: { endpoints: [endpoint, endpoint] } }, 'c_to_app', { current, sender: current.body.connector.id, capable: true })).toThrow();
  expect(m.appOperations).toEqual(v.appFrames.map(a => a.operation));
});

test('round 2: C post-Delivery refusals correlate concurrent requests, close codes and map HTTP; timeout stays unknown', async () => {
  const log = capture();
  const request2 = await m.makeLeave({ ...v.leave.body, nonce: 'ff'.repeat(16) }, unhex(v.seeds.departure), v.delegation);
  const cases = [
    { archive: currentArchive(), caps: { sender: false, peers: true }, commit: async () => {}, code: 'capability_withdrawn', http: 200, status: 'unsupported' },
    { archive: currentArchive(), caps: { sender: true, peers: false }, commit: async () => {}, code: 'peer_unsupported', http: 200, status: 'unsupported' },
    { archive: { ...currentArchive(), lists: chain.slice(1, 9) }, caps: { sender: true, peers: true }, commit: async () => {}, code: 'anchor_unavailable', http: 503 },
    { archive: v.archive, caps: { sender: true, peers: true }, commit: async () => {}, code: 'membership_changed', http: 200, status: 'evidence_required' },
    { archive: currentArchive(), caps: { sender: true, peers: true }, commit: async () => { throw Error('departure_storage'); }, code: 'intent_unavailable', http: 503 },
  ];
  for (const c of cases) {
    const reply = await m.deliverLeave(c.archive, v.leave, v.now, c.caps, connectorSeed, c.commit, log.emit);
    expect(reply.type).toBe('membership_leave_refused'); expect(reply.code).toBe(c.code);
    expect(reply.request_hash).toBe(await m.digest(v.leave)); expect(C(reply).length).toBeLessThanOrEqual(512);
    expect(() => m.checkWire({ ...reply, extra: true })).toThrow();
    expect(() => m.checkWire({ ...reply, status: 'accepted' })).toThrow();
    const http = await m.settleControl(chain[0], v.leave, reply); expect(http.http).toBe(c.http);
    if (c.status) expect(http.body.status).toBe(c.status);
    await expect(m.settleControl(chain[0], request2, reply)).rejects.toThrow('cursor_mismatch');
    expect(log.events.at(-1)?.event).toBe('membership.control.degraded');
  }
  const expired = await m.refuseLeave(v.leave, 'request_expired'); expect((await m.settleControl(chain[0], v.leave, expired)).http).toBe(401);
  const invalid = await m.refuseLeave(v.leave, 'invalid_request'); expect((await m.settleControl(chain[0], v.leave, invalid)).http).toBe(401);
  const success = await m.deliverLeave(currentArchive(), v.leave, v.now, { sender: true, peers: true }, connectorSeed, async () => {}, log.emit);
  expect((await m.settleControl(chain[0], v.leave, success)).body.status).toBe('accepted');
  expect((await m.settleControl(chain[0], v.leave, null)).body.status).toBe('pending');
  expect(() => m.decodeWire(C({ ...v.accepted }), 'control')).toThrow();
  const inbox = new m.LeaveInbox(() => chain[8], {}, () => false);
  const raced = await m.deliverLeave(currentArchive(), v.leave, v.now, { sender: true, peers: true }, connectorSeed, async (id, intent) => inbox.record(id, intent), log.emit);
  expect(raced.code).toBe('capability_withdrawn'); expect(inbox.saved).toEqual({});
});

test('round 2: notice dedup, observed/dismissed state survives restart and stays bound to retired generation', () => {
  const notice: m.RemovalNotice = { partition: 'c1'.repeat(16), binding: v.archive.binding, generation: 'c2'.repeat(16), evidence_head: v.page2.commitment.body.list_hash, agent: 'local name', created: v.now, observed: false, dismissed: false };
  const saved = m.saveNotice([], notice), observed = m.observeNotice(saved[0]); expect(observed.announce).toBe(true);
  const restarted = JSON.parse(JSON.stringify([observed.notice]));
  expect(m.observeNotice(restarted[0]).announce).toBe(false);
  const dismissed = [m.dismissNotice(restarted[0])];
  expect(m.saveNotice(dismissed, notice)).toBe(dismissed); expect(dismissed[0].dismissed).toBe(true);
  const next = m.saveNotice(dismissed, { ...notice, generation: 'd2'.repeat(16) });
  expect(next).toHaveLength(2); expect(next[0].generation).not.toBe(next[1].generation);
});


test('round 2: waiter lifecycle fences duplicate, unknown, late and old-C frames without accepting timed-out work', async () => {
  let now = v.now; const waiters = new m.ControlWaiters(() => now);
  await waiters.open(chain[0], v.leave, 'current-C');
  await expect(waiters.open(chain[0], v.leave, 'current-C')).rejects.toThrow('quota_exceeded');
  const refused = await m.refuseLeave(v.leave, 'anchor_unavailable');
  expect(await waiters.receive(refused, 'old-C')).toBeNull();
  expect(await waiters.receive({ ...refused, request_hash: '00'.repeat(32) }, 'current-C')).toBeNull();
  expect(waiters.pending.size).toBe(1);
  expect((await waiters.receive(refused, 'current-C'))?.http).toBe(503);
  expect(await waiters.receive(refused, 'current-C')).toBeNull();
  await waiters.open(chain[0], v.leave, 'current-C'); now += 15000;
  const recorded = { type: 'membership_leave_recorded' as const, receipt: v.accepted.receipt };
  expect(await waiters.receive(recorded, 'current-C')).toBeNull();
  const expired = await waiters.sweep(); expect(expired[0].response.body.status).toBe('pending');
  now = v.now; await waiters.open(chain[0], v.leave, 'current-C');
  const disconnected = await waiters.sweep('current-C'); expect(disconnected[0].response.body.status).toBe('pending');
  expect(await waiters.receive(recorded, 'current-C')).toBeNull();
  expect(new m.ControlWaiters(() => now).pending.size).toBe(0); // restart loses waiters
});


test('round 2: relay ACKs commitment only after durable persistence and cannot register a captured candidate through this lane', async () => {
  const publication = { type: 'membership_removal_commitment' as const, commitment: v.page2.commitment };
  let persisted = false;
  const ack = await m.recordCommitment(v.archive, publication, async value => { expect(value).toEqual(v.page2.commitment); persisted = true; });
  expect(persisted).toBe(true); expect(ack.epoch).toBe(10); expect(ack.list_hash).toBe(await m.digest(chain[9]));
  m.decodeWire(C(ack), 'control');
  await expect(m.recordCommitment(currentArchive(), publication, async () => { throw Error('must_not_write'); })).rejects.toThrow('unavailable');
  await expect(m.recordCommitment(v.archive, publication, async () => { throw Error('departure_storage'); })).rejects.toThrow('departure_storage');
});
