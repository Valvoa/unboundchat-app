// Pure revision-6 constructions. Callers own durable consent, deadlines and I/O.
// Failures propagate to the operation's structured diagnostic boundary.
import { C, cat, hex, unhex, utf8, random, sha, hmac, extract, expand, sign, verify, aesSeal, aesOpen, parseCanonical } from './crypto';
import { exact, padded, unpad, type Device } from './protocol';
import { verifyInvitation, type TrustedInvitation } from './trusted-add';
import { checkProtocolTime } from './protocol-time';

export const CODE_ALPHABET = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
export const E = (label: string) => utf8(`UnboundChat/trusted_add_code_v1/r6/${label}\0`);
type Body = Record<string, any>;
export interface RecordBinding { origin: string; locator: string; record_id: string; record_salt: string }
export interface CodeTicket extends RecordBinding { extension: 'trusted_add_code_v1'; revision: 6; ticket_id: string; ticket_key: string; bootstrap_enc: string; issued: number; expires: number }
export interface RecordHeader extends RecordBinding { extension: 'trusted_add_code_v1'; revision: 6; issued: number; expires: number }
export interface RendezvousRecord { header: RecordHeader; nonce: string; ciphertext: string }
export interface CodeOfferBase extends RecordBinding { extension: 'trusted_add_code_v1'; revision: 6; requester: string; offer_action_id: string; ticket_hash: string; invitation: TrustedInvitation }
export interface CodeOffer { body: CodeOfferBase & { sas_commitment: string }; signature: string }
export interface SignedCodeMessage { body: Body; signature: string }

function bytes(v: unknown, n: number): asserts v is string {
  if (typeof v !== 'string' || v.length !== 2 * n || !new RegExp(`^[0-9a-f]{${2 * n}}$`).test(v)) throw Error('invalid_shape');
}
function integer(v: unknown, min = 0): asserts v is number {
  if (!Number.isSafeInteger(v) || (v as number) < min || Object.is(v, -0)) throw Error('invalid_shape');
}
function symbols(s: unknown, n: number): asserts s is string {
  if (typeof s !== 'string' || s.length !== n || [...s].some(c => !CODE_ALPHABET.includes(c))) throw Error('invalid_code');
}
function version(b: Body) {
  if (b.extension !== 'trusted_add_code_v1' || b.revision !== 6) throw Error('unsupported_version');
}
function origin(s: unknown) {
  if (typeof s !== 'string' || s.length > 2048 || !/^https:\/\//.test(s)) throw Error('invalid_shape');
  if (!URL.canParse(s)) throw Error('invalid_shape');
  const u = new URL(s);
  if (u.origin !== s || u.username || u.password || u.pathname !== '/' || u.search || u.hash) throw Error('invalid_shape');
}
function binding(s: unknown) {
  if (typeof s !== 'string' || !s.startsWith('gw-') || s.length < 4 || s.length > 83 || /[^a-zA-Z0-9_-]/.test(s.slice(3))) throw Error('invalid_shape');
}
function recordBinding(b: Body) { origin(b.origin); symbols(b.locator, 2); bytes(b.record_id, 16); bytes(b.record_salt, 16); }
function device(d: Device) {
  exact(d, ['id', 'key_id', 'sign_key', 'enc_key', 'admin']);
  bytes(d.id, 16); bytes(d.key_id, 16); bytes(d.sign_key, 32); bytes(d.enc_key, 32);
  if (d.admin !== false) throw Error('invalid_shape');
}
function lifetime(b: Body, now?: number) {
  integer(b.issued); integer(b.expires);
  if (now !== undefined) integer(now);
  checkProtocolTime(b.issued, b.expires, now ?? b.issued, 'peer');
}
const bindingKeys = 'origin locator record_id record_salt';
const prefix = 'extension revision';
const schemas = {
  'offer-request': `${prefix} ${bindingKeys} binding requester clientActionId epoch list_hash owner_key admin`,
  offer: `${prefix} ${bindingKeys} requester offer_action_id ticket_hash invitation sas_commitment`,
  'ticket-redeem-signature': `${prefix} origin ticket_id ticket_hash request_id device issued expires`,
  'pair-transcript': `${prefix} offer_hash invitation_hash sas_commitment transcript`,
  ready: `${prefix} pair_id offer_hash transcript_hash device_id displayed`,
  'joiner-comparison': `${prefix} binding pair_id offer_action_id confirmation_action_id requester offer_hash invitation_hash sas_commitment transcript_hash device owner_key epoch list_hash expires confirmed`,
  approve: `${prefix} binding pair_id offer_action_id approval_action_id requester offer_hash invitation_hash transcript_hash b_confirmation_hash device owner_key epoch list_hash issued expires confirmed`,
  'plan-binding': `${prefix} binding plan_id pair_id offer_hash invitation_hash transcript_hash approval_hash b_confirmation_hash predecessor_epoch predecessor_hash next_epoch device expires`,
  'commit-receipt': `${prefix} binding pair_id offer_hash invitation_hash transcript_hash b_confirmation_hash approval_hash plan_id plan_binding_hash predecessor_epoch predecessor_hash device_id epoch list_hash state`,
  'join-status': `${prefix} binding pair_id offer_hash transcript_hash device_id request_id`,
  'survivor-evidence-request': `${prefix} binding pair_id offer_hash plan_id plan_binding_hash predecessor_epoch predecessor_hash device_id request_id recipient`,
  'survivor-evidence-result': `${prefix} request result plan_binding list receipt terminal`,
  abort: `${prefix} pair_id offer_hash transcript_hash reason`,
  'terminal-receipt': `${prefix} binding pair_id offer_hash invitation_hash transcript_hash predecessor_epoch predecessor_hash plans state reason`,
} as const;
export type SignatureKind = keyof typeof schemas;
// This slice implements the termination causes named by §15. Extending this
// allowlist requires protocol review; exception messages are never reasons.
export const TERMINAL_REASONS = ['user_cancelled', 'sas_mismatch', 'pair_expired', 'stale_epoch', 'invalid_proof'] as const;
const idFields = new Set('requester clientActionId pair_id offer_action_id confirmation_action_id approval_action_id ticket_id request_id device_id plan_id record_id'.split(' '));
const hashFields = new Set('ticket_hash offer_hash invitation_hash sas_commitment transcript_hash b_confirmation_hash approval_hash plan_binding_hash predecessor_hash list_hash owner_key'.split(' '));

/** Checks exact wire shape; does not authorize a state transition or consent. */
export function checkCodeBody(kind: SignatureKind, b: Body): void {
  if (!Object.hasOwn(schemas, kind)) throw Error('unsupported_operation');
  exact(b, schemas[kind].split(' ')); version(b);
  for (const [k, v] of Object.entries(b)) {
    if (idFields.has(k)) bytes(v, 16);
    if (hashFields.has(k)) {
      if (v === null && k === 'transcript_hash' && ['join-status', 'abort', 'terminal-receipt'].includes(kind)) continue;
      bytes(v, 32);
    }
    if (['epoch', 'predecessor_epoch', 'next_epoch'].includes(k)) integer(v, 1);
    if (['issued', 'expires'].includes(k)) integer(v);
  }
  if ('binding' in b) binding(b.binding);
  if ('device' in b) device(b.device);
  if ('origin' in b) origin(b.origin);
  if ('record_salt' in b) recordBinding(b);
  if ('issued' in b) lifetime(b);
  if ('confirmed' in b && b.confirmed !== true || 'displayed' in b && b.displayed !== true || 'admin' in b && b.admin !== false) throw Error('invalid_shape');
  if (kind === 'offer') invitationShape(b.invitation);
  if (kind === 'pair-transcript') frozenTranscript(b.transcript);
  if (kind === 'plan-binding' && b.next_epoch !== b.predecessor_epoch + 1) throw Error('invalid_shape');
  if (kind === 'commit-receipt' && (b.state !== 'committed' || b.epoch !== b.predecessor_epoch + 1)) throw Error('invalid_shape');
  if (kind === 'survivor-evidence-request' && !['predecessor', 'proposal'].includes(b.recipient)) throw Error('invalid_shape');
  if (kind === 'survivor-evidence-result') {
    checkCodeBody('survivor-evidence-request', b.request);
    if (!['pending', 'committed', 'noncommitted', 'unavailable'].includes(b.result)) throw Error('invalid_shape');
    for (const [key, k] of [['plan_binding', 'plan-binding'], ['receipt', 'commit-receipt'], ['terminal', 'terminal-receipt']] as const) {
      if (b[key] !== null) signedShape(k, b[key]);
    }
    if (b.result === 'committed') {
      if (!b.plan_binding || !b.list || !b.receipt || b.terminal !== null) throw Error('invalid_shape');
    } else if (b.result === 'noncommitted') {
      if (!b.plan_binding || !b.terminal || b.list !== null || b.receipt !== null) throw Error('invalid_shape');
    } else if (['plan_binding', 'list', 'receipt', 'terminal'].some(k => b[k] !== null)) throw Error('invalid_shape');
    if (b.list !== null) { exact(b.list, ['body', 'signer', 'signature']); bytes(b.list.signature, 64); }
  }
  if (kind === 'abort' && !['user_cancelled', 'sas_mismatch'].includes(b.reason)) throw Error('invalid_shape');
  if (kind === 'terminal-receipt') {
    if (!['cancelled', 'expired', 'stale', 'failed'].includes(b.state) || !TERMINAL_REASONS.includes(b.reason)) throw Error('invalid_shape');
    if (!Array.isArray(b.plans) || b.plans.length > 1) throw Error('invalid_shape');
    for (const p of b.plans) { exact(p, ['plan_id', 'plan_binding_hash']); bytes(p.plan_id, 16); bytes(p.plan_binding_hash, 32); }
  }
  const size = C(b).length;
  if (kind === 'survivor-evidence-result' && size > 49152) throw Error('limit_exceeded');
}
function signedShape(kind: SignatureKind, message: SignedCodeMessage) {
  exact(message, ['body', 'signature']); bytes(message.signature, 64); checkCodeBody(kind, message.body);
  const limit = kind === 'join-status' ? 1024 : kind === 'survivor-evidence-request' ? 2048 : kind === 'survivor-evidence-result' ? 49152 : Infinity;
  if (C(message).length > limit) throw Error('limit_exceeded');
}
function invitationShape(i: TrustedInvitation) {
  exact(i, ['body', 'signature']); bytes(i.signature, 64);
  const b = i.body, q = b.qr;
  exact(b, ['extension', 'qr', 'owner_key', 'admin', 'epoch', 'list_hash']);
  exact(q, ['v', 'url', 'binding', 'mode', 'pair_id', 'secret', 'issued', 'expires', 'connector_id', 'connector_key_id', 'connector_sign', 'connector_enc']);
  if (b.extension !== 'trusted_add_v1' || b.admin !== false || q.v !== 1 || q.mode !== 'e2e_v1') throw Error('invalid_shape');
  bytes(b.owner_key, 32); bytes(b.list_hash, 32); integer(b.epoch, 1);
  if (b.epoch > 1024) throw Error('limit_exceeded');
  for (const k of ['pair_id', 'connector_id', 'connector_key_id'] as const) bytes(q[k], 16);
  for (const k of ['secret', 'connector_sign', 'connector_enc'] as const) bytes(q[k], 32);
  binding(q.binding);
  if (typeof q.url !== 'string' || !URL.canParse(q.url)) throw Error('invalid_shape');
  const url = new URL(q.url);
  if (!['https:', 'wss:'].includes(url.protocol) || url.href !== q.url || url.username || url.password || url.search || url.hash || q.url.length > 2048) throw Error('invalid_shape');
  lifetime(q);
  if (C(q).length > 8192 || C(i).length > 12288) throw Error('limit_exceeded');
}
function frozenTranscript(t: Body) {
  exact(t, ['v', 'url', 'binding', 'mode', 'pair_id', 'issued', 'expires', 'connector_id', 'connector_key_id', 'connector_sign', 'connector_enc', 'owner_key', 'device', 'device_nonce', 'connector_nonce']);
  const { owner_key, device: d, device_nonce, connector_nonce, ...q } = t;
  invitationShape({ body: { extension: 'trusted_add_v1', qr: { ...q, secret: '00'.repeat(32) } as any, owner_key, admin: false, epoch: 1, list_hash: '00'.repeat(32) }, signature: '00'.repeat(64) });
  device(d); bytes(device_nonce, 32); bytes(connector_nonce, 32);
  if (t.connector_id === d.id || t.connector_key_id === d.key_id) throw Error('invalid_shape');
}

/** Canonical signing bytes for all extension signatures; ticket proof is raw. */
export function codeSignaturePayload(kind: SignatureKind, body: Body, proof?: string): Uint8Array {
  checkCodeBody(kind, body);
  if (kind === 'ticket-redeem-signature') { bytes(proof, 32); return cat(E(kind), C(body), unhex(proof)); }
  if (proof !== undefined) throw Error('invalid_shape');
  return cat(E(kind), C(body));
}
export async function signCodeMessage(kind: SignatureKind, body: Body, seed: Uint8Array, proof?: string): Promise<SignedCodeMessage> {
  const saved = parseCanonical(C(body));
  signedShape(kind, { body: saved, signature: '00'.repeat(64) });
  return { body: saved, signature: hex(await sign(seed, codeSignaturePayload(kind, saved, proof))) };
}
export async function verifyCodeMessage(kind: SignatureKind, message: SignedCodeMessage, publicKey: string, proof?: string): Promise<void> {
  signedShape(kind, message); bytes(publicKey, 32);
  if (!await verify(unhex(publicKey), codeSignaturePayload(kind, message.body, proof), unhex(message.signature))) throw Error('invalid_signature');
}
export const codeHash = async (value: unknown) => hex(await sha(C(value)));
export async function codeChecksum(data: string): Promise<string> {
  symbols(data, 15); return CODE_ALPHABET[(await sha(cat(E('checksum'), utf8(data))))[0] >>> 3];
}
/** Fifteen independent five-bit samples; masking is unbiased for 32 symbols. */
export async function generateCode(): Promise<string> { return codeFromEntropy(random(15)); }
/** Deterministic construction for public fixtures. Production uses generateCode. */
export async function codeFromEntropy(entropy: Uint8Array): Promise<string> {
  if (entropy.length !== 15) throw Error('invalid_shape');
  const data = [...entropy].map(x => CODE_ALPHABET[x & 31]).join('');
  return data + await codeChecksum(data);
}
export async function parseCode(input: string): Promise<{ canonical: string; locator: string; secret: string; display: string }> {
  if (typeof input !== 'string' || /[^a-zA-Z2-9 -]/.test(input)) throw Error('invalid_code');
  const canonical = input.replace(/[ -]/g, '').toUpperCase(); symbols(canonical, 16);
  if (await codeChecksum(canonical.slice(0, 15)) !== canonical[15]) throw Error('bad_checksum');
  return { canonical, locator: canonical.slice(0, 2), secret: canonical.slice(2, 15), display: canonical.match(/.{4}/g)!.join('-') };
}
export async function codeKdfContext(code: string, context: Body): Promise<Uint8Array> {
  exact(context, ['origin', 'locator', 'revision', 'record_salt']);
  origin(context.origin); symbols(context.locator, 2); bytes(context.record_salt, 16);
  if (context.revision !== 6) throw Error('unsupported_version');
  if ((await parseCode(code)).locator !== context.locator) throw Error('scope_mismatch');
  return C(context);
}
export async function deriveCodeKey(code: string, context: Body): Promise<Uint8Array> {
  const encoded = await codeKdfContext(code, context), parsed = await parseCode(code);
  return expand(await extract(await sha(cat(E('code-salt'), encoded)), utf8(parsed.secret)), E('code-key'), 32);
}
function checkTicket(ticket: CodeTicket, now?: number) {
  exact(ticket, [...bindingKeys.split(' '), 'extension', 'revision', 'ticket_id', 'ticket_key', 'bootstrap_enc', 'issued', 'expires']);
  version(ticket); recordBinding(ticket); bytes(ticket.ticket_id, 16); bytes(ticket.ticket_key, 32); bytes(ticket.bootstrap_enc, 32); lifetime(ticket, now);
}
function checkHeader(h: RecordHeader, now?: number) {
  exact(h, [...bindingKeys.split(' '), 'extension', 'revision', 'issued', 'expires']); version(h); recordBinding(h); lifetime(h, now);
}
const kdfContext = (h: RecordHeader) => ({ origin: h.origin, locator: h.locator, revision: h.revision, record_salt: h.record_salt });
function correlate(actual: Body, expected: Body) {
  for (const [k, v] of Object.entries(expected)) if (hex(C(actual[k])) !== hex(C(v))) throw Error('scope_mismatch');
}
export function codeRecordAad(header: RecordHeader): Uint8Array { checkHeader(header); return C(header); }
export async function sealCodeRecord(code: string, ticket: CodeTicket, nonce = random(12)): Promise<RendezvousRecord> {
  checkTicket(ticket); if (nonce.length !== 12) throw Error('invalid_shape');
  const { ticket_id, ticket_key, bootstrap_enc, ...header } = ticket;
  if (C(ticket).length > 15000) throw Error('limit_exceeded');
  const key = await deriveCodeKey(code, kdfContext(header));
  return { header, nonce: hex(nonce), ciphertext: hex(await aesSeal(key, nonce, codeRecordAad(header), padded(ticket, 16384))) };
}
export async function openCodeRecord(code: string, record: RendezvousRecord, expectedOrigin: string, now: number): Promise<CodeTicket> {
  exact(record, ['header', 'nonce', 'ciphertext']);
  if (C(record).length > 40960) throw Error('limit_exceeded');
  const h = record.header; checkHeader(h, now); bytes(record.nonce, 12); bytes(record.ciphertext, 16400);
  if (h.origin !== expectedOrigin || h.locator !== (await parseCode(code)).locator) throw Error('scope_mismatch');
  const plain = await aesOpen(await deriveCodeKey(code, kdfContext(h)), unhex(record.nonce), C(h), unhex(record.ciphertext));
  const ticket = unpad(plain) as CodeTicket;
  checkTicket(ticket, now); if (C(ticket).length > 15000) throw Error('limit_exceeded'); correlate(ticket, h);
  return ticket;
}
export async function createCommitment(offer: CodeOfferBase, connectorNonce: string): Promise<string> {
  checkCodeBody('offer', { ...offer, sas_commitment: '00'.repeat(32) }); bytes(connectorNonce, 32);
  return codeHashWithDomain('sas-commit', { offer, connector_nonce: connectorNonce });
}
const codeHashWithDomain = async (label: string, value: unknown) => hex(await sha(cat(E(label), C(value))));
export async function verifyCommitment(offer: CodeOffer, nonce: string): Promise<void> {
  const { sas_commitment, ...base } = offer.body;
  if (await createCommitment(base, nonce) !== sas_commitment) throw Error('commitment_mismatch');
}
export async function codeTranscript(offer: CodeOffer, d: Device, deviceNonce: string, connectorNonce: string): Promise<Body> {
  signedShape('offer', offer); await verifyCommitment(offer, connectorNonce); device(d); bytes(deviceNonce, 32);
  const { secret, ...qr } = offer.body.invitation.body.qr;
  return { extension: 'trusted_add_code_v1', revision: 6, offer_hash: await codeHash(offer), invitation_hash: await codeHash(offer.body.invitation), sas_commitment: offer.body.sas_commitment,
    transcript: { ...qr, owner_key: offer.body.invitation.body.owner_key, device: d, device_nonce: deviceNonce, connector_nonce: connectorNonce } };
}
export async function verifyCodeTranscript(offer: CodeOffer, t: Body, d: Device, deviceNonce: string, now: number): Promise<void> {
  checkCodeBody('pair-transcript', t); await verifyInvitation(offer.body.invitation, now);
  await verifyCodeMessage('offer', offer, offer.body.invitation.body.qr.connector_sign);
  const expected = await codeTranscript(offer, d, deviceNonce, t.transcript.connector_nonce);
  correlate(t, expected);
}
export async function codePairValues(t: Body, secret: string): Promise<{ transcript_hash: string; device_proof: string; connector_proof: string; sas: string; display: string }> {
  checkCodeBody('pair-transcript', t); bytes(secret, 32);
  const th = await sha(C(t)), key = unhex(secret);
  const sas = hex(await expand(await extract(th, key), cat(E('sas'), th), 6));
  return { transcript_hash: hex(th), device_proof: hex(await hmac(key, cat(E('pair-device'), th))), connector_proof: hex(await hmac(key, cat(E('pair-connector'), th))), sas, display: sas.match(/.{4}/g)!.join('-') };
}
export async function ticketRequestProof(ticketKey: string, body: Body): Promise<string> {
  bytes(ticketKey, 32); checkCodeBody('ticket-redeem-signature', body);
  return hex(await hmac(unhex(ticketKey), cat(E('ticket-redeem'), C(body))));
}
export async function ticketResultMac(ticketKey: string, body: Body): Promise<string> {
  bytes(ticketKey, 32); exact(body, ['request_id', 'ticket_hash', 'device', 'offer']); bytes(body.request_id, 16); bytes(body.ticket_hash, 32); device(body.device); signedShape('offer', body.offer);
  return hex(await hmac(unhex(ticketKey), cat(E('ticket-result-mac'), C(body))));
}
/** HPKE info/AAD for the existing frozen hpkeSeal/hpkeOpen helpers. */
export function ticketHpkeContext(direction: 'request' | 'result', ticketHash: string, header: Body) {
  exact(header, ['extension', 'revision', 'origin', 'ticket_id', 'request_id']); version(header); origin(header.origin); bytes(header.ticket_id, 16); bytes(header.request_id, 16); bytes(ticketHash, 32);
  if (!['request', 'result'].includes(direction)) throw Error('invalid_shape');
  return { info: cat(E(`ticket-${direction}`), unhex(ticketHash)), aad: C(header) };
}
export async function survivorHpkeContext(request: SignedCodeMessage) {
  signedShape('survivor-evidence-request', request);
  return { info: cat(E('survivor-evidence-response'), await sha(C(request))), aad: C(request.body) };
}
/** Pure correlations do not manufacture durable local comparison consent. */
export async function comparisonContext(offer: CodeOffer, t: Body): Promise<Body> {
  checkCodeBody('pair-transcript', t);
  const i = offer.body.invitation.body;
  const expected = await codeTranscript(offer, t.transcript.device, t.transcript.device_nonce, t.transcript.connector_nonce); correlate(t, expected);
  return { extension: 'trusted_add_code_v1', revision: 6, binding: i.qr.binding, pair_id: i.qr.pair_id, offer_action_id: offer.body.offer_action_id, requester: offer.body.requester, offer_hash: t.offer_hash, invitation_hash: t.invitation_hash, transcript_hash: await codeHash(t), device: t.transcript.device, owner_key: i.owner_key, epoch: i.epoch, list_hash: i.list_hash, expires: i.qr.expires, confirmed: true };
}
/** Live precommit check. Historical receipts retain their validity after expiry. */
export async function verifyComparison(message: SignedCodeMessage, offer: CodeOffer, t: Body, now: number): Promise<void> {
  await verifyCodeMessage('joiner-comparison', message, t.transcript.device.sign_key);
  lifetime(offer.body.invitation.body.qr, now);
  correlate(message.body, { ...await comparisonContext(offer, t), sas_commitment: offer.body.sas_commitment });
}
/** Live precommit check; not a substitute for the historical receipt/local gate. */
export async function verifyApproval(message: SignedCodeMessage, comparison: SignedCodeMessage, offer: CodeOffer, t: Body, now: number): Promise<void> {
  await verifyComparison(comparison, offer, t, now);
  await verifyCodeMessage('approve', message, offer.body.invitation.body.owner_key);
  lifetime(message.body, now);
  if (message.body.issued < offer.body.invitation.body.qr.issued) throw Error('scope_mismatch');
  correlate(message.body, { ...await comparisonContext(offer, t), b_confirmation_hash: await codeHash(comparison) });
}
/** Cross-operation replay rejection; exact retries remain idempotent. */
export async function verifyTerminalReceipt(receipt: SignedCodeMessage, plan: SignedCodeMessage, connectorKey: string): Promise<void> {
  await verifyCodeMessage('terminal-receipt', receipt, connectorKey); await verifyCodeMessage('plan-binding', plan, connectorKey);
  const p = plan.body;
  correlate(receipt.body, { extension: p.extension, revision: p.revision, binding: p.binding, pair_id: p.pair_id, offer_hash: p.offer_hash, invitation_hash: p.invitation_hash, transcript_hash: p.transcript_hash, predecessor_epoch: p.predecessor_epoch, predecessor_hash: p.predecessor_hash, plans: [{ plan_id: p.plan_id, plan_binding_hash: await codeHash(plan) }] });
}
