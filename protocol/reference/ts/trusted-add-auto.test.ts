// SPDX-License-Identifier: MIT
import { test, expect } from 'bun:test';
import { C, cat, hex, unhex, utf8, sha, hmac, extract, expand, publicKey, hpkeSeal, hpkeOpen } from './crypto';
import { padded, unpad, signList } from './protocol';
import * as r7 from './trusted-add-auto';
import * as r6 from './trusted-add-code';
import { buildAutoVectors } from './generate-trusted-add-auto';
const v = await Bun.file(new URL('../../vectors/trusted-add-auto-v1-r7.json', import.meta.url)).json();
const old = await Bun.file(new URL('../../vectors/trusted-add-code-v1.json', import.meta.url)).json();
const fill = (n: number, size = 32) => hex(new Uint8Array(size).fill(n));
const clone = <T>(x: T): T => structuredClone(x);

// Captured before r7 edits in the supplied 0b06c3365 tree; do not regenerate
// these pins from current files. This proves byte identity independently of
// the new fixture generator and the updated spec's freeze inventory.
const legacyPins = {
  "protocol/vectors/history-import-v1.json": "0c654509f8bbe18cf800ddfecaa9d310802c224a6a5ed580f9ecd5e19d8f702b",
  "protocol/vectors/entitlements-v1.json": "0758d7e60895588aa7355a95d0931e57315343a0df2d4f0ae9d7a403961683d8",
  "protocol/vectors/trusted-add-v1.json": "a2c6c3a3b957e27340838a562e2fd223efa6bdb10233538b4cdda93e729f02b5",
  "protocol/vectors/backups-v1.json": "83ea7acb9b26996a7b974992420b73ac3075b848f778deee2374d2952044056c",
  "protocol/vectors/desktop-stream-v1.json": "7b638b3f1c9acd4ba97f4115498f613e06f8a4930fc66c5c87e4743df56bb551",
  "protocol/vectors/agent-credentials-v1.json": "4b80352a9b6818156d545b0528ec810b4a4db5645e44fed9b30b215e6b5df190",
  "protocol/vectors/trusted-add-code-v1.json": "38ed3a73d82138c7c7fa27ae5eaa6a129fc00d056b001c65330bf6a1e1a35b25",
  "protocol/vectors/family-v1.json": "b0b221fae9cf04fe9a8ea41246991af1306eae05169705698e4e22e54456ba67",
  "protocol/vectors/rfc9180-0020-0001-0002.json": "506136d49ef19d8fb2a68a0464e89b490a36ae496da4fdd51b37d72752d1ff20",
  "protocol/vectors/boot-pairing-v1.json": "e6f4abe6ae5e83d6a625b723efbb66726828e86d2d54329877fe4b0943bdd363",
  "protocol/vectors/manual-pairing-v1.json": "06d9ed56d0303da91b277513c6573a665100da34db4e9d4ff68a08881fed9251",
  "protocol/vectors/e2e-v1.json": "aabcbca5b6f4f8fd68eb6cfe5b17ff5276014acfeb2394b0d1792c38d850aa52",
  "protocol/extensions/trusted_add_code_v1.md": "90505597781b5b623162354fe037b2614e283dd41f012526160887fb55194637",
  "protocol/reference/ts/generate-trusted-add-code.ts": "1007e154f9a097a4701c82e4bab0a65bb51f9ab0a91a585f4aa8e69a7f1e8e95",
  "protocol/reference/ts/protocol.ts": "f3aebd9b0d751184fccdcb8c57ce4a7bbee55c4a064c1002346c71046ef67f5f",
  "protocol/reference/ts/trusted-add-code.ts": "af98213493deae9e2b17c34ab6951b5cefe022a64e57031a34dfe28e2ad6c176",
  "protocol/reference/ts/trusted-add-code.test.ts": "a505347233573a7f80b23f33c0dbe79bb58875e039112e5c57de4885eff0d6ab",
  "protocol/reference/ts/crypto.ts": "59dd578ebcac26cbbdce4dc29beaf906ef71ae236ccb1d2e6a66d360f7d14c61",
  "protocol/reference/ts/trusted-add.ts": "6503022bdcdb334ee2623325bdf01c62e9d3e2516958befff3847ebd6088d35d"
};
test('all pre-r7 vectors and r6/core constructions retain their baseline SHA-256', async () => {
  for (const [path, digest] of Object.entries(legacyPins)) {
    expect(hex(await sha(new Uint8Array(await Bun.file(new URL(`../../../${path}`, import.meta.url)).arrayBuffer()))), path).toBe(digest);
  }
});

test('exact raw inputs for every new hash, KDF and MAC construction', async () => {
  const i = v.inputs;
  expect(hex(cat(r7.A7('commitment'), C({ offer: v.offer_base, connector_nonce: v.connector_nonce })))).toBe(i.commitment);
  expect(hex(await sha(unhex(i.commitment)))).toBe(v.commitment);
  expect(hex(C(v.transcript))).toBe(i.transcript_hash);
  expect(hex(await sha(unhex(i.transcript_hash)))).toBe(v.values.transcript_hash);
  for (const role of ['device', 'connector']) {
    const field = `${role}_proof`;
    expect(hex(cat(r7.A7(`pair-${role}`), unhex(v.values.transcript_hash)))).toBe(i[field]);
    expect(hex(await hmac(unhex(v.offer.body.invitation.body.qr.secret), unhex(i[field])))).toBe(v.values[field]);
  }
  expect(hex(cat(r7.A7('ticket-redeem'), C(v.ticket_request.body)))).toBe(i.ticket_proof);
  expect(hex(await hmac(unhex(v.ticket.ticket_key), unhex(i.ticket_proof)))).toBe(v.ticket_proof);
  expect(hex(cat(r7.A7('ticket-result-mac'), C(v.ticket_result.body)))).toBe(i.ticket_result_mac);
  expect(hex(await hmac(unhex(v.ticket.ticket_key), unhex(i.ticket_result_mac)))).toBe(v.ticket_result.mac);
  expect(hex(cat(r7.A7('code-salt'), C(v.kdf.context)))).toBe(i.code_salt);
  expect(hex(await sha(unhex(i.code_salt)))).toBe(v.kdf.salt);
  expect(hex(utf8((await r6.parseCode(v.code)).secret))).toBe(i.code_extract_ikm);
  expect(hex(r7.A7('code-key'))).toBe(i.code_expand_info);
  expect(hex(await expand(await extract(unhex(v.kdf.salt), unhex(i.code_extract_ikm)), unhex(i.code_expand_info), 32))).toBe(v.kdf.key);
});

test('all r7 public fixtures regenerate byte for byte without modifying files', async () => {
  expect(JSON.stringify(await buildAutoVectors(), null, 2) + '\n').toBe(await Bun.file(new URL('../../vectors/trusted-add-auto-v1-r7.json', import.meta.url)).text());
});
for (const o of v.objects) test(`exact unsigned object bytes: ${o.kind}`, async () => {
  r7.checkBody(o.kind, o.body);
  expect(hex(C(o.body))).toBe(o.canonical);
  expect(await r7.hash(o.body)).toBe(o.hash);
  expect(() => r7.checkBody(o.kind, { ...o.body, unexpected: true })).toThrow('invalid_shape');
});
for (const o of v.encoded_objects) test(`exact composite object bytes: ${o.id}`, async () => {
  expect(hex(C(o.value))).toBe(o.canonical);
  expect(await r7.hash(o.value)).toBe(o.hash);
});
test('every r7 schema has an exact-byte fixture', () => {
  const kinds = new Set([...v.objects, ...v.signatures].map(s => s.kind));
  for (const kind of [...Object.keys(r7.schemas), 'pair-transcript']) expect(kinds.has(kind)).toBe(true);
});
test('relay negotiation requires the exact authenticated acknowledgement, not a version floor', () => {
  r7.checkRelayNegotiation(r7.RELAY_SUBSCRIBE, 'subscribe');
  r7.checkRelayNegotiation(r7.RELAY_READY, 'ready');
  expect(() => r7.checkRelayNegotiation({ ...r7.RELAY_READY, revision: 8 }, 'ready')).toThrow('scope_mismatch');
  expect(() => r7.checkRelayNegotiation({ ...r7.RELAY_READY, channels: ['status', 'ticket', 'survivor_evidence'] }, 'ready')).toThrow('scope_mismatch');
  expect(() => r7.checkRelayNegotiation({ ...r7.RELAY_READY, grouped: false }, 'ready')).toThrow('scope_mismatch');
  expect(() => r7.checkRelayNegotiation({ supported: true }, 'ready')).toThrow('invalid_shape');
});
for (const s of v.signatures) test(`exact signature domain/input: ${s.id}`, async () => {
  expect(hex(C(s.message.body))).toBe(s.canonical);
  expect(hex(r7.signaturePayload(s.kind, s.message.body, s.proof))).toBe(s.payload);
  expect(await r7.hash(s.message)).toBe(s.hash);
  expect(await r7.signMessage(s.kind, s.message.body, unhex(v.seeds[s.signer]), s.proof)).toEqual(s.message);
  await r7.verifyMessage(s.kind, s.message, s.public_key, s.proof);
  await expect(r7.verifyMessage(s.kind, { ...s.message, signature: fill(0, 64) }, s.public_key, s.proof)).rejects.toThrow('invalid_signature');
});
test('mode-bound KDF, exact AAD, same-code independent sibling and encrypted record', async () => {
  expect(hex(C(r7.kdfContext(v.record.header)))).toBe(v.kdf.canonical);
  expect(hex(await sha(cat(r7.A7('code-salt'), C(v.kdf.context))))).toBe(v.kdf.salt);
  expect(hex(await r7.deriveCodeKey(v.code, v.kdf.context))).toBe(v.kdf.key);
  expect(hex(C(v.record.header))).toBe(v.kdf.aad);
  expect(await r7.sealRecord(v.code, v.ticket, unhex(v.record.nonce))).toEqual(v.record);
  expect(await r7.openRecord(v.code, v.record, v.ticket.origin, v.now)).toEqual(v.ticket);
  expect(await r6.openCodeRecord(v.code, v.sibling.record, v.ticket.origin, v.now)).toEqual(v.sibling.ticket);
  expect(v.ticket.record_salt).not.toBe(v.sibling.ticket.record_salt);
  await expect(r7.openRecord(v.code, v.sibling.record, v.ticket.origin, v.now)).rejects.toThrow('invalid_shape');
  await expect(r6.openCodeRecord(v.code, v.record, v.ticket.origin, v.now)).rejects.toThrow('invalid_shape');
  await expect(r7.deriveCodeKey(v.code, { ...v.kdf.context, revision: 6 })).rejects.toThrow('unsupported_version');
});
test('independent chain, owner request, offer, sibling publication and live time verification', async () => {
  await r7.verifyCreation(v.creation, v.predecessor, v.requester, v.now);
  const changedSibling = await r6.signCodeMessage('offer-request', { ...v.sibling.request.body, clientActionId: fill(1, 16) }, unhex(v.seeds.owner));
  await expect(r7.verifyCreation({ ...v.creation, r6_request: changedSibling }, v.predecessor, v.requester, v.now)).rejects.toThrow('scope_mismatch');
  await expect(r7.verifyCreation(v.creation, v.predecessor, v.device.id, v.now)).rejects.toThrow('scope_mismatch');
  await r7.verifyOffer(v.offer, v.request, v.ticket, [v.predecessor], v.now);
  await r7.verifyGroupReady(v.ready, v.request, v.offer, v.sibling.offer, v.now);
  await expect(r7.verifyOffer(v.offer, v.request, v.ticket, [], v.now)).rejects.toThrow('list_rollback');
  const ready = await r7.signMessage('group-ready', { ...v.ready.body, r6_offer_hash: fill(4) }, unhex(v.seeds.connector));
  await expect(r7.verifyGroupReady(ready, v.request, v.offer, v.sibling.offer, v.now)).rejects.toThrow('scope_mismatch');
  const request = await r7.signMessage('offer-request', { ...v.request.body, owner_key: fill(4) }, unhex(v.seeds.owner));
  await expect(r7.verifyOffer(v.offer, request, v.ticket, [v.predecessor], v.now)).rejects.toThrow('scope_mismatch');
});
test('120-s maximum, exact expiry, peer skew and strict self-issued checks', async () => {
  const w = { issued: 1000000, expires: 1120000 };
  r7.lifetime(w, w.issued - 60000); r7.lifetime(w, w.expires - 1, 'self');
  expect(() => r7.lifetime(w, w.issued - 60001)).toThrow('clock_skew');
  expect(() => r7.lifetime(w, w.issued - 1, 'self')).toThrow('pair_expired');
  expect(() => r7.lifetime(w, w.expires)).toThrow('pair_expired');
  expect(() => r7.lifetime({ ...w, expires: w.expires + 1 })).toThrow('pair_expired');
  expect(() => r7.lifetime({ ...w, expires: w.issued })).toThrow('pair_expired');
  await expect(r7.openRecord(v.code, v.record, v.ticket.origin, v.ticket.expires)).rejects.toThrow('pair_expired');
});
test('ticket MACs bind the exact request, Device, group and offer', async () => {
  expect(await r7.ticketProof(v.ticket.ticket_key, v.ticket_request.body)).toBe(v.ticket_proof);
  expect(await r7.ticketResultMac(v.ticket.ticket_key, v.ticket_result.body)).toBe(v.ticket_result.mac);
  await r7.verifyTicketRequest(v.ticket_request, v.ticket_proof, v.ticket, v.now);
  await r7.verifyTicketResult(v.ticket_result, v.ticket, v.ticket_request, [v.predecessor], v.now);
  // A correctly endpoint-signed packet still requires the secret ticket MAC.
  const fake = await r7.signMessage('ticket-request', v.ticket_request.body, unhex(v.seeds.device), fill(1));
  await expect(r7.verifyTicketRequest(fake, fill(1), v.ticket, v.now)).rejects.toThrow('invalid_proof');
  const other = await r7.signMessage('ticket-request', { ...v.ticket_request.body, group_id: fill(2, 16) }, unhex(v.seeds.device), v.ticket_proof);
  await expect(r7.verifyTicketRequest(other, v.ticket_proof, v.ticket, v.now)).rejects.toThrow('scope_mismatch');
  await expect(r7.verifyTicketResult({ ...v.ticket_result, mac: fill(3) }, v.ticket, v.ticket_request, [v.predecessor], v.now)).rejects.toThrow('invalid_proof');
});
for (const h of v.hpke) test(`exact HPKE info, AAD, padded bytes and ciphertext: ${h.id}`, async () => {
  const ctx = h.request ? await r7.evidenceHpkeContext(h.request) : r7.ticketHpkeContext(h.direction, h.ticket_hash, h.header);
  expect(hex(ctx.info)).toBe(h.info); expect(hex(ctx.aad)).toBe(h.aad);
  const plain = padded(h.plaintext, h.bucket);
  const encrypted = await hpkeSeal(await publicKey('X25519', unhex(h.recipient_seed)), ctx.info, ctx.aad, plain, unhex(h.ephemeral));
  const enc = h.packet?.enc ?? h.enc, ciphertext = h.packet?.ciphertext ?? h.ciphertext;
  expect(hex(encrypted.enc)).toBe(enc); expect(hex(encrypted.ct)).toBe(ciphertext);
  const opened = await hpkeOpen(unhex(h.recipient_seed), unhex(enc), ctx.info, ctx.aad, unhex(ciphertext));
  expect(hex(opened)).toBe(hex(plain)); expect(unpad(opened)).toEqual(h.plaintext);
  if (h.packet) r7.checkPacket(h.packet, h.direction);
});
test('commitment, flat transcript, both role MACs/signatures; no SAS or extension field', async () => {
  expect(await r7.commitment(v.offer_base, v.connector_nonce)).toBe(v.commitment);
  expect(await r7.transcript(v.offer, v.device, v.device_nonce, v.connector_nonce)).toEqual(v.transcript);
  expect(await r7.pairValues(v.transcript, v.offer.body.invitation.body.qr.secret)).toEqual(v.values);
  expect(Object.keys(v.values).sort()).toEqual(['connector_proof', 'device_proof', 'transcript_hash']);
  expect(v.transcript.v).toBe(1); expect(v.transcript.extension).toBeUndefined();
  r7.checkProof(v.challenge, true);
  expect(await r7.verifyPairProof(v.proof, v.offer, v.device, v.device_nonce, v.now)).toBe(v.values.transcript_hash);
});
for (const field of ['revision', 'confirmation', 'capability']) test(`reject wrong transcript ${field}`, async () => {
  const t = { ...v.transcript, [field]: field === 'revision' ? 6 : 'wrong' };
  await expect(r7.pairValues(t, v.offer.body.invitation.body.qr.secret)).rejects.toThrow('unsupported_version');
});
for (const [field, value] of [['group_id', fill(1, 16)], ['owner_key', fill(1)], ['offer_hash', fill(1)], ['device_nonce', fill(1)], ['connector_nonce', fill(1)]]) test(`proof substitution: ${field}`, async () => {
  const proof = clone(v.proof); proof.transcript[field] = value;
  await expect(r7.verifyPairProof(proof, v.offer, v.device, v.device_nonce, v.now)).rejects.toThrow();
});
test('role swap and signed-but-unproven endpoints fail', async () => {
  const proof = { ...v.proof, device_proof: v.proof.connector_proof, connector_proof: v.proof.device_proof };
  await expect(r7.verifyPairProof(proof, v.offer, v.device, v.device_nonce, v.now)).rejects.toThrow('invalid_proof');
  await expect(r7.verifyPairProof({ ...v.proof, device_signature: v.proof.connector_signature }, v.offer, v.device, v.device_nonce, v.now)).rejects.toThrow('invalid_signature');
  await expect(r7.verifyPairProof({ ...v.proof, device_proof: old.values.device_proof }, v.offer, v.device, v.device_nonce, v.now)).rejects.toThrow('invalid_proof');
  const wrongRole = clone(v.device); wrongRole.admin = true;
  await expect(r7.transcript(v.offer, wrongRole, v.device_nonce, v.connector_nonce)).rejects.toThrow('invalid_shape');
});
test('automatic authorization is B-specific, owner-signed and acceptance-hash bound', async () => {
  await r7.verifyAuthorization(v.acceptance, v.approval, v.offer, v.transcript, v.label, v.now);
  const wrongHash = await r7.signMessage('auto-approve', { ...v.approval.body, acceptance_hash: fill(1) }, unhex(v.seeds.owner));
  await expect(r7.verifyAuthorization(v.acceptance, wrongHash, v.offer, v.transcript, v.label, v.now)).rejects.toThrow('scope_mismatch');
  const connectorApproval = await r7.signMessage('auto-approve', v.approval.body, unhex(v.seeds.connector));
  await expect(r7.verifyAuthorization(v.acceptance, connectorApproval, v.offer, v.transcript, v.label, v.now)).rejects.toThrow('invalid_signature');
  await expect(r7.verifyAuthorization(old.comparison, v.approval, v.offer, v.transcript, v.label, v.now)).rejects.toThrow('invalid_shape');
  await expect(r7.verifyAuthorization(v.acceptance, v.approval, v.offer, v.transcript, v.label, v.ticket.expires)).rejects.toThrow('pair_expired');
});
const verifyCommit = (receipt = v.receipt, plan = v.plan, start = v.start, successor = v.successor) => r7.verifyCommit(receipt, plan, start, v.acceptance, v.approval, v.predecessor, successor);
test('secret-free historical receipt/terminal verification is repeatable after erasure', async () => {
  // These calls receive no invitation, ticket, code, secret or live clock.
  await verifyCommit(); await verifyCommit();
  await r7.verifyTerminal(v.terminal, v.start, v.predecessor.body.connector.sign_key);
  const replay = await r7.signMessage('commit-receipt', { ...v.receipt.body, group_id: fill(2, 16) }, unhex(v.seeds.connector));
  await expect(verifyCommit(replay)).rejects.toThrow('scope_mismatch');
  const replayTerminal = await r7.signMessage('terminal-receipt', { ...v.terminal.body, plans: [{ plan_id: fill(3, 16), plan_start_hash: v.plan.body.plan_start_hash }] }, unhex(v.seeds.connector));
  await expect(r7.verifyTerminal(replayTerminal, v.start, v.predecessor.body.connector.sign_key)).rejects.toThrow('scope_mismatch');
});
test('final plan and receipt cannot substitute a signed successor or start', async () => {
  const plan = await r7.signMessage('plan-binding', { ...v.plan.body, list_hash: fill(1) }, unhex(v.seeds.connector));
  await expect(verifyCommit(v.receipt, plan)).rejects.toThrow('scope_mismatch');
  const start = await r7.signMessage('plan-start', { ...v.start.body, plan_id: fill(1, 16) }, unhex(v.seeds.connector));
  await expect(verifyCommit(v.receipt, v.plan, start)).rejects.toThrow('scope_mismatch');
});
test('owner-signed wrong membership still fails the exact add-only successor contract', async () => {
  const body = clone(v.successor.body); body.devices.find((d: any) => d.id === v.device.id).admin = true;
  const successor = await signList(body, 'owner', unhex(v.seeds.owner));
  const plan = await r7.signMessage('plan-binding', { ...v.plan.body, list_hash: await r7.hash(successor) }, unhex(v.seeds.connector));
  const receipt = await r7.signMessage('commit-receipt', { ...v.receipt.body, list_hash: await r7.hash(successor), plan_binding_hash: await r7.hash(plan) }, unhex(v.seeds.connector));
  await expect(verifyCommit(receipt, plan, v.start, successor)).rejects.toThrow('scope_mismatch');
});
test('metadata and all-device event bind B label, A identity and actual commit time', async () => {
  await r7.verifyEvent(v.event, v.metadata, v.label, v.receipt, v.requester, v.ticket.issued, v.predecessor.body.connector.sign_key);
  const metadata = await r7.signMessage('device-metadata', { ...v.metadata.body, added_by: v.device.id }, unhex(v.seeds.connector));
  await expect(r7.verifyEvent(v.event, metadata, v.label, v.receipt, v.requester, v.ticket.issued, v.predecessor.body.connector.sign_key)).rejects.toThrow('scope_mismatch');
  const late = await r7.signMessage('device-metadata', { ...v.metadata.body, added_at: v.ticket.expires }, unhex(v.seeds.connector));
  await expect(r7.verifyEvent(v.event, late, v.label, v.receipt, v.requester, v.ticket.issued, v.predecessor.body.connector.sign_key)).rejects.toThrow('scope_mismatch');
  for (const name of ['', ' x', 'x\n', 'x\u007f', 'x'.repeat(65)]) expect(() => r7.checkBody('device-label', { ...v.label.body, name })).toThrow('invalid_shape');
  expect(() => r7.checkBody('device-label', { ...v.label.body, platform: 'web' })).toThrow('invalid_shape');
  expect(() => r7.checkBody('device-label', { ...v.label.body, device: { ...v.device, admin: true } })).toThrow('invalid_shape');
});
test('unknown/pending evidence cannot masquerade as a terminal result', () => {
  const pending = v.signatures.find((s: any) => s.kind === 'evidence-result' && s.message.body.state === 'pending').message.body;
  r7.checkBody('evidence-result', pending);
  expect(() => r7.checkBody('evidence-result', { ...pending, receipt: v.receipt })).toThrow('invalid_shape');
  expect(() => r7.checkBody('evidence-result', { ...v.evidence_result.body, receipt: null })).toThrow('invalid_shape');
  expect(() => r7.checkBody('evidence-result', { ...pending, state: 'unavailable', missing_survivors: 1 })).toThrow('invalid_shape');
  expect(() => r7.checkBody('terminal-receipt', { ...v.terminal.body, state: 'expired' })).toThrow('invalid_shape');
  expect(() => r7.checkBody('terminal-receipt', { ...v.terminal.body, selected_revision: null })).toThrow('invalid_shape');
  expect(() => r7.checkBody('terminal-receipt', { ...v.terminal.body, selected_revision: 6 })).toThrow('invalid_shape');
  expect(() => r7.checkBody('cancel', { ...v.cancel.body, reason: 'sas_mismatch' })).toThrow('invalid_shape');
});
