// SPDX-License-Identifier: MIT
import { expect, test } from 'bun:test';
import { C, hex, hpkeOpen, unhex } from './crypto';
import { unpad } from './protocol';
import * as r7 from './trusted-add-auto';
import * as adapter from './trusted-add-auto-adapter';

const crypto = await Bun.file(new URL('../../vectors/trusted-add-auto-v1-r7.json', import.meta.url)).json();
const contract = await Bun.file(new URL('../../extensions/trusted_add_auto_v1_r7_adapter.md', import.meta.url)).text();
const honest = crypto.hpke.find((item: any) => item.id === 'ticket_request');
const vectors = await Bun.file(new URL('../../vectors/trusted-add-auto-v1-r7-adapter.json', import.meta.url)).json();

test('adapter review 1: idle sockets across IPs consume aggregate admission and expire', () => {
  expect(contract.includes('origin-wide ceiling of 64 ticket read sockets')).toBe(true);
  const policy = new adapter.TicketSocketPolicy();
  // No code, packet or waiter: every accepted upgrade must still consume a slot.
  for (let i = 0; i < 64; i++) policy.upgrade(`socket-${i}`, `ip-${i}`, 0);
  expect(() => policy.upgrade('overflow', 'another-ip', 0)).toThrow('quota_exceeded');
  expect(policy.expire(4999)).toEqual([]);
  // Overdue open sockets cannot disappear from accounting before actual close.
  expect(() => policy.upgrade('overdue-overflow', 'another-ip', 5000)).toThrow('quota_exceeded');
  expect(() => policy.beginWait('socket-0', 5000, 25000, 120000)).toThrow('unavailable');
  const closing = policy.expire(5000);
  expect(closing).toHaveLength(64);
  // A close request is not a close callback. Capacity stays reserved between them.
  expect(() => policy.upgrade('closing-overflow', 'another-ip', 5000)).toThrow('quota_exceeded');
  expect(policy.expire(5001)).toEqual([]);
  expect(() => policy.beginWait('socket-0', 5001, 25000, 120000)).toThrow('unavailable');
  expect(() => policy.finishWait('socket-0', 5001)).toThrow('unavailable');
  policy.close(closing[0]);
  policy.upgrade('one-closed-slot', 'another-ip', 5001);
  expect(() => policy.upgrade('still-full', 'another-ip', 5001)).toThrow('quota_exceeded');
  policy.close(closing[0]); // Duplicate close callback cannot release a second slot.
  expect(() => policy.upgrade('still-full-again', 'another-ip', 5001)).toThrow('quota_exceeded');
  policy.close('one-closed-slot');
  for (const id of closing) policy.close(id);
  policy.upgrade('after-expiry', 'another-ip', 5000);
  policy.beginWait('after-expiry', 9999, 25000, 120000);
  expect(policy.expire(34998)).toEqual([]);
  // A wait deadline releases its waiter, then starts a bounded inter-wait idle.
  policy.finishWait('after-expiry', 34999);
  expect(policy.expire(39998)).toEqual([]);
  expect(policy.expire(39999)).toEqual(['after-expiry']);
});

test('ticket socket policy preserves IP cap, original expiry and delayed-timer deadline', () => {
  const policy = new adapter.TicketSocketPolicy();
  for (let i = 0; i < 16; i++) policy.upgrade(`socket-${i}`, 'same-ip', 0);
  expect(() => policy.upgrade('overflow', 'same-ip', 0)).toThrow('quota_exceeded');
  policy.close('socket-0'); policy.close('socket-0');
  policy.upgrade('replacement', 'same-ip', 0);
  policy.beginWait('replacement', 100, 25000, 1000);
  expect(() => policy.beginWait('replacement', 200, 25000, 120000)).toThrow('request_in_flight');
  // Lost/delayed timeout callback cannot hold the waiting socket forever.
  expect(policy.expire(5999)).toHaveLength(15);
  expect(() => policy.upgrade('closing-ip-overflow', 'same-ip', 5999)).toThrow('quota_exceeded');
  expect(policy.expire(6000)).toEqual(['replacement']);
  policy.upgrade('late-callback', 'other-ip', 6000);
  policy.beginWait('late-callback', 6001, 1000, 120000);
  policy.finishWait('late-callback', 13000);
  expect(policy.expire(13000)).toEqual(['late-callback']);
  policy.upgrade('early-result', 'other-ip', 13000);
  policy.beginWait('early-result', 13001, 25000, 120000);
  policy.finishWait('early-result', 13002);
  expect(policy.expire(18001)).toEqual([]);
  expect(policy.expire(18002)).toEqual(['early-result']);
});

test('adapter review 2: cursor reaches honest ninth request without consuming refusals', async () => {
  const group_id = crypto.ticket.group_id;
  const poll = { type: 'add_auto_ticket_poll', group_id, after: 0, limit: 8 };
  expect(() => adapter.checkFrame(poll)).not.toThrow();
  const entries = await Promise.all(Array.from({ length: 9 }, async (_, i) => {
    const packet = structuredClone(honest.packet);
    // These eight requests fit relay schemas/budgets but cannot pass HPKE AAD.
    if (i < 8) packet.header.request_id = (i + 1).toString(16).padStart(2, '0').repeat(16);
    return { admission: i + 1, revision: 7, packet_hash: await r7.hash(packet), packet };
  }));
  const before = hex(C(entries));
  const fixture = vectors.ticket_pagination;
  expect(fixture.id).toBe('eight_invalid_before_honest_ninth');
  expect(fixture.group_id).toBe(group_id); expect(fixture.limit).toBe(poll.limit);
  expect(entries.map(({ admission, packet_hash, packet }) => ({ admission, packet_hash, request_id: packet.header.request_id })))
    .toEqual(fixture.requests.map(({ admitted_ms, ...rest }: any) => rest));
  expect(fixture.requests.every((entry: any) => entry.admitted_ms < crypto.ticket.expires)).toBe(true);
  for (const entry of fixture.requests) {
    expect(fixture.requests.filter((r: any) => r.admitted_ms > entry.admitted_ms - 60000 && r.admitted_ms <= entry.admitted_ms).length).toBeLessThanOrEqual(6);
  }
  const first = adapter.ticketPage(poll, entries);
  adapter.checkTicketPage(poll, first);
  expect(first.packets.map((p: any) => p.admission)).toEqual([1, 2, 3, 4, 5, 6, 7, 8]);
  expect([first.next, first.more]).toEqual([8, true]);
  expect(adapter.ticketPage(poll, entries)).toEqual(first); // lost reply is replayable
  const nextPoll = { ...poll, after: first.next };
  const second = adapter.ticketPage(nextPoll, entries);
  adapter.checkTicketPage(nextPoll, second);
  expect(second.packets).toEqual([entries[8]]);
  expect([second.next, second.more]).toEqual([9, false]);
  const ctx = r7.ticketHpkeContext('request', await r7.hash(crypto.ticket), honest.packet.header);
  for (const entry of first.packets) {
    const badCtx = r7.ticketHpkeContext('request', await r7.hash(crypto.ticket), entry.packet.header);
    await expect(hpkeOpen(unhex(honest.recipient_seed), unhex(entry.packet.enc), badCtx.info, badCtx.aad, unhex(entry.packet.ciphertext))).rejects.toThrow();
  }
  const plaintext = unpad(await hpkeOpen(unhex(honest.recipient_seed), unhex(entries[8].packet.enc), ctx.info, ctx.aad, unhex(entries[8].packet.ciphertext)));
  await r7.verifyTicketRequest({ body: plaintext.body, signature: plaintext.signature }, plaintext.proof, crypto.ticket, crypto.now);
  expect(hex(C(entries))).toBe(before); // page traversal never drops fingerprints
  expect(adapter.ticketPage({ ...poll, after: 9 }, entries).packets).toEqual([]);
  for (const expected of fixture.expected_pages) {
    const page = adapter.ticketPage({ ...poll, after: expected.after }, entries);
    expect({ after: page.after, next: page.next, more: page.more, admissions: page.packets.map((p: any) => p.admission) }).toEqual(expected);
  }
  // Eviction/reconnect restores ordinals rather than starting a new admission log.
  expect(adapter.ticketPage(nextPoll, JSON.parse(new TextDecoder().decode(C(entries))))).toEqual(second);
  expect(() => adapter.ticketPage({ ...poll, after: 10 }, entries)).toThrow('invalid_shape');
  expect(() => adapter.checkTicketPage(nextPoll, first)).toThrow('scope_mismatch');
  expect(() => adapter.checkTicketPage({ ...poll, limit: 7 }, first)).toThrow('scope_mismatch');
  expect(() => adapter.checkFrame({ ...second, next: 8 })).toThrow('scope_mismatch');
  expect(() => adapter.checkFrame({ ...second, packets: [], more: true })).toThrow('scope_mismatch');
  expect(() => adapter.checkFrame({ ...first, packets: first.packets.toReversed() })).toThrow('scope_mismatch');
  expect(() => adapter.checkFrame({ ...poll, after: -0 })).toThrow('invalid_encoding');
});
