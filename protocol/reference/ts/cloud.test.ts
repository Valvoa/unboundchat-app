// SPDX-License-Identifier: MIT
import {test, expect} from 'bun:test';
import {C, aesSeal, cat, expand, extract, hex, parseCanonical, publicKey, sha, unhex, u32} from './crypto';
import {label, signed} from './cloud-common';
import {verifyGrant, verifyLink, verifyStatus} from './entitlements';
import {FamilyStore} from './family';
import {BackupVerifier, CHUNK, MAX_CHUNKS, chainChunk, openChunk, openManifest, receiveRestoreKey,
  releaseRestoreKey, sealChunk, sealManifest, signDescriptor, unwrapMaster, verifyBackupKey, verifyDescriptor, verifyRestore} from './backups';
import {cloudVectors, digest, id, seed} from './cloud-vectors';

const e=await Bun.file(new URL('../../vectors/entitlements-v1.json',import.meta.url)).json();
const f=await Bun.file(new URL('../../vectors/family-v1.json',import.meta.url)).json();
const b=await Bun.file(new URL('../../vectors/backups-v1.json',import.meta.url)).json();
const request={...e.scope,audience:'mailbox' as const,now:e.now};
const grant=(body:any)=>signed('service-grant',body,seed(101));
const status=(body:any)=>signed('service-status',body,seed(101));
const reload=(x:any)=>JSON.parse(JSON.stringify(x));
const source={binding:b.descriptor.header.binding,owner:b.descriptor.header.owner_key,connector:b.descriptor.header.source_connector};

test('Phase 10 vectors reproduce exactly without touching frozen v1 vectors',async()=>{
  const all=await cloudVectors(); expect(all.entitlements).toEqual(e); expect(all.family).toEqual(f); expect(all.backups).toEqual(b);
  expect(await digest(e.grant.body)).toBe(e.grant_body_hash);
});
test('grants accept exact retries and valid audience-specific issues',async()=>{
  const pins=await verifyGrant(e.grant,e.status,e.trust,request);
  expect(await verifyGrant(e.grant,e.status,e.trust,request,reload(pins))).toEqual(pins);
  for (const audience of ['mailbox','push','backup'] as const) {
    const g=await grant({...e.grant.body,audience,grant_id:id(40)});
    expect((await verifyGrant(g,e.status,e.trust,{...request,audience})).generation).toBe(1);
  }
});
test('shared grant negative vectors reject cross-service/account/binding and expiry/refund',async()=>{
  for (const v of e.negatives) {
    const {name,error,status,...changes}=v;
    await expect(verifyGrant(e.grant,status?e.revoked:e.status,e.trust,{...request,...changes})).rejects.toThrow(error);
  }
});
test('grants reject tampering, unknown keys, extra content fields, unbounded life and invalid quotas',async()=>{
  const tampered=structuredClone(e.grant); tampered.body.quotas.backup_bytes++;
  await expect(verifyGrant(tampered,e.status,e.trust,request)).rejects.toThrow('invalid_signature');
  for (const change of [{key_id:id(99)},{issuer:'attacker'}]) await expect(verifyGrant(await grant({...e.grant.body,...change}),e.status,e.trust,request)).rejects.toThrow('untrusted_signer');
  for (const body of [
    {...e.grant.body,preview:'private'}, {...e.grant.body,v:2},
    {...e.grant.body,expires:e.now+900001}, {...e.grant.body,issued:e.now+1},
    {...e.grant.body,services:['push','mailbox']}, {...e.grant.body,services:['mailbox','mailbox']},
    {...e.grant.body,quotas:{...e.grant.body.quotas,people:0}},
    {...e.grant.body,quotas:{...e.grant.body.quotas,envelopes_daily:-1}},
    {...e.grant.body,quotas:{...e.grant.body.quotas,backup_bytes:null}},
  ]) {
    // Negative integers cannot even be canonically signed.
    if (body.quotas.envelopes_daily===-1) expect(()=>C(body)).toThrow();
    else await expect(verifyGrant(await grant(body),e.status,e.trust,request)).rejects.toThrow();
  }
  const zero=await grant({...e.grant.body,quotas:{...e.grant.body.quotas,envelopes_daily:0,push_daily:0}});
  await verifyGrant(zero,e.status,e.trust,request);
});
test('revocation pins persist on denial; refund/transfer/delete cannot roll back or resurrect',async()=>{
  let pins=await verifyGrant(e.grant,e.status,e.trust,request);
  pins=await verifyStatus(e.revoked,e.trust,{...request,now:e.now+1000},pins);
  pins=reload(pins);
  await expect(verifyGrant(e.grant,e.revoked,e.trust,{...request,now:e.now+1000},pins)).rejects.toThrow('revoked');
  await expect(verifyGrant(e.grant,e.status,e.trust,{...request,now:e.now+1000},pins)).rejects.toThrow('rollback');
  const revived=await status({...e.revoked.body,active:true,issued:e.now+2000,expires:e.now+62000});
  await expect(verifyStatus(revived,e.trust,{...request,now:e.now+2000},pins)).rejects.toThrow('rollback');
  const active=await status({...revived.body,generation:3});
  const newGrant=await grant({...e.grant.body,generation:3,issued:e.now+2000,expires:e.now+902000});
  expect((await verifyGrant(newGrant,active,e.trust,{...request,now:e.now+2000},pins)).generation).toBe(3);
  const fork=await status({...e.status.body,expires:e.now+59999});
  await expect(verifyStatus(fork,e.trust,request,await verifyStatus(e.status,e.trust,request))).rejects.toThrow('rollback');
});
test('status is separately signed, bounded and expires before a still-valid grant',async()=>{
  const wrong=await signed('service-grant',e.status.body,seed(101));
  await expect(verifyStatus(wrong,e.trust,request)).rejects.toThrow('invalid_signature');
  await expect(verifyStatus(await status({...e.status.body,expires:e.now+60001}),e.trust,request)).rejects.toThrow('expired');
  await expect(verifyGrant(e.grant,e.status,e.trust,{...request,now:e.now+60000})).rejects.toThrow('expired');
});
test('Cloud linking proves pinned owner and all challenge fields, never enrollment',async()=>{
  const {v,type,issued,expires,...expected}=e.link.body;
  expect(await verifyLink(e.link,expected,e.now)).toBe('owner_proved');
  for (const k of ['mailbox','account','cloud_account','binding','owner_key','nonce']) {
    await expect(verifyLink(e.link,{...expected,[k]:k==='mailbox'?'https://other.example':k==='binding'?'gw-other':'00'.repeat(k==='account'||k==='cloud_account'?16:32)},e.now)).rejects.toThrow('wrong_scope');
  }
  await expect(verifyLink(await signed('cloud-link',e.link.body,seed(101)),expected,e.now)).rejects.toThrow('invalid_signature');
  await expect(verifyLink(e.link,expected,expires)).rejects.toThrow('expired');
  const bad={...e.link.body,mailbox:'https://mailbox.example/path'};
  await expect(verifyLink(await signed('cloud-link',bad,seed(102)),{...expected,mailbox:bad.mailbox},e.now)).rejects.toThrow('invalid_shape');
});

async function familyFull() {
  let store=new FamilyStore(f.family_id,f.owner);
  await store.apply(f.genesis); await store.accept(f.invite,f.acceptance,f.now); await store.apply(f.added);
  store=new FamilyStore(f.family_id,f.owner,reload(store.save()));
  await store.accept(f.memberInvite,f.memberAcceptance,f.now); await store.apply(f.full);
  await store.profile(f.profile,f.profile_owner); return store;
}
test('family invite proves both parties, is single-use, and survives reload',async()=>{
  let s=new FamilyStore(f.family_id,f.owner); await s.apply(f.genesis);
  expect(await s.accept(f.invite,f.acceptance,f.now)).toBe('accepted');
  s=new FamilyStore(f.family_id,f.owner,reload(s.save()));
  expect(await s.accept(f.invite,f.acceptance,f.now+600001)).toBe('duplicate');
  expect(await s.apply(f.added)).toBe('applied'); expect(await s.apply(f.added)).toBe('duplicate');
  const changed=await signed('family-invite',{...f.invite.body,expires:f.now+599999},seed(110));
  const answer=await signed('family-accept',{...f.acceptance.body,invite_hash:await digest(changed)},seed(111));
  await expect(s.accept(changed,answer,f.now)).rejects.toThrow('idempotency_conflict');
});
test('family admins see only opted-in coarse data; all roles need separate content/restore authority',async()=>{
  const s=await familyFull();
  expect(s.allows(f.admin,f.profile.body.binding,'health')).toBe(true);
  expect(s.allows(f.admin,f.profile.body.binding,'metadata')).toBe(true);
  expect(s.allows(f.admin,'gw-unknown','health')).toBe(false);
  expect(s.allows(f.admin,f.profile.body.binding,'invite')).toBe(false);
  expect(s.allows(f.owner,f.profile.body.binding,'invite')).toBe(true);
  expect(s.allows(f.member,f.profile.body.binding,'health')).toBe(true);
  for (const key of [f.admin,f.member,f.owner]) for (const op of ['content','restore'] as const) expect(s.allows(key,f.profile.body.binding,op)).toBe(false);
  const ownProfile=await signed('profile-policy',{...f.profile.body,binding:'gw-owner-profile',owner_key:hex(await publicKey('Ed25519',seed(140))),member_id:f.genesis.body.members[0].id,member_key:f.owner},seed(140));
  await s.profile(ownProfile,ownProfile.body.owner_key);
  expect(s.allows(f.member,'gw-owner-profile','health')).toBe(false);
});
test('family shared negatives: admin signature, payer profile approval, rollback, missing invite',async()=>{
  const s=await familyFull();
  const actions=[
    ()=>signed('family-policy',f.removed.body,seed(111)).then(p=>s.apply(p)),
    ()=>signed('profile-policy',{...f.profile.body,revision:2,previous:'00'.repeat(32)},seed(110)).then(p=>s.profile(p,f.profile_owner)),
    ()=>s.apply(f.added),
    async()=>{const fresh=new FamilyStore(f.family_id,f.owner);await fresh.apply(f.genesis);return fresh.apply(f.added);},
  ];
  for (let i=0;i<actions.length;i++) await expect(actions[i]()).rejects.toThrow(f.negatives[i].error);
});
test('expired, stale, forged and wrong-recipient invitations fail',async()=>{
  const s=new FamilyStore(f.family_id,f.owner); await s.apply(f.genesis);
  await expect(s.accept(f.invite,f.acceptance,f.now+600000)).rejects.toThrow('expired');
  await expect(s.accept(f.invite,await signed('family-accept',f.acceptance.body,seed(112)),f.now)).rejects.toThrow('invalid_signature');
  await expect(s.accept(await signed('family-invite',f.invite.body,seed(111)),f.acceptance,f.now)).rejects.toThrow('invalid_signature');
  const other={...f.acceptance.body,member_id:id(99)};
  await expect(s.accept(f.invite,await signed('family-accept',other,seed(111)),f.now)).rejects.toThrow('wrong_scope');
  const stale=await signed('family-invite',{...f.invite.body,revision:2},seed(110));
  await expect(s.accept(stale,await signed('family-accept',{...f.acceptance.body,invite_hash:await digest(stale)},seed(111)),f.now)).rejects.toThrow('rollback');
});
test('removal, role demotion, profile withdrawal and their rollback pins survive restart',async()=>{
  let s=await familyFull(); await s.apply(f.removed);
  s=new FamilyStore(f.family_id,f.owner,reload(s.save()));
  expect(s.allows(f.admin,f.profile.body.binding,'health')).toBe(false);
  await expect(s.apply(f.full)).rejects.toThrow('rollback');
  const returning=await signed('family-invite',{...f.invite.body,revision:4,policy_hash:await digest(f.removed),invite_id:id(31)},seed(110));
  const answer=await signed('family-accept',{...f.acceptance.body,invite_hash:await digest(returning)},seed(111));
  await expect(s.accept(returning,answer,f.now)).rejects.toThrow('retired_member');
  const withdraw=await signed('profile-policy',{...f.profile.body,revision:2,previous:await digest(f.profile),active:false},seed(102));
  await s.profile(withdraw,f.profile_owner);
  s=new FamilyStore(f.family_id,f.owner,reload(s.save()));
  expect(s.allows(f.owner,f.profile.body.binding,'health')).toBe(false);
  await expect(s.profile(f.profile,f.profile_owner)).rejects.toThrow('rollback');
  const other=await familyFull();
  const demoted=await signed('family-policy',{...f.full.body,revision:4,previous:await digest(f.full),members:f.full.body.members.map((m:any)=>m.role==='admin'?{...m,role:'member'}:m)},seed(110));
  await other.apply(demoted); expect(other.allows(f.admin,f.profile.body.binding,'health')).toBe(false);
});

test('backup key chain authenticates owner, fresh rotations and historical descriptor',async()=>{
  await verifyBackupKey(b.key,source.owner,source.binding); await verifyDescriptor(b.descriptor,source);
  const next=await signed('backup-key',{...b.key.body,generation:2,previous:await digest(b.key),key_id:id(35),enc_key:hex(await publicKey('X25519',seed(130)))},seed(102));
  await verifyBackupKey(next,source.owner,source.binding,b.key);
  await expect(verifyBackupKey(b.key,source.owner,source.binding,next)).rejects.toThrow('rollback');
  await expect(verifyBackupKey(await signed('backup-key',{...next.body,enc_key:b.key.body.enc_key},seed(102)),source.owner,source.binding,b.key)).rejects.toThrow('rotation_required');
  await expect(verifyBackupKey(await signed('backup-key',b.key.body,seed(110)),source.owner,source.binding)).rejects.toThrow('invalid_signature');
  await expect(verifyDescriptor(b.descriptor,{...source,connector:hex(await publicKey('Ed25519',seed(110)))})).rejects.toThrow('wrong_scope');
});
test('backup owner unwraps, manifest authenticates, chunks stream and final chain verifies',async()=>{
  const master=await unwrapMaster(b.descriptor,unhex(b.backup_seed)); expect(hex(master)).toBe(b.master);
  const manifest=await openManifest(master,b.descriptor.header,unhex(b.descriptor.manifest)); expect(manifest).toEqual(b.manifest);
  const stream=new BackupVerifier(master,b.descriptor.header,manifest),parts=[];
  for (let i=0;i<b.ciphertexts.length;i++) parts.push(await stream.chunk(i,unhex(b.ciphertexts[i])));
  expect(await stream.finish()).toBe('verified'); expect(hex(await sha(cat(...parts)))).toBe(b.plain_sha256);
  await expect(unwrapMaster(b.descriptor,seed(131))).rejects.toThrow();
});
test('backup shared negatives: truncation, reorder, extra, substituted target, expiry, replay',async()=>{
  const stream=new BackupVerifier(unhex(b.master),b.descriptor.header,b.manifest);
  await stream.chunk(0,unhex(b.ciphertexts[0]));
  await expect(stream.finish()).rejects.toThrow(b.negatives[0].error);
  const other=new BackupVerifier(unhex(b.master),b.descriptor.header,b.manifest);
  await expect(other.chunk(1,unhex(b.ciphertexts[1]))).rejects.toThrow(b.negatives[1].error);
  await expect(openChunk(unhex(b.master),b.descriptor.header,2,unhex(b.ciphertexts[0]))).rejects.toThrow(b.negatives[2].error);
  await expect(verifyRestore(b.approval,b.descriptor,source,{...b.target,binding:'gw-attacker'},b.now)).rejects.toThrow(b.negatives[3].error);
  await expect(verifyRestore(b.approval,b.descriptor,source,b.target,b.now+600000)).rejects.toThrow(b.negatives[4].error);
  const used=new Set<string>(); expect(hex(await receiveRestoreKey(b.restoreKey,b.descriptor,source,b.target,b.now,unhex(b.target_seed),used))).toBe(b.master);
  await expect(receiveRestoreKey(b.restoreKey,b.descriptor,source,b.target,b.now,unhex(b.target_seed),new Set(reload([...used])))).rejects.toThrow(b.negatives[5].error);
});
test('GCM, signatures and manifest chain reject tampering, substitution, duplicate and changed count',async()=>{
  const master=unhex(b.master),h=b.descriptor.header;
  const changed=unhex(b.ciphertexts[0]); changed[0]^=1;
  await expect(openChunk(master,h,0,changed)).rejects.toThrow();
  await expect(openChunk(master,h,1,unhex(b.ciphertexts[0]))).rejects.toThrow();
  await expect(openChunk(master,{...h,archive_id:id(99)},0,unhex(b.ciphertexts[0]))).rejects.toThrow();
  await expect(openChunk(master,{...h,chunks:3},0,unhex(b.ciphertexts[0]))).rejects.toThrow();
  const badManifest=unhex(b.descriptor.manifest); badManifest[0]^=1;
  await expect(openManifest(master,h,badManifest)).rejects.toThrow();
  const d=structuredClone(b.descriptor); d.wrap.ct='00'.repeat(48);
  await expect(verifyDescriptor(d,source)).rejects.toThrow('invalid_signature');
  const {signature,...unsigned}=d; const resigned=await signDescriptor(unsigned,seed(121));
  await verifyDescriptor(resigned,source); await expect(unwrapMaster(resigned,unhex(b.backup_seed))).rejects.toThrow();
  const s=new BackupVerifier(master,h,{...b.manifest,chunk_chain:'00'.repeat(32)});
  await s.chunk(0,unhex(b.ciphertexts[0])); await expect(s.chunk(0,unhex(b.ciphertexts[0]))).rejects.toThrow('sequence_gap');
  await s.chunk(1,unhex(b.ciphertexts[1])); await expect(s.finish()).rejects.toThrow('integrity_failed');
});
test('empty snapshot, fixed padding and manifest/chunk key separation',async()=>{
  const e=b.empty,master=unhex(e.master),s=new BackupVerifier(master,e.header,e.manifest);
  expect((await s.chunk(0,unhex(e.ciphertext))).length).toBe(0); expect(await s.finish()).toBe('verified');
  expect(await openManifest(master,e.header,unhex(e.encrypted_manifest))).toEqual(e.manifest);
  await expect(openChunk(master,e.header,0,unhex(e.encrypted_manifest))).rejects.toThrow();
  const padded=new Uint8Array(CHUNK); padded[0]=1;
  const nonzero=await sealChunk(master,e.header,0,padded);
  await expect(new BackupVerifier(master,e.header,e.manifest).chunk(0,nonzero)).rejects.toThrow('invalid_padding');
  await expect(sealChunk(master,{...e.header,chunks:MAX_CHUNKS+1},0,padded)).rejects.toThrow('limit_exceeded');
  await expect(sealManifest(master,e.header,{...e.manifest,plain_bytes:CHUNK+1})).rejects.toThrow('invalid_shape');
  // Produce an authenticated but noncanonical manifest independently of the encoder.
  const headerHash=await sha(C(e.header)),key=await expand(await extract(headerHash,master),cat(label('backup-manifest-key'),headerHash),32);
  const raw=new TextEncoder().encode('{ "v":1}'),data=new Uint8Array(CHUNK); data.set(u32(raw.length)); data.set(raw,4);
  const ct=await aesSeal(key,new Uint8Array(12),cat(label('backup-manifest'),C(e.header)),data);
  await expect(openManifest(master,e.header,ct)).rejects.toThrow('invalid_encoding');
  const canonical=C(e.manifest),badPadding=new Uint8Array(CHUNK);
  badPadding.set(u32(canonical.length)); badPadding.set(canonical,4); badPadding[CHUNK-1]=1;
  await expect(openManifest(master,e.header,await aesSeal(key,new Uint8Array(12),cat(label('backup-manifest'),C(e.header)),badPadding))).rejects.toThrow('invalid_shape');
});
test('fresh owner-authorized restore key is target-bound and safe against simultaneous nonce replay',async()=>{
  await verifyRestore(b.approval,b.descriptor,source,b.target,b.now);
  const used=new Set<string>();
  const results=await Promise.allSettled([1,2].map(()=>receiveRestoreKey(b.restoreKey,b.descriptor,source,b.target,b.now,unhex(b.target_seed),used)));
  expect(results.filter(x=>x.status==='fulfilled').length).toBe(1);
  expect(results.filter(x=>x.status==='rejected').length).toBe(1);
  await expect(receiveRestoreKey(b.restoreKey,b.descriptor,source,b.target,b.now,seed(132),new Set())).rejects.toThrow();
  const payerApproval=await signed('backup-restore',b.approval.body,seed(110));
  await expect(verifyRestore(payerApproval,b.descriptor,source,b.target,b.now)).rejects.toThrow('invalid_signature');
  // A storage object cannot nominate a new owner or connector trust root.
  const attackerOwner=hex(await publicKey('Ed25519',seed(150))),attackerConnector=hex(await publicKey('Ed25519',seed(151)));
  const attackerKey=await signed('backup-key',{...b.key.body,owner_key:attackerOwner},seed(150));
  const attackerHeader={...b.descriptor.header,owner_key:attackerOwner,source_connector:attackerConnector};
  const attackerDescriptor=await signDescriptor({header:attackerHeader,key:attackerKey,wrap:b.descriptor.wrap,manifest:b.descriptor.manifest},seed(151));
  const attackerApproval=await signed('backup-restore',{...b.approval.body,descriptor_hash:await digest(attackerDescriptor)},seed(150));
  await expect(verifyRestore(attackerApproval,attackerDescriptor,source,b.target,b.now)).rejects.toThrow('wrong_scope');
  for (const change of [{target_binding:source.binding},{target_owner:source.owner},{target_sign:source.connector}]) {
    const a=await signed('backup-restore',{...b.approval.body,...change},seed(102));
    const target={...b.target,binding:a.body.target_binding,owner:a.body.target_owner,sign:a.body.target_sign};
    await expect(verifyRestore(a,b.descriptor,source,target,b.now)).rejects.toThrow('fresh_identity_required');
  }
  const changed={...b.restoreKey,ct:'00'.repeat(48)};
  await expect(receiveRestoreKey(changed,b.descriptor,source,b.target,b.now,unhex(b.target_seed),new Set())).rejects.toThrow('invalid_signature');
  const newApproval=await signed('backup-restore',{...b.approval.body,nonce:'33'.repeat(32)},seed(102));
  const fresh=await releaseRestoreKey(unhex(b.master),newApproval,seed(102),seed(133));
  expect(hex(await receiveRestoreKey(fresh,b.descriptor,source,{...b.target,nonce:newApproval.body.nonce},b.now,unhex(b.target_seed),new Set()))).toBe(b.master);
});
test('backup nonces preserve full big-endian index at 255, 256 and the hard limit',async()=>{
  const h={...b.descriptor.header,chunks:MAX_CHUNKS},master=seed(160),plain=new Uint8Array(CHUNK).fill(17),ciphertexts=[];
  const headerHash=await sha(C(h)),key=await expand(await extract(headerHash,master),cat(label('backup-chunk-key'),headerHash),32);
  for (const index of [255,256,MAX_CHUNKS-1]) {
    const nonce=new Uint8Array(12); new DataView(nonce.buffer).setUint32(8,index);
    const indexBytes=new Uint8Array(4); new DataView(indexBytes.buffer).setUint32(0,index);
    const expected=await aesSeal(key,nonce,cat(label('backup-chunk'),C(h),indexBytes),plain);
    const ct=await sealChunk(master,h,index,plain); expect(ct).toEqual(expected);
    expect(await openChunk(master,h,index,ct)).toEqual(plain); ciphertexts.push(hex(await sha(ct)));
  }
  expect(new Set(ciphertexts).size).toBe(3);
});
test('extension canonical bytes reject duplicate keys and extra fields',async()=>{
  expect(()=>parseCanonical(new TextEncoder().encode('{"v":1,"v":1}'))).toThrow('invalid_encoding');
  const d={...b.descriptor,plaintext:'never public'}; await expect(verifyDescriptor(d,source)).rejects.toThrow('invalid_shape');
  const s=await familyFull();
  await expect(s.profile(await signed('profile-policy',{...f.profile.body,content:true},seed(102)),f.profile_owner)).rejects.toThrow('invalid_shape');
});
