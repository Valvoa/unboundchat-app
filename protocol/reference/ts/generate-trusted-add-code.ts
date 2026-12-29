// Public deterministic fixture material only. Never use these seeds live.
import { C, cat, hex, unhex, sha, sign, publicKey, aesSeal, hpkeSeal } from './crypto';
import { padded, signList } from './protocol';
import * as adc from './trusted-add-code';
import type { CodeOffer, CodeOfferBase, CodeTicket, SignatureKind, SignedCodeMessage } from './trusted-add-code';
const fixture = await Bun.file(new URL('../../vectors/trusted-add-v1.json', import.meta.url)).json();
const frozen = await Bun.file(new URL('../../vectors/e2e-v1.json', import.meta.url)).json();
const invitation = fixture.positive[0].invitation;
const qr = invitation.body.qr, now = qr.issued + 1000;
const fill = (v: number, n = 32) => hex(new Uint8Array(n).fill(v));
const seed = { connector: frozen.keys.connector_sign_seed, owner: frozen.keys.owner_seed, device: fill(113), survivor: frozen.keys.devices[0].sign_seed };
const device = { id: fill(114, 16), key_id: fill(115, 16), sign_key: hex(await publicKey('Ed25519', unhex(seed.device))), enc_key: hex(await publicKey('X25519', unhex(fill(116)))), admin: false };
const entropy = Uint8Array.from({ length: 15 }, (_, i) => i * 19 + 7);
const code = await adc.codeFromEntropy(entropy), parsed = await adc.parseCode(code);
const binding = { origin: 'https://mailbox.example', locator: parsed.locator, record_id: fill(117, 16), record_salt: fill(118, 16) };
const base = { extension: 'trusted_add_code_v1' as const, revision: 6 as const };
const ticket: CodeTicket = { ...base, ...binding, ticket_id: fill(119, 16), ticket_key: fill(120), bootstrap_enc: hex(await publicKey('X25519', unhex(fill(121)))), issued: qr.issued, expires: qr.expires };
const ticket_hash = await adc.codeHash(ticket);
const offerBase: CodeOfferBase = { ...base, ...binding, requester: frozen.list.body.devices[0].id, offer_action_id: fill(123, 16), ticket_hash, invitation };
const connector_nonce = fill(124), device_nonce = fill(125);
const sas_commitment = await adc.createCommitment(offerBase, connector_nonce);
const offer = await adc.signCodeMessage('offer', { ...offerBase, sas_commitment }, unhex(seed.connector)) as CodeOffer;
const transcript = await adc.codeTranscript(offer, device, device_nonce, connector_nonce);
const values = await adc.codePairValues(transcript, qr.secret);
const context = await adc.comparisonContext(offer, transcript);
const comparison = await adc.signCodeMessage('joiner-comparison', { ...context, sas_commitment, confirmation_action_id: fill(126, 16) }, unhex(seed.device));
const approval = await adc.signCodeMessage('approve', { ...context, b_confirmation_hash: await adc.codeHash(comparison), approval_action_id: fill(127, 16), issued: now }, unhex(seed.owner));
const plan = await adc.signCodeMessage('plan-binding', { ...base, binding: qr.binding, plan_id: fill(128, 16), pair_id: qr.pair_id, offer_hash: transcript.offer_hash, invitation_hash: transcript.invitation_hash, transcript_hash: values.transcript_hash, approval_hash: await adc.codeHash(approval), b_confirmation_hash: await adc.codeHash(comparison), predecessor_epoch: invitation.body.epoch, predecessor_hash: invitation.body.list_hash, next_epoch: invitation.body.epoch + 1, device, expires: qr.expires }, unhex(seed.connector));
const commonReceipt = { ...base, binding: qr.binding, pair_id: qr.pair_id, offer_hash: transcript.offer_hash, invitation_hash: transcript.invitation_hash, transcript_hash: values.transcript_hash, predecessor_epoch: plan.body.predecessor_epoch, predecessor_hash: plan.body.predecessor_hash };
const terminal = await adc.signCodeMessage('terminal-receipt', { ...commonReceipt, plans: [{ plan_id: plan.body.plan_id, plan_binding_hash: await adc.codeHash(plan) }], state: 'cancelled', reason: 'sas_mismatch' }, unhex(seed.connector));
const rotated = await Promise.all([frozen.list.body.connector, ...frozen.list.body.devices].map(async (d: any, i: number) => ({ ...d, key_id: fill(170 + i, 16), enc_key: hex(await publicKey('X25519', unhex(fill(174 + i)))) })));
const successor = await signList({ ...frozen.list.body, epoch: frozen.list.body.epoch + 1, previous: await adc.codeHash(frozen.list), connector: rotated[0], devices: [...rotated.slice(1), device].sort((a, b) => a.id < b.id ? -1 : 1) }, 'owner', unhex(seed.owner));
const commit = await adc.signCodeMessage('commit-receipt', { ...commonReceipt, b_confirmation_hash: await adc.codeHash(comparison), approval_hash: await adc.codeHash(approval), plan_id: plan.body.plan_id, plan_binding_hash: await adc.codeHash(plan), device_id: device.id, epoch: plan.body.next_epoch, list_hash: await adc.codeHash(successor), state: 'committed' }, unhex(seed.connector));
const ticketRequestBody = { ...base, origin: binding.origin, ticket_id: ticket.ticket_id, ticket_hash, request_id: fill(130, 16), device, issued: qr.issued, expires: qr.expires };
const ticketProof = await adc.ticketRequestProof(ticket.ticket_key, ticketRequestBody);
const ticketRequest = await adc.signCodeMessage('ticket-redeem-signature', ticketRequestBody, unhex(seed.device), ticketProof);
const ticketResultBody = { request_id: ticketRequestBody.request_id, ticket_hash, device, offer };
const ticketResultMac = await adc.ticketResultMac(ticket.ticket_key, ticketResultBody);
const routeHeader = { ...base, origin: binding.origin, ticket_id: ticket.ticket_id, request_id: ticketRequestBody.request_id };
const evidenceRequest = await adc.signCodeMessage('survivor-evidence-request', { ...base, binding: qr.binding, pair_id: qr.pair_id, offer_hash: transcript.offer_hash, plan_id: plan.body.plan_id, plan_binding_hash: await adc.codeHash(plan), predecessor_epoch: plan.body.predecessor_epoch, predecessor_hash: plan.body.predecessor_hash, device_id: frozen.list.body.devices[0].id, request_id: fill(131, 16), recipient: 'predecessor' }, unhex(seed.survivor));
const signatures: any[] = [];
async function add(kind: SignatureKind, message: SignedCodeMessage, signer: keyof typeof seed, proof?: string) {
  signatures.push({ signer, id: `${kind}_${signatures.length}`, kind, message, public_key: hex(await publicKey('Ed25519', unhex(seed[signer]))), payload: hex(adc.codeSignaturePayload(kind, message.body, proof)), canonical: hex(C(message.body)), hash: await adc.codeHash(message), ...(proof ? { proof } : {}) });
}
await add('offer-request', await adc.signCodeMessage('offer-request', { ...base, ...binding, binding: qr.binding, requester: offerBase.requester, clientActionId: offerBase.offer_action_id, epoch: invitation.body.epoch, list_hash: invitation.body.list_hash, owner_key: invitation.body.owner_key, admin: false }, unhex(seed.owner)), 'owner');
await add('offer', offer, 'connector');
await add('ticket-redeem-signature', ticketRequest, 'device', ticketProof);
await add('pair-transcript', await adc.signCodeMessage('pair-transcript', transcript, unhex(seed.device)), 'device');
await add('pair-transcript', await adc.signCodeMessage('pair-transcript', transcript, unhex(seed.connector)), 'connector');
await add('ready', await adc.signCodeMessage('ready', { ...base, pair_id: qr.pair_id, offer_hash: transcript.offer_hash, transcript_hash: values.transcript_hash, device_id: device.id, displayed: true }, unhex(seed.device)), 'device');
await add('joiner-comparison', comparison, 'device');
await add('approve', approval, 'owner');
await add('plan-binding', plan, 'connector');
await add('commit-receipt', commit, 'connector');
await add('join-status', await adc.signCodeMessage('join-status', { ...base, binding: qr.binding, pair_id: qr.pair_id, offer_hash: transcript.offer_hash, transcript_hash: values.transcript_hash, device_id: device.id, request_id: fill(132, 16) }, unhex(seed.device)), 'device');
await add('survivor-evidence-request', evidenceRequest, 'survivor');
await add('survivor-evidence-result', await adc.signCodeMessage('survivor-evidence-result', { ...base, request: evidenceRequest.body, result: 'noncommitted', plan_binding: plan, list: null, receipt: null, terminal }, unhex(seed.connector)), 'connector');
await add('survivor-evidence-result', await adc.signCodeMessage('survivor-evidence-result', { ...base, request: evidenceRequest.body, result: 'committed', plan_binding: plan, list: successor, receipt: commit, terminal: null }, unhex(seed.connector)), 'connector');
for (const result of ['pending', 'unavailable']) await add('survivor-evidence-result', await adc.signCodeMessage('survivor-evidence-result', { ...base, request: evidenceRequest.body, result, plan_binding: null, list: null, receipt: null, terminal: null }, unhex(seed.connector)), 'connector');
await add('abort', await adc.signCodeMessage('abort', { ...base, pair_id: qr.pair_id, offer_hash: transcript.offer_hash, transcript_hash: values.transcript_hash, reason: 'sas_mismatch' }, unhex(seed.device)), 'device');
await add('terminal-receipt', terminal, 'connector');
const record = await adc.sealCodeRecord(code, ticket, unhex(fill(133, 12)));
const codes = [];
for (const byte of [0, 31, 255]) {
  const entropy = fill(byte, 15), canonical = await adc.codeFromEntropy(unhex(entropy));
  codes.push({ entropy, ...await adc.parseCode(canonical) });
}
const records = [];
for (let i = 0; i < 4; i++) {
  const candidate = { ...ticket, record_salt: fill(150 + i, 16), record_id: fill(154 + i, 16), ticket_id: fill(158 + i, 16), ticket_key: fill(162 + i) };
  const context = { origin: candidate.origin, locator: candidate.locator, revision: 6, record_salt: candidate.record_salt };
  const sealed = await adc.sealCodeRecord(code, candidate, unhex(fill(166 + i, 12)));
  records.push({ id: `independent_record_${i}`, ticket: candidate, context, key: hex(await adc.deriveCodeKey(code, context)), record: sealed });
}

const kdfContext = { origin: binding.origin, locator: binding.locator, revision: 6, record_salt: binding.record_salt };
const key = await adc.deriveCodeKey(code, kdfContext);
const hpke: any[] = [];
for (const direction of ['request', 'result'] as const) {
  const c = adc.ticketHpkeContext(direction, ticket_hash, routeHeader);
  const plaintext = direction === 'request' ? { ...ticketRequest, proof: ticketProof } : { body: ticketResultBody, mac: ticketResultMac };
  const recipientSeed = direction === 'request' ? fill(121) : fill(116);
  const p = padded(plaintext, direction === 'request' ? 4096 : 32768);
  const encrypted = await hpkeSeal(await publicKey('X25519', unhex(recipientSeed)), c.info, c.aad, p, unhex(fill(direction === 'request' ? 134 : 135)));
  hpke.push({ id: `ticket_${direction}`, direction, recipient_seed: recipientSeed, header: routeHeader, ticket_hash, info: hex(c.info), aad: hex(c.aad), plaintext, bucket: p.length, enc: hex(encrypted.enc), ciphertext: hex(encrypted.ct) });
}
const survivorContext = await adc.survivorHpkeContext(evidenceRequest);
const evidencePlaintext = signatures.find(s => s.kind === 'survivor-evidence-result').message;
const evidenceEncrypted = await hpkeSeal(await publicKey('X25519', unhex(frozen.keys.devices[0].enc_seed)), survivorContext.info, survivorContext.aad, padded(evidencePlaintext, 65536), unhex(fill(136)));
hpke.push({ id: 'survivor_evidence', request: evidenceRequest, recipient_seed: frozen.keys.devices[0].enc_seed, info: hex(survivorContext.info), aad: hex(survivorContext.aad), plaintext: evidencePlaintext, bucket: 65536, enc: hex(evidenceEncrypted.enc), ciphertext: hex(evidenceEncrypted.ct) });
const negative: any[] = [];
const changedRecord = (id: string, mutate: (r: any) => void, codeExpected?: string) => { const r = structuredClone(record); mutate(r); negative.push({ id, operation: 'record', record: r, ...(codeExpected ? { error: codeExpected } : {}) }); };
negative.push({ id: 'bad_checksum', operation: 'parse', input: code.slice(0, 15) + (code[15] === 'A' ? 'B' : 'A'), error: 'bad_checksum' });
for (const input of ['A'.repeat(12), code + '\n', code.replace(code[0], 'Ｏ'), code.replace(code[0], '0'), code.replace(code[0], 'I'), code.replace(code[0], '1'), code.replace(code[0], '\t')]) negative.push({ id: `invalid_input_${negative.length}`, operation: 'parse', input, error: 'invalid_code' });
changedRecord('noncanonical_hex', r => r.header.record_salt += '\n', 'invalid_shape');
changedRecord('wrong_locator', r => r.header.locator = 'AA', 'scope_mismatch');
changedRecord('wrong_salt', r => r.header.record_salt = fill(137, 16));
changedRecord('wrong_aad', r => r.header.record_id = fill(138, 16));
changedRecord('tampered_record', r => r.ciphertext = (r.ciphertext[0] === '0' ? '1' : '0') + r.ciphertext.slice(1));
changedRecord('wrong_nonce', r => r.nonce = fill(139, 12));
changedRecord('wrong_revision', r => r.header.revision = 5, 'unsupported_version');
changedRecord('unknown_algorithm', r => r.header.algorithm = 'AES-GCM', 'invalid_shape');
changedRecord('wrong_origin', r => r.header.origin = 'https://elsewhere.example', 'scope_mismatch');
negative.push({ id: 'expired', operation: 'record', now: qr.expires, error: 'pair_expired' });
negative.push({ id: 'future_issuance', operation: 'record', now: qr.issued - 60001, error: 'clock_skew' });
const nonzero = padded(ticket, 16384); nonzero[nonzero.length - 1] = 1;
negative.push({ id: 'nonzero_padding', operation: 'record', record: { ...record, ciphertext: hex(await aesSeal(key, unhex(record.nonce), C(record.header), nonzero)) }, error: 'invalid_shape' });
const mismatched = { ...ticket, ticket_id: fill(140, 16), record_id: fill(141, 16) };
negative.push({ id: 'ticket_header_mismatch', operation: 'record', record: { ...record, ciphertext: hex(await aesSeal(key, unhex(record.nonce), C(record.header), padded(mismatched, 16384))) }, error: 'scope_mismatch' });
const noncanonical = padded(ticket, 16384);
const spaced = new TextEncoder().encode(JSON.stringify(ticket));
// The canonical parser must reject authenticated JSON with different key order.
noncanonical.fill(0); noncanonical.set(Uint8Array.of(spaced.length >>> 24, spaced.length >>> 16, spaced.length >>> 8, spaced.length)); noncanonical.set(spaced, 4);
negative.push({ id: 'noncanonical_plaintext', operation: 'record', record: { ...record, ciphertext: hex(await aesSeal(key, unhex(record.nonce), C(record.header), noncanonical)) }, error: 'invalid_encoding' });
negative.push({ id: 'commitment_mismatch' , operation: 'commitment', nonce: fill(142), error: 'commitment_mismatch' });
const wrongComparison = structuredClone(comparison); wrongComparison.body.transcript_hash = fill(143);
wrongComparison.signature = hex(await sign(unhex(seed.device), adc.codeSignaturePayload('joiner-comparison', wrongComparison.body)));
negative.push({ id: 'b_confirmation_other_transcript', operation: 'comparison', message: wrongComparison, error: 'scope_mismatch' });
const wrongApproval = structuredClone(approval); wrongApproval.body.transcript_hash = fill(144);
wrongApproval.signature = hex(await sign(unhex(seed.owner), adc.codeSignaturePayload('approve', wrongApproval.body)));
negative.push({ id: 'a_approval_other_transcript', operation: 'approval', message: wrongApproval, error: 'scope_mismatch' });
const wrongConfirmationHash = structuredClone(approval); wrongConfirmationHash.body.b_confirmation_hash = fill(146);
wrongConfirmationHash.signature = hex(await sign(unhex(seed.owner), adc.codeSignaturePayload('approve', wrongConfirmationHash.body)));
negative.push({ id: 'approval_other_b_confirmation', operation: 'approval', message: wrongConfirmationHash, error: 'scope_mismatch' });
const wrongSignature = structuredClone(comparison); wrongSignature.signature = '00'.repeat(64);
negative.push({ id: 'b_confirmation_invalid_signature', operation: 'comparison', message: wrongSignature, error: 'invalid_signature' });
const wrongRole = structuredClone(comparison); wrongRole.body.device.admin = true;
negative.push({ id: 'b_confirmation_wrong_role', operation: 'comparison', message: wrongRole, error: 'invalid_shape' });
const wrongBinding = structuredClone(comparison); wrongBinding.body.binding += '\n';
negative.push({ id: 'b_confirmation_noncanonical_binding', operation: 'comparison', message: wrongBinding, error: 'invalid_shape' });
const wrongRevision = structuredClone(approval); wrongRevision.body.revision = 5;
negative.push({ id: 'approval_wrong_revision', operation: 'approval', message: wrongRevision, error: 'unsupported_version' });
const replayPlan = await adc.signCodeMessage('plan-binding', { ...plan.body, plan_id: fill(180, 16), pair_id: fill(181, 16), offer_hash: fill(182), invitation_hash: fill(183), transcript_hash: fill(184) }, unhex(seed.connector));
const replay = await adc.signCodeMessage('terminal-receipt', { ...terminal.body, pair_id: replayPlan.body.pair_id, offer_hash: replayPlan.body.offer_hash, invitation_hash: replayPlan.body.invitation_hash, transcript_hash: replayPlan.body.transcript_hash, plans: [{ plan_id: replayPlan.body.plan_id, plan_binding_hash: await adc.codeHash(replayPlan) }] }, unhex(seed.connector));
await adc.verifyTerminalReceipt(replay, replayPlan, qr.connector_sign);
negative.push({ id: 'replayed_terminal_record', operation: 'terminal', message: replay, source_plan: replayPlan, error: 'scope_mismatch' });
const vectors = { version: 'trusted_add_code_v1', revision: 6, now, seeds: seed,
  codes, records, code: { entropy: hex(entropy), ...parsed, normalized_input: parsed.display.toLowerCase().replaceAll('-', ' - ') }, ticket, record,
  kdf: { context: kdfContext, canonical: hex(C(kdfContext)), salt: hex(await sha(cat(adc.E('code-salt'), C(kdfContext)))), key: hex(key), aad: hex(C(record.header)) },
  predecessor: frozen.list, successor, offer_base: offerBase, offer, connector_nonce, device_nonce, device, transcript, values, comparison, approval, plan, terminal,
  ticket_proof: ticketProof, ticket_result_body: ticketResultBody, ticket_result_mac: ticketResultMac, signatures, hpke, negative };
await Bun.write(new URL('../../vectors/trusted-add-code-v1.json', import.meta.url), JSON.stringify(vectors, null, 2) + '\n');
console.log('Generated trusted-add-code-v1.json (deterministic revision 6 vectors).');
