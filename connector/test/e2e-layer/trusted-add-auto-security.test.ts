// SPDX-License-Identifier: MIT
import { test, expect } from 'bun:test';
import { C, unhex, hpkeOpen } from '../../src/e2e/crypto';
import { unpad } from '../../src/e2e/wire';
import * as r7 from '../../src/e2e/trusted-add-auto-wire';
const v = await Bun.file(new URL('../../../protocol/vectors/trusted-add-auto-v1-r7.json', import.meta.url)).json();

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
  expect(r7.evidenceBucket(evidence.plaintext)).toBe(smallest);
  expect(evidence.bucket).toBe(smallest);
  expect(unhex(evidence.ciphertext).length).toBe(smallest + 16);
});

test('evidence buckets include length prefix and enforce the encrypted-result cap', () => {
  for (let bucket = 1024; bucket <= 131072; bucket *= 2) {
    // UCJ string quotes contribute two bytes, the length prefix four.
    expect(r7.evidenceBucket('x'.repeat(bucket - 6))).toBe(bucket);
    if (bucket < 131072) expect(r7.evidenceBucket('x'.repeat(bucket - 5))).toBe(bucket * 2);
  }
  expect(() => r7.evidenceBucket('x'.repeat(131072 - 5))).toThrow('limit_exceeded');
});
