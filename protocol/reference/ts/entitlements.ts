// SPDX-License-Identifier: MIT
import {C, hex, sha} from './crypto';
import {binding, bounded, bytes, checked, exact, fail, uint, window, type Signed} from './cloud-common';

export type Audience = 'mailbox' | 'push' | 'backup';
export type Quotas = {envelopes_daily: number | null; push_daily: number | null; media_bytes: number; backup_bytes: number; retention_ms: number; people: number};
export type ServiceGrant = {v: 1; type: 'service_grant_v1'; issuer: string; key_id: string; grant_id: string; account: string; binding: string; audience: Audience; generation: number; issued: number; expires: number; services: Audience[]; quotas: Quotas};
export type ServiceStatus = {v: 1; type: 'service_status_v1'; issuer: string; key_id: string; account: string; binding: string; generation: number; active: boolean; issued: number; expires: number};
export type Trust = {issuer: string; keys: Record<string, string>};
export type GrantPins = {generation: number; status_issued: number; status_hash: string; active: boolean};

function scope(b: ServiceGrant | ServiceStatus, trust: Trust, account: string, route: string) {
  if (b.v !== 1 || b.issuer !== trust.issuer || !Object.hasOwn(trust.keys, b.key_id)) fail('untrusted_signer');
  bytes(b.key_id, 16); bytes(b.account, 16); binding(b.binding); uint(b.generation, 1);
  if (b.account !== account || b.binding !== route) fail('wrong_scope');
}
export function quotas(q: Quotas) {
  exact(q, ['envelopes_daily', 'push_daily', 'media_bytes', 'backup_bytes', 'retention_ms', 'people']);
  for (const n of [q.envelopes_daily, q.push_daily]) if (n !== null) uint(n);
  for (const n of [q.media_bytes, q.backup_bytes, q.retention_ms]) uint(n);
  uint(q.people, 1);
}
// Persist these pins even when active=false or a later grant check fails.
export async function verifyStatus(status: Signed<ServiceStatus>, trust: Trust,
  expected: {account: string; binding: string; now: number}, pins: GrantPins = {generation: 0, status_issued: 0, status_hash: '', active: false}) {
  bounded(status,2048); const s=status.body;
  exact(s,['v','type','issuer','key_id','account','binding','generation','active','issued','expires']);
  scope(s,trust,expected.account,expected.binding);
  if (s.type!=='service_status_v1' || typeof s.active!=='boolean') fail('invalid_shape');
  await checked('service-status',status,trust.keys[s.key_id]); window(s.issued,s.expires,expected.now,60000);
  const digest=hex(await sha(C(status)));
  if (s.generation<pins.generation || s.issued<pins.status_issued || (s.generation===pins.generation && !pins.active && s.active) ||
    (s.issued===pins.status_issued && pins.status_hash!=='' && digest!==pins.status_hash)) fail('rollback');
  return {generation:s.generation,status_issued:s.issued,status_hash:digest,active:s.active};
}
// Returned pins MUST be committed atomically with admission. This helper does no I/O.
export async function verifyGrant(grant: Signed<ServiceGrant>, status: Signed<ServiceStatus>, trust: Trust,
  expected: {account: string; binding: string; audience: Audience; now: number}, pins: GrantPins = {generation: 0, status_issued: 0, status_hash: '', active: false}) {
  bounded(grant, 8192); bounded(status, 2048);
  const s = status.body, g = grant.body;
  exact(s, ['v','type','issuer','key_id','account','binding','generation','active','issued','expires']);
  exact(g, ['v','type','issuer','key_id','grant_id','account','binding','audience','generation','issued','expires','services','quotas']);
  scope(s, trust, expected.account, expected.binding); scope(g, trust, expected.account, expected.binding);
  if (s.type !== 'service_status_v1' || g.type !== 'service_grant_v1' || typeof s.active !== 'boolean') fail('invalid_shape');
  const next=await verifyStatus(status,trust,expected,pins);
  await checked('service-grant', grant, trust.keys[g.key_id]);
  window(s.issued, s.expires, expected.now, 60000); window(g.issued, g.expires, expected.now, 900000);
  bytes(g.grant_id, 16); quotas(g.quotas);
  if (!Array.isArray(g.services) || !g.services.length || g.services.length > 3 ||
    g.services.some(x => !['mailbox','push','backup'].includes(x)) ||
    g.services.join() !== [...new Set(g.services)].sort().join()) fail('invalid_shape');
  if (!['mailbox','push','backup'].includes(g.audience) || g.audience !== expected.audience || !g.services.includes(expected.audience)) fail('wrong_scope');
  if (!s.active || g.generation !== s.generation) fail('revoked');
  return next;
}

export type LinkChallenge = {v: 1; type: 'cloud_link_v1'; mailbox: string; account: string; cloud_account: string; binding: string; owner_key: string; nonce: string; issued: number; expires: number};
export async function verifyLink(link: Signed<LinkChallenge>, expected: Omit<LinkChallenge, 'v' | 'type' | 'issued' | 'expires'>, now: number) {
  const b = link.body;
  exact(b, ['v','type','mailbox','account','cloud_account','binding','owner_key','nonce','issued','expires']);
  if (b.v !== 1 || b.type !== 'cloud_link_v1') fail('invalid_shape');
  bytes(b.account, 16); bytes(b.cloud_account,16); binding(b.binding); bytes(b.owner_key, 32); bytes(b.nonce, 32);
  if (typeof b.mailbox !== 'string' || !/^https:\/\/[\x21-\x7e]+$/.test(b.mailbox) || b.mailbox.length > 256) fail('invalid_shape');
  const url=new URL(b.mailbox);
  if (url.origin!==b.mailbox || url.username || url.password || url.search || url.hash) fail('invalid_shape');
  for (const k of ['mailbox','account','cloud_account','binding','owner_key','nonce'] as const) if (b[k] !== expected[k]) fail('wrong_scope');
  window(b.issued, b.expires, now, 600000); await checked('cloud-link', link, expected.owner_key);
  return 'owner_proved'; // Cloud authentication and one-use challenge CAS are separate requirements.
}
