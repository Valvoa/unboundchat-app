// SPDX-License-Identifier: MIT
// Pure adapter wire/authorization and admission-policy reference; no runtime I/O.
// Trusted snapshots/identities passed to authorization helpers come from admitted storage.
import { C, hex, sha, parseCanonical } from './crypto';
import { exact, authorizeHeader, verifyList, type DeviceList, type Header } from './protocol';
import { verifyTrustedChain } from './trusted-add';
import * as r7 from './trusted-add-auto';
import * as r6 from './trusted-add-code';
import * as terminal from './trusted-add-auto-terminal';
import * as packetTerminal from './trusted-add-auto-packet-terminal';
import type { Body, SignedAuto } from './trusted-add-auto';

type Check = (v: any) => void;
const fail = (code = 'invalid_shape'): never => { throw Error(code); };
const h = (n: number): Check => v => r7.bytes(v, n);
const integer = (min = 0, max = Number.MAX_SAFE_INTEGER): Check => v => {
  if (!Number.isSafeInteger(v) || Object.is(v, -0) || v < min || v > max) fail();
};
const literal = (...values: any[]): Check => v => { if (!values.includes(v)) fail(); };
const nullable = (check: Check): Check => v => { if (v !== null) check(v); };
const array = (check: Check, min: number, max: number): Check => v => {
  if (!Array.isArray(v) || v.length < min || v.length > max) fail();
  v.forEach(check);
};
const object = (fields: Record<string, Check>): Check => v => {
  exact(v, Object.keys(fields));
  for (const [key, check] of Object.entries(fields)) check(v[key]);
};
const bounded = (check: Check, max: number): Check => v => {
  if (C(v).length > max) fail('limit_exceeded');
  check(v);
};
const gateway: Check = v => { if (typeof v !== 'string' || !/^gw-[A-Za-z0-9_-]{1,80}$/.test(v)) fail(); };
const locator: Check = v => { if (typeof v !== 'string' || !/^[ABCDEFGHJKLMNPQRSTUVWXYZ23456789]{2}$/.test(v)) fail(); };
const device = object({ id: h(16), key_id: h(16), sign_key: h(32), enc_key: h(32), admin: literal(true, false) });
const joiner: Check = v => { device(v); if (v.admin !== false) fail(); };
const p = { extension: literal(r7.MODE.extension), revision: literal(7), confirmation: literal(r7.MODE.confirmation), capability: literal(r7.MODE.capability), group_id: h(16) };
const signed = (kind: r7.Kind): Check => v => r7.signedShape(kind, v);
const r6signed = (kind: r6.SignatureKind): Check => object({ body: v => r6.checkCodeBody(kind, v), signature: h(64) });
const header7: Check = v => r7.checkBody('record-header', v);
const header6: Check = v => { r6.codeRecordAad(v); };
const record = (header: Check): Check => bounded(object({ header, nonce: h(12), ciphertext: h(16400) }), 40960);
const packet7 = (direction: 'request' | 'result'): Check => bounded(v => r7.checkPacket(v, direction), direction === 'request' ? 10240 : 81920);
const packet6: Check = object({
  header: object({ extension: literal('trusted_add_code_v1'), revision: literal(6), origin: v => {
    if (typeof v !== 'string' || v.length > 2048 || !URL.canParse(v) || new URL(v).origin !== v || !v.startsWith('https://')) fail();
  }, ticket_id: h(16), request_id: h(16) }), enc: h(32), ciphertext: h(4112),
});
const resultPacket6: Check = v => {
  packet6({ ...v, ciphertext: '00'.repeat(4112) }); h(32784)(v.ciphertext);
};
const statusRoute6 = object({ pair_id: h(16), offer_hash: h(32), issued: integer(), expires: integer(),
  requester: device, joiner, transcript_hash: nullable(h(32)) });
const planRoute6 = object({ plan_id: h(16), pair_id: h(16), offer_hash: h(32), plan_binding_hash: h(32),
  predecessor_epoch: integer(1), predecessor_hash: h(32),
  survivors: array(object({ device, proposal_key: nullable(h(32)) }), 1, 32) });
const readResult6 = object({ type: literal('add_code_status_result', 'add_terminal_result'), request_id: h(16),
  enc: h(32), ciphertext: h(65552) });
const memberStatus6 = object({ type: literal('add_code_status_fetch'), pair_id: h(16), offer_hash: h(32), request_id: h(16) });
const readJob6: Check = v => {
  const originating = v.kind === 'terminal' ? object({ type: literal('add_terminal_fetch'), request: r6signed('survivor-evidence-request') })
    : v.kind === 'join_status' ? object({ type: literal('add_code_join_status'), request: r6signed('join-status') }) : memberStatus6;
  object({ kind: literal('a_status', 'join_status', 'member_status', 'terminal'), endpoint: h(16), request: originating })(v);
  if (['terminal', 'join_status'].includes(v.kind)) same(v.endpoint, v.request.request.body.device_id);
};
// Frozen grouped-r6 frames use the same closed wrapper in both readiness modes. These
// registries are closed: they cannot dispatch arbitrary legacy commands.
const legacyRequests: Record<string, Record<string, Check>> = {
  add_code_status_register: { route: statusRoute6 },
  add_code_plan_register: { route: planRoute6 },
  add_code_ticket_result: { packet_hash: h(32), packet: resultPacket6 },
  add_code_read_poll: { limit: integer(1, 8) },
  add_code_read_result: { request_id: h(16), response: readResult6 },
  add_code_notice: { pair_id: h(16), envelope: v => checkBootstrapEnvelope(v) },
};
const legacyResponses: Record<string, Record<string, Check>> = {
  add_code_status_registered: { pair_id: h(16) },
  add_code_plan_registered: { plan_id: h(16) },
  add_code_ticket_result_stored: { ticket_id: h(16) },
  add_code_read_requests: { requests: array(readJob6, 0, 8) },
  add_code_read_result_stored: { request_id: h(16) },
  add_code_notice_stored: { pair_id: h(16), id: h(16) },
};
export const legacyRecoveryTypes = Object.keys(legacyRequests);
function checkLegacy(v: Body, response: boolean) {
  if (response && v.type === 'error') { checkFrame(v); return; }
  const registry = response ? legacyResponses : legacyRequests;
  if (!Object.hasOwn(registry, v.type)) fail('unknown_operation');
  bounded(object({ type: literal(v.type), ...registry[v.type] }), 160000)(v);
  if (v.type === 'add_code_read_result') same(v.request_id, v.response.request_id);
  if (v.type === 'add_code_plan_register') sortedDevices(v.route.survivors.map((s: Body) => s.device));
}
export function checkLegacyReply(request: Body, reply: Body) {
  checkFrame(request); checkFrame(reply);
  same(request.type, 'add_auto_legacy_recover'); same(reply.type, 'add_auto_legacy_recovered');
  same(request.group_id, reply.group_id);
  if (reply.response.type === 'error') return;
  const expected = Object.keys(legacyResponses)[legacyRecoveryTypes.indexOf(request.frame.type)];
  if (reply.response.type !== expected) fail('receipt_mismatch');
  const req = request.frame, res = reply.response;
  if (req.type === 'add_code_status_register') same(req.route.pair_id, res.pair_id);
  if (req.type === 'add_code_plan_register') same(req.route.plan_id, res.plan_id);
  if (req.type === 'add_code_ticket_result') same(req.packet.header.ticket_id, res.ticket_id);
  if (req.type === 'add_code_read_result') same(req.request_id, res.request_id);
  if (req.type === 'add_code_read_poll' && res.requests.length > req.limit) fail('receipt_mismatch');
  if (req.type === 'add_code_notice') same([req.pair_id, req.envelope.header.id], [res.pair_id, res.id]);
}
const ticketEntry: Check = v => {
  object({ admission: integer(1, 30), revision: literal(6, 7), packet_hash: h(32),
    packet: v.revision === 6 ? packet6 : packet7('request') })(v);
};
const same = (a: any, b: any) => { if (hex(C(a)) !== hex(C(b))) fail('scope_mismatch'); };
const sortedDevices: Check = v => {
  array(device, 1, 32)(v);
  if (v.some((d: Body, i: number) => i && d.id <= v[i - 1].id)) fail();
};
const slot = (revision: 6 | 7) => object({ revision: literal(revision), ticket_id: h(16), pair_id: h(16), header: revision === 6 ? header6 : header7 });

export const checkGroupRoute: Check = bounded(v => {
  object({ ...p, binding: gateway, issued: integer(), expires: integer(), request_hash: h(32), requester: device,
    predecessor_epoch: integer(1), predecessor_hash: h(32), survivors: sortedDevices, r6: slot(6), r7: slot(7) })(v);
  r7.lifetime(v);
  same(v.requester, v.survivors.find((d: Body) => d.id === v.requester.id) ?? null);
  if (!v.requester.admin) fail();
  for (const sibling of [v.r6, v.r7]) {
    same([sibling.header.issued, sibling.header.expires], [v.issued, v.expires]);
  }
  same([v.r6.header.origin, v.r6.header.locator], [v.r7.header.origin, v.r7.header.locator]);
  same(v.r7.header.group_id, v.group_id);
  for (const key of ['ticket_id', 'pair_id']) if (v.r6[key] === v.r7[key]) fail('scope_mismatch');
  for (const key of ['record_id', 'record_salt']) if (v.r6.header[key] === v.r7.header[key]) fail('scope_mismatch');
}, 32768);

export const checkContext: Check = bounded(object({ ...p, binding: gateway, selected_revision: literal(6, 7), pair_id: h(16),
  offer_hash: h(32), packet_hash: h(32), joiner, transcript_hash: nullable(h(32)) }), 4096);
export const checkPlanRoute: Check = bounded(v => {
  object({ ...p, binding: gateway, plan_id: h(16), plan_start_hash: h(32), pair_id: h(16), offer_hash: h(32), transcript_hash: h(32),
    predecessor_epoch: integer(1), predecessor_hash: h(32), survivors: array(object({ device, proposal_key: nullable(h(32)) }), 1, 32) })(v);
  sortedDevices(v.survivors.map((s: Body) => s.device));
}, 16384);

export function correlateSnapshots(route: Body, context: Body | null, plan: Body | null) {
  checkGroupRoute(route);
  if (context) {
    checkContext(context);
    same([context.group_id, context.binding], [route.group_id, route.binding]);
    same(context.pair_id, route[context.selected_revision === 6 ? 'r6' : 'r7'].pair_id);
    if (route.survivors.some((d: Body) => d.id === context.joiner.id)) fail('scope_mismatch');
  }
  if (plan) {
    checkPlanRoute(plan);
    if (!context || context.selected_revision !== 7) fail('scope_mismatch');
    for (const key of ['group_id', 'binding', 'pair_id', 'offer_hash', 'transcript_hash']) same(plan[key], context![key]);
    for (const key of ['predecessor_epoch', 'predecessor_hash']) same(plan[key], route[key]);
    same(plan.survivors.map((s: Body) => s.device), route.survivors);
  }
}

/** Group association is out of band: never add r7 keys to these r6 bodies. */
export function correlateGroupedR6Snapshots(route: Body, context: Body, status: Body, plan: Body | null) {
  correlateSnapshots(route, context, null); statusRoute6(status);
  same(context.selected_revision, 6);
  same([status.pair_id, status.offer_hash, status.issued, status.expires, status.requester, status.joiner, status.transcript_hash],
    [context.pair_id, context.offer_hash, route.issued, route.expires, route.requester, context.joiner, context.transcript_hash]);
  if (plan) {
    planRoute6(plan);
    if (context.transcript_hash === null) fail('scope_mismatch');
    same([plan.pair_id, plan.offer_hash, plan.predecessor_epoch, plan.predecessor_hash],
      [context.pair_id, context.offer_hash, route.predecessor_epoch, route.predecessor_hash]);
    same(plan.survivors.map((s: Body) => s.device), route.survivors);
  }
}

/** Public snapshot replay can only add its already accepted fixed key slots. */
export function checkSnapshotReplay(kind: 'context' | 'plan', saved: Body, next: Body) {
  (kind === 'context' ? checkContext : checkPlanRoute)(saved);
  (kind === 'context' ? checkContext : checkPlanRoute)(next);
  const strip = (v: Body) => kind === 'context' ? { ...v, transcript_hash: null }
    : { ...v, survivors: v.survivors.map((s: Body) => ({ ...s, proposal_key: null })) };
  if (hex(C(strip(saved))) !== hex(C(strip(next)))) fail('idempotency_conflict');
  const before = kind === 'context' ? [saved.transcript_hash] : saved.survivors.map((s: Body) => s.proposal_key);
  const after = kind === 'context' ? [next.transcript_hash] : next.survivors.map((s: Body) => s.proposal_key);
  if (before.some((v: any, i: number) => v !== null && v !== after[i])) fail('idempotency_conflict');
}

const request = signed('evidence-request');
const fetchFields = { request, wait_ms: integer(0, 25000) };
const evidenceResult: Check = bounded(object({ type: literal('add_auto_evidence_result'), request_id: h(16), enc: h(32), ciphertext: v => {
  if (typeof v !== 'string' || !/^(?:[a-f0-9]{2})+$/.test(v)) fail();
  const bucket = v.length / 2 - 16;
  if (bucket < 1024 || bucket > 131072 || !Number.isInteger(Math.log2(bucket))) fail();
} }), 270000);

export const errorCodes = ['not_found', 'unavailable', 'invalid_shape', 'invalid_encoding', 'unsupported_version', 'clock_skew',
  'pair_expired', 'forbidden', 'unauthenticated', 'idempotency_conflict', 'pair_used', 'locator_capacity', 'request_in_flight',
  'quota_exceeded', 'limit_exceeded', 'unknown_operation', 'unsupported_operation', 'temporarily_unavailable', 'rate_limited', 'invalid_envelope'] as const;

// These registries enumerate every new outer frame and exact nested body.
const fields: Record<string, Record<string, Check>> = {
  add_auto_legacy_recover: { group_id: h(16), frame: v => checkLegacy(v, false) },
  add_auto_legacy_recovered: { group_id: h(16), response: v => checkLegacy(v, true) },
  add_auto_group_register: { route: checkGroupRoute },
  add_auto_group_registered: { group_id: h(16), route_hash: h(32) },
  add_auto_group_put: { group_id: h(16), route_hash: h(32), r6_record: record(header6), r7_record: record(header7) },
  add_auto_group_stored: { group_id: h(16), route_hash: h(32), r6_record_hash: h(32), r7_record_hash: h(32) },
  add_auto_group_inspect: { group_id: h(16), route_hash: h(32) },
  add_auto_group_state: { group_id: h(16), route_hash: h(32), state: literal('registered', 'published', 'closed'), r6_record_hash: nullable(h(32)), r7_record_hash: nullable(h(32)) },
  add_auto_group_close: { group_id: h(16), route_hash: h(32), completed: literal(true, false) },
  add_auto_group_closed: { group_id: h(16), route_hash: h(32) },
  add_auto_context_register: { context: checkContext },
  add_auto_context_registered: { group_id: h(16), context_hash: h(32) },
  add_auto_plan_register: { route: checkPlanRoute },
  add_auto_plan_registered: { group_id: h(16), plan_id: h(16), route_hash: h(32) },
  add_auto_ticket_wait: { packet: packet7('request'), wait_ms: integer(0, 25000) },
  add_auto_ticket_poll: { group_id: h(16), after: integer(0, 30), limit: integer(1, 8) },
  add_auto_ticket_packets: { group_id: h(16), after: integer(0, 30), next: integer(0, 30),
    more: literal(true, false), packets: array(ticketEntry, 0, 8) },
  add_auto_ticket_result: { group_id: h(16), packet_hash: h(32), packet: packet7('result') },
  add_auto_ticket_result_stored: { group_id: h(16), packet_hash: h(32), request_id: h(16) },
  add_auto_ticket_fence: { group_id: h(16), route_hash: h(32) },
  add_auto_ticket_fenced: { group_id: h(16), route_hash: h(32), through: integer(0, 30), inbox_hash: h(32) },
  add_auto_ticket_refusal: { group_id: h(16), packet_hash: h(32), packet: packet7('result') },
  add_auto_ticket_refusal_stored: { group_id: h(16), packet_hash: h(32), request_id: h(16) },
  add_auto_packet_probe: { revision: literal(7) },
  add_auto_packet_ready: { revision: literal(7) },
  add_auto_packet_withdraw: { packet: packet7('request'), signature: h(64), wait_ms: literal(0) },
  add_auto_packet_terminal: {},
  add_auto_packet_poll: { group_id: h(16), after: integer(0,30), limit: integer(1,8) },
  add_auto_packet_jobs: { group_id: h(16), after: integer(0,30), next: integer(0,30), more: literal(true,false), jobs: array(v => { object({ admission: integer(1,30), revision: literal(6,7), packet_hash: h(32), header: header => v.revision===7 ? r7.checkBody('hpke-header',header) : packet6({header,enc:'00'.repeat(32),ciphertext:'00'.repeat(4112)}), packet: nullable(v.revision===7 ? packet7('request') : packet6), withdrawal: nullable(h(64)) })(v); },0,8) },
  add_auto_packet_terminal_store: { group_id: h(16), route_hash: h(32), result: packetTerminal.checkPacketTerminal },
  add_auto_packet_terminal_stored: { group_id: h(16), packet_hash: h(32) },
  add_auto_terminal_fence: { group_id: h(16), route_hash: h(32) },
  add_auto_terminal_fenced: { group_id: h(16), route_hash: h(32), through: integer(0, 30), inbox_hash: h(32) },
  add_auto_group_terminal: { group_id: h(16), route_hash: h(32), notice: terminal.checkTerminalNotice },
  add_auto_group_terminal_stored: { group_id: h(16), route_hash: h(32), notice_hash: h(32) },
  add_auto_terminal_probe: { revision: literal(7), disposition: literal('no_admissions') },
  add_auto_terminal_ready: { revision: literal(7), disposition: literal('no_admissions') },
  add_auto_ticket_terminal_wait: { packet: packet7('request'), wait_ms: integer(0, 25000) },
  add_auto_ticket_terminal: { packet_hash: h(32), header: header => r7.checkBody('hpke-header', header), notice: terminal.checkTerminalNotice },
  add_auto_work_subscribe: { request_id: h(16) },
  add_auto_work_ready: { request_id: h(16) },
  add_auto_work_available: { request_id: h(16) },
  add_auto_evidence_fetch: fetchFields,
  add_auto_member_fetch: fetchFields,
  add_auto_read_pending: { request_id: h(16) },
  add_auto_evidence_result: { request_id: h(16), enc: h(32), ciphertext: v => evidenceResult({ type: 'add_auto_evidence_result', request_id: '00'.repeat(16), enc: '00'.repeat(32), ciphertext: v }) },
  add_auto_read_poll: { channel: literal('status', 'survivor_evidence'), limit: integer(1, 8) },
  add_auto_read_requests: { channel: literal('status', 'survivor_evidence'), requests: array(object({ endpoint: h(16), admission: literal('historical', 'member'), request }), 0, 8) },
  add_auto_read_result: { group_id: h(16), request_id: h(16), response: evidenceResult },
  add_auto_read_result_stored: { group_id: h(16), request_id: h(16) },
  add_auto_notice: { group_id: h(16), envelope: v => checkBootstrapEnvelope(v) },
  add_auto_notice_stored: { group_id: h(16), id: h(16) },
};
export const connectorResponses = ['add_auto_packet_ready','add_auto_packet_jobs','add_auto_packet_terminal_stored','add_auto_terminal_fenced', 'add_auto_terminal_ready', 'add_auto_group_terminal_stored', 'add_auto_group_registered', 'add_auto_group_state', 'add_auto_group_closed', 'add_auto_context_registered',
  'add_auto_plan_registered', 'add_auto_ticket_packets', 'add_auto_ticket_result_stored', 'add_auto_ticket_fenced', 'add_auto_ticket_refusal_stored', 'add_auto_read_requests', 'add_auto_read_result_stored', 'add_auto_notice_stored', 'add_auto_legacy_recovered'];
export const connectorRequests = ['add_auto_packet_probe','add_auto_packet_poll','add_auto_packet_terminal_store','add_auto_terminal_fence', 'add_auto_terminal_probe', 'add_auto_group_terminal', 'add_auto_group_register', 'add_auto_group_inspect', 'add_auto_group_close', 'add_auto_context_register',
  'add_auto_plan_register', 'add_auto_ticket_poll', 'add_auto_ticket_result', 'add_auto_ticket_fence', 'add_auto_ticket_refusal', 'add_auto_read_poll', 'add_auto_read_result', 'add_auto_notice', 'add_auto_legacy_recover'];
export const RECOVERY_SUBSCRIBE = { ...r7.RELAY_SUBSCRIBE, type: 'add_auto_recovery_subscribe' } as const;
export const RECOVERY_READY = { ...r7.RELAY_READY, type: 'add_auto_recovery_ready' } as const;
export const frameTypes = ['add_auto_subscribe', 'add_auto_ready', 'add_auto_recovery_subscribe', 'add_auto_recovery_ready', ...Object.keys(fields), 'add_auto_rpc', 'add_auto_rpc_result'];

// Shape validation only. Frozen envelope signature, public-key authorization and
// AEAD verification still run at the existing endpoint/relay boundaries.
export function checkBootstrapEnvelope(v: Body) {
  exact(v, ['header', 'wraps', 'ciphertext', 'signature']);
  object({ v: literal(1), mode: literal('e2e_v1'), binding: gateway, epoch: literal(1), sender: h(16), seq: literal(1), id: h(16),
    time: integer(), notify_class: literal('silent'), bucket: integer(1024, 65536), nonce: h(12),
    recipients: array(object({ id: h(16), key_id: h(16) }), 1, 1) })(v.header);
  if (!Number.isInteger(Math.log2(v.header.bucket))) fail();
  array(object({ id: h(16), enc: h(32), ct: h(48) }), 1, 1)(v.wraps);
  same(v.wraps[0].id, v.header.recipients[0].id);
  h(v.header.bucket + 16)(v.ciphertext); h(64)(v.signature);
  if (C(v.header).length > 8192) fail('limit_exceeded');
}

export function checkFrame(v: Body): void {
  if (C(v).length > 280000) fail('limit_exceeded');
  if (v.type === 'add_auto_recovery_subscribe' || v.type === 'add_auto_recovery_ready') {
    r7.checkRelayNegotiation({ ...v, type: v.type === 'add_auto_recovery_ready' ? 'add_auto_ready' : 'add_auto_subscribe' },
      v.type === 'add_auto_recovery_ready' ? 'ready' : 'subscribe'); return;
  }
  if (v.type === 'add_auto_subscribe' || v.type === 'add_auto_ready') {
    r7.checkRelayNegotiation(v, v.type === 'add_auto_ready' ? 'ready' : 'subscribe'); return;
  }
  if (v.type === 'error') { object({ type: literal('error'), code: literal(...errorCodes) })(v); return; }
  if (v.type === 'add_auto_rpc' || v.type === 'add_auto_rpc_result') {
    const isRequest = v.type === 'add_auto_rpc', key = isRequest ? 'frame' : 'response';
    exact(v, ['type', 'request_id', key]); h(16)(v.request_id);
    const allowed = isRequest ? connectorRequests : [...connectorResponses, 'error'];
    if (!allowed.includes(v[key]?.type)) fail('unknown_operation');
    checkFrame(v[key]); return;
  }
  if (v.type === 'add_auto_packet_terminal') { packetTerminal.checkPacketTerminal(v); return; }
  if (!Object.hasOwn(fields, v.type)) fail('unknown_operation');
  object({ type: literal(v.type), ...fields[v.type] })(v);
  const max = v.type === 'add_auto_packet_jobs' ? 90000 : v.type === 'add_auto_packet_withdraw' ? 11264 : v.type === 'add_auto_packet_terminal_store' ? 4608 : ['add_auto_packet_poll','add_auto_packet_terminal_stored'].includes(v.type) ? 512 : v.type === 'add_auto_group_register' ? 32768 : v.type === 'add_auto_group_put' ? 85000 :
    ['add_auto_packet_probe', 'add_auto_packet_ready', 'add_auto_terminal_probe', 'add_auto_terminal_ready'].includes(v.type) ? 128 :
    v.type === 'add_auto_group_terminal_stored' ? 512 : v.type === 'add_auto_group_terminal' ? 4096 :
    v.type === 'add_auto_ticket_terminal' ? 4096 : v.type === 'add_auto_ticket_terminal_wait' ? 11264 :
    ['add_auto_ticket_fence', 'add_auto_ticket_fenced', 'add_auto_ticket_refusal_stored', 'add_auto_terminal_fence', 'add_auto_terminal_fenced'].includes(v.type) ? 512 :
    v.type === 'add_auto_ticket_refusal' ? 81920 :
    v.type === 'add_auto_ticket_packets' ? 90000 : v.type === 'add_auto_notice' ? 150000 :
    ['add_auto_evidence_fetch', 'add_auto_member_fetch'].includes(v.type) ? 2048 :
    v.type === 'add_auto_read_requests' ? 20000 : 280000;
  if (C(v).length > max) fail('limit_exceeded');
  if (v.type === 'add_auto_group_put') same(v.group_id, v.r7_record.header.group_id);
  if (v.type === 'add_auto_group_state') {
    if ((v.r6_record_hash === null) !== (v.r7_record_hash === null) ||
      v.state === 'registered' && v.r6_record_hash !== null || v.state === 'published' && v.r6_record_hash === null) fail();
  }
  if (v.type === 'add_auto_read_result') same(v.request_id, v.response.request_id);
  if (v.type === 'add_auto_group_terminal') same(v.group_id, v.notice.body.group_id);
  if (v.type === 'add_auto_ticket_terminal') terminal.checkTerminalResult(v);
  if (['add_auto_ticket_result', 'add_auto_ticket_refusal'].includes(v.type)) same(v.group_id, v.packet.header.group_id);
  if (v.type === 'add_auto_ticket_packets') {
    let cursor = v.after;
    const hashes = new Set<string>();
    for (const entry of v.packets) {
      if (entry.admission <= cursor || hashes.has(entry.packet_hash)) fail('scope_mismatch');
      if (entry.revision === 7) same(v.group_id, entry.packet.header.group_id);
      cursor = entry.admission; hashes.add(entry.packet_hash);
    }
    if (v.next !== cursor || v.more && !v.packets.length) fail('scope_mismatch');
  }
  if (v.type === 'add_auto_read_requests') for (const job of v.requests) {
    same(job.endpoint, job.request.body.device_id);
    const b = job.request.body;
    same(v.channel, b.recipient === 'reserved' || b.plan_id === null ? 'status' : 'survivor_evidence');
  }
}
export const decodeFrame = (bytes: Uint8Array): Body => { const v = parseCanonical(bytes); checkFrame(v); return v; };

/** Only chooses a socket permission, independent of saved group existence.
 * Runtime admission must still serialize flags, identity, quotas and storage. */
export function relayReadiness(subscribe: Body, creationEnabled: boolean, compatibilityEnabled = true): Body {
  checkFrame(subscribe);
  if (!['add_auto_subscribe', 'add_auto_recovery_subscribe'].includes(subscribe.type)) fail('unknown_operation');
  return structuredClone(creationEnabled && compatibilityEnabled && subscribe.type === 'add_auto_subscribe' ? r7.RELAY_READY : RECOVERY_READY);
}

/** One instance per admitted socket generation; never restore it on reconnect.
 * Deadlines and socket retirement are I/O obligations, not modeled timers. */
export class ConnectorReadiness {
  private mode: 'creation' | 'recovery' | null = null;
  private work: string | null = null;
  private ready = false;
  private retired = false;
  constructor(readonly creationEnabled: boolean) {}
  subscribe() { return structuredClone(this.creationEnabled ? r7.RELAY_SUBSCRIBE : RECOVERY_SUBSCRIBE); }
  accept(ack: Body) {
    if (this.retired) fail('unavailable');
    checkFrame(ack);
    const mode = ack.type === 'add_auto_recovery_ready' ? 'recovery' : ack.type === 'add_auto_ready' ? 'creation' : null;
    if (!mode || mode === 'creation' && !this.creationEnabled || this.mode && mode !== this.mode) fail('receipt_mismatch');
    this.mode = mode;
  }
  subscribeWork(request_id: string) {
    if (this.retired || !this.mode) fail('forbidden');
    h(16)(request_id);
    if (this.work && this.work !== request_id) fail('request_in_flight');
    this.work = request_id;
    return { type: 'add_auto_work_subscribe', request_id };
  }
  acceptWork(ack: Body) {
    if (this.retired || !this.mode || !this.work) fail('forbidden');
    checkFrame(ack);
    if (ack.type !== 'add_auto_work_ready' || ack.request_id !== this.work) fail('receipt_mismatch');
    this.ready = true;
  }
  get permitsCreation() { return !this.retired && this.ready && this.mode === 'creation' && this.creationEnabled; }
  requireRpc() { if (this.retired || !this.ready) fail('forbidden'); }
  retire() { this.retired = true; this.ready = false; this.work = null; this.mode = null; }
}

/** Round-9 and Round-11 gates augment the two frozen readiness ACKs.
 * A fresh instance and correlated RPC consumer belong to one socket generation. */
export class TerminalReadiness extends ConnectorReadiness {
  private terminal = false;
  private packetRequest: string | null = null;
  private packet = false;
  terminalProbe() {
    this.requireRpc();
    return { type: 'add_auto_terminal_probe', revision: 7, disposition: terminal.TERMINAL_DISPOSITION };
  }
  acceptTerminal(ack: Body) {
    this.requireRpc(); checkFrame(ack);
    if (ack.type !== 'add_auto_terminal_ready') fail('receipt_mismatch');
    this.terminal = true;
  }
  packetProbe(request_id: string) {
    this.requireRpc();
    if (!this.terminal) fail('forbidden');
    h(16)(request_id);
    if (this.packetRequest) fail('request_in_flight');
    this.packetRequest = request_id;
    return { type: 'add_auto_rpc', request_id, frame: { type: 'add_auto_packet_probe', revision: 7 } };
  }
  acceptPacket(reply: Body) {
    this.requireRpc();
    try {
      if (!this.terminal || !this.packetRequest) fail('forbidden');
      const refused = reply?.response?.type === 'error';
      checkRpcReply(reply, this.packetRequest, refused ? 'error' : 'add_auto_packet_ready', refused ? {} : { revision: 7 });
      if (refused) {
        if (!['unknown_operation', 'unsupported_operation', 'not_found', 'invalid_shape'].includes(reply.response.code)) fail('receipt_mismatch');
        this.packetRequest = null; this.packet = false;
        return;
      }
      this.packetRequest = null; this.packet = true;
    } catch (error) {
      this.retire(); throw error;
    }
  }
  packetTimeout(): never { this.retire(); return fail('outcome_unknown'); }
  get permitsAdapterCreation() { return this.permitsCreation && this.terminal && this.packet; }
  retire() { this.packet = false; this.packetRequest = null; this.terminal = false; super.retire(); }
}

/** Facts come from authenticated durable storage, never a caller's frame.
 * C checks pre-fence saves; R checks association/capacity/correlation separately.
 * This models the restricted allow-list, not storage/crypto/TTL qualification. */
export type RecoveryFacts = { group: boolean; exactAck?: boolean; snapshotRepair?: boolean; existingPlan?: boolean;
  admittedPacket?: boolean; savedResult?: boolean; authorizedJob?: boolean; authorizedNotice?: boolean; selectedR6?: boolean;
  savedTerminal?: boolean };
export function checkRecoveryCommand(frame: Body, saved: RecoveryFacts) {
  checkFrame(frame);
  if (!connectorRequests.includes(frame.type)) fail('unknown_operation');
  if (['add_auto_packet_probe','add_auto_terminal_probe'].includes(frame.type)) return; // No saved-work existence probe or group allocation.
  if (frame.type === 'add_auto_read_poll') return; // Filtered authorized existing-group jobs only.
  if (!saved.group) fail('unavailable');
  switch (frame.type) {
    case 'add_auto_packet_poll': return;
    case 'add_auto_packet_terminal_store': if (!saved.admittedPacket || !saved.savedTerminal) fail('not_found'); return;
    case 'add_auto_group_terminal': if (!saved.savedTerminal) fail('not_found'); return;
    case 'add_auto_terminal_fence': return; // Existing-group read/fence only; never selection or creation.
    case 'add_auto_group_register': if (!saved.exactAck) fail('not_found'); return;
    case 'add_auto_ticket_fence': if (!saved.exactAck) fail('not_found'); return;
    case 'add_auto_group_inspect': case 'add_auto_group_close': case 'add_auto_ticket_poll': return;
    case 'add_auto_context_register': if (!saved.exactAck && !(saved.snapshotRepair && saved.admittedPacket)) fail('not_found'); return;
    case 'add_auto_plan_register': if (!saved.existingPlan || !saved.exactAck && !saved.snapshotRepair) fail('not_found'); return;
    case 'add_auto_ticket_result': case 'add_auto_ticket_refusal': if (!saved.admittedPacket || !saved.savedResult) fail('not_found'); return;
    case 'add_auto_read_result': if (!saved.authorizedJob) fail('unavailable'); return;
    case 'add_auto_notice': if (!saved.authorizedNotice) fail('unavailable'); return;
    case 'add_auto_legacy_recover': {
      if (!saved.selectedR6) fail('unavailable');
      const inner = frame.frame;
      if (inner.type === 'add_code_read_poll') return;
      const mapped = inner.type === 'add_code_status_register' ? 'add_auto_context_register' : inner.type === 'add_code_plan_register' ? 'add_auto_plan_register'
        : inner.type === 'add_code_ticket_result' ? 'add_auto_ticket_result' : inner.type === 'add_code_read_result' ? 'add_auto_read_result' : 'add_auto_notice';
      // The closed legacy decoder above validates bytes; apply the same saved-work predicates.
      if (mapped === 'add_auto_context_register' && !saved.exactAck && !(saved.snapshotRepair && saved.admittedPacket) ||
        mapped === 'add_auto_plan_register' && (!saved.existingPlan || !saved.exactAck && !saved.snapshotRepair) ||
        mapped === 'add_auto_ticket_result' && (!saved.admittedPacket || !saved.savedResult)) fail('not_found');
      if (mapped === 'add_auto_read_result' && !saved.authorizedJob || mapped === 'add_auto_notice' && !saved.authorizedNotice) fail('unavailable');
    }
  }
}

/** Mode comes from this socket's two authenticated ACKs. liveAuthorization means
 * this operation's original r6 current-C/live-status/current-predecessor checks
 * (plus dual consent for a plan) passed at serialized admission, after awaits.
 * Initial status precedes comparison; it cannot grant plan consent. Not a wire bit
 * or storage proof; exact replay/repair otherwise keeps the recovery predicates. */
export function checkGroupedR6Command(frame: Body, mode: 'creation' | 'recovery',
  saved: RecoveryFacts & { liveAuthorization?: boolean }) {
  checkFrame(frame); same(frame.type, 'add_auto_legacy_recover');
  literal('creation', 'recovery')(mode);
  if (!saved.group || !saved.selectedR6) fail('unavailable');
  if (mode === 'creation' && saved.liveAuthorization &&
    ['add_code_status_register', 'add_code_plan_register'].includes(frame.frame.type)) return;
  checkRecoveryCommand(frame, saved);
}

/** Entries are the authenticated group's durable, nonconsuming inbox snapshot.
 * Admission/attempt charging remains the adapter's atomic storage obligation. */
export function ticketPage(poll: Body, entries: Body[]): Body {
  checkFrame(poll); same(poll.type, 'add_auto_ticket_poll');
  array(ticketEntry, 0, 30)(entries);
  let previous = 0;
  const hashes = new Set<string>();
  for (const entry of entries) {
    if (entry.admission <= previous || hashes.has(entry.packet_hash)) fail('scope_mismatch');
    if (entry.revision === 7) same(poll.group_id, entry.packet.header.group_id);
    previous = entry.admission; hashes.add(entry.packet_hash);
  }
  if (poll.after > previous) fail();
  const remaining = entries.filter(entry => entry.admission > poll.after);
  const packets = remaining.slice(0, poll.limit);
  const page = { type: 'add_auto_ticket_packets', group_id: poll.group_id, after: poll.after,
    next: packets.at(-1)?.admission ?? poll.after, more: remaining.length > packets.length, packets };
  checkTicketPage(poll, page);
  return page;
}

export function checkTicketPage(poll: Body, page: Body) {
  checkFrame(poll); checkFrame(page);
  same([poll.type, page.type], ['add_auto_ticket_poll', 'add_auto_ticket_packets']);
  same([page.group_id, page.after], [poll.group_id, poll.after]);
  if (page.packets.length > poll.limit || page.more && page.packets.length !== poll.limit) fail('scope_mismatch');
}

export const ticketSocketLimits = Object.freeze({ origin: 64, ip: 16, first_frame_ms: 5000, idle_ms: 5000, wait_ms: 25000 });

/** One deterministic origin-scoped policy instance. Real transports must reserve
 * upgrades atomically, restore attachments on eviction and close expired sockets.
 * Caller time is trusted monotonic elapsed time, never a peer timestamp. */
export class TicketSocketPolicy {
  private sockets = new Map<string, { ip: string; deadline: number; waiting: boolean; closing: boolean }>();

  upgrade(id: string, ip: string, now: number) {
    integer()(now);
    if (this.sockets.has(id)) fail('idempotency_conflict');
    // Deadline expiry requests a close; only the transport's close callback frees capacity.
    if (this.sockets.size >= ticketSocketLimits.origin ||
      [...this.sockets.values()].filter(s => s.ip === ip).length >= ticketSocketLimits.ip) fail('quota_exceeded');
    this.sockets.set(id, { ip, deadline: now + ticketSocketLimits.first_frame_ms, waiting: false, closing: false });
  }

  beginWait(id: string, now: number, waitMs: number, offerExpires: number) {
    integer()(now); integer(0, ticketSocketLimits.wait_ms)(waitMs); integer()(offerExpires);
    const socket = this.sockets.get(id);
    if (!socket || socket.closing || now >= socket.deadline) fail('unavailable');
    if (socket.waiting) fail('request_in_flight');
    if (now >= offerExpires) fail('pair_expired');
    socket.waiting = true; socket.deadline = Math.min(now + waitMs, offerExpires);
  }

  // Call after result/pending/error delivery, including wait expiry at deadline.
  finishWait(id: string, now: number) {
    integer()(now);
    const socket = this.sockets.get(id);
    if (!socket || socket.closing || !socket.waiting) fail('unavailable');
    // A late timer cannot renew an already elapsed idle deadline.
    socket.deadline = Math.min(now, socket.deadline) + ticketSocketLimits.idle_ms;
    socket.waiting = false;
  }

  expire(now: number): string[] {
    integer()(now);
    const closing: string[] = [];
    for (const [id, socket] of this.sockets) {
      if (socket.closing) continue;
      if (socket.waiting && now >= socket.deadline) {
        socket.waiting = false; socket.deadline += ticketSocketLimits.idle_ms;
      }
      if (now >= socket.deadline) { socket.closing = true; closing.push(id); }
    }
    return closing;
  }

  close(id: string) { this.sockets.delete(id); }
}

const chainScope = { ...p, binding: gateway, pair_id: h(16), offer_hash: h(32), invitation_hash: h(32) };
const chainRequest = bounded(object({ ...chainScope, request_id: h(16), device: joiner, after_epoch: integer(0, 1023) }), 2048);
const signedList = bounded(object({ body: object({ v: literal(1), binding: gateway, epoch: integer(1), previous: h(32),
  owner_key: h(32), connector: joiner, devices: sortedDevices }), signer: literal('owner'), signature: h(64) }), 32768);
const chainResult = bounded((v: Body) => {
  object({ ...chainScope, request_id: h(16), after_epoch: integer(0, 1023), lists: array(signedList, 0, 32), more: literal(true, false),
    error: literal(null, 'unavailable', 'limit_exceeded', 'quota_exceeded', 'pair_expired') })(v);
  if (v.error === null ? !v.lists.length : v.lists.length !== 0 || v.more) fail();
}, 49152);
const chainScopeValue = (v: Body) => Object.fromEntries(Object.keys(chainScope).map(k => [k, v[k]]));

/** offer, authenticatedDevice and currentHead are authenticated saved inputs
 * from C, never caller-selected keys/head or a grant inferred from a query.
 * Check new requests here; cached replay still verifies its exact saved seal. */
export async function checkChainAdmission(route: Body, context: Body | null, offer: SignedAuto, req: Body,
  authenticatedDevice: Body, currentHead: DeviceList, now: number, helloStarted = false) {
  correlateSnapshots(route, context, null); chainRequest(req); integer()(now);
  if (!context || context.selected_revision !== 7) fail('unavailable');
  if (now >= route.expires) fail('pair_expired');
  if (helloStarted || context.transcript_hash !== null) fail('pair_used');
  if (currentHead.body.epoch !== route.predecessor_epoch || await r7.hash(currentHead) !== route.predecessor_hash) fail('stale_epoch');
  same(authenticatedDevice, context.joiner); same(req.device, context.joiner);
  same([req.group_id, req.binding, req.pair_id, req.offer_hash],
    [context.group_id, context.binding, context.pair_id, context.offer_hash]);
  await checkChainScope(offer, req);
  same([offer.body.invitation.body.epoch, offer.body.invitation.body.list_hash],
    [route.predecessor_epoch, route.predecessor_hash]);
}

async function checkChainScope(offer: SignedAuto, req: Body) {
  signed('offer')(offer); chainRequest(req);
  const i = offer.body.invitation.body;
  same(chainScopeValue(req), { ...r7.MODE, group_id: offer.body.group_id, binding: i.qr.binding,
    pair_id: i.qr.pair_id, offer_hash: await r7.hash(offer), invitation_hash: await r7.hash(offer.body.invitation) });
  integer(1, 1024)(i.epoch);
  if (req.after_epoch >= i.epoch) fail('list_rollback');
}

/** Deterministic largest fitting page from C's verified fixed-head archive. */
export async function chainPage(offer: SignedAuto, req: Body, chain: DeviceList[]): Promise<Body> {
  await checkChainScope(offer, req);
  await verifyTrustedChain(offer.body.invitation, chain);
  const page: Body = { ...chainScopeValue(req), request_id: req.request_id, after_epoch: req.after_epoch, lists: [], more: false, error: null };
  for (const list of chain.slice(req.after_epoch, req.after_epoch + 32)) {
    signedList(list); page.lists.push(list);
    page.more = req.after_epoch + page.lists.length < chain.length;
    if (C(page).length > 49152) { page.lists.pop(); break; }
  }
  page.more = req.after_epoch + page.lists.length < chain.length;
  if (!page.lists.length) fail('limit_exceeded');
  chainResult(page); return page;
}

/** Returns a new prefix only after all page checks succeed. A partial prefix
 * never authorizes nonce creation: the caller still runs r7.verifyTicketResult. */
export async function verifyChainPage(offer: SignedAuto, req: Body, page: Body, prefix: DeviceList[]): Promise<DeviceList[]> {
  await checkChainScope(offer, req); chainResult(page);
  same(chainScopeValue(page), chainScopeValue(req)); same([page.request_id, page.after_epoch], [req.request_id, req.after_epoch]);
  if (page.error !== null) fail(page.error);
  const invite = offer.body.invitation;
  if (prefix.length !== req.after_epoch || req.after_epoch + page.lists.length > invite.body.epoch ||
    page.more !== (req.after_epoch + page.lists.length < invite.body.epoch)) fail('list_rollback');
  const next = [...prefix, ...page.lists] as DeviceList[];
  let previous: DeviceList | undefined;
  for (const list of next) {
    signedList(list); await verifyList(list, invite.body.owner_key, previous);
    same([list.body.binding, list.body.connector.id, list.body.connector.sign_key],
      [invite.body.qr.binding, invite.body.qr.connector_id, invite.body.qr.connector_sign]);
    previous = list;
  }
  if (!page.more) await verifyTrustedChain(invite, next);
  return next;
}

/** Wire size with fixed-width crypto fields and worst-case timestamp width;
 * this measures frozen Pair encoding, not a live seal or signature oracle. */
export function chainPairSize(operation: 'chain_request' | 'chain_result', body: Body): number {
  (operation === 'chain_request' ? chainRequest : chainResult)(body);
  const payload = { kind: 'trusted_add_auto_v1', revision: 7, operation, body };
  const bucket = Math.max(1024, 2 ** Math.ceil(Math.log2(C(payload).length + 4)));
  if (bucket > 65536) fail('limit_exceeded');
  const frame = { type: 'pair', pair_id: body.pair_id, envelope: {
    header: { v: 1, mode: 'e2e_v1', binding: body.binding, epoch: 1, sender: '00'.repeat(16), seq: 1,
      id: '00'.repeat(16), time: Number.MAX_SAFE_INTEGER, notify_class: 'silent', bucket, nonce: '00'.repeat(12),
      recipients: [{ id: '00'.repeat(16), key_id: '00'.repeat(16) }] },
    wraps: [{ id: '00'.repeat(16), enc: '00'.repeat(32), ct: '00'.repeat(48) }],
    ciphertext: '00'.repeat(bucket + 16), signature: '00'.repeat(64) } };
  const size = C(frame).length;
  if (size > (operation === 'chain_request' ? 10000 : 150000)) fail('limit_exceeded');
  return size;
}

/** Preflight includes existing unrelated Pair usage, not a double charge for
 * the first request. Runtime counters/journal still serialize every admission. */
export function checkChainBudget(pages: Body[], existingPackets = 0, existingBytes = 0) {
  integer()(existingPackets); integer()(existingBytes);
  array(chainResult, 1, 6)(pages);
  if (existingPackets + 2 * pages.length + 4 > 16 ||
    existingBytes + pages.reduce((n, page) => n + 10000 + chainPairSize('chain_result', page), 0) + 600000 > 1048576) fail('limit_exceeded');
}

/** Pure cursor/idempotency policy over already authenticated exchanges. Runtime
 * persists this journal together with the exact seals and actual Pair counters. */
export class ChainCursorPolicy {
  private exchanges: { id: string; request: Body; response: Body }[] = [];
  private through = 0;
  get servedThrough() { return this.through; }
  constructor(readonly head: number, saved: { id: string; request: Body; response: Body }[] = []) {
    integer(1, 1024)(head);
    for (const row of saved) this.record(row.id, row.request, row.response);
  }
  snapshot() { return structuredClone(this.exchanges); }
  record(id: string, req: Body, response: Body): Body {
    h(16)(id); chainRequest(req); chainResult(response);
    same(chainScopeValue(req), chainScopeValue(response)); same([id, req.request_id, req.after_epoch], [req.request_id, response.request_id, response.after_epoch]);
    const saved = this.exchanges.find(e => e.id === id);
    if (saved) {
      if (hex(C(saved.request)) !== hex(C(req)) || hex(C(saved.response)) !== hex(C(response))) fail('idempotency_conflict');
      return structuredClone(saved.response);
    }
    if (this.exchanges.length) {
      same(chainScopeValue(req), chainScopeValue(this.exchanges[0].request));
      same(req.device, this.exchanges[0].request.device);
    }
    if (req.after_epoch !== this.servedThrough || req.after_epoch >= this.head) fail('list_rollback');
    if (this.exchanges.length >= 6) fail('limit_exceeded');
    if (response.error === null && (req.after_epoch + response.lists.length > this.head ||
      response.more !== (req.after_epoch + response.lists.length < this.head) ||
      response.lists.some((list: DeviceList, i: number) => list.body.epoch !== req.after_epoch + i + 1))) fail('list_rollback');
    // Refusal does not advance, and a new ID can retry the unadvanced cursor.
    this.exchanges.push(structuredClone({ id, request: req, response }));
    if (response.error === null) this.through += response.lists.length;
    return structuredClone(response);
  }
  requireHello() { if (this.servedThrough !== this.head) fail('list_rollback'); }
}

const submission = object({ proof: v => r7.checkProof(v), label: signed('device-label'), acceptance: signed('auto-accept') });
export const checkAuthorization: Check = object({ ...p, binding: gateway, offer_request: signed('offer-request'), offer: signed('offer'),
  proof: v => r7.checkProof(v), label: signed('device-label'), acceptance: signed('auto-accept') });
const offerBundle = object({ request: signed('offer-request'), r6_request: r6signed('offer-request'), offer: signed('offer'),
  ticket: v => r7.checkBody('ticket', v), r6_offer: r6signed('offer'), r6_ticket: v => {
    exact(v, ['extension', 'revision', 'origin', 'locator', 'record_id', 'record_salt', 'issued', 'expires', 'ticket_id', 'ticket_key', 'bootstrap_enc']);
    const { ticket_id, ticket_key, bootstrap_enc, ...header } = v;
    header6(header); h(16)(ticket_id); h(32)(ticket_key); h(32)(bootstrap_enc);
  }, route_hash: h(32) });
const bootstrap: Record<string, Check> = {
  chain_request: chainRequest, chain_result: chainResult,
  offer_bundle: offerBundle, group_ready: signed('group-ready'), hello: v => r7.checkBody('hello', v),
  challenge: v => r7.checkProof(v, true), accept: submission, authorization: checkAuthorization,
  status_changed: object({ ...p, binding: gateway }),
  plan_start: signed('plan-start'), plan_binding: signed('plan-binding'), evidence: signed('evidence-result'), cancel: signed('cancel'),
};
export const bootstrapOperations = Object.keys(bootstrap);
export function checkBootstrap(v: Body) {
  exact(v, ['kind', 'revision', 'operation', 'body']);
  if (v.kind !== 'trusted_add_auto_v1' || v.revision !== 7) fail('unsupported_version');
  if (!Object.hasOwn(bootstrap, v.operation)) fail('unknown_operation');
  bounded(bootstrap[v.operation], v.operation === 'evidence' ? 66000 : v.operation === 'chain_result' ? 49152 : 32768)(v.body);
}
const deviceAdded = object({ request: signed('offer-request'), event: signed('device_added'),
  label: signed('device-label'), metadata: signed('device-metadata'), receipt: signed('commit-receipt') });
export const appChecks: Record<string, Check> = {
  trusted_add_auto_device_added: deviceAdded,
  trusted_add_auto_offer: v => r7.checkBody('group-create', v), trusted_add_auto_offer_result: offerBundle,
  trusted_add_auto_authorization_get: object({ ...p, binding: gateway }),
  trusted_add_auto_authorization_result: object({ authorization: nullable(checkAuthorization) }),
  trusted_add_auto_approve: signed('auto-approve'), trusted_add_auto_approve_result: object({ approval_hash: h(32) }),
  trusted_add_auto_cancel: signed('cancel'), trusted_add_auto_cancel_result: object({ group_id: h(16) }),
};
export function checkAppBody(operation: string, body: Body) {
  if (!Object.hasOwn(appChecks, operation)) fail('unknown_operation');
  bounded(appChecks[operation], 32768)(body);
}
export function checkHttpBody(kind: 'availability' | 'fetch' | 'records' | 'ticket' | 'ticket_wait' | 'ticket_pending' | 'ticket_result' | 'terminal_wait' | 'terminal_result' | 'error', v: Body) {
  const checks = {
    availability: object({ enabled: literal(true) }), fetch: bounded(object({ locator }), 128),
    records: object({ records: bounded(array(record(header7), 1, 4), 163840) }),
    ticket: packet7('request'), ticket_wait: bounded(object({ packet: packet7('request'), wait_ms: integer(0, 25000) }), 11264),
    ticket_pending: object({ pending: literal(true) }), ticket_result: object({ packet: packet7('result') }),
    terminal_wait: bounded(object({ packet: packet7('request'), wait_ms: integer(0, 25000) }), 11264),
    terminal_result: (v: Body) => v.type === 'add_auto_packet_terminal' ? packetTerminal.checkPacketTerminal(v) : terminal.checkTerminalResult(v),
    error: object({ error: literal(...errorCodes) }),
  };
  checks[kind](v);
}

/** Select an independently saved encryption key without any erased bearer.
 * current is an adapter-authenticated current Device for MemberFetch only;
 * it must never be constructed from request-supplied key material. */
export async function authorizeEvidence(route: Body, context: Body | null, plan: Body | null,
  req: SignedAuto, now: number, current?: Body): Promise<string> {
  correlateSnapshots(route, context, plan);
  request(req); integer()(now);
  const b = req.body;
  const unavailable = () => fail('unavailable');
  for (const key of ['group_id', 'binding', 'predecessor_epoch', 'predecessor_hash']) if (b[key] !== route[key]) unavailable();
  let who: Body | undefined, enc: string | undefined;
  if (b.recipient === 'reserved') {
    if (!context || context.selected_revision !== 7 || b.device_id !== context.joiner.id ||
      b.pair_id !== context.pair_id || b.transcript_hash !== null && b.transcript_hash !== context.transcript_hash ||
      b.plan_id !== null && (!plan || b.plan_id !== plan.plan_id || b.plan_start_hash !== plan.plan_start_hash) ||
      !current && now >= route.expires + 600000) unavailable();
    who = context!.joiner; enc = who!.enc_key;
  } else if (b.plan_id === null) {
    if (b.recipient !== 'predecessor' || b.device_id !== route.requester.id ||
      b.pair_id !== null && b.pair_id !== context?.pair_id || b.transcript_hash !== null && b.transcript_hash !== context?.transcript_hash) unavailable();
    who = route.requester; enc = who!.enc_key;
  } else {
    if (!context || context.selected_revision !== 7 || !plan || b.plan_id !== plan.plan_id || b.plan_start_hash !== plan.plan_start_hash ||
      b.pair_id !== plan.pair_id || b.transcript_hash !== plan.transcript_hash) unavailable();
    const saved = plan!.survivors.find((s: Body) => s.device.id === b.device_id);
    if (!saved || b.recipient === 'proposal' && saved.proposal_key === null) unavailable();
    who = saved.device; enc = b.recipient === 'proposal' ? saved.proposal_key : who!.enc_key;
  }
  try { await r7.verifyMessage('evidence-request', req, who!.sign_key); }
  catch (error) { return unavailable(); }
  if (current) {
    device(current);
    if (current.id !== b.device_id || current.sign_key !== who!.sign_key) unavailable();
    enc = current.enc_key;
  }
  return enc!;
}

export async function verifyPut(route: Body, put: Body) {
  checkGroupRoute(route); checkFrame(put);
  same(put.type, 'add_auto_group_put'); same(put.group_id, route.group_id);
  same(put.route_hash, await r7.hash(route));
  same(put.r6_record.header, route.r6.header); same(put.r7_record.header, route.r7.header);
  return { r6_record_hash: await r7.hash(put.r6_record), r7_record_hash: await r7.hash(put.r7_record) };
}
export async function frameHash(v: Body) { checkFrame(v); return hex(await sha(C(v))); }

export function checkRpcReply(reply: Body, requestId: string, expectedType: string, correlations: Body) {
  checkFrame(reply);
  if (reply.type !== 'add_auto_rpc_result' || reply.request_id !== requestId || reply.response.type !== expectedType) fail('receipt_mismatch');
  for (const [key, value] of Object.entries(correlations)) {
    if (!Object.hasOwn(reply.response, key) || hex(C(reply.response[key])) !== hex(C(value))) fail('receipt_mismatch');
  }
}

/** Both lists are from the receiver's independently verified pinned chain.
 * This verifies historical display evidence, never installs membership/keys. */
export async function verifyDeviceAdded(body: Body, predecessor: DeviceList, successor: DeviceList) {
  checkAppBody('trusted_add_auto_device_added', body);
  const { request, event, label, metadata, receipt } = body;
  const old = predecessor.body, next = successor.body, r = receipt.body, q = request.body;
  await verifyList(successor, old.owner_key, predecessor);
  await r7.verifyMessage('offer-request', request, old.owner_key);
  const requester = old.devices.find(d => d.id === q.requester);
  if (!requester?.admin) fail('untrusted_signer');
  r7.correlate(q, { binding: old.binding, owner_key: old.owner_key,
    predecessor_epoch: old.epoch, predecessor_hash: await r7.hash(predecessor) });
  r7.correlate(r, { group_id: q.group_id, binding: q.binding, expires: q.expires,
    predecessor_epoch: q.predecessor_epoch, predecessor_hash: q.predecessor_hash,
    epoch: next.epoch, list_hash: await r7.hash(successor) });
  // The event's Device is the exact new Device in the immediate successor;
  // subsequent current-epoch keys can differ and are never rolled back here.
  if (old.devices.some(d => d.id === r.device.id) || next.devices.length !== old.devices.length + 1 ||
    next.connector.id !== old.connector.id || next.connector.admin !== old.connector.admin) fail('scope_mismatch');
  for (const d of old.devices) {
    const n = next.devices.find(n => n.id === d.id);
    if (!n || n.sign_key !== d.sign_key || n.admin !== d.admin) fail('scope_mismatch');
  }
  same(next.devices.find(d => d.id === r.device.id) ?? null, r.device);
  await r7.verifyEvent(event, metadata, label, receipt, q.requester, q.issued, old.connector.sign_key);
  return { key: { binding: r.binding, group_id: r.group_id, epoch: r.epoch },
    event_hash: await r7.hash(event), body_hash: await r7.hash(body) };
}

/** Trusted records of authenticated protocol.accept against this list. No
 * network caller may supply these records as an alternative to negotiation. */
export type EventAcceptance = { endpoint: string; sign_key: string; list_hash: string; capability: string };
export async function checkDeviceAddedApp(app: Body, header: Header, current: DeviceList, accepted: EventAcceptance[]) {
  exact(app, ['kind', 'operation', 'request_id', 'scope', 'body', 'preview']);
  same([app.kind, app.operation, app.scope, app.preview], ['app_v3', 'trusted_add_auto_device_added', null, null]);
  h(16)(app.request_id); checkAppBody(app.operation, app.body);
  authorizeHeader(header, current);
  if (header.sender !== current.body.connector.id) fail('untrusted_signer');
  same(header.notify_class, 'silent');
  same(header.bucket, Math.max(1024, 2 ** Math.ceil(Math.log2(C(app).length + 4))));
  same(app.body.event.body.binding, current.body.binding);
  if (app.body.event.body.epoch > current.body.epoch) fail('scope_mismatch');
  const listHash = await r7.hash(current);
  if (!current.body.devices.every(d => accepted.some(a =>
    a.endpoint === d.id && a.sign_key === d.sign_key && a.list_hash === listHash && a.capability === r7.MODE.capability))) fail('unsupported_operation');
}

/** Caller commits this comparison and the verified body with its stream receipt
 * atomically. Receipt-first projection has a verified event_hash and a null
 * body_hash until its first ordinary App supplies the complete verified body. */
export function checkDeviceAddedReplay(saved: Body, next: Body) {
  if (hex(C(saved.key)) !== hex(C(next.key)) || saved.event_hash !== next.event_hash ||
    saved.body_hash !== null && saved.body_hash !== next.body_hash) fail('idempotency_conflict');
  return next;
}
