// SPDX-License-Identifier: MIT
// Public frozen fixtures only. Does not regenerate or modify r6/r7 crypto bytes.
import { C, cat, hex, unhex, sha, sign, publicKey, hpkeSeal, aesSeal } from './crypto';
import { buildEnvelope, openEnvelope, domain, padded, signList, type DeviceList } from './protocol';
import { trustedInvitation } from './trusted-add';
import * as r7 from './trusted-add-auto';
import * as adapter from './trusted-add-auto-adapter';
import { buildGroupedR6Lifecycle } from './grouped-r6-adapter-vectors';
import { buildLoserVectors } from './trusted-add-auto-loser-vectors';
import { buildPacketTerminalVectors } from './trusted-add-auto-round11-vectors';
import { buildTerminalVectors } from './trusted-add-auto-terminal-vectors';

export async function buildAdapterVectors() {
  const v = await Bun.file(new URL('../../vectors/trusted-add-auto-v1-r7.json', import.meta.url)).json();
  const old = await Bun.file(new URL('../../vectors/trusted-add-code-v1.json', import.meta.url)).json();
  const p = { ...r7.MODE, group_id: v.ticket.group_id }, b = v.request.body;
  const id = (n: number) => n.toString(16).padStart(2, '0').repeat(16);
  const ticketRequest = v.hpke.find((h: any) => h.id === 'ticket_request').packet;
  const ticketResult = v.hpke.find((h: any) => h.id === 'ticket_result').packet;
  const evidence = v.hpke.find((h: any) => h.id === 'evidence');
  const route = { ...p, binding: b.binding, issued: b.issued, expires: b.expires, request_hash: await r7.hash(v.request),
    requester: v.predecessor.body.devices.find((d: any) => d.id === b.requester),
    predecessor_epoch: b.predecessor_epoch, predecessor_hash: b.predecessor_hash, survivors: v.predecessor.body.devices,
    r6: { revision: 6, ticket_id: v.sibling.ticket.ticket_id, pair_id: v.sibling.offer.body.invitation.body.qr.pair_id, header: v.sibling.record.header },
    r7: { revision: 7, ticket_id: v.ticket.ticket_id, pair_id: v.offer.body.invitation.body.qr.pair_id, header: v.record.header } };
  const route_hash = await r7.hash(route), packet_hash = await r7.hash(ticketRequest);
  const context = { ...p, binding: b.binding, selected_revision: 7, pair_id: v.transcript.pair_id,
    offer_hash: await r7.hash(v.offer), packet_hash, joiner: v.device, transcript_hash: v.values.transcript_hash };
  const plan = { ...p, binding: b.binding, plan_id: v.start.body.plan_id, plan_start_hash: await r7.hash(v.start),
    pair_id: context.pair_id, offer_hash: context.offer_hash, transcript_hash: context.transcript_hash,
    predecessor_epoch: b.predecessor_epoch, predecessor_hash: b.predecessor_hash,
    survivors: route.survivors.map((d: any) => ({ device: d, proposal_key: v.successor.body.devices.find((n: any) => n.id === d.id).enc_key })) };
  const group = { group_id: p.group_id }, rh = { ...group, route_hash };
  const hashes = { r6_record_hash: await r7.hash(v.sibling.record), r7_record_hash: await r7.hash(v.record) };
  const response = { type: 'add_auto_evidence_result', request_id: v.evidence_request.body.request_id, enc: evidence.enc, ciphertext: evidence.ciphertext };
  const frames: any[] = [];
  const add = (type: string, fields: any = {}) => { const frame = { type, ...fields }; adapter.checkFrame(frame); frames.push(frame); return frame; };
  add('add_auto_subscribe', Object.fromEntries(Object.entries(r7.RELAY_SUBSCRIBE).filter(([k]) => k !== 'type')));
  add('add_auto_ready', Object.fromEntries(Object.entries(r7.RELAY_READY).filter(([k]) => k !== 'type')));
  add('add_auto_recovery_subscribe', Object.fromEntries(Object.entries(adapter.RECOVERY_SUBSCRIBE).filter(([k]) => k !== 'type')));
  add('add_auto_recovery_ready', Object.fromEntries(Object.entries(adapter.RECOVERY_READY).filter(([k]) => k !== 'type')));
  const register = add('add_auto_group_register', { route });
  const registered = add('add_auto_group_registered', rh);
  add('add_auto_group_put', { ...rh, r6_record: v.sibling.record, r7_record: v.record });
  add('add_auto_group_stored', { ...rh, ...hashes });
  add('add_auto_group_inspect', rh);
  add('add_auto_group_state', { ...rh, state: 'published', ...hashes });
  add('add_auto_group_state', { ...rh, state: 'registered', r6_record_hash: null, r7_record_hash: null });
  add('add_auto_group_close', { ...rh, completed: true });
  add('add_auto_group_closed', rh);
  add('add_auto_context_register', { context });
  add('add_auto_context_registered', { ...group, context_hash: await r7.hash(context) });
  add('add_auto_plan_register', { route: plan });
  add('add_auto_plan_registered', { ...group, plan_id: plan.plan_id, route_hash: await r7.hash(plan) });
  add('add_auto_ticket_wait', { packet: ticketRequest, wait_ms: 25000 });
  add('add_auto_ticket_poll', { ...group, after: 0, limit: 8 });
  const legacy = old.hpke.find((h: any) => h.id === 'ticket_request');
  const legacyPacket = { header: legacy.header, enc: legacy.enc, ciphertext: legacy.ciphertext };
  add('add_auto_ticket_packets', { ...group, after: 0, next: 2, more: false,
    packets: [{ admission: 1, revision: 7, packet_hash, packet: ticketRequest },
    { admission: 2, revision: 6, packet_hash: await r7.hash(legacyPacket), packet: legacyPacket }] });
  add('add_auto_ticket_poll', { ...group, after: 2, limit: 8 });
  add('add_auto_ticket_packets', { ...group, after: 2, next: 2, more: false, packets: [] });
  add('add_auto_ticket_result', { ...group, packet_hash, packet: ticketResult });
  add('add_auto_ticket_result_stored', { ...group, packet_hash, request_id: ticketResult.header.request_id });
  const loser_refusal = await buildLoserVectors(route, v);
  add('add_auto_ticket_fence', rh);
  const { type: fenceType, ...fenceFields } = loser_refusal.fence.value;
  add(fenceType, fenceFields);
  const { type: refusalType, ...refusalFields } = loser_refusal.store.value;
  add(refusalType, refusalFields);
  add('add_auto_ticket_refusal_stored', { ...group, packet_hash: refusalFields.packet_hash, request_id: refusalFields.packet.header.request_id });
  for (const type of ['add_auto_work_subscribe', 'add_auto_work_ready', 'add_auto_work_available']) add(type, { request_id: id(10) });
  for (const type of ['add_auto_evidence_fetch', 'add_auto_member_fetch']) add(type, { request: v.evidence_request, wait_ms: 25000 });
  add('add_auto_read_pending', { request_id: response.request_id });
  add('add_auto_evidence_result', { request_id: response.request_id, enc: response.enc, ciphertext: response.ciphertext });
  add('add_auto_read_poll', { channel: 'survivor_evidence', limit: 8 });
  add('add_auto_read_requests', { channel: 'status', requests: [{ endpoint: v.evidence_request.body.device_id, admission: 'historical', request: v.evidence_request }] });
  add('add_auto_read_result', { ...group, request_id: response.request_id, response });
  add('add_auto_read_result_stored', { ...group, request_id: response.request_id });
  // Shape fixture only: signature/tag are deliberately not presented as crypto proof.
  const envelope = { header: { v: 1, mode: 'e2e_v1', binding: b.binding, epoch: 1, sender: v.predecessor.body.connector.id,
    seq: 1, id: id(11), time: v.now, notify_class: 'silent', bucket: 1024, nonce: '00'.repeat(12),
    recipients: [{ id: route.requester.id, key_id: route.requester.key_id }] }, wraps: [{ id: route.requester.id, enc: '00'.repeat(32), ct: '00'.repeat(48) }],
    ciphertext: '00'.repeat(1040), signature: '00'.repeat(64) };
  add('add_auto_notice', { ...group, envelope }); add('add_auto_notice_stored', { ...group, id: envelope.header.id });
  // Legacy frames retain their exact r6 bytes. The new group-scoped wrapper
  // supplies recovery routing without widening the v6 creation handshake.
  const legacyStatus = { pair_id: route.r6.pair_id, offer_hash: await r7.hash(v.sibling.offer), issued: b.issued, expires: b.expires,
    requester: route.requester, joiner: v.device, transcript_hash: null };
  const legacyPlan = { plan_id: old.plan.body.plan_id, pair_id: legacyStatus.pair_id, offer_hash: legacyStatus.offer_hash,
    plan_binding_hash: await r7.hash(old.plan), predecessor_epoch: route.predecessor_epoch, predecessor_hash: route.predecessor_hash,
    survivors: plan.survivors };
  const oldSeal = old.hpke.find((h: any) => h.id === 'ticket_result');
  const oldResult = { header: oldSeal.header, enc: oldSeal.enc, ciphertext: oldSeal.ciphertext };
  const legacyRead = old.hpke.find((h: any) => h.id === 'survivor_evidence');
  const legacyRequest = { type: 'add_terminal_fetch', request: old.signatures.find((s: any) => s.kind === 'survivor-evidence-request').message };
  const legacyResponse = { type: 'add_terminal_result', request_id: legacyRequest.request.body.request_id,
    enc: legacyRead.enc, ciphertext: legacyRead.ciphertext };
  const legacyPairs = [
    [{ type: 'add_code_status_register', route: legacyStatus }, { type: 'add_code_status_registered', pair_id: legacyStatus.pair_id }],
    [{ type: 'add_code_plan_register', route: legacyPlan }, { type: 'add_code_plan_registered', plan_id: legacyPlan.plan_id }],
    [{ type: 'add_code_ticket_result', packet_hash: await r7.hash(legacyPacket), packet: oldResult },
      { type: 'add_code_ticket_result_stored', ticket_id: oldResult.header.ticket_id }],
    [{ type: 'add_code_read_poll', limit: 8 }, { type: 'add_code_read_requests', requests: [
      { kind: 'terminal', endpoint: legacyRequest.request.body.device_id, request: legacyRequest }] }],
    [{ type: 'add_code_read_result', request_id: legacyResponse.request_id, response: legacyResponse },
      { type: 'add_code_read_result_stored', request_id: legacyResponse.request_id }],
    [{ type: 'add_code_notice', pair_id: legacyStatus.pair_id, envelope },
      { type: 'add_code_notice_stored', pair_id: legacyStatus.pair_id, id: envelope.header.id }],
  ].map(([frame, response]) => {
    const request = add('add_auto_legacy_recover', { ...group, frame });
    const reply = add('add_auto_legacy_recovered', { ...group, response });
    adapter.checkLegacyReply(request, reply);
    return { request, reply };
  });
  add('add_auto_legacy_recovered', { ...group, response: { type: 'error', code: 'unavailable' } });
  add('add_auto_rpc', { request_id: id(12), frame: register });
  add('add_auto_rpc_result', { request_id: id(12), response: registered });
  add('add_auto_rpc_result', { request_id: id(13), response: { type: 'error', code: 'quota_exceeded' } });
  const authorization = { ...p, binding: b.binding, offer_request: v.request, offer: v.offer, proof: v.proof, label: v.label, acceptance: v.acceptance };
  const bundle = { request: v.request, r6_request: v.sibling.request, offer: v.offer, ticket: v.ticket,
    r6_offer: v.sibling.offer, r6_ticket: v.sibling.ticket, route_hash };
  const chain_request = { ...p, binding: b.binding, pair_id: context.pair_id, offer_hash: context.offer_hash,
    invitation_hash: await r7.hash(v.offer.body.invitation), request_id: id(240), device: v.device, after_epoch: 0 };
  const chain_result = await adapter.chainPage(v.offer, chain_request, [v.predecessor]);
  const chain_refusal = { ...chain_result, lists: [], more: false, error: 'quota_exceeded' };
  const bodies: Record<string, any> = { offer_bundle: bundle, group_ready: v.ready, hello: v.hello, challenge: v.challenge,
    chain_request, chain_result,
    status_changed: { ...p, binding: b.binding },
    accept: { proof: v.proof, label: v.label, acceptance: v.acceptance }, authorization,
    plan_start: v.start, plan_binding: v.plan, evidence: v.evidence_result, cancel: v.cancel };
  const bootstraps = Object.entries(bodies).map(([operation, body]) => {
    const value = { kind: 'trusted_add_auto_v1', revision: 7, operation, body }; adapter.checkBootstrap(value); return value;
  });
  const apps = Object.entries({ trusted_add_auto_offer: v.creation, trusted_add_auto_offer_result: bundle,
    trusted_add_auto_authorization_get: { ...p, binding: b.binding }, trusted_add_auto_authorization_result: { authorization },
    trusted_add_auto_approve: v.approval, trusted_add_auto_approve_result: { approval_hash: await r7.hash(v.approval) },
    trusted_add_auto_cancel: v.cancel, trusted_add_auto_cancel_result: group,
    trusted_add_auto_device_added: { request: v.request, event: v.event, label: v.label, metadata: v.metadata, receipt: v.receipt } }).map(([operation, body]) => {
    adapter.checkAppBody(operation, body); return { operation, body };
  });
  const eventApp = { kind: 'app_v3', operation: 'trusted_add_auto_device_added', request_id: id(225), scope: null,
    body: apps.find(a => a.operation === 'trusted_add_auto_device_added')!.body, preview: null };
  const eventHeader = { v: 1 as const, mode: 'e2e_v1' as const, binding: b.binding, epoch: v.successor.body.epoch,
    sender: v.successor.body.connector.id, seq: 3, id: id(226), time: v.now + 2000, notify_class: 'silent' as const,
    bucket: Math.max(1024, 2 ** Math.ceil(Math.log2(C(eventApp).length + 4))), nonce: 'e3'.repeat(12),
    recipients: v.successor.body.devices.map((d: any) => ({ id: d.id, key_id: d.key_id })) };
  const accepted = v.successor.body.devices.map((d: any) => ({ endpoint: d.id, sign_key: d.sign_key, list_hash: v.receipt.body.list_hash, capability: r7.MODE.capability }));
  await adapter.checkDeviceAddedApp(eventApp, eventHeader, v.successor, accepted);
  await adapter.verifyDeviceAdded(eventApp.body, v.predecessor, v.successor);
  const eventEnvelope = await buildEnvelope(eventHeader, eventApp, v.successor, unhex(v.seeds.connector),
    { key: unhex('e4'.repeat(32)), ephemeral: v.successor.body.devices.map((_: any, i: number) => unhex((230 + i).toString(16).repeat(32))) });
  const recipients = v.successor.body.devices.map((d: any) => ({ id: d.id,
    seed: d.id === v.device.id ? 'ca'.repeat(32) : (161 + v.predecessor.body.devices.findIndex((o: any) => o.id === d.id)).toString(16).repeat(32) }));
  for (const recipient of recipients) {
    const opened = await openEnvelope(eventEnvelope, recipient.id, unhex(recipient.seed), v.successor);
    if (hex(C(opened)) !== hex(C(eventApp))) throw Error('fixture_event_mismatch');
  }
  const device_added_negatives = [
    { id: 'missing_required_label', path: ['body', 'label'], value: null },
    { id: 'unknown_body_key', path: ['body', 'unknown'], value: true },
    { id: 'legacy_event_revision', path: ['body', 'event', 'body', 'revision'], value: 6 },
    { id: 'unknown_signed_body_key', path: ['body', 'metadata', 'body', 'unknown'], value: true },
    { id: 'non_null_scope', path: ['scope'], value: {} },
    { id: 'plaintext_preview', path: ['preview'], value: 'synthetic_private_sentinel' },
  ];
  const device_added_delivery = { app: eventApp, envelope: eventEnvelope, accepted, recipients,
    canonical: hex(C(eventApp)), hash: await r7.hash(eventApp) };
  const http = Object.entries({ availability: { enabled: true }, fetch: { locator: b.locator }, records: { records: [v.record] },
    ticket: ticketRequest, ticket_wait: { packet: ticketRequest, wait_ms: 25000 }, ticket_pending: { pending: true },
    ticket_result: { packet: ticketResult }, error: { error: 'unavailable' } }).map(([kind, body]) => {
    adapter.checkHttpBody(kind as any, body); return { kind, body };
  });
  const makeReq = async (changes: any, seed: string) => r7.signMessage('evidence-request', { ...v.evidence_request.body, ...changes }, unhex(seed));
  const aRequest = await makeReq({ device_id: route.requester.id, pair_id: null, transcript_hash: null, plan_id: null, plan_start_hash: null, recipient: 'predecessor' }, v.seeds.survivor);
  const bRequest = await makeReq({ device_id: v.device.id, pair_id: context.pair_id, transcript_hash: null, plan_id: null, plan_start_hash: null, recipient: 'reserved' }, v.seeds.device);
  const survivorRequest = await makeReq({ device_id: route.requester.id, recipient: 'predecessor' }, v.seeds.survivor);
  const proposalRequest = await makeReq({ device_id: route.requester.id, recipient: 'proposal' }, v.seeds.survivor);
  const historical = [
    { id: 'a_before_reservation_after_grace', context: null, plan: null, request: aRequest, now: b.expires + 600000, key: route.requester.enc_key },
    { id: 'b_before_challenge_in_grace', context, plan: null, request: bRequest, now: b.expires + 599999, key: v.device.enc_key },
    { id: 'survivor_after_grace', context, plan, request: survivorRequest, now: b.expires + 600001, key: route.requester.enc_key },
    { id: 'accepted_proposal_after_grace', context, plan, request: proposalRequest, now: b.expires + 600001, key: plan.survivors.find((s: any) => s.device.id === proposalRequest.body.device_id).proposal_key },
    { id: 'b_current_member_after_grace', context, plan: null, request: bRequest, now: b.expires + 600001,
      current: { ...v.device, enc_key: 'ab'.repeat(32) }, key: 'ab'.repeat(32) },
  ];
  for (const item of historical) {
    const key = await adapter.authorizeEvidence(route, item.context, item.plan, item.request, item.now, item.current);
    if (key !== item.key) throw Error('fixture_authorization_mismatch');
  }
  const encoded = async (value: any) => ({ value, canonical: hex(C(value)), hash: await r7.hash(value) });
  // Genuine frozen single-recipient bootstrap envelopes, with public fixture
  // randomness only. No synthetic membership list or ordinary App admission.
  async function chainSeal(operation: string, body: any, sender: any, recipient: any, signing: string, tag: number) {
    const payload = { kind: 'trusted_add_auto_v1', revision: 7, operation, body };
    adapter.checkBootstrap(payload);
    const bucket = Math.max(1024, 2 ** Math.ceil(Math.log2(C(payload).length + 4)));
    const header = { v: 1, mode: 'e2e_v1', binding: b.binding, epoch: 1, sender: sender.id, seq: 1,
      id: id(tag), time: v.now, notify_class: 'silent', bucket, nonce: tag.toString(16).repeat(12),
      recipients: [{ id: recipient.id, key_id: recipient.key_id }] };
    const key = unhex(tag.toString(16).repeat(32));
    const wrap = await hpkeSeal(unhex(recipient.enc_key), cat(domain('wrap'), await sha(C(header))),
      C({ header, recipient: recipient.id }), key, unhex((tag + 1).toString(16).repeat(32)));
    const unsigned = { header, wraps: [{ id: recipient.id, enc: hex(wrap.enc), ct: hex(wrap.ct) }],
      ciphertext: hex(await aesSeal(key, unhex(header.nonce), C(header), padded(payload, bucket))) };
    const envelope = { ...unsigned, signature: hex(await sign(unhex(signing), cat(domain('envelope'), C(unsigned)))) };
    adapter.checkBootstrapEnvelope(envelope);
    return { type: 'pair', pair_id: context.pair_id, envelope };
  }
  const base = await Bun.file(new URL('../../vectors/e2e-v1.json', import.meta.url)).json();
  const chain_transport = {
    request: await encoded(await chainSeal('chain_request', chain_request, v.device, v.predecessor.body.connector, v.seeds.device, 240)),
    result: await encoded(await chainSeal('chain_result', chain_result, v.predecessor.body.connector, v.device, v.seeds.connector, 242)),
    refusal: await encoded({ kind: 'trusted_add_auto_v1', revision: 7, operation: 'chain_result', body: chain_refusal }),
    connector_decrypt_seed: base.keys.connector_enc_seed, joiner_decrypt_seed: 'ca'.repeat(32),
    negatives: [
      { id: 'pairing_nonce_in_request', operation: 'chain_request', path: ['device_nonce'], value: v.hello.device_nonce, error: 'invalid_shape' },
      { id: 'negative_cursor', operation: 'chain_request', path: ['after_epoch'], value: -1, error: 'invalid_encoding' },
      { id: 'request_id_injection', operation: 'chain_request', path: ['request_id'], value: '00', error: 'invalid_shape' },
      { id: 'epoch_guard', operation: 'chain_request', path: ['after_epoch'], value: 1024, error: 'invalid_shape' },
      { id: 'empty_success', operation: 'chain_result', path: ['lists'], value: [], error: 'invalid_shape' },
      { id: 'unknown_error_text', operation: 'chain_result', path: ['error'], value: 'synthetic_private_sentinel', error: 'invalid_shape' },
      { id: 'wrong_signed_list_shape', operation: 'chain_result', path: ['lists', 0, 'body', 'extra'], value: true, error: 'invalid_shape' },
    ],
  };
  // A fresh adapter-only archive/ticket context exercises multiple maximum-fit
  // pages and real survivor rotations without changing any frozen crypto object.
  const chain: DeviceList[] = [v.predecessor];
  for (let epoch = 2; epoch <= 33; epoch++) {
    const previous = chain.at(-1)!;
    const rotated = await Promise.all([previous.body.connector, ...previous.body.devices].map(async (d, i) => {
      const seed = await sha(C({ fixture: 'adapter_chain', epoch, endpoint: d.id }));
      return { ...d, key_id: (epoch * 32 + i).toString(16).padStart(32, '0'), enc_key: hex(await publicKey('X25519', seed)) };
    }));
    chain.push(await signList({ ...previous.body, epoch, previous: await r7.hash(previous), connector: rotated[0],
      devices: rotated.slice(1) }, 'owner', unhex(v.seeds.owner)));
  }
  const head = chain.at(-1)!;
  const owner_request = await r7.signMessage('offer-request', { ...v.request.body,
    predecessor_epoch: head.body.epoch, predecessor_hash: await r7.hash(head) }, unhex(v.seeds.owner));
  const qr = { ...v.offer.body.invitation.body.qr, connector_key_id: head.body.connector.key_id, connector_enc: head.body.connector.enc_key };
  const invitation = await trustedInvitation(qr, head, false, { device: head.body.connector, signing: unhex(v.seeds.connector) });
  const { commitment: ignoredCommitment, ...oldBase } = v.offer.body;
  const offerBase = { ...oldBase, invitation, request_hash: await r7.hash(owner_request) };
  const offer = await r7.signMessage('offer', { ...offerBase,
    commitment: await r7.commitment(offerBase, v.connector_nonce) }, unhex(v.seeds.connector));
  const multiRequest = { ...chain_request, offer_hash: await r7.hash(offer), invitation_hash: await r7.hash(invitation) };
  const pages: any[] = [], expected_pages: any[] = [];
  let through = 0;
  while (through < head.body.epoch) {
    const page = await adapter.chainPage(offer, { ...multiRequest, request_id: id(100 + pages.length), after_epoch: through }, chain);
    pages.push(page); expected_pages.push({ request_id: page.request_id, after_epoch: through, epochs: page.lists.map((l: any) => l.body.epoch), more: page.more });
    through += page.lists.length;
  }
  adapter.checkChainBudget(pages);
  const ticketBody = { ...v.hpke.find((h: any) => h.id === 'ticket_result').plaintext.body, offer, offer_request: owner_request };
  const chain_pagination = { offer, request: multiRequest, chain, expected_pages,
    ticket_result: { body: ticketBody, mac: await r7.ticketResultMac(v.ticket.ticket_key, ticketBody) } };
  // Compact shared negative vectors: patch a positive frame by exact key path.
  const negatives = [
    { id: 'recovery_ack_optional_mode', type: 'add_auto_recovery_ready', path: ['mode'], value: 'creation', error: 'invalid_shape' },
    { id: 'recovery_ack_channel_order', type: 'add_auto_recovery_ready', path: ['channels'], value: ['status', 'ticket', 'survivor_evidence'], error: 'scope_mismatch' },
    { id: 'recovery_subscribe_group_probe', type: 'add_auto_recovery_subscribe', path: ['group_id'], value: p.group_id, error: 'invalid_shape' },
    { id: 'legacy_recovery_create_smuggling', type: 'add_auto_legacy_recover', path: ['frame', 'type'], value: 'add_code_ticket_register', error: 'unknown_operation' },
    { id: 'wait_over_bound', type: 'add_auto_ticket_wait', path: ['wait_ms'], value: 25001, error: 'invalid_shape' },
    { id: 'poll_over_bound', type: 'add_auto_ticket_poll', path: ['limit'], value: 9, error: 'invalid_shape' },
    { id: 'cursor_over_bound', type: 'add_auto_ticket_poll', path: ['after'], value: 31, error: 'invalid_shape' },
    { id: 'cursor_before_page', type: 'add_auto_ticket_packets', path: ['after'], value: 1, error: 'scope_mismatch' },
    { id: 'cursor_wrong_next', type: 'add_auto_ticket_packets', path: ['next'], value: 3, error: 'scope_mismatch' },
    { id: 'duplicate_admission', type: 'add_auto_ticket_packets', path: ['packets', 1, 'admission'], value: 1, error: 'scope_mismatch' },
    { id: 'mixed_revision_packet', type: 'add_auto_ticket_wait', path: ['packet', 'header', 'revision'], value: 6, error: 'unsupported_version' },
    { id: 'half_publication', type: 'add_auto_group_state', path: ['r6_record_hash'], value: null, error: 'invalid_shape' },
    { id: 'request_id_substitution', type: 'add_auto_read_result', path: ['request_id'], value: id(99), error: 'scope_mismatch' },
    { id: 'endpoint_substitution', type: 'add_auto_read_requests', path: ['requests', 0, 'endpoint'], value: id(99), error: 'scope_mismatch' },
    { id: 'rpc_put_smuggling', type: 'add_auto_rpc', path: ['frame', 'type'], value: 'add_auto_group_put', error: 'unknown_operation' },
    { id: 'rpc_unbounded_error_text', type: 'add_auto_rpc_result', path: ['response'], value: { type: 'error', code: 'synthetic_private_text' }, error: 'invalid_shape' },
  ];
  // Compact nine-request regression: reconstruct packets from the frozen r7
  // request, replacing only header.request_id. First eight fail HPKE AAD.
  const ticket_pagination = {
    id: 'eight_invalid_before_honest_ninth', group_id: p.group_id, limit: 8,
    requests: await Promise.all(Array.from({ length: 9 }, async (_, i) => {
      const packet = structuredClone(ticketRequest);
      if (i < 8) packet.header.request_id = id(i + 1);
      return { admission: i + 1, admitted_ms: b.issued + (i < 6 ? 0 : 60001),
        request_id: packet.header.request_id, packet_hash: await r7.hash(packet) };
    })),
    expected_pages: [
      { after: 0, next: 8, more: true, admissions: [1, 2, 3, 4, 5, 6, 7, 8] },
      { after: 8, next: 9, more: false, admissions: [9] },
      { after: 9, next: 9, more: false, admissions: [] },
    ],
  };
  const recovery = {
    negotiation: [
      { request: r7.RELAY_SUBSCRIBE, relay_enabled: true, response: r7.RELAY_READY, creates: true },
      { request: r7.RELAY_SUBSCRIBE, relay_enabled: false, response: adapter.RECOVERY_READY, creates: false },
      { request: r7.RELAY_SUBSCRIBE, relay_enabled: true, compatibility_enabled: false, response: adapter.RECOVERY_READY, creates: false },
      { request: adapter.RECOVERY_SUBSCRIBE, relay_enabled: true, response: adapter.RECOVERY_READY, creates: false },
      { request: adapter.RECOVERY_SUBSCRIBE, relay_enabled: false, response: adapter.RECOVERY_READY, creates: false },
    ],
    legacy_pairs: legacyPairs,
    // The facts are trusted-journal preconditions, never additional wire keys.
    operations: [
      { type: 'add_auto_group_register', saved: { group: true }, error: 'not_found' },
      { type: 'add_auto_group_register', saved: { group: true, exactAck: true }, error: null },
      { type: 'add_auto_group_inspect', saved: { group: true }, error: null },
      { type: 'add_auto_group_close', saved: { group: true }, error: null },
      { type: 'add_auto_ticket_poll', saved: { group: true }, error: null },
      { type: 'add_auto_context_register', saved: { group: true, snapshotRepair: true }, error: 'not_found' },
      { type: 'add_auto_context_register', saved: { group: true, snapshotRepair: true, admittedPacket: true }, error: null },
      { type: 'add_auto_plan_register', saved: { group: true, snapshotRepair: true }, error: 'not_found' },
      { type: 'add_auto_plan_register', saved: { group: true, existingPlan: true, snapshotRepair: true }, error: null },
      { type: 'add_auto_ticket_result', saved: { group: true, admittedPacket: true }, error: 'not_found' },
      { type: 'add_auto_ticket_result', saved: { group: true, admittedPacket: true, savedResult: true }, error: null },
      { type: 'add_auto_read_poll', saved: { group: false }, error: null },
      { type: 'add_auto_read_result', saved: { group: true, authorizedJob: true }, error: null },
      { type: 'add_auto_read_result', saved: { group: true }, error: 'unavailable' },
      { type: 'add_auto_notice', saved: { group: true, authorizedNotice: true }, error: null },
      { type: 'add_auto_notice', saved: { group: true }, error: 'unavailable' },
      { type: 'add_auto_legacy_recover', saved: { group: true, snapshotRepair: true, admittedPacket: true, selectedR6: true }, error: null },
      { type: 'add_auto_legacy_recover', saved: { group: true, snapshotRepair: true, admittedPacket: true }, error: 'unavailable' },
    ],
  };
  const grouped_r6_lifecycle = await buildGroupedR6Lifecycle(v, route);
  const group_terminal = await buildTerminalVectors(route, v);
  const terminalCase = group_terminal.scenarios[0];
  frames.push(group_terminal.fence_request.value, group_terminal.fence.value, group_terminal.nonempty_fence.value, terminalCase.store.value, terminalCase.ack.value,
    { type: 'add_auto_ticket_terminal_wait', packet: group_terminal.anchor.packet, wait_ms: 25000 }, terminalCase.response.value);
  frames.push({ type: 'add_auto_terminal_probe', revision: 7, disposition: 'no_admissions' }, { type: 'add_auto_terminal_ready', revision: 7, disposition: 'no_admissions' });
  for (const frame of frames.slice(-6)) adapter.checkFrame(frame);
  http.push({ kind: 'terminal_wait', body: { packet: group_terminal.anchor.packet, wait_ms: 25000 } },
    { kind: 'terminal_result', body: terminalCase.response.value });
  for (const item of http.slice(-2)) adapter.checkHttpBody(item.kind as any, item.body);
  // Round 7 response fixtures pin both raw HTTP bodies and their local
  // request/status association. Candidate cases patch the frozen record rather
  // than duplicating large ciphertext; no crypto fixture is regenerated.
  const discovery = {
    responses: await Promise.all([
      { id: 'availability_supported', stage: 'availability', status: 200, body: { enabled: true }, kind: 'available', code: null, action: 'continue_r7' },
      { id: 'empty_fetch', stage: 'fetch', status: 404, body: { error: 'unavailable' }, kind: 'empty', code: 'unavailable', action: 'may_discover_r6' },
      ...['availability', 'fetch'].flatMap(stage => [
        { id: `${stage}_absent`, stage, status: 404, body: { error: 'not_found' }, kind: 'unsupported', code: 'not_found', action: 'may_discover_r6' },
        ...['unknown_operation', 'unsupported_operation'].map(code => ({ id: `${stage}_${code}`, stage, status: 400, body: { error: code }, kind: 'unsupported', code, action: 'may_discover_r6' })),
      ]),
      { id: 'availability_unavailable_is_not_empty', stage: 'availability', status: 404, body: { error: 'unavailable' }, kind: 'refused', code: 'unavailable', action: 'retry_r7' },
      { id: 'successful_empty_array_is_malformed', stage: 'fetch', status: 200, body: { records: [] }, kind: 'malformed', code: 'invalid_shape', action: 'retry_r7' },
      { id: 'wrong_status_is_malformed', stage: 'fetch', status: 503, body: { error: 'unavailable' }, kind: 'malformed', code: 'invalid_shape', action: 'retry_r7' },
      { id: 'bare_404_is_malformed', stage: 'fetch', status: 404, body: {}, kind: 'malformed', code: 'invalid_shape', action: 'retry_r7' },
      { id: 'unknown_error_is_malformed', stage: 'fetch', status: 404, body: { error: 'synthetic_private_sentinel' }, kind: 'malformed', code: 'invalid_shape', action: 'retry_r7' },
      { id: 'extra_key_is_malformed', stage: 'fetch', status: 404, body: { error: 'unavailable', reason: 'synthetic_private_sentinel' }, kind: 'malformed', code: 'invalid_shape', action: 'retry_r7' },
      { id: 'storage_failure_is_not_empty', stage: 'fetch', status: 503, body: { error: 'temporarily_unavailable' }, kind: 'refused', code: 'temporarily_unavailable', action: 'retry_r7' },
      { id: 'quota_is_not_empty', stage: 'fetch', status: 429, body: { error: 'quota_exceeded' }, kind: 'refused', code: 'quota_exceeded', action: 'retry_r7' },
      { id: 'wrong_revision_is_not_unsupported', stage: 'fetch', status: 400, body: { error: 'unsupported_version' }, kind: 'refused', code: 'unsupported_version', action: 'retry_r7' },
    ].map(async ({ id, kind, code, action, ...response }) => ({ id, response: await encoded(response),
      body_canonical: hex(C(response.body)), expected: { kind, code, action } }))),
    candidates: [
      { id: 'valid_record', patches: [], at_expiry: false, kind: 'ticket', code: null, action: 'continue_r7' },
      { id: 'nonempty_bad_tag', patches: [{ path: ['nonce'], value: 'ff'.repeat(12) }], at_expiry: false, kind: 'invalid_records', code: 'unavailable', action: 'retry_r7' },
      { id: 'nonempty_expired', patches: [], at_expiry: true, kind: 'invalid_records', code: 'unavailable', action: 'retry_r7' },
      { id: 'nonempty_malformed', patches: [{ path: ['header', 'extra'], value: true }], at_expiry: false, kind: 'malformed', code: 'invalid_shape', action: 'retry_r7' },
    ],
    transport: [
      { kind: 'transport_failure', code: 'temporarily_unavailable', action: 'retry_r7' },
      { kind: 'timeout', code: 'delivery_unknown', action: 'retry_r7' },
    ],
    selected_modes: [{ revision: 7, action: 'resume_r7' }, { revision: 6, action: 'resume_r6' }],
    boundary: { now: v.now, deadline: v.ticket.expires, expired_action: 'fail', expired_code: 'pair_expired' },
  };
  return { version: 'trusted_add_auto_v1_r7_adapter', fixture_keys_are_public: true, notice_is_shape_only: true, legacy_pairs_are_shape_only: true,
    grouped_r6_lifecycle, discovery, loser_refusal, group_terminal,
    route, context, plan, historical, negatives, ticket_pagination, device_added_delivery, device_added_negatives, chain_transport, chain_pagination, recovery, frames: await Promise.all(frames.map(encoded)),
    bootstraps: await Promise.all(bootstraps.map(encoded)), apps: await Promise.all(apps.map(encoded)), http: await Promise.all(http.map(encoded)),
    packet_terminal: await buildPacketTerminalVectors(group_terminal,v) };
}
if (import.meta.main) {
  await Bun.write(new URL('../../vectors/trusted-add-auto-v1-r7-adapter.json', import.meta.url), JSON.stringify(await buildAdapterVectors(), null, 2) + '\n');
  console.log('Generated trusted-add-auto-v1-r7-adapter.json (public adapter frames; existing crypto vectors unchanged).');
}
