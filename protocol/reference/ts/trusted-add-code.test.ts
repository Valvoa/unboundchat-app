import { test, expect } from 'bun:test';
import { C, cat, hex, unhex, sha, sign, hpkeOpen } from './crypto';
import { padded, unpad, verifyList } from './protocol';
import * as adc from './trusted-add-code';
import type { SignatureKind } from './trusted-add-code';
const v = await Bun.file(new URL('../../vectors/trusted-add-code-v1.json', import.meta.url)).json();
test('2/13/1 generation, canonical normalization, checksum and CSPRNG syntax', async () => {
  expect(await adc.codeFromEntropy(unhex(v.code.entropy))).toBe(v.code.canonical);
  expect(await adc.parseCode(v.code.normalized_input)).toEqual({ canonical: v.code.canonical, locator: v.code.locator, secret: v.code.secret, display: v.code.display });
  for (const c of v.codes) {
    expect(await adc.codeFromEntropy(unhex(c.entropy))).toBe(c.canonical);
    expect((await adc.parseCode(c.display.toLowerCase())).secret).toBe(c.secret);
  }
  expect((await adc.parseCode(await adc.generateCode())).canonical).toHaveLength(16);
});
test('HKDF extract/expand context, salt and exact header AAD', async () => {
  expect(hex(await adc.codeKdfContext(v.code.canonical, v.kdf.context))).toBe(v.kdf.canonical);
  expect(hex(await sha(cat(adc.E('code-salt'), C(v.kdf.context))))).toBe(v.kdf.salt);
  expect(hex(await adc.deriveCodeKey(v.code.canonical, v.kdf.context))).toBe(v.kdf.key);
  expect(hex(adc.codeRecordAad(v.record.header))).toBe(v.kdf.aad);
});
test('record seal/open is byte-identical and peer clock has no expiry grace', async () => {
  expect(await adc.sealCodeRecord(v.code.canonical, v.ticket, unhex(v.record.nonce))).toEqual(v.record);
  expect(await adc.openCodeRecord(v.code.canonical, v.record, v.ticket.origin, v.now)).toEqual(v.ticket);
  expect(await adc.openCodeRecord(v.code.canonical, v.record, v.ticket.origin, v.ticket.issued - 60000)).toEqual(v.ticket);
});
for (const r of v.records) test(`independent salt/KDF and record: ${r.id}`, async () => {
  expect(hex(await adc.deriveCodeKey(v.code.canonical, r.context))).toBe(r.key);
  expect(await adc.sealCodeRecord(v.code.canonical, r.ticket, unhex(r.record.nonce))).toEqual(r.record);
  expect(await adc.openCodeRecord(v.code.canonical, r.record, r.ticket.origin, v.now)).toEqual(r.ticket);
});
test('complete offer commitment, transcript, role proofs and full SAS', async () => {
  expect(await adc.createCommitment(v.offer_base, v.connector_nonce)).toBe(v.offer.body.sas_commitment);
  await adc.verifyCommitment(v.offer, v.connector_nonce);
  expect(await adc.codeTranscript(v.offer, v.device, v.device_nonce, v.connector_nonce)).toEqual(v.transcript);
  await adc.verifyCodeTranscript(v.offer, v.transcript, v.device, v.device_nonce, v.now);
  expect(await adc.codePairValues(v.transcript, v.offer.body.invitation.body.qr.secret)).toEqual(v.values);
});
for (const s of v.signatures) test(`canonical signature: ${s.id}`, async () => {
  expect(hex(C(s.message.body))).toBe(s.canonical);
  expect(hex(adc.codeSignaturePayload(s.kind as SignatureKind, s.message.body, s.proof))).toBe(s.payload);
  expect(await adc.codeHash(s.message)).toBe(s.hash);
  await adc.verifyCodeMessage(s.kind, s.message, s.public_key, s.proof);
  const signer = v.seeds[s.signer];
  expect(hex(await sign(unhex(signer), unhex(s.payload)))).toBe(s.message.signature);
  const tampered = structuredClone(s.message); tampered.signature = '00'.repeat(64);
  await expect(adc.verifyCodeMessage(s.kind, tampered, s.public_key, s.proof)).rejects.toThrow('invalid_signature');
});
test('ticket HMACs and context-bound confirmations, approval and terminal retries', async () => {
  const request = v.signatures.find((s: any) => s.kind === 'ticket-redeem-signature').message.body;
  expect(await adc.ticketRequestProof(v.ticket.ticket_key, request)).toBe(v.ticket_proof);
  expect(await adc.ticketResultMac(v.ticket.ticket_key, v.ticket_result_body)).toBe(v.ticket_result_mac);
  await verifyList(v.successor, v.offer.body.invitation.body.owner_key, v.predecessor);
  await adc.verifyComparison(v.comparison, v.offer, v.transcript, v.now);
  await adc.verifyApproval(v.approval, v.comparison, v.offer, v.transcript, v.now);
  await adc.verifyTerminalReceipt(v.terminal, v.plan, v.offer.body.invitation.body.qr.connector_sign);
  // Exact terminal retries are evidence retrieval, not operation resurrection.
  await adc.verifyTerminalReceipt(v.terminal, v.plan, v.offer.body.invitation.body.qr.connector_sign);
});
for (const h of v.hpke) test(`HPKE domain/AAD and padded canonical payload: ${h.id}`, async () => {
  const c = h.request ? await adc.survivorHpkeContext(h.request) : adc.ticketHpkeContext(h.direction, h.ticket_hash, h.header);
  expect(hex(c.info)).toBe(h.info); expect(hex(c.aad)).toBe(h.aad);
  const plain = await hpkeOpen(unhex(h.recipient_seed), unhex(h.enc), c.info, c.aad, unhex(h.ciphertext));
  expect(plain.length).toBe(h.bucket); expect(hex(plain)).toBe(hex(padded(h.plaintext, h.bucket)));
  expect(unpad(plain)).toEqual(h.plaintext);
});
async function negative(n: any) {
  switch (n.operation) {
    case 'parse': return adc.parseCode(n.input);
    case 'record': return adc.openCodeRecord(v.code.canonical, n.record ?? v.record, v.ticket.origin, n.now ?? v.now);
    case 'commitment': return adc.verifyCommitment(v.offer, n.nonce);
    case 'comparison': return adc.verifyComparison(n.message, v.offer, v.transcript, v.now);
    case 'approval': return adc.verifyApproval(n.message, v.comparison, v.offer, v.transcript, v.now);
    case 'terminal': return adc.verifyTerminalReceipt(n.message, v.plan, v.offer.body.invitation.body.qr.connector_sign);
    default: throw Error('unknown_vector_operation');
  }
}
for (const n of v.negative) test(`shared negative: ${n.id}`, async () => {
  if (n.source_plan) await adc.verifyTerminalReceipt(n.message, n.source_plan, v.offer.body.invitation.body.qr.connector_sign);
  if (n.error) await expect(negative(n)).rejects.toThrow(n.error);
  else await expect(negative(n)).rejects.toBeDefined(); // Platform AEAD error text is intentionally not wire data.
});
