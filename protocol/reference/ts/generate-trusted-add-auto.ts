// SPDX-License-Identifier: MIT
// Public deterministic fixture material only; never use fixed values live.
import { C, cat, hex, unhex, sha, publicKey, hpkeSeal } from './crypto';
import { padded, signList } from './protocol';
import { trustedInvitation } from './trusted-add';
import * as r6 from './trusted-add-code';
import * as r7 from './trusted-add-auto';
import type { Kind, Body } from './trusted-add-auto';

export async function buildAutoVectors() {
  const f = await Bun.file(new URL('../../vectors/e2e-v1.json', import.meta.url)).json();
  const legacy = await Bun.file(new URL('../../vectors/trusted-add-code-v1.json', import.meta.url)).json();
  const fill = (v: number, n = 32) => hex(new Uint8Array(n).fill(v));
  const seeds = { owner: f.keys.owner_seed, connector: f.keys.connector_sign_seed, device: fill(201), survivor: f.keys.devices[0].sign_seed };
  const pk = async (kind: 'Ed25519' | 'X25519', seed: string) => hex(await publicKey(kind, unhex(seed)));
  const predecessor = f.list;
  const originalQr = legacy.offer.body.invitation.body.qr;
  const qr = { ...originalQr, pair_id: fill(218, 16), secret: fill(219), expires: originalQr.issued + 120000 };
  const now = qr.issued + 1000;
  const device = { id: fill(204, 16), key_id: fill(205, 16), sign_key: await pk('Ed25519', seeds.device), enc_key: await pk('X25519', fill(202)), admin: false };
  const p = { ...r7.MODE, group_id: fill(206, 16) };
  const code = legacy.code.canonical, parsed = await r6.parseCode(code);
  const rb = { origin: 'https://mailbox.example', locator: parsed.locator, record_id: fill(207, 16), record_salt: fill(208, 16) };
  const window = { issued: qr.issued, expires: qr.expires };
  const r6Record = { ...rb, record_id: fill(180, 16), record_salt: fill(181, 16) };
  const requestBody = { ...p, ...rb, ...window, binding: qr.binding, requester: predecessor.body.devices[0].id, action_id: fill(211, 16), predecessor_epoch: predecessor.body.epoch, predecessor_hash: await r7.hash(predecessor), owner_key: predecessor.body.owner_key, admin: false, r6_record: r6Record, r6_action_id: fill(212, 16) };
  const signatures: any[] = [];
  async function signed(kind: Kind, body: Body, signer: keyof typeof seeds, proof?: string) {
    const message = await r7.signMessage(kind, body, unhex(seeds[signer]), proof);
    signatures.push({ id: `${kind}_${signatures.length}`, kind, signer, public_key: await pk('Ed25519', seeds[signer]), message, canonical: hex(C(body)), payload: hex(r7.signaturePayload(kind, body, proof)), hash: await r7.hash(message), ...(proof ? { proof } : {}) });
    return message;
  }
  const request = await signed('offer-request', requestBody, 'owner');
  const invitation = await trustedInvitation(qr, predecessor, false, { device: predecessor.body.connector, signing: unhex(seeds.connector) });
  const ticket = { ...p, ...rb, ...window, ticket_id: fill(209, 16), ticket_key: fill(210), bootstrap_enc: await pk('X25519', fill(203)) };
  const offerBase = { ...p, ...rb, ...window, requester: requestBody.requester, offer_action_id: requestBody.action_id, request_hash: await r7.hash(request), ticket_hash: await r7.hash(ticket), invitation };
  const connector_nonce = fill(213), device_nonce = fill(214);
  const commitment = await r7.commitment(offerBase, connector_nonce);
  const offer = await signed('offer', { ...offerBase, commitment }, 'connector');
  // Build a grouped sibling with unchanged r6 constructors, not new r6 schemas.
  const r6Qr = { ...qr, pair_id: fill(185, 16), secret: fill(186) };
  const r6Invitation = await trustedInvitation(r6Qr, predecessor, false, { device: predecessor.body.connector, signing: unhex(seeds.connector) });
  const r6Base = { extension: 'trusted_add_code_v1' as const, revision: 6 as const };
  const r6Request = await r6.signCodeMessage('offer-request', { ...r6Base, ...r6Record, binding: qr.binding, requester: requestBody.requester, clientActionId: requestBody.r6_action_id, epoch: predecessor.body.epoch, list_hash: requestBody.predecessor_hash, owner_key: requestBody.owner_key, admin: false }, unhex(seeds.owner));
  const creation = { ...p, request, r6_request: r6Request };
  const r6Ticket = { ...r6Base, ...r6Record, ...window, ticket_id: fill(182, 16), ticket_key: fill(183), bootstrap_enc: await pk('X25519', fill(184)) };
  const r6OfferBase = { ...r6Base, ...r6Record, requester: requestBody.requester, offer_action_id: requestBody.r6_action_id, ticket_hash: await r6.codeHash(r6Ticket), invitation: r6Invitation };
  const r6Offer = await r6.signCodeMessage('offer', { ...r6OfferBase, sas_commitment: await r6.createCommitment(r6OfferBase, fill(187)) }, unhex(seeds.connector));
  const r6Sealed = await r6.sealCodeRecord(code, r6Ticket, unhex(fill(188, 12)));
  const ready = await signed('group-ready', { ...p, ...window, binding: qr.binding, request_hash: await r7.hash(request), r6_offer_hash: await r7.hash(r6Offer), r7_offer_hash: await r7.hash(offer), published: true }, 'connector');
  const transcript = await r7.transcript(offer, device, device_nonce, connector_nonce);
  const values = await r7.pairValues(transcript, qr.secret);
  const deviceTranscript = await signed('pair-transcript', transcript, 'device');
  const connectorTranscript = await signed('pair-transcript', transcript, 'connector');
  const proof = { transcript, device_proof: values.device_proof, connector_proof: values.connector_proof, device_signature: deviceTranscript.signature, connector_signature: connectorTranscript.signature };
  const challenge = { transcript, connector_proof: values.connector_proof, connector_signature: connectorTranscript.signature };
  const hello = { ...p, pair_id: qr.pair_id, offer_hash: await r7.hash(offer), device, device_nonce };
  const dctx = { ...p, binding: qr.binding, pair_id: qr.pair_id, transcript_hash: values.transcript_hash, device };
  const label = await signed('device-label', { ...dctx, name: 'Test phone', platform: 'android' }, 'device');
  const ctx = await r7.acceptanceContext(offer, transcript, label);
  const acceptance = await signed('auto-accept', ctx, 'device');
  const approval = await signed('auto-approve', { ...ctx, acceptance_hash: await r7.hash(acceptance) }, 'owner');
  const start = await signed('plan-start', { ...approval.body, approval_hash: await r7.hash(approval), plan_id: fill(215, 16), next_epoch: predecessor.body.epoch + 1 }, 'connector');
  const rotated = await Promise.all([predecessor.body.connector, ...predecessor.body.devices].map(async (d: any, i: number) => ({ ...d, key_id: fill(150 + i, 16), enc_key: await pk('X25519', fill(160 + i)) })));
  const successor = await signList({ ...predecessor.body, epoch: start.body.next_epoch, previous: await r7.hash(predecessor), connector: rotated[0], devices: [...rotated.slice(1), device].sort((a, b) => a.id < b.id ? -1 : 1) }, 'owner', unhex(seeds.owner));
  const plan = await signed('plan-binding', { ...start.body, plan_start_hash: await r7.hash(start), list_hash: await r7.hash(successor) }, 'connector');
  const receipt = await signed('commit-receipt', { ...approval.body, approval_hash: await r7.hash(approval), plan_id: start.body.plan_id, plan_binding_hash: await r7.hash(plan), epoch: start.body.next_epoch, list_hash: await r7.hash(successor), state: 'committed' }, 'connector');
  const metadata = await signed('device-metadata', { ...label.body, added_by: requestBody.requester, added_at: now + 1000, label_hash: await r7.hash(label), epoch: receipt.body.epoch, list_hash: receipt.body.list_hash }, 'connector');
  const event = await signed('device_added', { ...dctx, epoch: receipt.body.epoch, list_hash: receipt.body.list_hash, added_at: metadata.body.added_at, receipt_hash: await r7.hash(receipt), metadata_hash: await r7.hash(metadata) }, 'connector');
  const ticketRequestBody = { ...p, ...window, origin: rb.origin, ticket_id: ticket.ticket_id, ticket_hash: await r7.hash(ticket), request_id: fill(216, 16), device };
  const ticket_proof = await r7.ticketProof(ticket.ticket_key, ticketRequestBody);
  const ticketRequest = await signed('ticket-request', ticketRequestBody, 'device', ticket_proof);
  const ticketResultBody = { ...p, request_id: ticketRequestBody.request_id, ticket_hash: await r7.hash(ticket), device, offer, offer_request: request };
  const ticketResult = { body: ticketResultBody, mac: await r7.ticketResultMac(ticket.ticket_key, ticketResultBody) };
  const hpkeHeader = { ...p, origin: rb.origin, ticket_id: ticket.ticket_id, request_id: ticketRequestBody.request_id };
  const cancel = await signed('cancel', { ...p, binding: qr.binding, pair_id: qr.pair_id, transcript_hash: values.transcript_hash, requester: device.id, request_id: fill(217, 16), reason: 'user_cancelled' }, 'device');
  await signed('cancel', { ...cancel.body, pair_id: null, transcript_hash: null, requester: requestBody.requester }, 'survivor');
  const terminalBase = { ...p, binding: qr.binding, selected_revision: 7, pair_id: qr.pair_id, offer_hash: await r7.hash(offer), transcript_hash: values.transcript_hash, predecessor_epoch: predecessor.body.epoch, predecessor_hash: await r7.hash(predecessor), plans: [{ plan_id: start.body.plan_id, plan_start_hash: await r7.hash(start) }] };
  const terminal = await signed('terminal-receipt', { ...terminalBase, state: 'cancelled', reason: 'user_cancelled' }, 'connector');
  for (const [state, reason] of [['expired', 'pair_expired'], ['stale', 'stale_epoch'], ['failed', 'invalid_proof']]) await signed('terminal-receipt', { ...terminalBase, state, reason }, 'connector');
  await signed('terminal-receipt', { ...terminalBase, selected_revision: null, pair_id: null, offer_hash: null, transcript_hash: null, plans: [], state: 'cancelled', reason: 'user_cancelled' }, 'connector');
  const evidenceBody = { ...p, binding: qr.binding, pair_id: qr.pair_id, transcript_hash: values.transcript_hash, device_id: device.id, request_id: fill(220, 16), recipient: 'reserved', plan_id: start.body.plan_id, plan_start_hash: await r7.hash(start), predecessor_epoch: predecessor.body.epoch, predecessor_hash: await r7.hash(predecessor) };
  const evidenceRequest = await signed('evidence-request', evidenceBody, 'device');
  for (const recipient of ['predecessor', 'proposal']) await signed('evidence-request', { ...evidenceBody, recipient, device_id: predecessor.body.devices[0].id }, 'survivor');
  const nil = { acceptance: null, approval: null, start: null, plan: null, list: null, receipt: null, terminal: null, label: null, metadata: null, event: null };
  const evidenceResult = await signed('evidence-result', { ...p, request: evidenceBody, state: 'committed', missing_survivors: 0, acceptance, approval, start, plan, list: successor, receipt, terminal: null, label, metadata, event }, 'connector');
  for (const state of ['pending', 'unavailable', 'noncommitted']) await signed('evidence-result', { ...p, request: evidenceBody, state, missing_survivors: 0, ...nil, ...(state === 'noncommitted' ? { start, terminal } : {}) }, 'connector');
  const record = await r7.sealRecord(code, ticket, unhex(fill(221, 12)));
  const kdfContext = r7.kdfContext(record.header);
  const hpke: any[] = [];
  for (const direction of ['request', 'result'] as const) {
    const c = r7.ticketHpkeContext(direction, await r7.hash(ticket), hpkeHeader);
    const plaintext = direction === 'request' ? { ...ticketRequest, proof: ticket_proof } : ticketResult;
    const bucket = direction === 'request' ? 4096 : 32768;
    const recipient_seed = direction === 'request' ? fill(203) : fill(202);
    const ephemeral = fill(direction === 'request' ? 222 : 223);
    const sealed = await hpkeSeal(unhex(await pk('X25519', recipient_seed)), c.info, c.aad, padded(plaintext, bucket), unhex(ephemeral));
    hpke.push({ id: `ticket_${direction}`, direction, ticket_hash: await r7.hash(ticket), header: hpkeHeader, info: hex(c.info), aad: hex(c.aad), recipient_seed, ephemeral, bucket, plaintext, packet: { header: hpkeHeader, enc: hex(sealed.enc), ciphertext: hex(sealed.ct) } });
  }
  const ec = await r7.evidenceHpkeContext(evidenceRequest);
  const evidenceLength = C(evidenceResult).length + 4;
  let evidenceBucket = 1024;
  while (evidenceBucket < evidenceLength) evidenceBucket *= 2;
  if (evidenceBucket > 131072) throw Error('limit_exceeded');
  const es = await hpkeSeal(unhex(device.enc_key), ec.info, ec.aad, padded(evidenceResult, evidenceBucket), unhex(fill(224)));
  hpke.push({ id: 'evidence', request: evidenceRequest, info: hex(ec.info), aad: hex(ec.aad), recipient_seed: fill(202), ephemeral: fill(224), bucket: evidenceBucket, plaintext: evidenceResult, enc: hex(es.enc), ciphertext: hex(es.ct) });
  const objects = [
    { kind: 'group-create', body: creation },
    { kind: 'ticket', body: ticket }, { kind: 'record-header', body: record.header },
    { kind: 'ticket-result', body: ticketResultBody }, { kind: 'hpke-header', body: hpkeHeader },
    { kind: 'hello', body: hello }, { kind: 'pair-transcript', body: transcript },
  ].map(o => ({ ...o, canonical: hex(C(o.body)), hash: '' }));
  for (const o of objects) o.hash = await r7.hash(o.body);
  const inputs = {
    commitment: hex(cat(r7.A7('commitment'), C({ offer: offerBase, connector_nonce }))),
    transcript_hash: hex(C(transcript)),
    device_proof: hex(cat(r7.A7('pair-device'), unhex(values.transcript_hash))),
    connector_proof: hex(cat(r7.A7('pair-connector'), unhex(values.transcript_hash))),
    ticket_proof: hex(cat(r7.A7('ticket-redeem'), C(ticketRequestBody))),
    ticket_result_mac: hex(cat(r7.A7('ticket-result-mac'), C(ticketResultBody))),
    code_salt: hex(cat(r7.A7('code-salt'), C(kdfContext))),
    code_extract_ikm: hex(new TextEncoder().encode(parsed.secret)),
    code_expand_info: hex(r7.A7('code-key')),
  };
  const raw_objects = [
    { id: 'relay-subscribe', value: r7.RELAY_SUBSCRIBE }, { id: 'relay-ready', value: r7.RELAY_READY },
    { id: 'record', value: record }, { id: 'kdf-context', value: kdfContext },
    { id: 'challenge', value: challenge }, { id: 'pair-proof', value: proof },
    { id: 'ticket-request-plaintext', value: { ...ticketRequest, proof: ticket_proof } },
    { id: 'ticket-result-plaintext', value: ticketResult },
    ...hpke.filter(h => h.packet).map(h => ({ id: `${h.id}-packet`, value: h.packet })),
  ];
  const encoded_objects = await Promise.all(raw_objects.map(async o => ({ ...o, canonical: hex(C(o.value)), hash: await r7.hash(o.value) })));
  return { version: 'trusted_add_auto_v1_r7', revision: 7, now, seeds, code, requester: requestBody.requester,
    ticket, record, creation, request, offer_base: offerBase, commitment, offer, ready, predecessor, successor,
    sibling: { request: r6Request, ticket: r6Ticket, offer: r6Offer, record: r6Sealed },
    kdf: { context: kdfContext, canonical: hex(C(kdfContext)), salt: hex(await sha(cat(r7.A7('code-salt'), C(kdfContext)))), key: hex(await r7.deriveCodeKey(code, kdfContext)), aad: hex(C(record.header)) },
    connector_nonce, device_nonce, device, hello, transcript, values, challenge, proof, label, acceptance, approval,
    start, plan, receipt, metadata, event, cancel, terminal, ticket_request: ticketRequest, ticket_proof,
    ticket_result: ticketResult, evidence_request: evidenceRequest, evidence_result: evidenceResult, signatures, objects, encoded_objects, inputs, hpke };
}

if (import.meta.main) {
  await Bun.write(new URL('../../vectors/trusted-add-auto-v1-r7.json', import.meta.url), JSON.stringify(await buildAutoVectors(), null, 2) + '\n');
  console.log('Generated trusted-add-auto-v1-r7.json (deterministic public r7 vectors).');
}
