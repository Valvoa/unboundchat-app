// SPDX-License-Identifier: MIT
import { expect, test } from 'bun:test';
import { autoRelayFixture } from '../support/add-auto-relay-fixture';
import { packet } from '../support/add-auto-fixture';
import { C, cat, hex, hpkeOpen, hpkeSeal, publicKey, random, unhex, aesSeal, hpkeContext } from '../../src/e2e/crypto';
import { padded, unpad } from '../../src/e2e/wire';
import { codeHash } from '../../src/e2e/trusted-add-code-wire';
import { MailboxTrustedAddAutoChannel } from '../../src/e2e/trusted-add-auto-channel';
import * as r7 from '../../src/e2e/trusted-add-auto-wire';
import * as native from '../../src/e2e/trusted-add-auto-loser';
// Independent reference verifier, not the native implementation under test.
const reference = await import(new URL('../../../protocol/reference/ts/trusted-add-auto-loser.ts', import.meta.url).href);
const id = () => hex(random(16));
const v = await Bun.file(new URL('../../../protocol/vectors/trusted-add-auto-v1-r7-adapter.json', import.meta.url)).json();
const core = await Bun.file(new URL('../../../protocol/vectors/trusted-add-auto-v1-r7.json', import.meta.url)).json();

test('round-8 native fence, DH/HKDF/MAC, plaintext and HPKE reproduce independent bytes', () => {
  const l = v.loser_refusal, ticket = core.ticket;
  expect(native.ticketFence(v.route, l.entries)).toEqual(l.fence.value);
  expect(hex(C(native.ticketFence(v.route, l.entries)))).toBe(l.fence.canonical);
  const seed = unhex(l.bootstrap_seed);
  const value = native.ticketRefusal(ticket, l.entries[1].packet_hash, l.request, seed);
  expect(hex(native.refusalKey(seed, l.request.body.device.enc_key, ticket, l.entries[1].packet_hash))).toBe(l.authentication.key);
  expect(value).toEqual(l.plaintext.value); expect(hex(C(value))).toBe(l.plaintext.canonical);
  const ctx = r7.ticketHpkeContext('result', codeHash(ticket), l.entries[1].packet.header), ephemeral = unhex(l.result_ephemeral);
  const enc = publicKey('X25519', ephemeral), hpke = hpkeContext(ephemeral, unhex(l.request.body.device.enc_key), enc, unhex(l.request.body.device.enc_key), ctx.info);
  try {
    const seal = { type: 'add_auto_ticket_refusal', group_id: v.route.group_id, packet_hash: l.entries[1].packet_hash,
      packet: { header: l.entries[1].packet.header, enc: hex(enc), ciphertext: hex(aesSeal(hpke.key, hpke.nonce, ctx.aad, padded(value, 32768))) } };
    expect(hex(C(seal))).toBe(l.store.canonical); expect(codeHash(seal)).toBe(l.store.hash);
    expect(native.openTicketRefusal(seal.packet, ticket, l.entries[1].packet, l.request, unhex(l.device_seed))).toEqual(value);
  } finally { seed.fill(0); ephemeral.fill(0); hpke.key.fill(0); hpke.secret.fill(0); hpke.shared.fill(0); }
});

async function admitted(x: Awaited<ReturnType<typeof autoRelayFixture>>, winnerRevision = 7) {
  await x.channel.synchronize(x.f.auto);
  const winner = await packet(x.f, x.bundle, winnerRevision), losing = await packet(x.f, x.bundle, 7, x.f.c);
  // The relay assigns admission order after async hashing. Admit the intended
  // winner first, keeping both requests pending until C drains the shared queue.
  const first = winnerRevision === 7
    ? await x.host.rendezvous.ticketAuto(winner, winner.header.origin, 'winner')
    : await x.host.rendezvous.ticket(winner, winner.header.origin, 'winner');
  expect(first).toEqual({ pending: true });
  expect(await x.host.rendezvous.ticketAuto(losing, losing.header.origin, 'loser')).toEqual({ pending: true });
  const entries = (await x.channel.request({ type: 'add_auto_ticket_poll', group_id: x.group, after: 0, limit: 8 }, 'add_auto_ticket_packets', { group_id: x.group, after: 0 })).packets;
  expect(entries.map((e: any) => e.packet_hash)).toEqual([codeHash(winner), codeHash(losing)]);
  return { winner, losing, entries };
}
async function verifyLoser(x: Awaited<ReturnType<typeof autoRelayFixture>>, losing: any) {
  const result = x.host.rendezvous.observation(x.group, codeHash(losing)).response;
  expect(result.packet).toBeDefined();
  const t = x.bundle.ticket, ctx = r7.ticketHpkeContext('request', codeHash(t), losing.header);
  const requestBytes = hpkeOpen(unhex(x.originalSeed), unhex(losing.enc), ctx.info, ctx.aad, unhex(losing.ciphertext));
  const request = unpad(requestBytes); requestBytes.fill(0);
  const verified = await reference.openTicketRefusal(result.packet, t, losing, { body: request.body, signature: request.signature }, x.f.c.encryption);
  expect(reference.projectTicketRefusal(verified, codeHash(losing), 1, 1)).toEqual(v.loser_refusal.projection);
  expect(native.openTicketRefusal(result.packet, t, losing, { body: request.body, signature: request.signature }, x.f.c.encryption)).toEqual(verified);
  return { result, request, verified };
}

for (const revision of [7, 6]) test(`hosted D5/R11 milestones: r${revision} winner; authenticated immediate loser refusal; cancellation never promotes`, async () => {
  const x = await autoRelayFixture(), milestones: string[] = [];
  try {
    const { winner, losing, entries } = await admitted(x, revision); milestones.push('both_admitted');
    const started = performance.now(); await x.channel.synchronize(x.f.auto);
    const selection = x.f.store.get<any>(x.f.binding, 'auto_ticket_selection', x.group);
    expect(selection).not.toBeNull(); expect(selection.fence.through).toBe(2); native.checkTicketFence(x.f.auto.load(x.group).route, selection.fence, entries);
    milestones.push('fence_durable', 'both_validated', 'reservation_and_all_seals_durable');
    expect(x.f.auto.load(x.group).context?.packet_hash).toBe(codeHash(winner)); expect(x.f.auto.load(x.group).ticket_seed).toBeNull();
    expect(x.f.store.entries<any>(x.f.binding, 'auto_ticket_outbox')).toHaveLength(2);
    expect(x.f.store.entries<any>(x.f.binding, 'auto_ticket_outbox').every(r => r.value.sent)).toBe(true);
    milestones.push('context_durable', 'refusal_stored');
    const before = await verifyLoser(x, losing); milestones.push('loser_authenticated_refused');
    expect(performance.now() - started).toBeLessThan(5000);
    expect(x.f.logs).toContain('add_auto_ticket_selection_durable'); expect(x.f.logs).toContain('add_auto_ticket_refusal_stored');
    const s = x.f.auto.load(x.group);
    x.f.auto.cancel(x.f.b.device.id, await r7.signMessage('cancel', { ...r7.MODE, group_id: x.group, binding: x.f.binding,
      pair_id: s.context!.pair_id, transcript_hash: null, requester: x.f.b.device.id, request_id: id(), reason: 'user_cancelled' }, x.f.b.signing));
    await x.channel.synchronize(x.f.auto);
    expect(x.host.rendezvous.observation(x.group, codeHash(losing)).response).toEqual(before.result);
    const late = await packet(x.f, x.bundle, 7, x.f.c);
    await expect(x.host.rendezvous.ticketAuto(late, late.header.origin, 'late')).rejects.toThrow('pair_used');
    expect(x.f.auto.load(x.group).context?.packet_hash).toBe(codeHash(winner)); expect(x.f.auto.load(x.group).state).toBe('cancelled');
    expect(milestones).toEqual(v.loser_refusal.milestones);
    console.log('D5/R11 reached ' + JSON.stringify({ winner_revision: revision, milestones, elapsed_ms: Math.round(performance.now() - started) }));
  } finally { await x.close(); }
});

test('independent verifier rejects a code-holder forgery and packet/code/group replay', async () => {
  const x = await autoRelayFixture();
  try {
    const { losing } = await admitted(x); await x.channel.synchronize(x.f.auto);
    const { result, request, verified } = await verifyLoser(x, losing), t = x.bundle.ticket;
    const ctx = r7.ticketHpkeContext('result', codeHash(t), losing.header);
    const fake = structuredClone(verified); fake.auth = hex(random(32));
    // Public HPKE sealing is possible for every code holder; static-DH auth
    // still rejects this correctly encrypted, exactly bound forged refusal.
    const seal = hpkeSeal(unhex(x.f.c.device.enc_key), ctx.info, ctx.aad, padded(fake, 32768));
    await expect(reference.openTicketRefusal({ header: losing.header, enc: hex(seal.enc), ciphertext: hex(seal.ct) }, t, losing,
      { body: request.body, signature: request.signature }, x.f.c.encryption)).rejects.toThrow('invalid_proof');
    for (const [ticket, packet] of [[{ ...t, ticket_key: hex(random(32)) }, losing], [{ ...t, group_id: id() }, losing], [t, { ...losing, enc: hex(random(32)) }]]) {
      await expect(reference.openTicketRefusal(result.packet, ticket, packet, { body: request.body, signature: request.signature }, x.f.c.encryption)).rejects.toThrow();
    }
    expect(() => reference.projectTicketRefusal(verified, codeHash(losing), 2, 1)).toThrow('receipt_mismatch');
  } finally { await x.close(); }
});

import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { join, resolve } from 'node:path';
const scratch = resolve(import.meta.dir, '../.scratch');
for (const fault of ['auto_ticket_outbox', 'durable:auto_ticket_outbox']) test(`SIGKILL with real relay fence: ${fault}; restart preserves the selected candidate and every seal`, async () => {
  mkdirSync(scratch, { recursive: true }); const dir = mkdtempSync(join(scratch, 'r8-')), path = join(dir, 'state.sqlite');
  const x = await autoRelayFixture(path);
  try {
    const { losing, entries } = await admitted(x);
    x.f.auto.candidate(x.group, entries[0]);
    const fence = await x.channel.request({ type: 'add_auto_ticket_fence', group_id: x.group, route_hash: x.f.auto.load(x.group).route_hash }, 'add_auto_ticket_fenced', { group_id: x.group });
    expect(fence.through).toBe(2); native.checkTicketFence(x.f.auto.load(x.group).route, fence, entries);
    const input = join(dir, 'input.json');
    writeFileSync(input, JSON.stringify({ path, key: hex(x.f.key), binding: x.f.binding, clock: x.f.clock.id, mono: x.f.time.mono, now: x.f.time.wall,
      operation: 'select-frozen', fault, args: { group: x.group, fence, entries } }), { mode: 0o600 });
    const child = Bun.spawn([process.execPath, resolve(import.meta.dir, '../support/add-auto-crash-worker.ts'), input], { stdout: 'pipe', stderr: 'pipe' });
    const stdout = new Response(child.stdout).text(), stderr = new Response(child.stderr).text();
    await child.exited; expect(await stdout).toBe(''); expect(await stderr).toBe(''); expect(child.signalCode).toBe('SIGKILL');
    const committed = fault.startsWith('durable:');
    expect(x.f.auto.load(x.group).context !== null).toBe(committed);
    expect(x.f.store.entries(x.f.binding, 'auto_ticket_outbox')).toHaveLength(committed ? 2 : 0);
    expect(x.f.auto.load(x.group).ticket_seed === null).toBe(committed);
    x.channel.close(); x.f.restart();
    const next = await x.connect(); await next.negotiateTrustedAddAuto(true, () => {}, code => x.f.logs.push(code));
    await next.trustedAddAuto!.synchronize(x.f.auto);
    await verifyLoser(x, losing);
    expect(x.f.auto.load(x.group).context?.packet_hash).toBe(entries[0].packet_hash);
    expect(x.f.store.entries<any>(x.f.binding, 'auto_ticket_outbox').every(row => row.value.sent)).toBe(true);
    expect(x.f.logs).toContain('add_auto_ticket_refusal_stored');
  } finally { await x.close(); rmSync(dir, { recursive: true, force: true }); }
}, 15000);

for (const phase of ['after-seals', 'during-delivery']) test(`keyless outbox after cancellation/Close/restart: ${phase}`, async () => {
  const x = await autoRelayFixture();
  try {
    const { losing, entries } = await admitted(x);
    const store = x.f.store.put.bind(x.f.store); let injected = false;
    // A lost local ACK is an unknown delivery even when R durably saved it.
    x.f.store.put = (...args) => {
      if (!injected && args[1] === 'auto_ticket_outbox' && (args[3] as any).sent && (args[3] as any).frame.type === 'add_auto_ticket_refusal') { injected = true; throw Error('storage_overflow'); }
      store(...args);
    };
    if (phase === 'after-seals') {
      x.f.auto.candidate(x.group, entries[0]);
      const fence = await x.channel.request({ type: 'add_auto_ticket_fence', group_id: x.group, route_hash: x.f.auto.load(x.group).route_hash }, 'add_auto_ticket_fenced', { group_id: x.group });
      x.f.auto.selectFrozen(x.group, fence, entries);
    } else await expect(x.channel.synchronize(x.f.auto)).rejects.toThrow('storage_overflow');
    x.f.store.put = store;
    const refusal = x.f.store.entries<any>(x.f.binding, 'auto_ticket_outbox').find(r => r.value.frame.type === 'add_auto_ticket_refusal')!.value.frame;
    const s = x.f.auto.load(x.group);
    x.f.auto.cancel(x.f.a.device.id, await r7.signMessage('cancel', { ...r7.MODE, group_id: x.group, binding: x.f.binding, pair_id: s.context!.pair_id,
      transcript_hash: null, requester: x.f.a.device.id, request_id: id(), reason: 'user_cancelled' }, x.f.a.signing));
    x.channel.close(); x.f.restart(); x.f.auto.configure(false, false, true);
    const next = await x.connect(); await next.negotiateTrustedAddAuto(false, () => {}, code => x.f.logs.push(code));
    await next.trustedAddAuto!.synchronize(x.f.auto);
    expect(x.f.auto.load(x.group).bundle).toBeNull(); expect(x.f.auto.load(x.group).ticket_seed).toBeNull();
    expect(x.f.auto.load(x.group).state).toBe('cancelled');
    const verified = await verifyLoser(x, losing); expect(verified.result.packet).toEqual(refusal.packet);
    expect(x.f.store.entries<any>(x.f.binding, 'auto_ticket_outbox').every(r => r.value.sent)).toBe(true);
    expect(x.f.logs).toContain('add_auto_ticket_refusal_stored');
  } finally { await x.close(); }
});
