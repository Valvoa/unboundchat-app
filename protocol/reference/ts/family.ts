// SPDX-License-Identifier: MIT
import {C, hex, sha} from './crypto';
import {binding, bounded, bytes, checked, exact, fail, uint, window, type Signed} from './cloud-common';

export type Member = {id: string; key: string; role: 'owner' | 'admin' | 'member'};
export type FamilyPolicy = {v: 1; type: 'family_policy_v1'; family_id: string; owner_key: string; revision: number; previous: string; members: Member[]};
export type Invite = {v: 1; type: 'family_invite_v1'; family_id: string; policy_hash: string; revision: number; invite_id: string; member: Member; issued: number; expires: number};
export type Acceptance = {v: 1; type: 'family_accept_v1'; family_id: string; invite_hash: string; member_id: string};
export type ProfilePolicy = {v: 1; type: 'profile_policy_v1'; binding: string; owner_key: string; family_id: string; family_owner: string; member_id: string; member_key: string; revision: number; previous: string; active: boolean};
export type FamilyState = {policy: Signed<FamilyPolicy> | null; receipts: [string,string][]; pending: {invite_id: string; member: Member; revision: number}[]; retired: string[]; profiles: Signed<ProfilePolicy>[]};
function member(m: Member) {
  exact(m, ['id','key','role']); bytes(m.id, 16); bytes(m.key, 32);
  if (!['owner','admin','member'].includes(m.role)) fail('invalid_shape');
}
export class FamilyStore {
  state: FamilyState;
  constructor(public family: string, public owner: string, state?: FamilyState) {
    bytes(family, 16); bytes(owner, 32);
    this.state = structuredClone(state ?? {policy: null, receipts: [], pending: [], retired: [], profiles: []});
  }
  save() { return structuredClone(this.state); }
  async apply(policy: Signed<FamilyPolicy>) {
    bounded(policy, 16384); const b = policy.body;
    exact(b, ['v','type','family_id','owner_key','revision','previous','members']);
    bytes(b.previous, 32); uint(b.revision, 1);
    if (b.v !== 1 || b.type !== 'family_policy_v1' || b.family_id !== this.family || b.owner_key !== this.owner) fail('wrong_scope');
    if (!Array.isArray(b.members) || !b.members.length || b.members.length > 64) fail('limit_exceeded');
    b.members.forEach(member);
    if (new Set(b.members.map(m=>m.id)).size !== b.members.length || new Set(b.members.map(m=>m.key)).size !== b.members.length ||
      b.members.map(m=>m.id).join() !== b.members.map(m=>m.id).sort().join() ||
      b.members.filter(m=>m.role==='owner').length !== 1 || !b.members.some(m=>m.role==='owner' && m.key===this.owner)) fail('invalid_shape');
    await checked('family-policy', policy, this.owner);
    const old = this.state.policy;
    if (old && hex(await sha(C(policy))) === hex(await sha(C(old)))) return 'duplicate';
    if (b.revision !== (old?.body.revision ?? 0) + 1 || b.previous !== (old ? hex(await sha(C(old))) : '00'.repeat(32))) fail('rollback');
    for (const m of b.members) {
      const prior = old?.body.members.find(p=>p.id===m.id);
      if (this.state.retired.includes(m.id) || (prior && prior.key !== m.key)) fail('retired_member');
      if (!prior && !(b.revision===1 && m.role==='owner') && !this.state.pending.some(p=>
        p.revision===b.revision-1 && p.member.id===m.id && p.member.key===m.key && p.member.role===m.role)) fail('invitation_required');
    }
    if (old) for (const m of old.body.members) if (!b.members.some(n=>n.id===m.id)) this.state.retired.push(m.id);
    this.state.policy = structuredClone(policy); this.state.pending = [];
    return 'applied';
  }
  async accept(invite: Signed<Invite>, acceptance: Signed<Acceptance>, now: number) {
    const p = this.state.policy; if (!p) fail('policy_required');
    bounded(invite, 2048); const i = invite.body, a = acceptance.body;
    exact(i, ['v','type','family_id','policy_hash','revision','invite_id','member','issued','expires']);
    exact(a, ['v','type','family_id','invite_hash','member_id']);
    bytes(i.invite_id,16); bytes(i.policy_hash,32); member(i.member); bytes(a.invite_hash,32);
    if (i.v!==1 || i.type!=='family_invite_v1' || a.v!==1 || a.type!=='family_accept_v1' ||
      i.family_id!==this.family || a.family_id!==this.family || a.member_id!==i.member.id || i.member.role==='owner') fail('wrong_scope');
    await checked('family-invite', invite, this.owner); await checked('family-accept', acceptance, i.member.key);
    const digest = hex(await sha(C(invite)));
    if (a.invite_hash!==digest) fail('wrong_scope');
    const receipt = this.state.receipts.find(r=>r[0]===i.invite_id);
    const request = hex(await sha(C({invite,acceptance})));
    if (receipt) { if (receipt[1]!==request) fail('idempotency_conflict'); return 'duplicate'; }
    window(i.issued,i.expires,now,600000);
    if (i.revision!==p.body.revision || i.policy_hash!==hex(await sha(C(p)))) fail('rollback');
    if (this.state.retired.includes(i.member.id) || p.body.members.some(m=>m.id===i.member.id || m.key===i.member.key) ||
      this.state.pending.some(m=>m.member.id===i.member.id || m.member.key===i.member.key)) fail('retired_member');
    if (this.state.pending.length>=64) fail('limit_exceeded');
    this.state.receipts.push([i.invite_id,request]);
    this.state.pending.push({invite_id:i.invite_id,member:structuredClone(i.member),revision:i.revision});
    return 'accepted';
  }
  // pinnedOwner comes from a verified v1 binding, never from the family policy.
  async profile(policy: Signed<ProfilePolicy>, pinnedOwner: string) {
    bounded(policy, 2048); const b = policy.body;
    exact(b, ['v','type','binding','owner_key','family_id','family_owner','member_id','member_key','revision','previous','active']);
    binding(b.binding); bytes(b.owner_key,32); bytes(b.member_id,16); bytes(b.member_key,32); bytes(b.previous,32); uint(b.revision,1);
    if (b.v!==1 || b.type!=='profile_policy_v1' || b.family_id!==this.family || b.family_owner!==this.owner ||
      b.owner_key!==pinnedOwner || typeof b.active!=='boolean') fail('wrong_scope');
    await checked('profile-policy', policy, pinnedOwner);
    const old = this.state.profiles.find(p=>p.body.binding===b.binding);
    if (old && hex(await sha(C(old)))===hex(await sha(C(policy)))) return 'duplicate';
    if (old && old.body.owner_key!==pinnedOwner) fail('wrong_scope');
    if (b.revision!==(old?.body.revision??0)+1 || b.previous!==(old?hex(await sha(C(old))):'00'.repeat(32))) fail('rollback');
    if (b.active && !this.state.policy?.body.members.some(m=>m.id===b.member_id && m.key===b.member_key)) fail('forbidden');
    this.state.profiles = [...this.state.profiles.filter(p=>p.body.binding!==b.binding),structuredClone(policy)];
    return 'applied';
  }
  allows(memberKey: string, route: string, operation: 'health' | 'metadata' | 'content' | 'restore' | 'invite') {
    const m = this.state.policy?.body.members.find(m=>m.key===memberKey);
    if (!m) return false;
    if (operation==='invite') return m.role==='owner';
    const p = this.state.profiles.find(p=>p.body.binding===route)?.body;
    if (!p?.active || !this.state.policy?.body.members.some(m=>m.id===p.member_id && m.key===p.member_key)) return false;
    return (operation==='health' || operation==='metadata') && (m.role==='owner' || m.role==='admin' || m.id===p.member_id);
  }
}
