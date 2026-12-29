// SPDX-License-Identifier: MIT
// Pure contract model. Adapters own protected storage, timers, HTTP, quotas and erasure.
import { C, cat, hex, parseCanonical, publicKey, random, sha, sign, unhex, verify } from './crypto';
import { domain, exact, verifyList, type DeviceList } from './protocol';
import { checkProtocolTime } from './protocol-time';

export const CAPABILITY = 'membership_removal_v1';
export const LIFE = 604800000, MAX_ATTEMPTS = 32, PAGE_LISTS = 8;
export const limits = { request: 2048, reply: 2048, control: 4096, page: 270336, list: 32768, pages: 512, listBytes: 134217728, journal: 73728 } as const;
type Common = { v: 1; origin: string; binding: string; endpoint: string; anchor_epoch: number; anchor_hash: string; nonce: string; issued: number; expires: number };
export type ReadBody = Common & { after_epoch: number; after_hash: string };
export type LeaveBody = Common & { departure_id: string; created: number; deadline: number };
export type DelegationBody = { v: 1; origin: string; binding: string; endpoint: string; anchor_epoch: number; anchor_hash: string; departure_id: string; created: number; deadline: number; departure_key: string };
export type Delegation = { body: DelegationBody; signature: string };
export type Read = { type: 'membership_removal_read'; body: ReadBody; delegation: Delegation | null; signature: string };
export type Leave = { type: 'membership_leave_submit'; body: LeaveBody; delegation: Delegation; signature: string };
export type Page = { type: 'membership_removal_page'; binding: string; endpoint: string; anchor_epoch: number; anchor_hash: string; after_epoch: number; after_hash: string; request_nonce: string; lists: DeviceList[]; more: boolean; commitment: Commitment | null };
export type AcceptedBody = { v: 1; binding: string; endpoint: string; departure_id: string; created: number; deadline: number; request_hash: string; connector_id: string; anchor_epoch: number; anchor_hash: string };
export type Accepted = { body: AcceptedBody; signature: string };
export type LeaveResult = { type: 'membership_leave_status'; departure_id: string; request_nonce: string; status: 'accepted' | 'pending' | 'unsupported' | 'evidence_required'; receipt: Accepted | null };
export type CommitmentBody = { v: 1; binding: string; epoch: number; list_hash: string; connector_id: string };
export type Commitment = { body: CommitmentBody; signature: string };
// Supplied only from the adapter's committed, owner-verified, immutable archive.
export type Archive = { origin: string; binding: string; lists: DeviceList[]; commitments: Commitment[] };
export const digest = async (value: unknown) => hex(await sha(C(value)));
function must(ok: unknown, code = 'invalid_shape'): asserts ok { if (!ok) throw Error(code); }
function uint(value: number, min = 0, max = Number.MAX_SAFE_INTEGER) { must(Number.isSafeInteger(value) && !Object.is(value, -0) && value >= min && value <= max); }
function bytes(value: string, count: number) { must(typeof value === 'string' && new RegExp(`^[0-9a-f]{${count * 2}}$`).test(value), 'invalid_encoding'); }
function binding(value: string) { must(typeof value === 'string' && /^gw-[A-Za-z0-9_-]{1,80}$/.test(value)); }
function origin(value: string) {
  must(typeof value === 'string' && new TextEncoder().encode(value).length <= 256);
  let url: URL;
  try { url = new URL(value); } catch (error) { throw Error('invalid_shape', { cause: error }); }
  must(url.protocol === 'https:' && url.origin === value);
}
function size(value: unknown, max: number) { must(C(value).length <= max, 'limit_exceeded'); }
function common(b: Common) {
  must(b.v === 1); origin(b.origin); binding(b.binding); bytes(b.endpoint, 16);
  uint(b.anchor_epoch, 1, 4096); bytes(b.anchor_hash, 32); bytes(b.nonce, 16); uint(b.issued); uint(b.expires);
  must(b.expires > b.issued && b.expires - b.issued <= 60000, 'request_expired');
}
const commonKeys = ['v', 'origin', 'binding', 'endpoint', 'anchor_epoch', 'anchor_hash', 'nonce', 'issued', 'expires'];
export function checkRequest(request: Read | Leave) {
  size(request, limits.request); exact(request, ['type', 'body', 'delegation', 'signature']); bytes(request.signature, 64);
  if (request.type === 'membership_removal_read') {
    const b = request.body; exact(b, [...commonKeys, 'after_epoch', 'after_hash']); common(b);
    if (request.delegation !== null) checkDelegation(request.delegation);
    uint(b.after_epoch, b.anchor_epoch, 4096); bytes(b.after_hash, 32); must(b.expires - b.issued === 60000, 'request_expired');
  } else {
    must(request.type === 'membership_leave_submit'); checkDelegation(request.delegation); const b = request.body;
    exact(b, [...commonKeys, 'departure_id', 'created', 'deadline']); common(b); bytes(b.departure_id, 16); uint(b.created); uint(b.deadline);
    must(b.deadline - b.created === LIFE && b.created <= b.issued && b.issued < b.deadline && b.expires <= b.deadline, 'request_expired');
  }
}
export async function makeRead(body: ReadBody, seed: Uint8Array, delegation: Delegation | null = null): Promise<Read> {
  const request: Read = { type: 'membership_removal_read', body, delegation, signature: hex(await sign(seed, cat(domain('membership-removal/read'), C(body)))) };
  checkRequest(request); return request;
}
export async function makeLeave(body: LeaveBody, seed: Uint8Array, delegation: Delegation): Promise<Leave> {
  const request: Leave = { type: 'membership_leave_submit', body, delegation, signature: hex(await sign(seed, cat(domain('membership-removal/leave'), C(body)))) };
  checkRequest(request); return request;
}
const member = (list: DeviceList, endpoint: string) => list.body.devices.find(d => d.id === endpoint);
const includesEndpoint = (list: DeviceList, endpoint: string) => list.body.connector.id === endpoint || !!member(list, endpoint);
export function checkDelegation(value: Delegation) {
  exact(value, ['body', 'signature']); bytes(value.signature, 64); const b = value.body;
  exact(b, ['v', 'origin', 'binding', 'endpoint', 'anchor_epoch', 'anchor_hash', 'departure_id', 'created', 'deadline', 'departure_key']);
  must(b.v === 1); origin(b.origin); binding(b.binding); bytes(b.endpoint, 16); uint(b.anchor_epoch, 1, 4096);
  bytes(b.anchor_hash, 32); bytes(b.departure_id, 16); bytes(b.departure_key, 32); uint(b.created); uint(b.deadline);
  must(b.deadline - b.created === LIFE, 'request_expired');
}
export async function makeDelegation(body: DelegationBody, endpointSeed: Uint8Array): Promise<Delegation> {
  const delegation = { body, signature: hex(await sign(endpointSeed, cat(domain('membership-removal/self-leave-delegation'), C(body)))) };
  checkDelegation(delegation); return delegation;
}
async function authenticate(archive: Archive, request: Read | Leave, now: number) {
  checkRequest(request); uint(now); const b = request.body;
  must(b.binding === archive.binding && b.origin === archive.origin, 'unavailable');
  checkProtocolTime(b.issued, b.expires, now, 'peer', 60000, 'request_expired');
  const anchor = archive.lists.find(l => l.body.epoch === b.anchor_epoch), device = anchor && member(anchor, b.endpoint);
  must(anchor && device && await digest(anchor) === b.anchor_hash, 'unavailable');
  let key = device.sign_key;
  if (request.delegation !== null) {
    const d = request.delegation.body;
    for (const field of ['origin', 'binding', 'endpoint', 'anchor_epoch', 'anchor_hash'] as const) must(d[field] === b[field], 'invalid_signature');
    must(d.created <= b.issued && b.expires <= d.deadline && now < d.deadline, 'request_expired');
    if (request.type === 'membership_leave_submit') for (const field of ['departure_id', 'created', 'deadline'] as const) must(d[field] === request.body[field], 'invalid_signature');
    must(![anchor.body.owner_key, anchor.body.connector.sign_key, ...anchor.body.devices.map(d => d.sign_key)].includes(d.departure_key), 'invalid_signature');
    must(await verify(unhex(device.sign_key), cat(domain('membership-removal/self-leave-delegation'), C(d)), unhex(request.delegation.signature)), 'invalid_signature');
    key = d.departure_key;
  }
  const purpose = request.type === 'membership_removal_read' ? 'read' : 'leave';
  must(await verify(unhex(key), cat(domain(`membership-removal/${purpose}`), C(b)), unhex(request.signature)), 'invalid_signature');
  return anchor;
}
function checkCommitment(value: Commitment) {
  exact(value, ['body', 'signature']); bytes(value.signature, 64); const b = value.body;
  exact(b, ['v', 'binding', 'epoch', 'list_hash', 'connector_id']); must(b.v === 1); binding(b.binding);
  uint(b.epoch, 1, 4096); bytes(b.list_hash, 32); bytes(b.connector_id, 16);
}
export async function verifyCommitment(anchor: DeviceList, list: DeviceList, value: Commitment | null) {
  must(value, 'commitment_required'); checkCommitment(value); const b = value.body;
  must(b.binding === anchor.body.binding && b.epoch === list.body.epoch && b.list_hash === await digest(list) && b.connector_id === anchor.body.connector.id, 'commitment_invalid');
  must(await verify(unhex(anchor.body.connector.sign_key), cat(domain('membership-removal/committed-list'), C(b)), unhex(value.signature)), 'commitment_invalid');
}
// The adapter supplies only its durable committed archive, NEVER a recovery candidate.
export async function attestCommitted(archive: Archive, epoch: number, connectorSeed: Uint8Array): Promise<Commitment> {
  const list = archive.lists.find(l => l.body.epoch === epoch); must(list, 'unavailable');
  must(hex(await publicKey('Ed25519', connectorSeed)) === list.body.connector.sign_key, 'invalid_signature');
  const body: CommitmentBody = { v: 1, binding: archive.binding, epoch, list_hash: await digest(list), connector_id: list.body.connector.id };
  return { body, signature: hex(await sign(connectorSeed, cat(domain('membership-removal/committed-list'), C(body)))) };
}
export type CommitmentRecorded = { type: 'membership_removal_commitment_recorded'; epoch: number; list_hash: string };
export async function recordCommitment(archive: Archive, publication: { type: 'membership_removal_commitment'; commitment: Commitment }, persist: (value: Commitment) => Promise<void>): Promise<CommitmentRecorded> {
  checkWire(publication); const value = publication.commitment;
  const list = archive.lists.find(l => l.body.epoch === value.body.epoch); must(list, 'unavailable');
  await verifyCommitment(archive.lists[0], list, value);
  const previous = archive.commitments.find(c => c.body.epoch === value.body.epoch);
  must(!previous || previous.body.list_hash === value.body.list_hash, 'cursor_mismatch');
  await persist(structuredClone(value)); // adapter's durable idempotent transaction, not a send callback
  return { type: 'membership_removal_commitment_recorded', epoch: value.body.epoch, list_hash: value.body.list_hash };
}
export async function serveEvidence(archive: Archive, request: Read, now: number): Promise<Page> {
  await authenticate(archive, request, now); const b = request.body;
  const cursor = archive.lists.find(l => l.body.epoch === b.after_epoch);
  must(cursor && await digest(cursor) === b.after_hash, 'cursor_mismatch');
  // A caller cannot jump over an earlier exclusion by supplying a later cursor.
  for (let epoch = b.anchor_epoch; epoch <= b.after_epoch; epoch++) {
    const list = archive.lists.find(l => l.body.epoch === epoch);
    must(list, 'unavailable'); must(includesEndpoint(list, b.endpoint), 'cursor_mismatch');
  }
  const head = archive.lists.at(-1)!; const lists: DeviceList[] = [];
  let removed = false;
  for (let epoch = b.after_epoch + 1; epoch <= head.body.epoch && lists.length < PAGE_LISTS; epoch++) {
    const list = archive.lists.find(l => l.body.epoch === epoch); must(list, 'unavailable');
    lists.push(list); if (!includesEndpoint(list, b.endpoint)) { removed = true; break; }
  }
  const page: Page = { type: 'membership_removal_page', binding: b.binding, endpoint: b.endpoint,
    anchor_epoch: b.anchor_epoch, anchor_hash: b.anchor_hash, after_epoch: b.after_epoch, after_hash: b.after_hash,
    request_nonce: b.nonce, lists, commitment: lists.length ? archive.commitments.find(c => c.body.epoch === lists.at(-1)!.body.epoch) ?? null : null, more: !removed && (lists.at(-1) ?? cursor).body.epoch < head.body.epoch };
  if (lists.length) await verifyCommitment(archive.lists.find(l => l.body.epoch === b.anchor_epoch)!, lists.at(-1)!, page.commitment);
  checkPage(page); return page;
}
function listShape(list: DeviceList) {
  size(list, limits.list); exact(list, ['body', 'signer', 'signature']); bytes(list.signature, 64); must(list.signer === 'owner');
  const b = list.body; exact(b, ['v', 'binding', 'epoch', 'previous', 'owner_key', 'connector', 'devices']);
  must(b.v === 1); binding(b.binding); uint(b.epoch, 1, 4096); bytes(b.previous, 32); bytes(b.owner_key, 32);
  must(Array.isArray(b.devices) && b.devices.length >= 1 && b.devices.length <= 32, 'limit_exceeded');
  for (const device of [b.connector, ...b.devices]) {
    exact(device, ['id', 'key_id', 'sign_key', 'enc_key', 'admin']); bytes(device.id, 16); bytes(device.key_id, 16);
    bytes(device.sign_key, 32); bytes(device.enc_key, 32); must(typeof device.admin === 'boolean');
  }
}
export function checkPage(page: Page) {
  size(page, limits.page); exact(page, ['type', 'binding', 'endpoint', 'anchor_epoch', 'anchor_hash', 'after_epoch', 'after_hash', 'request_nonce', 'lists', 'more', 'commitment']);
  must(page.type === 'membership_removal_page'); binding(page.binding); bytes(page.endpoint, 16); uint(page.anchor_epoch, 1, 4096);
  uint(page.after_epoch, page.anchor_epoch, 4096); bytes(page.anchor_hash, 32); bytes(page.after_hash, 32); bytes(page.request_nonce, 16);
  must(typeof page.more === 'boolean' && Array.isArray(page.lists) && page.lists.length <= PAGE_LISTS);
  must(!page.more || page.lists.length === PAGE_LISTS, 'cursor_mismatch'); page.lists.forEach(listShape);
  if (page.commitment !== null) checkCommitment(page.commitment);
}
export type EvidenceState = { anchor: DeviceList; cursor: DeviceList; endpoint: string; pages: number; listBytes: number };
export async function verifyEvidence(state: EvidenceState, request: Read, page: Page) {
  checkRequest(request); checkPage(page); const b = request.body;
  must(state.pages < limits.pages && member(state.anchor, state.endpoint) && member(state.cursor, state.endpoint), 'cursor_mismatch');
  must(b.binding === state.anchor.body.binding && b.endpoint === state.endpoint && b.anchor_epoch === state.anchor.body.epoch && b.anchor_hash === await digest(state.anchor) && b.after_epoch === state.cursor.body.epoch && b.after_hash === await digest(state.cursor), 'cursor_mismatch');
  for (const key of ['binding', 'endpoint', 'anchor_epoch', 'anchor_hash', 'after_epoch', 'after_hash'] as const) must(page[key] === b[key], 'cursor_mismatch');
  must(page.request_nonce === b.nonce, 'cursor_mismatch');
  let cursor = state.cursor, listBytes = state.listBytes, removed = false;
  for (const list of page.lists) {
    must(!removed, 'cursor_mismatch'); listBytes += C(list).length; must(listBytes <= limits.listBytes, 'limit_exceeded');
    await verifyList(list, state.anchor.body.owner_key, cursor); cursor = list; removed = !includesEndpoint(cursor, state.endpoint);
  }
  must(!removed || !page.more, 'cursor_mismatch');
  // Even a containing candidate can fork the durable cursor if cancellation wins.
  if (page.lists.length) await verifyCommitment(state.anchor, cursor, page.commitment);
  else must(page.commitment === null, 'commitment_invalid');
  // Return a new snapshot only after the WHOLE page verifies; never mutate pins on failure.
  return { verdict: removed ? 'verified_removed' as const : 'inconclusive' as const,
    state: { ...state, cursor, pages: state.pages + (page.lists.length ? 1 : 0), listBytes } };
}
function checkAccepted(receipt: Accepted) {
  size(receipt, limits.reply); exact(receipt, ['body', 'signature']); bytes(receipt.signature, 64); const b = receipt.body;
  exact(b, ['v', 'binding', 'endpoint', 'departure_id', 'created', 'deadline', 'request_hash', 'connector_id', 'anchor_epoch', 'anchor_hash']);
  must(b.v === 1); binding(b.binding); bytes(b.endpoint, 16); bytes(b.departure_id, 16); bytes(b.connector_id, 16);
  bytes(b.request_hash, 32); uint(b.created); uint(b.deadline); must(b.deadline - b.created === LIFE); uint(b.anchor_epoch, 1, 4096); bytes(b.anchor_hash, 32);
}
export function checkResult(result: LeaveResult) {
  size(result, limits.reply); exact(result, ['type', 'departure_id', 'request_nonce', 'status', 'receipt']);
  must(result.type === 'membership_leave_status'); bytes(result.departure_id, 16); bytes(result.request_nonce, 16);
  must(['accepted', 'pending', 'unsupported', 'evidence_required'].includes(result.status));
  if (result.status === 'accepted') { must(result.receipt); checkAccepted(result.receipt); } else must(result.receipt === null);
}
function acceptedBody(request: Leave, anchor: DeviceList, request_hash: string): AcceptedBody {
  const b = request.body;
  return { v: 1, binding: b.binding, endpoint: b.endpoint, departure_id: b.departure_id, created: b.created, deadline: b.deadline,
    request_hash, connector_id: anchor.body.connector.id, anchor_epoch: b.anchor_epoch, anchor_hash: b.anchor_hash };
}
export async function verifyAccepted(anchor: DeviceList, request: Leave, result: LeaveResult) {
  checkRequest(request); checkResult(result); const b = request.body;
  must(result.status === 'accepted' && result.departure_id === b.departure_id && result.request_nonce === b.nonce && result.receipt, 'receipt_invalid');
  must(await digest(anchor) === b.anchor_hash && anchor.body.epoch === b.anchor_epoch && anchor.body.binding === b.binding && member(anchor, b.endpoint), 'receipt_invalid');
  const expected = acceptedBody(request, anchor, await digest(request));
  must(hex(C(result.receipt.body)) === hex(C(expected)), 'receipt_invalid');
  must(await verify(unhex(anchor.body.connector.sign_key), cat(domain('membership-removal/leave-accepted'), C(expected)), unhex(result.receipt.signature)), 'receipt_invalid');
}
export type Intent = { departure_id: string; created: number; deadline: number };
export class LeaveInbox {
  constructor(readonly current: () => DeviceList, readonly saved: Record<string, Intent> = {}, readonly capable: () => boolean = () => true) {}
  record(endpoint: string, intent: Intent) {
    // Adapters execute this check and write in their CURRENT membership transaction.
    must(member(this.current(), endpoint), 'unavailable'); must(this.capable(), 'unsupported_operation'); const previous = this.saved[endpoint];
    if (previous) {
      must(previous.departure_id !== intent.departure_id || previous.created === intent.created && previous.deadline === intent.deadline, 'cursor_mismatch');
      return;
    }
    must(Object.keys(this.saved).length < 32, 'quota_exceeded'); this.saved[endpoint] = structuredClone(intent);
  }
}
// This interface MUST be supplied by the connector's transaction adapter, not by HTTP input.
export type IntentTransaction = (endpoint: string, intent: Intent) => Promise<void>;
export async function acceptLeave(archive: Archive, request: Leave, now: number, capable: boolean, connectorSeed: Uint8Array, commitIntent: IntentTransaction): Promise<LeaveResult> {
  const anchor = await authenticate(archive, request, now), b = request.body;
  must(now < b.deadline, 'request_expired'); const current = archive.lists.at(-1)!, device = member(current, b.endpoint);
  const result = (status: LeaveResult['status'], receipt: Accepted | null = null): LeaveResult => ({ type: 'membership_leave_status', departure_id: b.departure_id, request_nonce: b.nonce, status, receipt });
  if (!device) return result('evidence_required');
  must(device.sign_key === member(anchor, b.endpoint)!.sign_key, 'invalid_signature');
  if (!capable) return result('unsupported');
  must(current.body.connector.id === anchor.body.connector.id && current.body.connector.sign_key === anchor.body.connector.sign_key, 'unavailable');
  must(hex(await publicKey('Ed25519', connectorSeed)) === anchor.body.connector.sign_key, 'invalid_signature');
  await commitIntent(b.endpoint, { departure_id: b.departure_id, created: b.created, deadline: b.deadline });
  const body = acceptedBody(request, anchor, await digest(request));
  return result('accepted', { body, signature: hex(await sign(connectorSeed, cat(domain('membership-removal/leave-accepted'), C(body)))) });
}
export const refusalStatus = { capability_withdrawn: 'unsupported', peer_unsupported: 'unsupported', anchor_unavailable: 'retry', intent_unavailable: 'retry', membership_changed: 'evidence_required', invalid_request: 'retry', request_expired: 'retry' } as const;
export type Refused = { type: 'membership_leave_refused'; request_hash: string; status: 'unsupported' | 'retry' | 'evidence_required'; code: keyof typeof refusalStatus };
export function checkRefusal(value: Refused) {
  size(value, 512); exact(value, ['type', 'request_hash', 'status', 'code']);
  must(value.type === 'membership_leave_refused'); bytes(value.request_hash, 32);
  must(Object.hasOwn(refusalStatus, value.code) && refusalStatus[value.code] === value.status);
}
export async function refuseLeave(request: Leave, code: Refused['code']): Promise<Refused> {
  checkRequest(request); const value: Refused = { type: 'membership_leave_refused', request_hash: await digest(request), status: refusalStatus[code], code };
  checkRefusal(value); return value;
}
export async function settleControl(anchor: DeviceList, request: Leave, frame: Refused | { type: 'membership_leave_recorded'; receipt: Accepted } | null) {
  const result = (status: LeaveResult['status'], receipt: Accepted | null = null): LeaveResult => ({ type: 'membership_leave_status', departure_id: request.body.departure_id, request_nonce: request.body.nonce, status, receipt });
  // null is the absolute deadline/disconnect result: unknown, never accepted.
  if (frame === null) return { http: 200, body: result('pending') };
  checkWire(frame);
  const requestHash = frame.type === 'membership_leave_refused' ? frame.request_hash : frame.receipt.body.request_hash;
  must(requestHash === await digest(request), 'cursor_mismatch');
  if (frame.type === 'membership_leave_refused') {
    if (frame.status === 'retry') return { http: ['invalid_request', 'request_expired'].includes(frame.code) ? 401 : 503, body: { type: 'membership_removal_error', code: frame.code === 'invalid_request' ? 'invalid_signature' : frame.code === 'request_expired' ? 'request_expired' : 'temporarily_unavailable' } };
    return { http: 200, body: result(frame.status) };
  }
  const body = result('accepted', frame.receipt); await verifyAccepted(anchor, request, body); return { http: 200, body };
}

// One single-reader owner per binding. Adapters persist quotas, not these ephemeral waiters.
export class ControlWaiters {
  readonly pending = new Map<string, { anchor: DeviceList; request: Leave; connection: string; deadline: number }>();
  constructor(readonly now: () => number) {}
  async open(anchor: DeviceList, request: Leave, connection: string) {
    checkRequest(request); const hash = await digest(request);
    must(!this.pending.has(hash) && this.pending.size < 8 && ![...this.pending.values()].some(v => v.request.body.endpoint === request.body.endpoint), 'quota_exceeded');
    this.pending.set(hash, { anchor, request: structuredClone(request), connection, deadline: Math.min(this.now() + 15000, request.body.expires) });
    return hash;
  }
  async receive(frame: Refused | { type: 'membership_leave_recorded'; receipt: Accepted }, connection: string) {
    checkWire(frame); const hash = frame.type === 'membership_leave_refused' ? frame.request_hash : frame.receipt.body.request_hash;
    const saved = this.pending.get(hash);
    if (!saved || saved.connection !== connection || this.now() >= saved.deadline) return null;
    const response = await settleControl(saved.anchor, saved.request, frame);
    if (this.pending.get(hash) !== saved || this.now() >= saved.deadline) return null;
    this.pending.delete(hash); return response;
  }
  async sweep(connection?: string) {
    const settled: { hash: string; response: Awaited<ReturnType<typeof settleControl>> }[] = [];
    for (const [hash, saved] of this.pending) if (connection === saved.connection || this.now() >= saved.deadline) {
      this.pending.delete(hash); settled.push({ hash, response: await settleControl(saved.anchor, saved.request, null) });
    }
    return settled;
  }
}

export async function deliverLeave(archive: Archive, request: Leave, now: number, capabilities: { sender: boolean; peers: boolean }, connectorSeed: Uint8Array, commit: IntentTransaction, emit: Emit): Promise<Refused | { type: 'membership_leave_recorded'; receipt: Accepted }> {
  checkRequest(request);
  emit({ event: 'membership.control.started', errorCode: 'departure_pending', count: 1 });
  try {
    const result = await acceptLeave(archive, request, now, capabilities.sender && capabilities.peers, connectorSeed, commit);
    if (result.status === 'accepted') { emit({ event: 'membership.control.ok', errorCode: 'departure_accepted', count: 1 }); return { type: 'membership_leave_recorded', receipt: result.receipt! }; }
    const code = result.status === 'evidence_required' ? 'membership_changed' : !capabilities.sender ? 'capability_withdrawn' : 'peer_unsupported';
    emit({ event: 'membership.control.degraded', errorCode: result.status === 'evidence_required' ? 'removal_inconclusive' : 'removal_unsupported', count: 1 });
    return refuseLeave(request, code);
  } catch (error) {
    const code = safeCode(error);
    emit({ event: 'membership.control.degraded', errorCode: code, count: 1 });
    return refuseLeave(request, code === 'unavailable' ? 'anchor_unavailable' : code === 'unsupported_operation' ? 'capability_withdrawn' : code === 'request_expired' || code === 'clock_skew' ? 'request_expired' : code === 'invalid_signature' ? 'invalid_request' : 'intent_unavailable');
  }
}

export const appOperations = ['membership_leave', 'membership_leave_result', 'membership_leave_notice', 'membership_leaves', 'membership_leaves_result'] as const;
export type LeaveApp = { kind: 'app_v3'; operation: typeof appOperations[number]; request_id: string; scope: { deviceId: string; deviceGeneration: string; capabilityRevision: number } | null; body: { endpoint: string } | { endpoints: string[] } | Record<string, never>; preview: null };
// Context comes from the normal authenticated envelope/scope/negotiation transaction.
export function checkLeaveApp(app: LeaveApp, direction: 'app_to_c' | 'c_to_app', context: { current: DeviceList; sender: string; capable: boolean; expectedRequest?: string }) {
  size(app, 4096); exact(app, ['kind', 'operation', 'request_id', 'scope', 'body', 'preview']);
  must(app.kind === 'app_v3' && app.preview === null && appOperations.includes(app.operation)); bytes(app.request_id, 16);
  must(context.capable, 'unsupported_operation');
  const upstream = ['membership_leave', 'membership_leaves'].includes(app.operation);
  must(upstream === (direction === 'app_to_c'));
  if (upstream) {
    must(member(context.current, context.sender), 'unavailable'); must(app.scope);
    exact(app.scope, ['deviceId', 'deviceGeneration', 'capabilityRevision']);
    for (const value of [app.scope.deviceId, app.scope.deviceGeneration]) must(typeof value === 'string' && value.length === 36 && /^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(value));
    uint(app.scope.capabilityRevision);
    // Native adapter ALSO validates the exact registry mapping, unchanged from base §13.
  } else {
    must(context.sender === context.current.body.connector.id && app.scope === null, 'unavailable');
    if (app.operation !== 'membership_leave_notice' && context.expectedRequest !== undefined) must(app.request_id === context.expectedRequest, 'cursor_mismatch');
  }
  if (app.operation === 'membership_leaves') {
    exact(app.body, []); must(member(context.current, context.sender)?.admin, 'unavailable');
  } else if (app.operation === 'membership_leaves_result') {
    exact(app.body, ['endpoints']); const endpoints = (app.body as { endpoints: string[] }).endpoints;
    must(Array.isArray(endpoints) && endpoints.length <= 32); endpoints.forEach(id => { bytes(id, 16); must(member(context.current, id), 'unavailable'); });
    must(endpoints.every((id, i) => !i || endpoints[i - 1] < id));
  } else {
    exact(app.body, ['endpoint']); const endpoint = (app.body as { endpoint: string }).endpoint; bytes(endpoint, 16);
    must(member(context.current, endpoint), 'unavailable');
    if (upstream) must(endpoint === context.sender, 'invalid_signature');
  }
}

export const errorCodes = ['invalid_shape', 'invalid_encoding', 'limit_exceeded', 'invalid_signature', 'request_expired', 'clock_skew', 'unavailable', 'cursor_mismatch', 'quota_exceeded', 'temporarily_unavailable', 'unsupported_operation'] as const;
export function checkWire(value: any) {
  if (value?.type === 'membership_removal_read' || value?.type === 'membership_leave_submit') return checkRequest(value);
  if (value?.type === 'membership_removal_page') return checkPage(value);
  if (value?.type === 'membership_leave_status') return checkResult(value);
  if (value?.type === 'membership_removal_error') { size(value, 128); exact(value, ['type', 'code']); must(errorCodes.includes(value.code)); return; }
  if (value?.type === 'membership_removal_subscribe' || value?.type === 'membership_removal_ready') {
    size(value, 128); exact(value, ['type', 'capability']); must(value.capability === CAPABILITY); return;
  }
  size(value, limits.control);
  if (value?.type === 'membership_removal_commitment_recorded') { size(value, 256); exact(value, ['type', 'epoch', 'list_hash']); uint(value.epoch, 1, 4096); bytes(value.list_hash, 32); return; }
  if (value?.type === 'membership_removal_commitment') { exact(value, ['type', 'commitment']); checkCommitment(value.commitment); return; }
  if (value?.type === 'membership_leave_refused') { checkRefusal(value); return; }
  if (value?.type === 'membership_leave_delivery') { exact(value, ['type', 'request']); must(value.request?.type === 'membership_leave_submit'); checkRequest(value.request); return; }
  must(value?.type === 'membership_leave_recorded'); exact(value, ['type', 'receipt']); checkAccepted(value.receipt);
}
export function decodeWire(bytes: Uint8Array, kind: 'request' | 'reply' | 'page' | 'control') {
  must(bytes.length <= limits[kind], 'limit_exceeded'); const value = parseCanonical(bytes); checkWire(value);
  const allowed = { request: ['membership_removal_read', 'membership_leave_submit'], reply: ['membership_leave_status', 'membership_removal_error'],
    page: ['membership_removal_page', 'membership_removal_error'], control: ['membership_removal_subscribe', 'membership_removal_ready', 'membership_leave_delivery', 'membership_leave_recorded', 'membership_leave_refused', 'membership_removal_commitment', 'membership_removal_commitment_recorded', 'membership_removal_error'] };
  must(allowed[kind].includes(value.type)); return value;
}

export type Departure = { generation: string; created: number; deadline: number; attempts: number; next_attempt: number; high_water: number; stage: 'departing' | 'erasing' };
// Only scheduler metadata lives here. The adapter transfers the explicit §4.1 key allowlist.
export function departure(generation: string, now: number): Departure {
  bytes(generation, 16); uint(now); uint(now + LIFE);
  return { generation, created: now, deadline: now + LIFE, attempts: 0, next_attempt: now, high_water: now, stage: 'departing' };
}
export type DepartureRecord = Departure & { partition: string; origin: string; binding: string; endpoint: string; anchor: DeviceList; evidence_cursor: DeviceList | null; departure_seed: string; delegation: Delegation; departure_id: string; capability: true };
export async function prepareDeparture(authority: { partition: string; generation: string; origin: string; anchor: DeviceList; endpoint: string; signingSeed: Uint8Array; capable: boolean; owner: boolean }, now: number, departure_id: string, departureSeed: Uint8Array = random(32)): Promise<DepartureRecord> {
  must(authority.capable && !authority.owner, 'unsupported_operation');
  bytes(authority.partition, 16); origin(authority.origin); listShape(authority.anchor); bytes(departure_id, 16);
  const device = member(authority.anchor, authority.endpoint); must(device, 'unavailable');
  must(hex(await publicKey('Ed25519', authority.signingSeed)) === device.sign_key, 'invalid_signature');
  const departure_key = hex(await publicKey('Ed25519', departureSeed));
  must(![authority.anchor.body.owner_key, authority.anchor.body.connector.sign_key, ...authority.anchor.body.devices.map(d => d.sign_key)].includes(departure_key), 'invalid_signature');
  const delegation = await makeDelegation({ v: 1, origin: authority.origin, binding: authority.anchor.body.binding, endpoint: authority.endpoint,
    anchor_epoch: authority.anchor.body.epoch, anchor_hash: await digest(authority.anchor), departure_id, created: now, deadline: now + LIFE, departure_key }, authority.signingSeed);
  const record: DepartureRecord = { ...departure(authority.generation, now), partition: authority.partition,
    origin: authority.origin, binding: authority.anchor.body.binding, endpoint: authority.endpoint,
    anchor: structuredClone(authority.anchor), evidence_cursor: null, departure_seed: hex(departureSeed), delegation, departure_id, capability: true };
  size(record, limits.journal); return record;
}
export function boundRecords(records: DepartureRecord[], incoming: DepartureRecord, emit: Emit) {
  must(records.length <= 32, 'limit_exceeded');
  if (records.length < 32) return { retained: [...records, incoming], erase: [] as DepartureRecord[] };
  const oldest = records.reduce((a, b) => a.created <= b.created ? a : b);
  emit({ event: 'membership.departure.degraded', errorCode: 'departure_capacity', count: 32 });
  // The adapter must commit erasure of this record BEFORE installing incoming.
  return { retained: [...records.filter(r => r !== oldest), incoming], erase: [oldest] };
}
export type Code = typeof errorCodes[number] | 'commitment_required' | 'commitment_invalid' | 'removal_verified' | 'removal_inconclusive' | 'removal_unverified' | 'removal_unsupported' | 'receipt_invalid' | 'list_rollback' | 'rotation_required' | 'untrusted_signer' | 'request_timed_out' | 'departure_pending' | 'departure_accepted' | 'departure_expired' | 'departure_clock' | 'departure_capacity' | 'departure_storage' | 'departure_fenced';
export type Event = { event: 'membership.removal.started' | 'membership.removal.ok' | 'membership.removal.degraded' | 'membership.departure.started' | 'membership.departure.ok' | 'membership.departure.degraded' | 'membership.departure.timedOut' | 'membership.control.started' | 'membership.control.ok' | 'membership.control.degraded' | 'membership.control.timedOut'; errorCode: Code; count: number };
export type Emit = (event: Event) => void;
const diagnosticCodes: readonly Code[] = [...errorCodes, 'commitment_required', 'commitment_invalid', 'removal_verified', 'removal_inconclusive', 'removal_unverified', 'removal_unsupported', 'receipt_invalid', 'list_rollback', 'rotation_required', 'untrusted_signer', 'request_timed_out', 'departure_pending', 'departure_accepted', 'departure_expired', 'departure_clock', 'departure_capacity', 'departure_storage', 'departure_fenced'];
export function safeCode(error: unknown): Code { return error instanceof Error && diagnosticCodes.includes(error.message as Code) ? error.message as Code : 'removal_unverified'; }
export async function observeControl<T>(action: () => Promise<T>, emit: Emit) {
  // Real adapters add their content-free operation ID, mode and measured duration.
  emit({ event: 'membership.control.started', errorCode: 'departure_pending', count: 1 });
  try { const result = await action(); emit({ event: 'membership.control.ok', errorCode: 'departure_pending', count: 1 }); return result; }
  catch (error) {
    const errorCode = safeCode(error);
    emit({ event: errorCode === 'request_timed_out' ? 'membership.control.timedOut' : 'membership.control.degraded', errorCode, count: 1 }); throw error;
  }
}
export async function observeEvidence(state: EvidenceState, request: Read, page: Page, emit: Emit) {
  emit({ event: 'membership.removal.started', errorCode: 'removal_inconclusive', count: state.pages });
  try {
    const result = await verifyEvidence(state, request, page);
    emit({ event: result.verdict === 'verified_removed' ? 'membership.removal.ok' : 'membership.removal.degraded', errorCode: result.verdict === 'verified_removed' ? 'removal_verified' : 'removal_inconclusive', count: result.state.pages }); return result;
  } catch (error) { emit({ event: 'membership.removal.degraded', errorCode: safeCode(error), count: state.pages }); throw error; }
}
export function startAttempt(state: Departure, now: number, generation: string, restarted: boolean, clockTrusted: boolean, jitter: number, emit: Emit) {
  uint(now); must(Number.isFinite(jitter) && jitter >= 0 && jitter <= 0.2); let terminal: Code | undefined;
  if (generation !== state.generation) terminal = 'departure_fenced';
  else if (!clockTrusted || restarted && now < state.high_water) terminal = 'departure_clock';
  else if (now >= state.deadline || state.attempts >= MAX_ATTEMPTS) terminal = 'departure_expired';
  if (terminal) {
    emit({ event: 'membership.departure.degraded', errorCode: terminal, count: state.attempts });
    return { action: 'erase' as const, state: { ...state, stage: 'erasing' as const } };
  }
  if (state.stage === 'erasing') return { action: 'erase' as const, state };
  const high_water = Math.max(now, state.high_water);
  if (now < state.next_attempt) return { action: 'wait' as const, state: { ...state, high_water } };
  const attempts = state.attempts + 1, delays = [60000, 300000, 900000, 3600000, 21600000];
  const delay = delays[Math.min(attempts - 1, delays.length - 1)];
  emit({ event: 'membership.departure.started', errorCode: 'departure_pending', count: attempts });
  return { action: 'send' as const, state: { ...state, attempts, high_water, next_attempt: Math.min(state.deadline, now + Math.floor(delay * (1 + jitter))) } };
}
export function finishAttempt(state: Departure, outcome: 'accepted' | 'removed' | 'unsupported' | 'pending' | 'timed_out' | 'invalid' | 'storage', emit: Emit): Departure {
  // accepted/removed are already cryptographically VERIFIED outcomes, never raw HTTP strings.
  const terminal = ['accepted', 'removed', 'unsupported'].includes(outcome), exhausted = state.attempts >= MAX_ATTEMPTS;
  const codes: Record<typeof outcome, Code> = { accepted: 'departure_accepted', removed: 'removal_verified', unsupported: 'removal_unsupported', pending: 'departure_pending', timed_out: 'request_timed_out', invalid: 'receipt_invalid', storage: 'departure_storage' };
  emit({ event: outcome === 'timed_out' ? 'membership.departure.timedOut' : terminal ? 'membership.departure.ok' : 'membership.departure.degraded', errorCode: codes[outcome], count: state.attempts });
  if (exhausted && !terminal) emit({ event: 'membership.departure.degraded', errorCode: 'departure_expired', count: state.attempts });
  return { ...state, stage: terminal || exhausted ? 'erasing' : state.stage };
}
export function settleAttempt(current: Departure, attempted: Departure, outcome: Parameters<typeof finishAttempt>[1], now: number, emit: Emit): Departure {
  uint(now);
  if (current.generation !== attempted.generation || current.created !== attempted.created || current.deadline !== attempted.deadline) {
    emit({ event: 'membership.departure.degraded', errorCode: 'departure_fenced', count: attempted.attempts }); return current;
  }
  if (now >= current.deadline) {
    emit({ event: 'membership.departure.degraded', errorCode: 'departure_expired', count: current.attempts }); return { ...current, stage: 'erasing' };
  }
  if (current.stage === 'erasing') return current;
  if (current.attempts !== attempted.attempts && !['accepted', 'removed'].includes(outcome)) {
    emit({ event: 'membership.departure.degraded', errorCode: 'departure_fenced', count: attempted.attempts }); return current;
  }
  return finishAttempt(current, outcome, emit);
}

// Platform adapter atomically stores this with terminal proof BEFORE cleanup/UI callbacks.
export type RemovalNotice = { partition: string; binding: string; generation: string; evidence_head: string; agent: string | null; created: number; observed: boolean; dismissed: boolean };
export function saveNotice(notices: RemovalNotice[], notice: RemovalNotice) {
  return notices.some(n => n.partition === notice.partition && n.binding === notice.binding && n.generation === notice.generation && n.evidence_head === notice.evidence_head) ? notices : [...notices, { ...notice, observed: false, dismissed: false }];
}
export function observeNotice(notice: RemovalNotice) {
  return { announce: !notice.observed && !notice.dismissed, notice: { ...notice, observed: true } };
}
export function dismissNotice(notice: RemovalNotice) { return { ...notice, observed: true, dismissed: true }; }
