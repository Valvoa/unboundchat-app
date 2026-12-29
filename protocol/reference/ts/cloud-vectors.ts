// SPDX-License-Identifier: MIT
// Public fixed test keys only. No deployment credential may use these seeds.
import {C, hex, publicKey, sha} from './crypto';
import {signed} from './cloud-common';
import type {ServiceGrant, ServiceStatus, LinkChallenge} from './entitlements';
import type {FamilyPolicy, Invite, Acceptance, ProfilePolicy} from './family';
import {CHUNK, chainChunk, sealChunk, sealManifest, signDescriptor, wrapMaster, releaseRestoreKey,
  type BackupKey, type BackupHeader, type Manifest, type RestoreApproval} from './backups';

export const seed = (n: number) => new Uint8Array(32).fill(n);
export const id = (n: number) => n.toString(16).padStart(32,'0');
export const digest = async (x: unknown) => hex(await sha(C(x)));
const warning = 'PUBLIC TEST MATERIAL ONLY. Fixed seeds MUST NOT be used live.';
export async function cloudVectors() {
  const now=1792530000000;
  const billing=hex(await publicKey('Ed25519',seed(101))),owner=hex(await publicKey('Ed25519',seed(102)));
  const trust={issuer:'unbound-test',keys:{[id(1)]:billing}};
  const scope={account:id(2),binding:'gw-cloud-vector'};
  const gb: ServiceGrant={v:1,type:'service_grant_v1',issuer:trust.issuer,key_id:id(1),grant_id:id(3),...scope,
    audience:'mailbox',generation:1,issued:now,expires:now+900000,services:['backup','mailbox','push'],
    quotas:{envelopes_daily:null,push_daily:null,media_bytes:10737418240,backup_bytes:53687091200,retention_ms:2419200000,people:6}};
  const sb: ServiceStatus={v:1,type:'service_status_v1',issuer:trust.issuer,key_id:id(1),...scope,generation:1,active:true,issued:now,expires:now+60000};
  const grant=await signed('service-grant',gb,seed(101)),status=await signed('service-status',sb,seed(101));
  const revoked=await signed('service-status',{...sb,generation:2,active:false,issued:now+1000,expires:now+61000},seed(101));
  const linkBody: LinkChallenge={v:1,type:'cloud_link_v1',mailbox:'https://mailbox.example',...scope,cloud_account:id(4),owner_key:owner,nonce:'05'.repeat(32),issued:now,expires:now+600000};
  const link=await signed('cloud-link',linkBody,seed(102));
  const entitlements={warning,now,trust,scope,grant,status,revoked,link,
    grant_body_hash:await digest(gb),
    negatives:[
      {name:'wrong audience',audience:'push',error:'wrong_scope'},
      {name:'wrong account',account:id(9),error:'wrong_scope'},
      {name:'wrong binding',binding:'gw-other',error:'wrong_scope'},
      {name:'status expiry',now:now+60000,error:'expired'},
      {name:'refund generation',status:'revoked',now:now+1000,error:'revoked'},
    ]};

  const familyOwner=hex(await publicKey('Ed25519',seed(110))),admin=hex(await publicKey('Ed25519',seed(111))),member=hex(await publicKey('Ed25519',seed(112)));
  const fb: FamilyPolicy={v:1,type:'family_policy_v1',family_id:id(10),owner_key:familyOwner,revision:1,previous:'00'.repeat(32),members:[{id:id(11),key:familyOwner,role:'owner'}]};
  const genesis=await signed('family-policy',fb,seed(110));
  const ib: Invite={v:1,type:'family_invite_v1',family_id:fb.family_id,policy_hash:await digest(genesis),revision:1,invite_id:id(12),member:{id:id(13),key:admin,role:'admin'},issued:now,expires:now+600000};
  const invite=await signed('family-invite',ib,seed(110));
  const ab: Acceptance={v:1,type:'family_accept_v1',family_id:fb.family_id,invite_hash:await digest(invite),member_id:ib.member.id};
  const acceptance=await signed('family-accept',ab,seed(111));
  const added=await signed('family-policy',{...fb,revision:2,previous:await digest(genesis),members:[...fb.members,ib.member]},seed(110));
  const ib2: Invite={...ib,policy_hash:await digest(added),revision:2,invite_id:id(14),member:{id:id(15),key:member,role:'member'}};
  const memberInvite=await signed('family-invite',ib2,seed(110));
  const memberAcceptance=await signed('family-accept',{...ab,invite_hash:await digest(memberInvite),member_id:id(15)},seed(112));
  const full=await signed('family-policy',{...fb,revision:3,previous:await digest(added),members:[...added.body.members,ib2.member]},seed(110));
  const removed=await signed('family-policy',{...fb,revision:4,previous:await digest(full),members:[fb.members[0],ib2.member]},seed(110));
  const pb: ProfilePolicy={v:1,type:'profile_policy_v1',binding:scope.binding,owner_key:owner,family_id:fb.family_id,family_owner:familyOwner,
    member_id:id(15),member_key:member,revision:1,previous:'00'.repeat(32),active:true};
  const profile=await signed('profile-policy',pb,seed(102));
  const family={warning,now,family_id:fb.family_id,owner:familyOwner,profile_owner:owner,admin,member,genesis,invite,acceptance,added,memberInvite,memberAcceptance,full,removed,profile,
    negatives:[{name:'admin changes policy',error:'invalid_signature'},{name:'payer opts in profile',error:'invalid_signature'},{name:'old family policy',error:'rollback'},{name:'uninvited member',error:'invitation_required'}]};

  const backupSeed=seed(120),connector=hex(await publicKey('Ed25519',seed(121)));
  const kb: BackupKey={v:1,type:'backup_key_v1',binding:scope.binding,owner_key:owner,key_id:id(20),enc_key:hex(await publicKey('X25519',backupSeed)),generation:1,previous:'00'.repeat(32)};
  const key=await signed('backup-key',kb,seed(102));
  const master=seed(122);
  const h: BackupHeader={v:1,type:'backup_archive_v1',archive_id:id(21),binding:scope.binding,owner_key:owner,backup_key_id:kb.key_id,
    source_connector:connector,created:now,chunk_size:CHUNK,chunks:2};
  const plainBytes=CHUNK+3;
  const plain=Uint8Array.from({length:plainBytes},(_,i)=>i%251);
  const ciphertexts=[]; let chain=new Uint8Array(32);
  for (let i=0;i<h.chunks;i++) {
    const padded=new Uint8Array(CHUNK); padded.set(plain.subarray(i*CHUNK,(i+1)*CHUNK));
    const ct=await sealChunk(master,h,i,padded); ciphertexts.push(hex(ct)); chain=await chainChunk(chain,i,ct);
  }
  const m: Manifest={v:1,type:'backup_manifest_v1',header_hash:await digest(h),chunk_chain:hex(chain),plain_bytes:plainBytes,format:'ustar_profile_v1'};
  const descriptor=await signDescriptor({header:h,key,wrap:await wrapMaster(master,h,key,seed(123)),manifest:hex(await sealManifest(master,h,m))},seed(121));
  const target={binding:'gw-restored-vector',owner:hex(await publicKey('Ed25519',seed(125))),sign:hex(await publicKey('Ed25519',seed(126))),enc:hex(await publicKey('X25519',seed(127))),nonce:'22'.repeat(32)};
  const rb: RestoreApproval={v:1,type:'backup_restore_v1',archive_id:h.archive_id,descriptor_hash:await digest(descriptor),source_binding:h.binding,
    target_binding:target.binding,target_owner:target.owner,target_sign:target.sign,target_enc:target.enc,nonce:target.nonce,issued:now,expires:now+600000};
  const approval=await signed('backup-restore',rb,seed(102));
  const restoreKey=await releaseRestoreKey(master,approval,seed(102),seed(128));
  const emptyHeader={...h,archive_id:id(23),chunks:1};
  const emptyCiphertext=await sealChunk(seed(129),emptyHeader,0,new Uint8Array(CHUNK));
  const emptyManifest: Manifest={...m,header_hash:await digest(emptyHeader),plain_bytes:0,chunk_chain:hex(await chainChunk(new Uint8Array(32),0,emptyCiphertext))};
  const backups={warning,now,key,master:hex(master),backup_seed:hex(backupSeed),target_seed:hex(seed(127)),descriptor,manifest:m,ciphertexts,plain_bytes:plainBytes,plain_sha256:hex(await sha(plain)),
    plaintext_note:'Cipher-only byte pattern, not a valid USTAR payload. Filesystem importer is outside this reference.',
    target,approval,restoreKey,
    empty:{header:emptyHeader,master:hex(seed(129)),ciphertext:hex(emptyCiphertext),manifest:emptyManifest,encrypted_manifest:hex(await sealManifest(seed(129),emptyHeader,emptyManifest))},
    negatives:[{name:'missing final chunk',error:'integrity_failed'},{name:'chunk reorder',error:'sequence_gap'},{name:'extra chunk',error:'invalid_shape'},{name:'substitute target',error:'wrong_scope'},{name:'expired restore',error:'expired'},{name:'restore nonce reused',error:'replay_rejected'}]};
  return {entitlements,family,backups};
}
if (import.meta.main) {
  const all=await cloudVectors();
  for (const [name,value] of Object.entries(all)) await Bun.write(new URL(`../../vectors/${name}-v1.json`,import.meta.url),JSON.stringify(value,null,2)+'\n');
}
