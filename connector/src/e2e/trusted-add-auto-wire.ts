// SPDX-License-Identifier: MIT
// Pure r7 constructions using the connector crypto backend.
// This module grants no runtime capability, durable intent or membership.
// Failures propagate to the owning operation diagnostic boundary.
// Keep byte agreement pinned by the shared public protocol vectors.
import { timingSafeEqual } from 'node:crypto';
import { C, cat, hex, unhex, utf8, random, sha, hmac, extract, expand, sign, verify, aesSeal, aesOpen, parseCanonical } from './crypto';
import { exact, padded, unpad, verifyList, type Device, type DeviceList } from './wire';
import { verifyInvitation, verifyTrustedChain, type TrustedInvitation } from './trusted-add';
import { parseCode } from './trusted-add-code-wire';
import { checkCodeBody, verifyCodeMessage, type CodeOffer } from './trusted-add-code-wire';
import { checkProtocolTime, type ProtocolTimestampSource } from './protocol-time';

export type Body = Record<string, any>;
export interface SignedAuto { body: Body; signature: string }
export const MODE = { extension: 'trusted_add_auto_v1', revision: 7, confirmation: 'bearer_v1', capability: 'trusted_add_auto_v1_r7' } as const;
export const A7 = (label: string) => utf8(`UnboundChat/trusted_add_auto_v1/r7/${label}\0`);
export const RELAY_SUBSCRIBE = { type: 'add_auto_subscribe', revision: 7, confirmation: MODE.confirmation, capability: MODE.capability } as const;
export const RELAY_READY = { type: 'add_auto_ready', revision: 7, confirmation: MODE.confirmation, capability: MODE.capability, channels: ['ticket', 'status', 'survivor_evidence'], grouped: true } as const;
/** These frames grant nothing outside the existing authenticated C↔R socket. */
export function checkRelayNegotiation(frame: Body, direction: 'subscribe' | 'ready') {
  const expected = direction === 'subscribe' ? RELAY_SUBSCRIBE : RELAY_READY;
  exact(frame, Object.keys(expected)); correlate(frame, expected);
}
const prefix = 'extension revision confirmation capability group_id';
const record = 'origin locator record_id record_salt';
const context = `${prefix} binding pair_id offer_hash transcript_hash device predecessor_epoch predecessor_hash expires label_hash`;
// Exact flat schemas, mirrored in the normative extension. No r6 body is widened.
export const schemas = {
  'group-create': `${prefix} request r6_request`,
  'offer-request': `${prefix} ${record} binding requester action_id predecessor_epoch predecessor_hash owner_key admin issued expires r6_record r6_action_id`,
  offer: `${prefix} ${record} requester offer_action_id request_hash ticket_hash invitation issued expires commitment`,
  'group-ready': `${prefix} binding request_hash r6_offer_hash r7_offer_hash issued expires published`,
  ticket: `${prefix} ${record} ticket_id ticket_key bootstrap_enc issued expires`,
  'record-header': `${prefix} ${record} issued expires`,
  'ticket-request': `${prefix} origin ticket_id ticket_hash request_id device issued expires`,
  'ticket-result': `${prefix} request_id ticket_hash device offer offer_request`,
  'hpke-header': `${prefix} origin ticket_id request_id`,
  hello: `${prefix} pair_id offer_hash device device_nonce`,
  'auto-accept': context,
  'auto-approve': `${context} acceptance_hash`,
  // Also embedded as membership_plan.add_auto_start; the signed shape is unchanged.
  'plan-start': `${context} acceptance_hash approval_hash plan_id next_epoch`,
  'plan-binding': `${context} acceptance_hash approval_hash plan_id next_epoch plan_start_hash list_hash`,
  'commit-receipt': `${context} acceptance_hash approval_hash plan_id plan_binding_hash epoch list_hash state`,
  'device-label': `${prefix} binding pair_id transcript_hash device name platform`,
  'device-metadata': `${prefix} binding pair_id transcript_hash device name platform added_by added_at label_hash epoch list_hash`,
  device_added: `${prefix} binding pair_id transcript_hash device epoch list_hash added_at receipt_hash metadata_hash`,
  cancel: `${prefix} binding pair_id transcript_hash requester request_id reason`,
  'terminal-receipt': `${prefix} binding selected_revision pair_id offer_hash transcript_hash predecessor_epoch predecessor_hash plans state reason`,
  'evidence-request': `${prefix} binding pair_id transcript_hash device_id request_id recipient plan_id plan_start_hash predecessor_epoch predecessor_hash`,
  'evidence-result': `${prefix} request state missing_survivors acceptance approval start plan list receipt terminal label metadata event`,
} as const;
export type Kind = keyof typeof schemas | 'pair-transcript';
const transcriptKeys = 'v url binding mode pair_id issued expires connector_id connector_key_id connector_sign connector_enc owner_key device device_nonce connector_nonce revision confirmation capability group_id offer_hash';
const ids = new Set('group_id record_id record_salt requester action_id r6_action_id offer_action_id ticket_id request_id pair_id plan_id device_id added_by'.split(' '));
const hashes = new Set('predecessor_hash owner_key request_hash ticket_hash commitment transcript_hash offer_hash acceptance_hash approval_hash plan_binding_hash plan_start_hash list_hash label_hash receipt_hash metadata_hash r6_offer_hash r7_offer_hash ticket_key bootstrap_enc device_nonce'.split(' '));
export function bytes(v: unknown, n: number): asserts v is string {
  if (typeof v !== 'string' || !new RegExp(`^[0-9a-f]{${n * 2}}$`).test(v)) throw Error('invalid_shape');
}
function uint(v: unknown, min = 0) {
  if (!Number.isSafeInteger(v) || (v as number) < min || Object.is(v, -0)) throw Error('invalid_shape');
}
function binding(v: unknown) {
  if (typeof v !== 'string' || !/^gw-[a-zA-Z0-9_-]{1,80}$/.test(v)) throw Error('invalid_shape');
}
function origin(v: unknown) {
  if (typeof v !== 'string' || v.length > 2048 || !URL.canParse(v)) throw Error('invalid_shape');
  const u = new URL(v);
  if (u.protocol !== 'https:' || u.origin !== v || u.username || u.password || u.search || u.hash) throw Error('invalid_shape');
}
function recordShape(b: Body) {
  origin(b.origin); bytes(b.record_id, 16); bytes(b.record_salt, 16);
  if (typeof b.locator !== 'string' || !/^[A-HJ-NP-Z2-9]{2}$/.test(b.locator)) throw Error('invalid_shape');
}
function device(d: Device) {
  exact(d, ['id', 'key_id', 'sign_key', 'enc_key', 'admin']);
  bytes(d.id, 16); bytes(d.key_id, 16); bytes(d.sign_key, 32); bytes(d.enc_key, 32);
  if (d.admin !== false) throw Error('invalid_shape');
}
export function lifetime(b: Body, now = b.issued, source: ProtocolTimestampSource = 'peer') {
  uint(b.issued); uint(b.expires); uint(now);
  checkProtocolTime(b.issued, b.expires, now, source, 120000, 'pair_expired');
}
function mode(b: Body, transcript = false) {
  if ((!transcript && b.extension !== MODE.extension) || b.revision !== 7 || b.confirmation !== MODE.confirmation || b.capability !== MODE.capability) throw Error('unsupported_version');
  bytes(b.group_id, 16);
}
function namePlatform(b: Body) {
  if (typeof b.name !== 'string' || b.name.trim() !== b.name || /[\u0000-\u001f\u007f-\u009f]/u.test(b.name) || [...b.name].length < 1 || [...b.name].length > 64) throw Error('invalid_shape');
  if (!['android', 'ios', 'macos', 'windows', 'linux'].includes(b.platform)) throw Error('invalid_shape');
}
function invitationShape(i: TrustedInvitation) {
  exact(i, ['body', 'signature']); bytes(i.signature, 64);
  const b = i.body, q = b.qr;
  exact(b, ['extension', 'qr', 'owner_key', 'admin', 'epoch', 'list_hash']);
  exact(q, ['v', 'url', 'binding', 'mode', 'pair_id', 'secret', 'issued', 'expires', 'connector_id', 'connector_key_id', 'connector_sign', 'connector_enc']);
  if (b.extension !== 'trusted_add_v1' || b.admin !== false || q.v !== 1 || q.mode !== 'e2e_v1') throw Error('invalid_shape');
  bytes(b.owner_key, 32); bytes(b.list_hash, 32); uint(b.epoch, 1);
  if (b.epoch > 1024) throw Error('limit_exceeded');
  for (const k of ['pair_id', 'connector_id', 'connector_key_id'] as const) bytes(q[k], 16);
  for (const k of ['secret', 'connector_sign', 'connector_enc'] as const) bytes(q[k], 32);
  binding(q.binding); lifetime(q);
  if (typeof q.url !== 'string' || !URL.canParse(q.url)) throw Error('invalid_shape');
  const u = new URL(q.url);
  if (!['https:', 'wss:'].includes(u.protocol) || u.href !== q.url || u.username || u.password || u.search || u.hash || q.url.length > 2048) throw Error('invalid_shape');
  if (C(q).length > 8192 || C(i).length > 12288) throw Error('limit_exceeded');
}
/** Shape checks are deliberately distinct from state/authority verification. */
export function checkBody(kind: Kind, b: Body): void {
  if (kind === 'pair-transcript') {
    exact(b, transcriptKeys.split(' ')); mode(b, true);
    const { revision, confirmation, capability, group_id, offer_hash, owner_key, device: d, device_nonce, connector_nonce, ...q } = b;
    invitationShape({ body: { extension: 'trusted_add_v1', qr: { ...q, secret: '00'.repeat(32) } as any, owner_key, admin: false, epoch: 1, list_hash: '00'.repeat(32) }, signature: '00'.repeat(64) });
    device(d); bytes(device_nonce, 32); bytes(connector_nonce, 32); bytes(offer_hash, 32);
    if (b.connector_id === d.id || b.connector_key_id === d.key_id) throw Error('invalid_shape');
    return;
  }
  if (!Object.hasOwn(schemas, kind)) throw Error('unsupported_operation');
  exact(b, schemas[kind].split(' ')); mode(b);
  const nullable = (key: string) => ['cancel', 'terminal-receipt', 'evidence-request'].includes(kind) && ['pair_id', 'offer_hash', 'transcript_hash', 'plan_id', 'plan_start_hash'].includes(key);
  for (const [k, v] of Object.entries(b)) {
    if (v === null && nullable(k)) continue;
    if (ids.has(k)) bytes(v, 16);
    if (hashes.has(k)) bytes(v, 32);
    if (['issued', 'expires', 'added_at', 'missing_survivors'].includes(k)) uint(v);
    if (['predecessor_epoch', 'epoch', 'next_epoch'].includes(k)) uint(v, 1);
  }
  if ('binding' in b) binding(b.binding);
  if ('origin' in b) origin(b.origin);
  if ('record_salt' in b) recordShape(b);
  if ('device' in b) device(b.device);
  if ('issued' in b) lifetime(b);
  if ('name' in b) namePlatform(b);
  if (kind === 'offer-request') {
    if (b.admin !== false) throw Error('invalid_shape');
    exact(b.r6_record, record.split(' ')); recordShape(b.r6_record);
    if (b.origin !== b.r6_record.origin || b.locator !== b.r6_record.locator || b.record_id === b.r6_record.record_id || b.record_salt === b.r6_record.record_salt || b.action_id === b.r6_action_id) throw Error('scope_mismatch');
  }
  if (kind === 'group-create') {
    signedShape('offer-request', b.request);
    exact(b.r6_request, ['body', 'signature']); bytes(b.r6_request.signature, 64);
    checkCodeBody('offer-request', b.r6_request.body);
    correlate(b, { group_id: b.request.body.group_id });
  }
  if (kind === 'offer') { invitationShape(b.invitation); correlate(b, { issued: b.invitation.body.qr.issued, expires: b.invitation.body.qr.expires }); }
  if (kind === 'group-ready' && b.published !== true) throw Error('invalid_shape');
  if (kind === 'ticket-result') { signedShape('offer', b.offer); signedShape('offer-request', b.offer_request); }
  if (['plan-start', 'plan-binding'].includes(kind) && b.next_epoch !== b.predecessor_epoch + 1) throw Error('invalid_shape');
  if (kind === 'commit-receipt' && (b.state !== 'committed' || b.epoch !== b.predecessor_epoch + 1)) throw Error('invalid_shape');
  if (kind === 'cancel' && b.reason !== 'user_cancelled') throw Error('invalid_shape');
  if (kind === 'cancel' && b.pair_id === null && b.transcript_hash !== null) throw Error('invalid_shape');
  if (kind === 'terminal-receipt') {
    const reasons = { cancelled: 'user_cancelled', expired: 'pair_expired', stale: 'stale_epoch', failed: 'invalid_proof' };
    if (!Object.hasOwn(reasons, b.state) || reasons[b.state as keyof typeof reasons] !== b.reason || ![null, 6, 7].includes(b.selected_revision)) throw Error('invalid_shape');
    if (!Array.isArray(b.plans) || b.plans.length > 1) throw Error('invalid_shape');
    for (const p of b.plans) { exact(p, ['plan_id', 'plan_start_hash']); bytes(p.plan_id, 16); bytes(p.plan_start_hash, 32); }
    if (b.selected_revision === null) {
      if (b.pair_id !== null || b.offer_hash !== null || b.transcript_hash !== null || b.plans.length) throw Error('invalid_shape');
    } else if (b.pair_id === null || b.offer_hash === null) throw Error('invalid_shape');
    if (b.plans.length && (b.selected_revision !== 7 || b.transcript_hash === null)) throw Error('invalid_shape');
  }
  if (kind === 'evidence-request') {
    if (!['reserved', 'predecessor', 'proposal'].includes(b.recipient) || (b.plan_id === null) !== (b.plan_start_hash === null)) throw Error('invalid_shape');
  }
  if (kind === 'evidence-result') {
    checkBody('evidence-request', b.request);
    correlate(b, { group_id: b.request.group_id });
    if (!['pending', 'committed', 'noncommitted', 'unavailable'].includes(b.state) || b.missing_survivors > 33) throw Error('invalid_shape');
    for (const [key, k] of [['acceptance', 'auto-accept'], ['approval', 'auto-approve'], ['start', 'plan-start'], ['plan', 'plan-binding'], ['receipt', 'commit-receipt'], ['terminal', 'terminal-receipt'], ['label', 'device-label'], ['metadata', 'device-metadata'], ['event', 'device_added']] as const) if (b[key] !== null) signedShape(k, b[key]);
    const fields = ['acceptance', 'approval', 'start', 'plan', 'list', 'receipt', 'terminal', 'label', 'metadata', 'event'];
    if (b.state === 'committed') {
      if (fields.filter(k => k !== 'terminal').some(k => b[k] === null) || b.terminal !== null || b.missing_survivors !== 0) throw Error('invalid_shape');
      exact(b.list, ['body', 'signer', 'signature']); bytes(b.list.signature, 64);
    } else if (b.state === 'noncommitted') {
      if (b.terminal === null || fields.filter(k => !['terminal', 'start', 'plan'].includes(k)).some(k => b[k] !== null) || b.missing_survivors !== 0) throw Error('invalid_shape');
    } else if (fields.some(k => b[k] !== null) || b.state === 'unavailable' && b.missing_survivors !== 0) throw Error('invalid_shape');
  }
  if (C(b).length > (kind === 'evidence-result' ? 65536 : 32768)) throw Error('limit_exceeded');
}
export function signedShape(kind: Kind, m: SignedAuto) {
  exact(m, ['body', 'signature']); bytes(m.signature, 64); checkBody(kind, m.body);
}
export const hash = async (v: unknown) => hex(await sha(C(v)));
export function correlate(actual: Body, expected: Body) {
  for (const [k, v] of Object.entries(expected)) if (hex(C(actual[k])) !== hex(C(v))) throw Error('scope_mismatch');
}
export function signaturePayload(kind: Kind, body: Body, proof?: string) {
  checkBody(kind, body);
  if (kind === 'ticket-request') { bytes(proof, 32); return cat(A7(kind), C(body), unhex(proof)); }
  if (proof !== undefined || ['group-create', 'ticket', 'record-header', 'ticket-result', 'hpke-header', 'hello'].includes(kind)) throw Error('unsupported_operation');
  return cat(A7(kind), C(body));
}
export async function signMessage(kind: Kind, body: Body, seed: Uint8Array, proof?: string): Promise<SignedAuto> {
  const saved = parseCanonical(C(body));
  return { body: saved, signature: hex(await sign(seed, signaturePayload(kind, saved, proof))) };
}
export async function verifyMessage(kind: Kind, message: SignedAuto, key: string, proof?: string) {
  signedShape(kind, message); bytes(key, 32);
  if (!await verify(unhex(key), signaturePayload(kind, message.body, proof), unhex(message.signature))) throw Error('invalid_signature');
}
export function kdfContext(header: Body) {
  checkBody('record-header', header);
  const { extension, revision, confirmation, capability, group_id, origin, locator, record_salt } = header;
  return { extension, revision, confirmation, capability, group_id, origin, locator, record_salt };
}
export async function deriveCodeKey(code: string, ctx: Body) {
  exact(ctx, `${prefix} origin locator record_salt`.split(' ')); mode(ctx); origin(ctx.origin); bytes(ctx.record_salt, 16);
  const parsed = await parseCode(code);
  if (ctx.locator !== parsed.locator) throw Error('scope_mismatch');
  return expand(await extract(await sha(cat(A7('code-salt'), C(ctx))), utf8(parsed.secret)), A7('code-key'), 32);
}
export async function sealRecord(code: string, ticket: Body, nonce = random(12)) {
  checkBody('ticket', ticket); if (nonce.length !== 12) throw Error('invalid_shape');
  const { ticket_id, ticket_key, bootstrap_enc, ...header } = ticket;
  checkBody('record-header', header);
  return { header, nonce: hex(nonce), ciphertext: hex(await aesSeal(await deriveCodeKey(code, kdfContext(header)), nonce, C(header), padded(ticket, 16384))) };
}
export async function openRecord(code: string, r: Body, expectedOrigin: string, now: number) {
  exact(r, ['header', 'nonce', 'ciphertext']); checkBody('record-header', r.header); lifetime(r.header, now);
  bytes(r.nonce, 12); bytes(r.ciphertext, 16400);
  if (r.header.origin !== expectedOrigin) throw Error('scope_mismatch');
  const t = unpad(await aesOpen(await deriveCodeKey(code, kdfContext(r.header)), unhex(r.nonce), C(r.header), unhex(r.ciphertext)));
  checkBody('ticket', t); correlate(t, r.header); lifetime(t, now); return t;
}
export async function commitment(base: Body, nonce: string) {
  checkBody('offer', { ...base, commitment: '00'.repeat(32) }); bytes(nonce, 32);
  return hex(await sha(cat(A7('commitment'), C({ offer: base, connector_nonce: nonce }))));
}
export async function transcript(offer: SignedAuto, d: Device, deviceNonce: string, connectorNonce: string) {
  signedShape('offer', offer);
  const { commitment: saved, ...base } = offer.body;
  if (saved !== await commitment(base, connectorNonce)) throw Error('commitment_mismatch');
  const { secret, ...q } = offer.body.invitation.body.qr;
  const t = { ...q, owner_key: offer.body.invitation.body.owner_key, device: d, device_nonce: deviceNonce, connector_nonce: connectorNonce, revision: 7, confirmation: MODE.confirmation, capability: MODE.capability, group_id: offer.body.group_id, offer_hash: await hash(offer) };
  checkBody('pair-transcript', t); return t;
}
export async function pairValues(t: Body, secret: string) {
  checkBody('pair-transcript', t); bytes(secret, 32);
  const th = await sha(C(t));
  return { transcript_hash: hex(th), device_proof: hex(await hmac(unhex(secret), cat(A7('pair-device'), th))), connector_proof: hex(await hmac(unhex(secret), cat(A7('pair-connector'), th))) };
}
export async function ticketProof(key: string, body: Body) {
  bytes(key, 32); checkBody('ticket-request', body);
  return hex(await hmac(unhex(key), cat(A7('ticket-redeem'), C(body))));
}
export async function ticketResultMac(key: string, body: Body) {
  bytes(key, 32); checkBody('ticket-result', body);
  return hex(await hmac(unhex(key), cat(A7('ticket-result-mac'), C(body))));
}
/** Complete B's pre-hello gate using only delivered evidence and its saved chain. */
export async function verifyTicketResult(result: Body, ticket: Body, request: SignedAuto, chain: DeviceList[], now: number) {
  exact(result, ['body', 'mac']); bytes(result.mac, 32);
  checkBody('ticket', ticket); signedShape('ticket-request', request);
  checkBody('ticket-result', result.body);
  correlate(result.body, { ...MODE, group_id: ticket.group_id, request_id: request.body.request_id, ticket_hash: await hash(ticket), device: request.body.device });
  if (!timingSafeEqual(unhex(result.mac), unhex(await ticketResultMac(ticket.ticket_key, result.body)))) throw Error('invalid_proof');
  await verifyOffer(result.body.offer, result.body.offer_request, ticket, chain, now);
}
export async function verifyTicketRequest(request: SignedAuto, proof: string, ticket: Body, now: number) {
  checkBody('ticket', ticket); lifetime(ticket, now, 'self');
  const b = request.body;
  await verifyMessage('ticket-request', request, b.device.sign_key, proof);
  correlate(b, { ...MODE, group_id: ticket.group_id, origin: ticket.origin, ticket_id: ticket.ticket_id, ticket_hash: await hash(ticket), issued: ticket.issued, expires: ticket.expires });
  bytes(proof, 32);
  if (!timingSafeEqual(unhex(proof), unhex(await ticketProof(ticket.ticket_key, b)))) throw Error('invalid_proof');
}
export function ticketHpkeContext(direction: 'request' | 'result', ticketHash: string, header: Body) {
  checkBody('hpke-header', header); bytes(ticketHash, 32);
  if (!['request', 'result'].includes(direction)) throw Error('invalid_shape');
  return { info: cat(A7(`ticket-${direction}`), unhex(ticketHash)), aad: C(header) };
}
export async function evidenceHpkeContext(request: SignedAuto) {
  signedShape('evidence-request', request);
  return { info: cat(A7('evidence-response'), await sha(C(request))), aad: C(request.body) };
}
/** Includes the length prefix; do not round up an already fitting bucket. */
export function evidenceBucket(result: unknown): number {
  const required = 4 + C(result).length;
  let bucket = 1024;
  while (bucket < required && bucket < 131072) bucket *= 2;
  if (required > bucket) throw Error('limit_exceeded');
  return bucket;
}
export async function verifyCreation(group: Body, predecessor: DeviceList, authenticatedRequester: string, now: number) {
  checkBody('group-create', group);
  const r = group.request.body, old = predecessor.body;
  lifetime(r, now);
  await verifyMessage('offer-request', group.request, old.owner_key);
  await verifyCodeMessage('offer-request', group.r6_request, old.owner_key);
  correlate(r, { binding: old.binding, requester: authenticatedRequester, predecessor_epoch: old.epoch, predecessor_hash: await hash(predecessor), owner_key: old.owner_key });
  if (!old.devices.some(d => d.id === authenticatedRequester && d.admin)) throw Error('untrusted_signer');
  correlate(group.r6_request.body, { extension: 'trusted_add_code_v1', revision: 6, ...r.r6_record, binding: r.binding, requester: r.requester, clientActionId: r.r6_action_id, epoch: r.predecessor_epoch, list_hash: r.predecessor_hash, owner_key: r.owner_key, admin: false });
}
export async function verifyOffer(offer: SignedAuto, request: SignedAuto, ticket: Body, chain: DeviceList[], now: number) {
  const b = offer.body, i = b.invitation;
  signedShape('offer', offer); checkBody('ticket', ticket);
  await verifyInvitation(i, now); lifetime(b, now); lifetime(request.body, now);
  await verifyTrustedChain(i, chain);
  await verifyMessage('offer-request', request, i.body.owner_key);
  await verifyMessage('offer', offer, i.body.qr.connector_sign);
  correlate(b, { ...MODE, group_id: ticket.group_id, origin: ticket.origin, locator: ticket.locator, record_id: ticket.record_id, record_salt: ticket.record_salt, ticket_hash: await hash(ticket), request_hash: await hash(request), requester: request.body.requester, offer_action_id: request.body.action_id, issued: ticket.issued, expires: ticket.expires });
  correlate(request.body, { ...MODE, group_id: b.group_id, origin: b.origin, locator: b.locator, record_id: b.record_id, record_salt: b.record_salt, binding: i.body.qr.binding, predecessor_epoch: i.body.epoch, predecessor_hash: i.body.list_hash, owner_key: i.body.owner_key, issued: b.issued, expires: b.expires });
  const a = chain.at(-1)!.body.devices.find(d => d.id === b.requester);
  if (!a?.admin) throw Error('untrusted_signer');
}
export async function verifyGroupReady(ready: SignedAuto, request: SignedAuto, offer: SignedAuto, sibling: CodeOffer, now: number) {
  const q = offer.body.invitation.body.qr;
  await verifyMessage('group-ready', ready, q.connector_sign); lifetime(ready.body, now);
  await verifyMessage('offer', offer, q.connector_sign);
  await verifyMessage('offer-request', request, offer.body.invitation.body.owner_key);
  await verifyCodeMessage('offer', sibling, q.connector_sign);
  await verifyInvitation(sibling.body.invitation, now);
  correlate(ready.body, { ...MODE, group_id: request.body.group_id, binding: q.binding, request_hash: await hash(request), r6_offer_hash: await hash(sibling), r7_offer_hash: await hash(offer), issued: q.issued, expires: q.expires, published: true });
  correlate(offer.body, { group_id: request.body.group_id, request_hash: await hash(request), issued: request.body.issued, expires: request.body.expires });
  correlate(sibling.body, { ...request.body.r6_record, requester: request.body.requester, offer_action_id: request.body.r6_action_id });
  const sq = sibling.body.invitation.body.qr;
  correlate(sibling.body.invitation.body, { owner_key: request.body.owner_key, epoch: request.body.predecessor_epoch, list_hash: request.body.predecessor_hash, admin: false });
  correlate(sq, { binding: q.binding, issued: q.issued, expires: q.expires, connector_id: q.connector_id, connector_key_id: q.connector_key_id, connector_sign: q.connector_sign, connector_enc: q.connector_enc });
  if (sq.pair_id === q.pair_id || sq.secret === q.secret || sibling.body.ticket_hash === offer.body.ticket_hash) throw Error('scope_mismatch');
}
export async function verifyPairProof(p: Body, offer: SignedAuto, d: Device, nonce: string, now: number, source: ProtocolTimestampSource = 'peer') {
  checkProof(p);
  lifetime(offer.body, now, source);
  await verifyMessage('offer', offer, offer.body.invitation.body.qr.connector_sign);
  await verifyInvitation(offer.body.invitation, now, source);
  const t = p.transcript;
  correlate(t, await transcript(offer, d, nonce, t.connector_nonce));
  const values = await pairValues(t, offer.body.invitation.body.qr.secret);
  for (const k of ['device_proof', 'connector_proof'] as const) {
    bytes(p[k], 32);
    if (!timingSafeEqual(unhex(p[k]), unhex(values[k]))) throw Error('invalid_proof');
  }
  await verifyMessage('pair-transcript', { body: t, signature: p.device_signature }, d.sign_key);
  await verifyMessage('pair-transcript', { body: t, signature: p.connector_signature }, t.connector_sign);
  return values.transcript_hash;
}
export function checkProof(p: Body, challenge = false) {
  exact(p, challenge ? ['transcript', 'connector_proof', 'connector_signature'] : ['transcript', 'device_proof', 'connector_proof', 'device_signature', 'connector_signature']);
  checkBody('pair-transcript', p.transcript); bytes(p.connector_proof, 32); bytes(p.connector_signature, 64);
  if (!challenge) { bytes(p.device_proof, 32); bytes(p.device_signature, 64); }
}
export function checkPacket(p: Body, direction: 'request' | 'result') {
  exact(p, ['header', 'enc', 'ciphertext']); checkBody('hpke-header', p.header); bytes(p.enc, 32);
  bytes(p.ciphertext, direction === 'request' ? 4112 : 32784);
}
export async function acceptanceContext(offer: SignedAuto, t: Body, label: SignedAuto) {
  correlate(t, await transcript(offer, t.device, t.device_nonce, t.connector_nonce));
  const i = offer.body.invitation.body;
  await verifyMessage('device-label', label, t.device.sign_key);
  correlate(label.body, { ...MODE, group_id: t.group_id, binding: t.binding, pair_id: t.pair_id, transcript_hash: await hash(t), device: t.device });
  return { ...MODE, group_id: t.group_id, binding: t.binding, pair_id: t.pair_id, offer_hash: t.offer_hash, transcript_hash: await hash(t), device: t.device, predecessor_epoch: i.epoch, predecessor_hash: i.list_hash, expires: t.expires, label_hash: await hash(label) };
}
export async function verifyAuthorization(acceptance: SignedAuto, approval: SignedAuto, offer: SignedAuto, t: Body, label: SignedAuto, now: number) {
  lifetime(offer.body, now);
  const ctx = await acceptanceContext(offer, t, label);
  await verifyMessage('auto-accept', acceptance, t.device.sign_key); correlate(acceptance.body, ctx);
  await verifyMessage('auto-approve', approval, t.owner_key); correlate(approval.body, { ...ctx, acceptance_hash: await hash(acceptance) });
  return ctx;
}
/** Historical verification deliberately does not require an unexpired secret. */
export async function verifyCommit(receipt: SignedAuto, plan: SignedAuto, start: SignedAuto, acceptance: SignedAuto, approval: SignedAuto, predecessor: DeviceList, successor: DeviceList) {
  const p = plan.body, key = predecessor.body.connector.sign_key;
  await verifyMessage('plan-binding', plan, key); await verifyMessage('commit-receipt', receipt, key);
  await verifyMessage('plan-start', start, key);
  const { plan_start_hash, list_hash, ...startBody } = p;
  correlate(start.body, startBody);
  if (plan_start_hash !== await hash(start)) throw Error('scope_mismatch');
  await verifyMessage('auto-accept', acceptance, p.device.sign_key);
  await verifyMessage('auto-approve', approval, predecessor.body.owner_key);
  const ctx = Object.fromEntries(context.split(' ').map(k => [k, p[k]]));
  correlate(acceptance.body, ctx); correlate(approval.body, { ...ctx, acceptance_hash: await hash(acceptance) });
  correlate(p, { acceptance_hash: await hash(acceptance), approval_hash: await hash(approval), binding: predecessor.body.binding, predecessor_epoch: predecessor.body.epoch, predecessor_hash: await hash(predecessor), list_hash: await hash(successor) });
  correlate(receipt.body, { ...ctx, acceptance_hash: p.acceptance_hash, approval_hash: p.approval_hash, plan_id: p.plan_id, plan_binding_hash: await hash(plan), epoch: p.next_epoch, list_hash: p.list_hash, state: 'committed' });
  await verifyList(successor, predecessor.body.owner_key, predecessor);
  const old = predecessor.body, next = successor.body;
  if (old.devices.some(d => d.id === p.device.id) || next.connector.id !== old.connector.id || next.connector.admin !== old.connector.admin || next.devices.length !== old.devices.length + 1) throw Error('scope_mismatch');
  for (const d of old.devices) {
    const n = next.devices.find(n => n.id === d.id);
    if (!n || n.sign_key !== d.sign_key || n.admin !== d.admin) throw Error('scope_mismatch');
  }
  const added = next.devices.find(d => d.id === p.device.id);
  if (!added) throw Error('scope_mismatch'); correlate(added, p.device);
}
export async function verifyTerminal(terminal: SignedAuto, start: SignedAuto, connectorKey: string) {
  await verifyMessage('terminal-receipt', terminal, connectorKey);
  await verifyMessage('plan-start', start, connectorKey);
  const p = start.body;
  correlate(terminal.body, { ...MODE, group_id: p.group_id, binding: p.binding, selected_revision: 7, pair_id: p.pair_id, offer_hash: p.offer_hash, transcript_hash: p.transcript_hash, predecessor_epoch: p.predecessor_epoch, predecessor_hash: p.predecessor_hash, plans: [{ plan_id: p.plan_id, plan_start_hash: await hash(start) }] });
}
export async function verifyEvent(event: SignedAuto, metadata: SignedAuto, label: SignedAuto, receipt: SignedAuto, requester: string, issued: number, connectorKey: string) {
  const r = receipt.body, m = metadata.body;
  await verifyMessage('commit-receipt', receipt, connectorKey);
  await verifyMessage('device-metadata', metadata, connectorKey); await verifyMessage('device_added', event, connectorKey);
  await verifyMessage('device-label', label, r.device.sign_key);
  const ctx = { ...MODE, group_id: r.group_id, binding: r.binding, pair_id: r.pair_id, transcript_hash: r.transcript_hash, device: r.device };
  correlate(label.body, ctx);
  correlate(m, { ...ctx, name: label.body.name, platform: label.body.platform, added_by: requester, label_hash: r.label_hash, epoch: r.epoch, list_hash: r.list_hash });
  if (await hash(label) !== m.label_hash || m.added_at < issued || m.added_at >= r.expires) throw Error('scope_mismatch');
  correlate(event.body, { ...ctx, epoch: r.epoch, list_hash: r.list_hash, added_at: m.added_at, receipt_hash: await hash(receipt), metadata_hash: await hash(metadata) });
}
