// SPDX-License-Identifier: MIT
import { expect, test } from 'bun:test';
import { C, hex, sha } from './crypto';
import { discoveryAction, observeDiscovery, type DiscoveryObservation } from './trusted-add-auto-discovery';
import * as r7 from './trusted-add-auto';
import * as r6 from './trusted-add-code';

const vectors = await Bun.file(new URL('../../vectors/trusted-add-auto-v1-r7-adapter.json', import.meta.url)).json();
const crypto = await Bun.file(new URL('../../vectors/trusted-add-auto-v1-r7.json', import.meta.url)).json();
const fixtures = vectors.discovery;
const action = (selected: 6 | 7 | null, observed: DiscoveryObservation, now = fixtures.boundary.now) =>
  discoveryAction(selected, observed, now, fixtures.boundary.deadline);
const observe = (response: any, now = crypto.now) => observeDiscovery(response, crypto.code, crypto.ticket.origin, now);

test('round 7: both contracts authorize empty-bucket fallback before context acceptance', async () => {
  const extension = await Bun.file(new URL('../../extensions/trusted_add_auto_v1_r7.md', import.meta.url)).text();
  const adapter = await Bun.file(new URL('../../extensions/trusted_add_auto_v1_r7_adapter.md', import.meta.url)).text();
  for (const text of [extension, adapter]) {
    // Report the missing requirement without dumping the entire contract.
    for (const rule of ['empty v7 locator bucket', 'MAY run r6 discovery', 'both human SAS comparisons', 'Non-empty']) {
      expect(text.includes(rule), rule).toBe(true);
    }
  }
  expect(adapter).toContain('404 `{error:"unavailable"}`');
  expect(adapter).toContain('404 `{error:"not_found"}`');
  expect(adapter).toContain('Old r6-only owner');
});

for (const fixture of fixtures.responses) test(`round 7 discovery HTTP: ${fixture.id}`, async () => {
  const response = fixture.response.value;
  expect(hex(C(response))).toBe(fixture.response.canonical);
  expect(await r7.hash(response)).toBe(fixture.response.hash);
  expect(hex(C(response.body))).toBe(fixture.body_canonical);
  const observed = await observe(response);
  expect(observed).toEqual({ kind: fixture.expected.kind, code: fixture.expected.code });
  expect(action(null, observed)).toEqual({ action: fixture.expected.action, code: fixture.expected.code });
  expect(action(null, observed, fixtures.boundary.deadline)).toEqual({ action: fixtures.boundary.expired_action, code: fixtures.boundary.expired_code });
  // Restart/late callback re-reads this protected mode; no observation changes it.
  for (const saved of fixtures.selected_modes) {
    const restored = JSON.parse(JSON.stringify({ selected: saved.revision }));
    expect(action(restored.selected, observed)).toEqual({ action: saved.action, code: 'upgrade_required' });
    expect(action(restored.selected, observed, fixtures.boundary.deadline + 1).action).toBe(saved.action);
  }
  expect(JSON.stringify(observed)).not.toContain('synthetic_private_sentinel');
});

for (const fixture of fixtures.candidates) test(`round 7 discovery candidates: ${fixture.id}`, async () => {
  const record = structuredClone(crypto.record);
  for (const patch of fixture.patches) {
    let target = record;
    for (const key of patch.path.slice(0, -1)) target = target[key];
    target[patch.path.at(-1)] = patch.value;
  }
  const observed = await observe({ stage: 'fetch', status: 200, body: { records: [record] } }, fixture.at_expiry ? crypto.ticket.expires : crypto.now);
  expect(observed.kind).toBe(fixture.kind); expect(observed.code).toBe(fixture.code);
  expect(action(null, observed)).toEqual({ action: fixture.action, code: fixture.code });
  if (fixture.kind === 'ticket') expect(observed.ticket).toEqual(crypto.ticket);
  for (const saved of fixtures.selected_modes) expect(action(saved.revision, observed).action).toBe(saved.action);
});

test('round 7: old r6-only owner works after positive v7 hint and empty locator without synthetic SAS', async () => {
  const old = await Bun.file(new URL('../../vectors/trusted-add-code-v1.json', import.meta.url)).json();
  // This owner has only an ungrouped r6 record, no r7 offer/context/sibling.
  const hint = await observe({ stage: 'availability', status: 200, body: { enabled: true } });
  expect(action(null, hint).action).toBe('continue_r7');
  const empty = await observe({ stage: 'fetch', status: 404, body: { error: 'unavailable' } });
  expect(action(null, empty).action).toBe('may_discover_r6');
  expect(await r6.openCodeRecord(old.code.canonical, old.record, old.ticket.origin, old.now)).toEqual(old.ticket);
  await r6.verifyComparison(old.comparison, old.offer, old.transcript, old.now);
  await r6.verifyApproval(old.approval, old.comparison, old.offer, old.transcript, old.now);
  for (const [side, message] of [['joiner', old.comparison], ['owner', old.approval]] as const) {
    const bad = structuredClone(message); bad.body.confirmed = false;
    if (side === 'joiner') await expect(r6.verifyComparison(bad, old.offer, old.transcript, old.now)).rejects.toThrow();
    else await expect(r6.verifyApproval(bad, old.comparison, old.offer, old.transcript, old.now)).rejects.toThrow();
  }
});

test('round 7: exact round-7 and round-6 vector pins survive additive round-8/9/10/11 sections', async () => {
  const { loser_refusal, group_terminal, packet_terminal, ...round7 } = structuredClone(vectors);
  const round9Types = new Set(['add_auto_terminal_fence', 'add_auto_terminal_fenced', 'add_auto_group_terminal', 'add_auto_group_terminal_stored', 'add_auto_ticket_terminal_wait', 'add_auto_ticket_terminal', 'add_auto_terminal_probe', 'add_auto_terminal_ready']);
  round7.frames = round7.frames.filter((f: any) => !round9Types.has(f.value.type));
  round7.http = round7.http.filter((h: any) => !['terminal_wait', 'terminal_result'].includes(h.value.kind));
  const round8Types = new Set(['add_auto_ticket_fence', 'add_auto_ticket_fenced', 'add_auto_ticket_refusal', 'add_auto_ticket_refusal_stored']);
  round7.frames = round7.frames.filter((f: any) => !round8Types.has(f.value.type));
  expect(vectors.frames.length - round7.frames.length).toBe(13);
  expect(hex(await sha(new TextEncoder().encode(JSON.stringify(round7, null, 2) + '\n'))))
    .toBe('a32ae522060e259fbf0152acdaea0d3952f2ff811b0e333d25fd790a361902de');
  const { discovery, ...round6 } = round7;
  const bytes = new TextEncoder().encode(JSON.stringify(round6, null, 2) + '\n');
  expect(hex(await sha(bytes))).toBe('9f9a376d824dad27e318b20695a96c32d4ca1825038440ac155429363c4bd3e2');
});

test('round 7: invalid entries cannot filter to empty, and valid mixed buckets still select r7', async () => {
  const bad = { ...crypto.record, nonce: 'ff'.repeat(12), header: { ...crypto.record.header, record_id: 'ff'.repeat(16) } };
  const response = { stage: 'fetch', status: 200, body: { records: [bad, crypto.record] } } as const;
  const valid = await observe(response);
  expect(valid.kind).toBe('ticket'); expect(valid.ticket).toEqual(crypto.ticket);
  const invalid = await observe({ ...response, body: { records: [bad] } });
  expect(invalid).toEqual({ kind: 'invalid_records', code: 'unavailable' });
  expect(action(null, invalid).action).toBe('retry_r7');
  const wrongScope = { ...crypto.record, header: { ...crypto.record.header, locator: 'ZZ' } };
  expect((await observe({ ...response, body: { records: [wrongScope] } })).kind).toBe('invalid_records');
  const malformed = { ...bad, extra: true };
  expect((await observe({ ...response, body: { records: [crypto.record, malformed] } })).kind).toBe('malformed');
  // A later exact empty response qualifies while still unselected. A failure
  // itself never grants fallback; acceptance, rather than availability, pins it.
  const empty = await observe({ stage: 'fetch', status: 404, body: { error: 'unavailable' } });
  expect(action(null, empty).action).toBe('may_discover_r6');
  expect(action(7, empty).action).toBe('resume_r7');
});

test('round 7: ambiguous valid tickets fail; duplicate records and limits fail before decryption', async () => {
  const ticket = { ...crypto.ticket, record_id: 'fe'.repeat(16), record_salt: 'fd'.repeat(16) };
  const second = await r7.sealRecord(crypto.code, ticket);
  const response = { stage: 'fetch', status: 200, body: { records: [crypto.record, second] } } as const;
  const conflict = await observe(response);
  expect(conflict).toEqual({ kind: 'conflict', code: 'protocol_conflict' });
  expect(action(null, conflict)).toEqual({ action: 'fail', code: 'protocol_conflict' });
  expect((await observe({ ...response, body: { records: [crypto.record, crypto.record] } })).kind).toBe('malformed');
  expect((await observe({ ...response, body: { records: Array(5).fill(crypto.record) } })).kind).toBe('malformed');
});

test('round 7: no response, decode failure and timeout never become fallback or reset deadline', () => {
  for (const fixture of fixtures.transport) {
    const observation = { kind: fixture.kind, code: fixture.code } as DiscoveryObservation;
    expect(action(null, observation)).toEqual({ action: fixture.action, code: fixture.code });
    expect(action(null, observation, fixtures.boundary.deadline)).toEqual({ action: 'fail', code: 'pair_expired' });
    expect(action(7, observation).action).toBe('resume_r7');
  }
  const decodeFailure = { kind: 'malformed', code: 'invalid_encoding' } as const;
  expect(action(null, decodeFailure).action).toBe('retry_r7');
  expect(action(7, decodeFailure).action).toBe('resume_r7');
});
