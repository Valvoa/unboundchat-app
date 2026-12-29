// SPDX-License-Identifier: MIT
// One adapter-only execution of the existing r6 sibling. All seeds are public
// fixture material; frozen r6/r7 files and their constructors remain unchanged.
import { C, cat, hex, unhex, sign, hpkeSeal } from './crypto';
import { domain, padded } from './protocol';
import * as r6 from './trusted-add-code';
import * as r7 from './trusted-add-auto';
import * as adapter from './trusted-add-auto-adapter';

export async function buildGroupedR6Lifecycle(v: any, route: any) {
  const base = await Bun.file(new URL('../../vectors/e2e-v1.json', import.meta.url)).json();
  const fill = (n: number, bytes = 32) => n.toString(16).padStart(2, '0').repeat(bytes);
  const version = { extension: 'trusted_add_code_v1', revision: 6 };
  const { ticket, offer } = v.sibling, qr = offer.body.invitation.body.qr;
  const encoded = async (value: any) => ({ value, canonical: hex(C(value)), hash: await r7.hash(value) });
  const signed = (kind: r6.SignatureKind, body: any, seed = v.seeds.connector, proof?: string) =>
    r6.signCodeMessage(kind, body, unhex(seed), proof);
  const ticket_hash = await r6.codeHash(ticket);
  const header = { ...version, origin: ticket.origin, ticket_id: ticket.ticket_id, request_id: fill(145, 16) };
  const requestBody = { ...version, origin: ticket.origin, ticket_id: ticket.ticket_id, ticket_hash,
    request_id: header.request_id, device: v.device, issued: ticket.issued, expires: ticket.expires };
  const proof = await r6.ticketRequestProof(ticket.ticket_key, requestBody);
  const request = await signed('ticket-redeem-signature', requestBody, v.seeds.device, proof);
  const resultBody = { request_id: header.request_id, ticket_hash, device: v.device, offer };
  const result = { body: resultBody, mac: await r6.ticketResultMac(ticket.ticket_key, resultBody) };
  async function sealTicket(direction: 'request' | 'result', plaintext: any, recipient: string, tag: number) {
    const ctx = r6.ticketHpkeContext(direction, ticket_hash, header);
    const seal = await hpkeSeal(unhex(recipient), ctx.info, ctx.aad,
      padded(plaintext, direction === 'request' ? 4096 : 32768), unhex(fill(tag)));
    return { header, enc: hex(seal.enc), ciphertext: hex(seal.ct) };
  }
  const packet = await sealTicket('request', { ...request, proof }, ticket.bootstrap_enc, 146);
  const resultPacket = await sealTicket('result', result, v.device.enc_key, 147);
  const packet_hash = await r7.hash(packet);
  const context = { ...r7.MODE, group_id: route.group_id, binding: route.binding, selected_revision: 6,
    pair_id: qr.pair_id, offer_hash: await r6.codeHash(offer), packet_hash, joiner: v.device, transcript_hash: null };
  const connector_nonce = fill(187), device_nonce = fill(148);
  const transcript = await r6.codeTranscript(offer, v.device, device_nonce, connector_nonce);
  const values = await r6.codePairValues(transcript, qr.secret);
  const deviceTranscript = await signed('pair-transcript', transcript, v.seeds.device);
  const connectorTranscript = await signed('pair-transcript', transcript);
  const pair_proof = { transcript, device_proof: values.device_proof, connector_proof: values.connector_proof,
    device_signature: deviceTranscript.signature, connector_signature: connectorTranscript.signature };
  const ready = await signed('ready', { ...version, pair_id: qr.pair_id, offer_hash: context.offer_hash,
    transcript_hash: values.transcript_hash, device_id: v.device.id, displayed: true }, v.seeds.device);
  const comparisonContext = await r6.comparisonContext(offer, transcript);
  const comparison = await signed('joiner-comparison', { ...comparisonContext, sas_commitment: offer.body.sas_commitment,
    confirmation_action_id: fill(149, 16) }, v.seeds.device);
  const approval = await signed('approve', { ...comparisonContext, b_confirmation_hash: await r6.codeHash(comparison),
    approval_action_id: fill(150, 16), issued: v.now }, v.seeds.owner);
  const plan = await signed('plan-binding', { ...version, binding: route.binding, plan_id: fill(151, 16),
    pair_id: qr.pair_id, offer_hash: context.offer_hash, invitation_hash: transcript.invitation_hash,
    transcript_hash: values.transcript_hash, approval_hash: await r6.codeHash(approval),
    b_confirmation_hash: await r6.codeHash(comparison), predecessor_epoch: route.predecessor_epoch,
    predecessor_hash: route.predecessor_hash, next_epoch: route.predecessor_epoch + 1, device: v.device, expires: route.expires });
  const planRoute = { plan_id: plan.body.plan_id, pair_id: qr.pair_id, offer_hash: context.offer_hash,
    plan_binding_hash: await r6.codeHash(plan), predecessor_epoch: route.predecessor_epoch,
    predecessor_hash: route.predecessor_hash, survivors: route.survivors.map((device: any) => ({ device, proposal_key: null })) };
  const proposals = await Promise.all([v.predecessor.body.connector, ...route.survivors].map(async (d: any) => {
    const next = d.id === v.successor.body.connector.id ? v.successor.body.connector : v.successor.body.devices.find((n: any) => n.id === d.id);
    const body = { plan_id: plan.body.plan_id, binding: route.binding, next_epoch: plan.body.next_epoch,
      previous: route.predecessor_hash, endpoint_id: d.id, key_id: next.key_id, enc_key: next.enc_key };
    const seed = d.id === v.predecessor.body.connector.id ? v.seeds.connector : base.keys.devices.find((n: any) => n.id === d.id).sign_seed;
    return { body, signature: hex(await sign(unhex(seed), cat(domain('key-proposal'), C(body)))) };
  }));
  const acceptedPlanRoute = { ...planRoute, survivors: planRoute.survivors.map((s: any) =>
    ({ ...s, proposal_key: proposals.find(p => p.body.endpoint_id === s.device.id)!.body.enc_key })) };
  const receipt = await signed('commit-receipt', { ...version, binding: route.binding, pair_id: qr.pair_id,
    offer_hash: context.offer_hash, invitation_hash: transcript.invitation_hash, transcript_hash: values.transcript_hash,
    predecessor_epoch: route.predecessor_epoch, predecessor_hash: route.predecessor_hash,
    b_confirmation_hash: plan.body.b_confirmation_hash, approval_hash: plan.body.approval_hash,
    plan_id: plan.body.plan_id, plan_binding_hash: planRoute.plan_binding_hash, device_id: v.device.id,
    epoch: v.successor.body.epoch, list_hash: await r7.hash(v.successor), state: 'committed' });
  const evidenceRequest = await signed('survivor-evidence-request', { ...version, binding: route.binding,
    pair_id: qr.pair_id, offer_hash: context.offer_hash, plan_id: plan.body.plan_id,
    plan_binding_hash: planRoute.plan_binding_hash, predecessor_epoch: route.predecessor_epoch,
    predecessor_hash: route.predecessor_hash, device_id: route.requester.id, request_id: fill(152, 16), recipient: 'predecessor' }, v.seeds.survivor);
  const evidence = await signed('survivor-evidence-result', { ...version, request: evidenceRequest.body,
    result: 'committed', plan_binding: plan, list: v.successor, receipt, terminal: null });
  const ec = await r6.survivorHpkeContext(evidenceRequest);
  const sealed = await hpkeSeal(unhex(route.requester.enc_key), ec.info, ec.aad, padded(evidence, 65536), unhex(fill(153)));
  const response = { type: 'add_terminal_result', request_id: evidenceRequest.body.request_id,
    enc: hex(sealed.enc), ciphertext: hex(sealed.ct) };
  const steps: any[] = [], group = { group_id: route.group_id }, rh = { ...group, route_hash: await r7.hash(route) };
  async function step(id: string, req: any, reply: any, mode = 'creation', facts?: any) {
    adapter.checkFrame(req); adapter.checkFrame(reply);
    steps.push({ id, mode, ...(facts ? { facts } : {}), request: await encoded(req), reply: await encoded(reply) });
  }
  async function bridge(id: string, frame: any, response: any, mode = 'creation', extra: any = {}) {
    const request = { type: 'add_auto_legacy_recover', ...group, frame };
    const reply = { type: 'add_auto_legacy_recovered', ...group, response };
    const facts = { group: true, selectedR6: true, ...extra };
    adapter.checkLegacyReply(request, reply); adapter.checkGroupedR6Command(request, mode as 'creation' | 'recovery', facts);
    await step(id, request, reply, mode, facts);
  }
  await step('register', { type: 'add_auto_group_register', route }, { type: 'add_auto_group_registered', ...rh });
  const put = { type: 'add_auto_group_put', ...rh, r6_record: v.sibling.record, r7_record: v.record };
  await step('publish', put, { type: 'add_auto_group_stored', ...rh, ...await adapter.verifyPut(route, put) });
  await step('ticket_poll', { type: 'add_auto_ticket_poll', ...group, after: 0, limit: 8 },
    adapter.ticketPage({ type: 'add_auto_ticket_poll', ...group, after: 0, limit: 8 }, [{ admission: 1, revision: 6, packet_hash, packet }]));
  await step('reserve_context', { type: 'add_auto_context_register', context },
    { type: 'add_auto_context_registered', ...group, context_hash: await r7.hash(context) });
  const status = { pair_id: qr.pair_id, offer_hash: context.offer_hash, issued: route.issued, expires: route.expires,
    requester: route.requester, joiner: v.device, transcript_hash: null };
  await bridge('initial_status', { type: 'add_code_status_register', route: status },
    { type: 'add_code_status_registered', pair_id: qr.pair_id }, 'creation', { liveAuthorization: true });
  await bridge('ticket_result', { type: 'add_code_ticket_result', packet_hash, packet: resultPacket },
    { type: 'add_code_ticket_result_stored', ticket_id: ticket.ticket_id }, 'creation', { admittedPacket: true, savedResult: true });
  const proven = { ...context, transcript_hash: values.transcript_hash };
  await step('proven_context', { type: 'add_auto_context_register', context: proven },
    { type: 'add_auto_context_registered', ...group, context_hash: await r7.hash(proven) });
  await bridge('proven_status', { type: 'add_code_status_register', route: { ...status, transcript_hash: values.transcript_hash } },
    { type: 'add_code_status_registered', pair_id: qr.pair_id }, 'creation', { liveAuthorization: true });
  await bridge('initial_plan', { type: 'add_code_plan_register', route: planRoute },
    { type: 'add_code_plan_registered', plan_id: plan.body.plan_id }, 'creation', { liveAuthorization: true });
  await bridge('accepted_proposals', { type: 'add_code_plan_register', route: acceptedPlanRoute },
    { type: 'add_code_plan_registered', plan_id: plan.body.plan_id }, 'creation', { existingPlan: true, snapshotRepair: true });
  await step('committed_cleanup', { type: 'add_auto_group_close', ...rh, completed: true }, { type: 'add_auto_group_closed', ...rh });
  await bridge('reconnected_plan_replay', { type: 'add_code_plan_register', route: acceptedPlanRoute },
    { type: 'add_code_plan_registered', plan_id: plan.body.plan_id }, 'recovery', { existingPlan: true, exactAck: true });
  await bridge('historical_read_poll', { type: 'add_code_read_poll', limit: 8 },
    { type: 'add_code_read_requests', requests: [{ kind: 'terminal', endpoint: route.requester.id,
      request: { type: 'add_terminal_fetch', request: evidenceRequest } }] }, 'recovery');
  await bridge('historical_read_result', { type: 'add_code_read_result', request_id: response.request_id, response },
    { type: 'add_code_read_result_stored', request_id: response.request_id }, 'recovery', { authorizedJob: true });
  return { id: 'grouped_r6_creation_commit_reconnect', now: v.now, route, context, proven_context: proven,
    plan_route: planRoute, accepted_plan_route: acceptedPlanRoute, steps,
    ticket_request: { request, proof, packet, decrypt_seed: fill(184) },
    ticket_result: { plaintext: result, packet: resultPacket, decrypt_seed: fill(202) },
    connector_nonce, device_nonce, transcript, values, pair_proof, ready, comparison, approval, plan, proposals,
    successor: v.successor, receipt, evidence_request: evidenceRequest,
    evidence_result: { plaintext: evidence, response, decrypt_seed: base.keys.devices.find((d: any) => d.id === route.requester.id).enc_seed } };
}
