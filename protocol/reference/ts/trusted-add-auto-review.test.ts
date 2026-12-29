// SPDX-License-Identifier: MIT
import { test, expect } from 'bun:test';
import { C, unhex, hpkeOpen } from './crypto';
import { unpad } from './protocol';
import * as r7 from './trusted-add-auto';

const v = await Bun.file(new URL('../../vectors/trusted-add-auto-v1-r7.json', import.meta.url)).json();

test('r7 review 1: normative terminal transaction and survivor cleanup bind saved plan-start', async () => {
  // Persistence belongs to adapters. Check the normative obligations here,
  // rather than claiming a toy storage model proves crash-safe cleanup.
  const spec = await Bun.file(new URL('../../extensions/trusted_add_auto_v1_r7.md', import.meta.url)).text();
  const section = spec.split('## 8. ')[1].split('## 9. ')[0].replace(/\s+/g, ' ');
  for (const rule of [
    'one authoritative terminal-transition transaction',
    'If committed, preserve active and installation keys and return the committed receipt',
    'Retire every linked still-staging membership plan',
    'Release its predecessor lock only if still owned by that plan',
    'Erase connector private keys staged exclusively for that plan',
    'Invalidate further prepare, proposal, acceptance, approval and commit',
    'Persist the terminal receipt, saved signed plan-start/hash, any final plan-binding and evidence authorization records',
    'Stage durable survivor cleanup and result notifications',
    'Group termination, sibling fencing and linked-plan retirement MUST NOT commit separately',
    'Exact plan ID and plan_start_hash in the terminal receipt',
    'Saved plan-start signature and H(Signed<plan-start>)',
    'local proposal binding, plan ID, predecessor hash and next epoch',
    'Deletion is an atomic local compare-and-set transaction',
    'Persist verified evidence or its durable validated reference',
    'Mark that staging generation terminal',
    'Remove only its unactivated staged private key and obsolete staging metadata',
    'Preserve active keys, other plans, pins and stream state',
    'persist a deletion journal first and replay it idempotently',
    'Only then may a fresh otherwise authorized plan stage new keys',
  ]) expect(section).toContain(rule);

  await r7.verifyTerminal(v.terminal, v.start, v.predecessor.body.connector.sign_key);
  const wrongStartHash = await r7.signMessage('terminal-receipt', {
    ...v.terminal.body, plans: [{ plan_id: v.start.body.plan_id, plan_start_hash: '00'.repeat(32) }],
  }, unhex(v.seeds.connector));
  await expect(r7.verifyTerminal(wrongStartHash, v.start, v.predecessor.body.connector.sign_key)).rejects.toThrow('scope_mismatch');
});

test('r7 review 2: B verifies delivered owner request before hello without fixture injection', async () => {
  const packet = v.hpke.find((h: any) => h.id === 'ticket_result');
  const ctx = r7.ticketHpkeContext('result', await r7.hash(v.ticket), packet.header);
  const result = unpad(await hpkeOpen(unhex(packet.recipient_seed), unhex(packet.packet.enc), ctx.info, ctx.aad, unhex(packet.packet.ciphertext)));
  expect(result.body.offer_request).toBeDefined();
  await r7.verifyTicketResult(result, v.ticket, v.ticket_request, [v.predecessor], v.now);
  expect(await r7.hash(result.body.offer_request)).toBe(result.body.offer.body.request_hash);

  const { offer_request, ...missing } = result.body;
  await expect(r7.verifyTicketResult({ ...result, body: missing }, v.ticket, v.ticket_request, [v.predecessor], v.now)).rejects.toThrow('invalid_shape');
  const changed = await r7.signMessage('offer-request', {
    ...offer_request.body, action_id: '00'.repeat(16),
  }, unhex(v.seeds.owner));
  const body = { ...result.body, offer_request: changed };
  await expect(r7.verifyTicketResult({ body, mac: result.mac }, v.ticket, v.ticket_request, [v.predecessor], v.now)).rejects.toThrow('invalid_proof');
  // Even a bearer who can recompute the MAC cannot substitute another request.
  await expect(r7.verifyTicketResult({ body, mac: await r7.ticketResultMac(v.ticket.ticket_key, body) }, v.ticket, v.ticket_request, [v.predecessor], v.now)).rejects.toThrow('scope_mismatch');
  const forged = { ...offer_request, signature: '00'.repeat(64) };
  const offer = await r7.signMessage('offer', { ...result.body.offer.body, request_hash: await r7.hash(forged) }, unhex(v.seeds.connector));
  const forgedBody = { ...result.body, offer, offer_request: forged };
  await expect(r7.verifyTicketResult({ body: forgedBody, mac: await r7.ticketResultMac(v.ticket.ticket_key, forgedBody) }, v.ticket, v.ticket_request, [v.predecessor], v.now)).rejects.toThrow('invalid_signature');
  await expect(r7.verifyTicketResult(result, v.ticket, v.ticket_request, [], v.now)).rejects.toThrow('list_rollback');
});

test('r7 review 3: evidence ciphertext uses independently calculated smallest fitting frozen bucket', () => {
  const evidence = v.hpke.find((h: any) => h.id === 'evidence');
  const required = C(evidence.plaintext).length + 4;
  expect(required).toBe(11797);
  const smallest = Math.max(1024, 2 ** Math.ceil(Math.log2(required)));
  expect(smallest).toBe(16384);
  expect(evidence.bucket).toBe(smallest);
  expect(unhex(evidence.ciphertext).length).toBe(smallest + 16);
});
