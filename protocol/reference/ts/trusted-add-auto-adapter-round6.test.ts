// SPDX-License-Identifier: MIT
import { expect, test } from 'bun:test';
import * as adapter from './trusted-add-auto-adapter';
import * as r6 from './trusted-add-code';
import * as r7 from './trusted-add-auto';
import { C, cat, hex, unhex, hpkeOpen, verify } from './crypto';
import { domain, unpad, verifyList } from './protocol';

const vectors = await Bun.file(new URL('../../vectors/trusted-add-auto-v1-r7-adapter.json', import.meta.url)).json();

test('round 6: coherent grouped-r6 lifecycle includes initial creation-ready plan registration', async () => {
  expect(vectors.grouped_r6_lifecycle).toBeDefined();
  const flow = vectors.grouped_r6_lifecycle;
  const crypto = await Bun.file(new URL('../../vectors/trusted-add-auto-v1-r7.json', import.meta.url)).json();
  const step = (id: string) => flow.steps.find((s: any) => s.id === id);
  expect(flow.route).toEqual(vectors.route);
  expect(flow.steps.map((s: any) => s.id)).toEqual(['register', 'publish', 'ticket_poll', 'reserve_context', 'initial_status',
    'ticket_result', 'proven_context', 'proven_status', 'initial_plan', 'accepted_proposals', 'committed_cleanup',
    'reconnected_plan_replay', 'historical_read_poll', 'historical_read_result']);
  for (const step of flow.steps) {
    for (const frame of [step.request, step.reply]) {
      adapter.checkFrame(frame.value);
      expect(hex(C(frame.value))).toBe(frame.canonical);
      expect(await r7.hash(frame.value)).toBe(frame.hash);
    }
    if (step.request.value.type === 'add_auto_legacy_recover') {
      adapter.checkLegacyReply(step.request.value, step.reply.value);
      adapter.checkGroupedR6Command(step.request.value, step.mode, step.facts);
      expect(() => adapter.checkGroupedR6Command(step.request.value, step.mode, { ...step.facts, group: false })).toThrow('unavailable');
    }
  }
  expect(step('register').request.value.route).toEqual(flow.route);
  expect(await adapter.verifyPut(flow.route, step('publish').request.value)).toEqual({
    r6_record_hash: step('publish').reply.value.r6_record_hash, r7_record_hash: step('publish').reply.value.r7_record_hash });
  expect(await r6.openCodeRecord(crypto.code, step('publish').request.value.r6_record, crypto.ticket.origin, flow.now)).toEqual(crypto.sibling.ticket);
  await r6.verifyCodeMessage('offer-request', crypto.sibling.request, crypto.predecessor.body.owner_key);
  await r6.verifyCodeMessage('offer', crypto.sibling.offer, crypto.predecessor.body.connector.sign_key);
  expect(flow.context).toEqual(step('reserve_context').request.value.context);
  const status = step('initial_status').request.value.frame.route;
  const provenStatus = step('proven_status').request.value.frame.route;
  adapter.correlateGroupedR6Snapshots(flow.route, flow.context, status, null);
  adapter.correlateGroupedR6Snapshots(flow.route, flow.proven_context, provenStatus, flow.plan_route);
  adapter.correlateGroupedR6Snapshots(flow.route, flow.proven_context, provenStatus, flow.accepted_plan_route);
  adapter.checkSnapshotReplay('context', flow.context, flow.proven_context);
  expect(flow.plan_route).toEqual(step('initial_plan').request.value.frame.route);
  expect(flow.accepted_plan_route).toEqual(step('accepted_proposals').request.value.frame.route);
  expect(step('reconnected_plan_replay').request.value.frame.route).toEqual(flow.accepted_plan_route);
  expect(() => adapter.correlateSnapshots(flow.route, flow.proven_context, vectors.plan)).toThrow('scope_mismatch');
  for (const change of [{ pair_id: flow.route.r7.pair_id }, { predecessor_hash: 'aa'.repeat(32) }, { survivors: [] }]) {
    expect(() => adapter.correlateGroupedR6Snapshots(flow.route, flow.proven_context, provenStatus, { ...flow.plan_route, ...change })).toThrow();
  }
  const hash = await r6.codeHash(crypto.sibling.ticket);
  for (const [direction, material] of [['request', flow.ticket_request], ['result', flow.ticket_result]] as const) {
    const packet = material.packet, ctx = r6.ticketHpkeContext(direction, hash, packet.header);
    const plaintext = unpad(await hpkeOpen(unhex(material.decrypt_seed), unhex(packet.enc), ctx.info, ctx.aad, unhex(packet.ciphertext)));
    expect(plaintext).toEqual(direction === 'request' ? { ...material.request, proof: material.proof } : material.plaintext);
    expect(packet.header.ticket_id).toBe(flow.route.r6.ticket_id);
    expect(packet.header.request_id).toBe(flow.ticket_request.packet.header.request_id);
  }
  const tr = flow.ticket_request;
  expect(tr.request.body.device).toEqual(flow.context.joiner);
  expect(await r6.ticketRequestProof(crypto.sibling.ticket.ticket_key, tr.request.body)).toBe(tr.proof);
  await r6.verifyCodeMessage('ticket-redeem-signature', tr.request, flow.context.joiner.sign_key, tr.proof);
  expect(await r7.hash(tr.packet)).toBe(flow.context.packet_hash);
  expect(step('ticket_poll').reply.value.packets[0].packet).toEqual(tr.packet);
  expect(step('ticket_result').request.value.frame).toEqual({ type: 'add_code_ticket_result', packet_hash: flow.context.packet_hash, packet: flow.ticket_result.packet });
  expect(await r6.ticketResultMac(crypto.sibling.ticket.ticket_key, flow.ticket_result.plaintext.body)).toBe(flow.ticket_result.plaintext.mac);
  expect(flow.ticket_result.plaintext.body.offer).toEqual(crypto.sibling.offer);
  await r6.verifyCodeTranscript(crypto.sibling.offer, flow.transcript, crypto.device, flow.device_nonce, flow.now);
  expect(await r6.codePairValues(flow.transcript, crypto.sibling.offer.body.invitation.body.qr.secret)).toEqual(flow.values);
  expect(flow.values.transcript_hash).toBe(flow.proven_context.transcript_hash);
  expect(flow.pair_proof.transcript).toEqual(flow.transcript);
  expect(flow.pair_proof.device_proof).toBe(flow.values.device_proof);
  expect(flow.pair_proof.connector_proof).toBe(flow.values.connector_proof);
  for (const [field, key] of [['device_signature', crypto.device.sign_key], ['connector_signature', crypto.predecessor.body.connector.sign_key]]) {
    await r6.verifyCodeMessage('pair-transcript', { body: flow.transcript, signature: flow.pair_proof[field] }, key);
  }
  await r6.verifyCodeMessage('ready', flow.ready, crypto.device.sign_key);
  expect(flow.ready.body).toEqual({ extension: 'trusted_add_code_v1', revision: 6, pair_id: flow.context.pair_id,
    offer_hash: flow.context.offer_hash, transcript_hash: flow.values.transcript_hash, device_id: crypto.device.id, displayed: true });
  await r6.verifyApproval(flow.approval, flow.comparison, crypto.sibling.offer, flow.transcript, flow.now);
  await r6.verifyCodeMessage('plan-binding', flow.plan, crypto.predecessor.body.connector.sign_key);
  expect(flow.plan.body).toMatchObject({ binding: flow.route.binding, pair_id: flow.context.pair_id,
    offer_hash: flow.context.offer_hash, invitation_hash: flow.transcript.invitation_hash, transcript_hash: flow.values.transcript_hash,
    device: crypto.device, approval_hash: await r7.hash(flow.approval), b_confirmation_hash: await r7.hash(flow.comparison),
    predecessor_epoch: flow.route.predecessor_epoch, predecessor_hash: flow.route.predecessor_hash, expires: flow.route.expires });
  expect(await r7.hash(flow.plan)).toBe(flow.plan_route.plan_binding_hash);
  await verifyList(flow.successor, crypto.predecessor.body.owner_key, crypto.predecessor);
  expect(flow.successor.body.devices.find((d: any) => d.id === crypto.device.id)).toEqual(crypto.device);
  expect(flow.proposals).toHaveLength(flow.route.survivors.length + 1);
  for (const proposal of flow.proposals) {
    const before = [crypto.predecessor.body.connector, ...flow.route.survivors].find(d => d.id === proposal.body.endpoint_id);
    const after = [flow.successor.body.connector, ...flow.successor.body.devices].find(d => d.id === proposal.body.endpoint_id);
    expect(await verify(unhex(before.sign_key), cat(domain('key-proposal'), C(proposal.body)), unhex(proposal.signature))).toBe(true);
    expect(proposal.body).toEqual({ plan_id: flow.plan.body.plan_id, binding: flow.route.binding, next_epoch: flow.successor.body.epoch,
      previous: flow.route.predecessor_hash, endpoint_id: before.id, key_id: after.key_id, enc_key: after.enc_key });
    if (before.id !== crypto.predecessor.body.connector.id) {
      expect(flow.plan_route.survivors.find((s: any) => s.device.id === before.id).proposal_key).toBe(null);
      expect(flow.accepted_plan_route.survivors.find((s: any) => s.device.id === before.id).proposal_key).toBe(after.enc_key);
    }
  }
  await r6.verifyCodeMessage('commit-receipt', flow.receipt, crypto.predecessor.body.connector.sign_key);
  expect(flow.receipt.body).toEqual({ extension: 'trusted_add_code_v1', revision: 6, binding: flow.route.binding,
    pair_id: flow.context.pair_id, offer_hash: flow.context.offer_hash, invitation_hash: flow.transcript.invitation_hash,
    transcript_hash: flow.values.transcript_hash, predecessor_epoch: flow.route.predecessor_epoch, predecessor_hash: flow.route.predecessor_hash,
    b_confirmation_hash: await r7.hash(flow.comparison), approval_hash: await r7.hash(flow.approval),
    plan_id: flow.plan_route.plan_id, plan_binding_hash: flow.plan_route.plan_binding_hash, device_id: crypto.device.id,
    epoch: flow.successor.body.epoch, list_hash: await r7.hash(flow.successor), state: 'committed' });
  expect(step('committed_cleanup').request.value).toEqual({ type: 'add_auto_group_close', group_id: flow.route.group_id,
    route_hash: await r7.hash(flow.route), completed: true });
  // After erasure/reconnect, public plan participation selects the read key.
  const read = flow.evidence_request, savedPlan = flow.accepted_plan_route;
  const survivor = savedPlan.survivors.find((s: any) => s.device.id === read.body.device_id);
  await r6.verifyCodeMessage('survivor-evidence-request', read, survivor.device.sign_key);
  expect(read.body).toEqual({ extension: 'trusted_add_code_v1', revision: 6, binding: flow.route.binding,
    pair_id: savedPlan.pair_id, offer_hash: savedPlan.offer_hash, plan_id: savedPlan.plan_id,
    plan_binding_hash: savedPlan.plan_binding_hash, predecessor_epoch: savedPlan.predecessor_epoch,
    predecessor_hash: savedPlan.predecessor_hash, device_id: flow.route.requester.id,
    request_id: read.body.request_id, recipient: 'predecessor' });
  expect(step('historical_read_poll').reply.value.response.requests[0].request.request).toEqual(read);
  const result = flow.evidence_result, ctx = await r6.survivorHpkeContext(read);
  expect(step('historical_read_result').request.value.frame.response).toEqual(result.response);
  const opened = unpad(await hpkeOpen(unhex(result.decrypt_seed), unhex(result.response.enc), ctx.info, ctx.aad, unhex(result.response.ciphertext)));
  await r6.verifyCodeMessage('survivor-evidence-result', opened, crypto.predecessor.body.connector.sign_key);
  expect(opened).toEqual(result.plaintext);
  expect(opened.body).toEqual({ extension: 'trusted_add_code_v1', revision: 6, request: read.body,
    result: 'committed', plan_binding: flow.plan, list: flow.successor, receipt: flow.receipt, terminal: null });
});

test('round 6: initial grouped-r6 plan is permitted only with live creation authority', async () => {
  const request = vectors.recovery.legacy_pairs.find((p: any) => p.request.frame.type === 'add_code_plan_register').request;
  // Mode is authenticated socket state; liveAuthorization is a protected-journal
  // predicate, not authority supplied by the wire or inferred from a ready ACK.
  const saved = { group: true, selectedR6: true, liveAuthorization: true };
  expect(() => adapter.checkGroupedR6Command(request, 'creation', saved)).not.toThrow();
  expect(() => adapter.checkGroupedR6Command(request, 'recovery', saved)).toThrow('not_found');
  expect(() => adapter.checkGroupedR6Command(request, 'creation', { ...saved, liveAuthorization: false })).toThrow('not_found');
  expect(() => adapter.checkGroupedR6Command(request, 'creation', { ...saved, selectedR6: false })).toThrow('unavailable');
  expect(() => adapter.checkGroupedR6Command(request, 'creation', { ...saved, group: false })).toThrow('unavailable');
  expect(() => adapter.checkGroupedR6Command(request, 'recovery', { ...saved, snapshotRepair: true })).toThrow('not_found');
  expect(() => adapter.checkGroupedR6Command(request, 'recovery', { ...saved, existingPlan: true, snapshotRepair: true })).not.toThrow();
  expect(() => adapter.checkGroupedR6Command(request, 'recovery', { ...saved, existingPlan: true, exactAck: true })).not.toThrow();
  expect(() => adapter.checkGroupedR6Command({ ...request, frame: { type: 'add_code_ticket_register' } }, 'creation', saved)).toThrow('unknown_operation');
});

test('round 6: adapter conformance inventory matches every closed decoder and rejects prefix dispatch', async () => {
  const contract = await Bun.file(new URL('../../extensions/trusted_add_auto_v1_r7_adapter.md', import.meta.url)).text();
  const inventory = contract.split('### 14.2.')[1];
  const names = (surface: string) => inventory.split('\n').filter(line => line.startsWith(`| ${surface} |`))
    .flatMap(line => [...line.split('|')[2].matchAll(/`([^`]+)`/g)].map(match => match[1])).sort();
  expect(names('Frame')).toEqual(adapter.frameTypes.toSorted());
  expect(names('Legacy request')).toEqual(adapter.legacyRecoveryTypes.toSorted());
  expect(names('Legacy response')).toEqual(vectors.recovery.legacy_pairs.map((p: any) => p.reply.response.type).sort());
  expect(names('Bootstrap')).toEqual(adapter.bootstrapOperations.toSorted());
  expect(names('App')).toEqual(Object.keys(adapter.appChecks).sort());
  expect(names('HTTP body')).toEqual(vectors.http.map((h: any) => h.value.kind).sort());
  for (const suffix of ['_unknown', '.suffix']) {
    for (const frame of vectors.frames) {
      expect(() => adapter.checkFrame({ ...frame.value, type: frame.value.type + suffix })).toThrow('unknown_operation');
    }
    for (const app of vectors.apps) {
      expect(() => adapter.checkAppBody(app.value.operation + suffix, app.value.body)).toThrow('unknown_operation');
    }
    for (const bootstrap of vectors.bootstraps) {
      expect(() => adapter.checkBootstrap({ ...bootstrap.value, operation: bootstrap.value.operation + suffix })).toThrow('unknown_operation');
    }
    const bridge = vectors.recovery.legacy_pairs[0].request;
    for (const type of adapter.legacyRecoveryTypes) {
      expect(() => adapter.checkFrame({ ...bridge, frame: { type: type + suffix } })).toThrow('unknown_operation');
    }
  }
  expect(contract).toContain('explicit union');
  expect(contract).toContain('transactionally recorded fence/control/socket generations');
});
