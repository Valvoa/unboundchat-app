// SPDX-License-Identifier: MIT
// PUBLIC fixed fixture material. Never read or rewrite any older fixture.
import { C, cat, hex, publicKey, sha, unhex, utf8 } from './crypto';
import { domain, signList, type DeviceList } from './protocol';
import * as removal from './membership-removal';

export async function buildRemovalVectors() {
  const f = await Bun.file(new URL('../../vectors/e2e-v1.json', import.meta.url)).json();
  const now = 1793883600000, origin = 'https://mailbox.example';
  const seeds = { owner: f.keys.owner_seed, connector: f.keys.connector_sign_seed, device: f.keys.devices[2].sign_seed, departure: hex(await sha(utf8('membership-removal-departure-fixture'))) };
  const endpoint = f.keys.devices[2].id, chain: DeviceList[] = [f.list];
  for (let epoch = 2; epoch <= 11; epoch++) {
    const previous = chain.at(-1)!;
    const rotated = await Promise.all([previous.body.connector, ...previous.body.devices].map(async (d, i) => ({ ...d,
      key_id: hex((await sha(utf8(`membership-removal-vector-id-${epoch}-${i}`))).slice(0, 16)),
      enc_key: hex(await publicKey('X25519', await sha(utf8(`membership-removal-vector-key-${epoch}-${i}`)))) })));
    chain.push(await signList({ ...previous.body, epoch, previous: await removal.digest(previous), connector: rotated[0],
      devices: rotated.slice(1).filter(d => epoch < 10 || d.id !== endpoint) }, 'owner', unhex(seeds.owner)));
  }
  const archive = { origin, binding: f.list.body.binding, lists: chain, commitments: [] as removal.Commitment[] };
  archive.commitments.push(await removal.attestCommitted(archive, 10, unhex(seeds.connector)));
  archive.commitments.push(await removal.attestCommitted(archive, 9, unhex(seeds.connector)));
  const base = { v: 1 as const, origin, binding: archive.binding, endpoint, anchor_epoch: 1, anchor_hash: await removal.digest(chain[0]),
    nonce: 'a1'.repeat(16), issued: now, expires: now + 60000 };
  const read1 = await removal.makeRead({ ...base, after_epoch: 1, after_hash: base.anchor_hash }, unhex(seeds.device));
  const read2 = await removal.makeRead({ ...base, nonce: 'a2'.repeat(16), after_epoch: 9, after_hash: await removal.digest(chain[8]) }, unhex(seeds.device));
  const page1 = await removal.serveEvidence(archive, read1, now), page2 = await removal.serveEvidence(archive, read2, now);
  const delegation = await removal.makeDelegation({ v: 1, origin, binding: archive.binding, endpoint, anchor_epoch: 1, anchor_hash: base.anchor_hash,
    departure_id: 'b1'.repeat(16), created: now - 1000, deadline: now - 1000 + removal.LIFE,
    departure_key: hex(await publicKey('Ed25519', unhex(seeds.departure))) }, unhex(seeds.device));
  const leave = await removal.makeLeave({ ...base, nonce: 'a3'.repeat(16), departure_id: 'b1'.repeat(16), created: now - 1000, deadline: now - 1000 + removal.LIFE }, unhex(seeds.departure), delegation);
  const accepted = await removal.acceptLeave({ ...archive, lists: chain.slice(0, 9) }, leave, now, true, unhex(seeds.connector), async () => {});
  const frames: { id: string; value: unknown; canonical: string; hash: string }[] = [];
  async function frame(id: string, value: unknown) { frames.push({ id, value, canonical: hex(C(value)), hash: await removal.digest(value) }); }
  await frame('subscribe', { type: 'membership_removal_subscribe', capability: removal.CAPABILITY });
  await frame('ready', { type: 'membership_removal_ready', capability: removal.CAPABILITY });
  await frame('read_first', read1); await frame('read_resume', read2); await frame('page_first', page1); await frame('page_removed', page2);
  await frame('leave', leave); await frame('accepted', accepted);
  for (const status of ['pending', 'unsupported', 'evidence_required']) await frame(status, { ...accepted, status, receipt: null });
  await frame('delivery', { type: 'membership_leave_delivery', request: leave });
  await frame('commitment_publication', { type: 'membership_removal_commitment', commitment: archive.commitments[0] });
  await frame('commitment_recorded', await removal.recordCommitment(archive, { type: 'membership_removal_commitment', commitment: archive.commitments[0] }, async () => {}));
  await frame('containing_commitment_publication', { type: 'membership_removal_commitment', commitment: archive.commitments[1] });
  for (const code of Object.keys(removal.refusalStatus) as removal.Refused['code'][]) await frame(`refused_${code}`, await removal.refuseLeave(leave, code));
  await frame('read_departing', await removal.makeRead(read2.body, unhex(seeds.departure), delegation));
  await frame('recorded', { type: 'membership_leave_recorded', receipt: accepted.receipt });
  for (const code of removal.errorCodes) await frame(`error_${code}`, { type: 'membership_removal_error', code });
  const scope = { deviceId: '44444444-4444-4444-8444-444444444444', deviceGeneration: '33333333-3333-4333-8333-333333333333', capabilityRevision: 1 };
  const appFrames = removal.appOperations.map(operation => ({ kind: 'app_v3' as const, operation, request_id: 'd1'.repeat(16),
    scope: ['membership_leave', 'membership_leaves'].includes(operation) ? scope : null,
    body: operation === 'membership_leaves' ? {} : operation === 'membership_leaves_result' ? { endpoints: [endpoint] } : { endpoint }, preview: null }));
  const appNegative: { id: string; app: removal.LeaveApp; error: string }[] = [];
  for (const app of appFrames.filter(a => a.scope)) for (const field of ['deviceId', 'deviceGeneration']) {
    for (const [id, value] of Object.entries({ opaque: 'fixture-device', empty: '', compact: '44444444444444448444444444444444', version_zero: '44444444-4444-0444-8444-444444444444', version_six: '44444444-4444-6444-8444-444444444444', variant: '44444444-4444-4444-7444-444444444444', newline: scope.deviceId + '\n', whitespace: ' ' + scope.deviceId, null: null, number: 42 })) {
      appNegative.push({ id: `${app.operation}_${field}_${id}`, app: { ...app, scope: { ...app.scope!, [field]: value } }, error: 'invalid_shape' });
    }
  }
  const containingNegative: { id: string; page: removal.Page; error: string }[] = [];
  for (const [id, error, edit] of [
    ['missing', 'commitment_required', (p: removal.Page) => { p.commitment = null; }],
    ['forged', 'commitment_invalid', (p: removal.Page) => { p.commitment!.signature = '00'.repeat(64); }],
    ['wrong_hash', 'commitment_invalid', (p: removal.Page) => { p.commitment!.body.list_hash = '00'.repeat(32); }],
    ['wrong_final_list', 'commitment_invalid', (p: removal.Page) => { p.commitment = archive.commitments[0]; }],
  ] as const) {
    const page = structuredClone(page1); edit(page); containingNegative.push({ id, page, error });
  }
  const signatures = [
    { id: 'read', public_key: chain[0].body.devices.find(d => d.id === endpoint)!.sign_key, signature: read1.signature, payload: hex(cat(domain('membership-removal/read'), C(read1.body))) },
    { id: 'leave', public_key: delegation.body.departure_key, signature: leave.signature, payload: hex(cat(domain('membership-removal/leave'), C(leave.body))) },
    { id: 'accepted', public_key: chain[0].body.connector.sign_key, signature: accepted.receipt!.signature, payload: hex(cat(domain('membership-removal/leave-accepted'), C(accepted.receipt!.body))) },
    { id: 'delegation', public_key: chain[0].body.devices.find(d => d.id === endpoint)!.sign_key, signature: delegation.signature, payload: hex(cat(domain('membership-removal/self-leave-delegation'), C(delegation.body))) },
    { id: 'committed', public_key: chain[0].body.connector.sign_key, signature: archive.commitments[0].signature, payload: hex(cat(domain('membership-removal/committed-list'), C(archive.commitments[0].body))) },
  ];
  const negative: { id: string; page: removal.Page; error: string }[] = [];
  function bad(id: string, error: string, edit: (p: removal.Page) => void) { const page = structuredClone(page2); edit(page); negative.push({ id, page, error }); }
  bad('cancelled_candidate_no_commitment', 'commitment_required', p => { p.commitment = null; });
  bad('relay_forged_commitment', 'commitment_invalid', p => { p.commitment!.signature = '00'.repeat(64); });
  bad('commitment_wrong_hash', 'commitment_invalid', p => { p.commitment!.body.list_hash = '00'.repeat(32); });
  bad('commitment_wrong_binding', 'commitment_invalid', p => { p.commitment!.body.binding = 'gw-other'; });
  bad('commitment_wrong_epoch', 'commitment_invalid', p => { p.commitment!.body.epoch = 9; });
  bad('commitment_wrong_connector', 'commitment_invalid', p => { p.commitment!.body.connector_id = endpoint; });
  bad('signature_forged', 'invalid_signature', p => { p.lists[0].signature = '00'.repeat(64); });
  bad('wrong_nonce', 'cursor_mismatch', p => { p.request_nonce = 'ab'.repeat(16); });
  bad('wrong_endpoint', 'cursor_mismatch', p => { p.endpoint = chain[0].body.devices[0].id; });
  bad('wrong_anchor', 'cursor_mismatch', p => { p.anchor_hash = '00'.repeat(32); });
  bad('wrong_cursor', 'cursor_mismatch', p => { p.after_hash = '00'.repeat(32); });
  bad('wrong_binding', 'cursor_mismatch', p => { p.binding = 'gw-another'; });
  bad('trailing_post_removal', 'cursor_mismatch', p => { p.lists.push(chain[10]); });
  bad('missing_prefix', 'list_rollback', p => { p.lists = [chain[10]]; });
  bad('rollback', 'list_rollback', p => { p.lists = [chain[0]]; });
  bad('lying_more', 'cursor_mismatch', p => { p.more = true; });
  for (const [id, error, patch] of [
    ['owner_signed_wrong_previous', 'list_rollback', { previous: 'ee'.repeat(32) }],
    ['owner_signed_wrong_root', 'untrusted_signer', { owner_key: 'ee'.repeat(32) }],
    ['owner_signed_wrong_binding', 'list_rollback', { binding: 'gw-another' }],
    ['owner_signed_no_rotation', 'rotation_required', { connector: chain[8].body.connector }],
  ] as const) {
    const list = await signList({ ...chain[9].body, ...patch }, 'owner', unhex(seeds.owner));
    bad(id, error, p => { p.lists = [list]; });
  }
  const deviceSigned = await signList(chain[9].body, 'owner', unhex(seeds.device));
  bad('device_cannot_sign_removal', 'invalid_signature', p => { p.lists = [deviceSigned]; });
  return { warning: 'PUBLIC TEST MATERIAL ONLY. Fixed keys and nonces MUST NOT be used live.', version: removal.CAPABILITY,
    now, seeds, endpoint, archive, read1, read2, page1, page2, delegation, leave, accepted, frames, appFrames, appNegative, containingNegative, signatures, negative,
    departure: { created: now, deadline: now + removal.LIFE, max_attempts: 32, delays: [60000, 300000, 900000, 3600000, 21600000, 21600000] } };
}
if (import.meta.main) await Bun.write(new URL('../../vectors/membership-removal-v1.json', import.meta.url), JSON.stringify(await buildRemovalVectors(), null, 2) + '\n');
