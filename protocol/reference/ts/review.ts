// SPDX-License-Identifier: MIT
// Pure review-contract checks. Callers own durable transactions and receipt stores.
import {C, canonical, hex, unhex, cat, sha, sign, verify} from './crypto';
import {exact, domain, verifyList, type DeviceList} from './protocol';
const fail=(code:string):never=>{throw Error(code);};
const same=(a:unknown,b:unknown)=>canonical(a)===canonical(b);
const h=(s:any,n:number)=>{if(typeof s!=='string'||!new RegExp(`^[0-9a-f]{${n*2}}$`).test(s))fail('invalid_shape');};
export type ReviewedPrompt={binding:string;channelId:string;conversationId:string;promptMessageId:string;promptId:string;action:object;options:{id:string;label:string}[];owner:string;body:string};
export class PromptStore {
  #current?:{review:ReviewedPrompt;version:string;submitted:boolean};
  constructor(public used=new Set<string>()){}
  save(){return structuredClone({used:[...this.used],current:this.#current??null});}
  static load(state:any){const p=new PromptStore(new Set(state.used));p.#current=structuredClone(state.current)??undefined;return p;}
  publish(review:ReviewedPrompt,version:string) {
    h(version,32);C(review);
    if(this.#current&&same(this.#current.review,review)&&this.#current.version===version)return;
    if(this.used.has(version))fail('idempotency_conflict');
    this.used.add(version);this.#current={review:structuredClone(review),version,submitted:false};
  }
  accept(answer:any) {
    exact(answer,['binding','channelId','conversationId','promptMessageId','promptId','optionId','answerId','promptVersion']);
    const p=this.#current;if(!p||p.submitted||answer.promptVersion!==p.version)fail('prompt_outdated');
    for(const k of ['binding','channelId','conversationId','promptMessageId','promptId'] as const)if(answer[k]!==p.review[k])fail('prompt_outdated');
    if(!p.review.options.some(o=>o.id===answer.optionId))fail('prompt_outdated');
    p.submitted=true;return 'accepted';
  }
}
export type RecoveryBody={v:1;binding:string;epoch:number;list_hash:string;sender:string;id:string;code:'stream_reset_required'};
export async function recoveryHint(body:RecoveryBody,sk:Uint8Array){return {body,signature:hex(await sign(sk,cat(domain('recovery'),C(body))))};}
export async function checkRecovery(hint:any,list:DeviceList,seen:Set<string>) {
  exact(hint,['body','signature']);exact(hint.body,['v','binding','epoch','list_hash','sender','id','code']);
  const b=hint.body;h(b.id,16);h(b.list_hash,32);h(hint.signature,64);
  if(C(hint).length>1024)fail('limit_exceeded');
  if(b.v!==1||b.binding!==list.body.binding||b.epoch!==list.body.epoch||b.list_hash!==hex(await sha(C(list)))||b.sender!==list.body.connector.id||b.code!=='stream_reset_required')fail('invalid_shape');
  if(!await verify(unhex(list.body.connector.sign_key),cat(domain('recovery'),C(b)),unhex(hint.signature)))fail('invalid_signature');
  if(seen.has(b.id))return 'duplicate';seen.add(b.id);return 'owner_rotation_requested';
}
// Recovery carries only public membership metadata, independently of App streams.
export async function recoveryExchange(body:any,sk:Uint8Array){return {body,signature:hex(await sign(sk,cat(domain('recovery-exchange'),C(body))))};}
export class RecoveryStore {
  constructor(public list:DeviceList,public state:any={plan:null,proposals:[],committed:null,cancelled:false,receipts:[]}){}
  save(){return structuredClone(this.state);}
  async accept(frame:any){
    if(C(frame).length>65536)fail('limit_exceeded');
    exact(frame,['body','signature']);const b=frame.body,lb=this.list.body;
    exact(b,['v','binding','epoch','list_hash','sender','id','plan_id','kind','payload']);
    h(b.id,16);h(b.plan_id,16);h(b.list_hash,32);h(frame.signature,64);
    if(b.v!==1||b.binding!==lb.binding||b.epoch!==lb.epoch||b.list_hash!==hex(await sha(C(this.list))))fail('invalid_shape');
    const endpoint=[lb.connector,...lb.devices].find(d=>d.id===b.sender);
    const pk=b.sender==='owner'?lb.owner_key:endpoint?.sign_key;
    if(!pk)fail('untrusted_signer');
    if(!await verify(unhex(pk),cat(domain('recovery-exchange'),C(b)),unhex(frame.signature)))fail('invalid_signature');
    const digest=hex(await sha(C(frame))),old=this.state.receipts.find((r:any)=>r[0]===b.id);
    if(old){if(old[1]!==digest)fail('idempotency_conflict');return 'duplicate';}
    if(this.state.committed||this.state.cancelled)fail('revision_conflict');
    if(b.kind==='plan'){
      exact(b.payload,['clientActionId','next_epoch','previous','remove','added']);
      const p=b.payload;h(p.clientActionId,16);h(p.previous,32);
      if(b.sender!==lb.connector.id)fail('untrusted_signer');
      if(this.state.plan||p.next_epoch!==lb.epoch+1||p.previous!==b.list_hash||p.added!==null||!Array.isArray(p.remove)||p.remove.length>32||new Set(p.remove).size!==p.remove.length||p.remove.some((id:any)=>!lb.devices.some(d=>d.id===id))||p.remove.length===lb.devices.length)fail('revision_conflict');
      this.state.plan={...structuredClone(p),plan_id:b.plan_id};
    }else{
      const p=this.state.plan;if(!p||p.plan_id!==b.plan_id)fail('revision_conflict');
      const survivors=[lb.connector,...lb.devices.filter(d=>!p.remove.includes(d.id))];
      if(b.kind==='proposal'){
        exact(b.payload,['body','signature']);const q=b.payload.body;
        exact(q,['plan_id','binding','next_epoch','previous','endpoint_id','key_id','enc_key']);
        h(q.endpoint_id,16);h(q.key_id,16);h(q.enc_key,32);h(b.payload.signature,64);
        const d=survivors.find(d=>d.id===b.sender);
        if(!d||q.endpoint_id!==b.sender||q.plan_id!==p.plan_id||q.binding!==lb.binding||q.next_epoch!==p.next_epoch||q.previous!==p.previous||q.key_id===d.key_id||q.enc_key===d.enc_key||this.state.proposals.some((v:any)=>v.body.endpoint_id===b.sender))fail('revision_conflict');
        if(!await verify(unhex(d.sign_key),cat(domain('key-proposal'),C(q)),unhex(b.payload.signature)))fail('invalid_signature');
        this.state.proposals.push(structuredClone(b.payload));
      }else if(b.kind==='commit'){
        if(b.sender!=='owner')fail('untrusted_signer');
        await verifyList(b.payload,lb.owner_key,this.list);
        const next=[b.payload.body.connector,...b.payload.body.devices];
        if(next.length!==survivors.length||next[0].id!==lb.connector.id||this.state.proposals.length!==survivors.length||survivors.some(d=>{const n=next.find((n:any)=>n.id===d.id),q=this.state.proposals.find((v:any)=>v.body.endpoint_id===d.id)?.body;return !n||!q||n.key_id!==q.key_id||n.enc_key!==q.enc_key||n.admin!==d.admin;}))fail('revision_conflict');
        this.state.committed=structuredClone(b.payload);
      }else if(b.kind==='cancel'){
        exact(b.payload,[]);if(b.sender!=='owner')fail('untrusted_signer');this.state.cancelled=true;
      }else fail('invalid_shape');
    }
    this.state.receipts.push([b.id,digest]);return b.kind==='commit'?'committed':b.kind==='cancel'?'cancelled':'staged';
  }
}
export async function restoreAllowed(checkpoint:any,restored:any) {
  exact(checkpoint,['binding','ledgerThrough','ledgerHash','authenticated','rollbackWitness']);
  exact(restored,['binding','ledgerThrough','ledgerHash','records']);
  if(checkpoint.authenticated!==true||checkpoint.rollbackWitness!==true||checkpoint.binding!==restored.binding||checkpoint.ledgerThrough!==restored.ledgerThrough||checkpoint.ledgerHash!==restored.ledgerHash)fail('recovery_blocked');
  if(!Array.isArray(restored.records)||restored.records.length!==checkpoint.ledgerThrough)fail('recovery_blocked');
  let digest=new Uint8Array(32);
  for(let i=0;i<restored.records.length;i++){const record=restored.records[i];exact(record,['seq','identity','fingerprint','state']);if(record.seq!==i+1)fail('recovery_blocked');digest=await sha(cat(digest,C(record)));}
  if(hex(digest)!==checkpoint.ledgerHash)fail('recovery_blocked');
  return 'rotation_required';
}
export function scopedSender(sender:string,scope:any,mapping:any) {
  exact(scope,['deviceId','deviceGeneration','capabilityRevision']);
  if(sender!==mapping.endpoint||!same(scope,mapping.scope))fail('forbidden');return 'scoped';
}
export class PreviewCache {
  through=0;appAck=0;cache=new Map<number,string>();
  preview(seq:number,payload:any){this.cache.set(seq,canonical(payload));return 'cached';}
  foreground(seq:number,payload:any){if(seq!==this.through+1)fail('sequence_gap');this.cache.delete(seq);this.through=seq;return canonical(payload);}
}
// Persist one instance per binding; all OS actors share its lease and counters.
export class WorkBudget {
  window=-1;fetch=0;checks=0;decrypt=0;seen=new Set<string>();failures=0;retryAt=0;
  take(now:number,hint:string,fetch:number,checks:number,decrypt:number) {
    if(![now,fetch,checks,decrypt].every(n=>Number.isSafeInteger(n)&&n>=0))fail('invalid_shape');
    if(now<this.retryAt)return false;
    const window=Math.floor(now/60000);if(window>this.window){this.window=window;this.fetch=0;this.checks=0;this.decrypt=0;this.seen.clear();}
    if(this.seen.has(hint)||this.fetch+fetch>4||this.checks+checks>128||this.decrypt+decrypt>32)return false;
    this.seen.add(hint);this.fetch+=fetch;this.checks+=checks;this.decrypt+=decrypt;return true;
  }
  succeeded(){this.failures=0;this.retryAt=0;}
  failed(now:number){this.retryAt=now+Math.min(300000,1000*2**Math.min(this.failures++,9));}
}
export function pairCleanup(state:string,secret:string|null){return {state,secret:['paired','expired','cancelled'].includes(state)?null:secret};}
export type BlobProof={v:1;session:string;origin:string;binding:string;endpoint:string;epoch:number;method:'PUT'|'GET';file_id:string;index:number;digest:string;nonce:string;expires:number};
export async function blobProof(body:BlobProof,sk:Uint8Array){return {body,signature:hex(await sign(sk,cat(domain('blob-auth'),C(body))))};}
export async function checkBlob(proof:any,session:any,request:any,pk:string,used:Set<string>,now:number) {
  exact(proof,['body','signature']);const b=proof.body;
  exact(b,['v','session','origin','binding','endpoint','epoch','method','file_id','index','digest','nonce','expires']);
  h(b.session,32);h(b.file_id,16);h(b.digest,32);h(b.nonce,32);h(proof.signature,64);
  if(b.v!==1||(b.method==='GET'&&b.digest!=='00'.repeat(32))||!['PUT','GET'].includes(b.method)||!Number.isSafeInteger(b.index)||b.index<0||b.index>1599||!Number.isSafeInteger(b.expires)||now>=b.expires||b.expires>now+60000||!session.active||session.expires<b.expires||b.session!==session.id||b.origin!==session.origin||b.binding!==session.binding||b.endpoint!==session.endpoint||b.epoch!==session.epoch||!same(request,{method:b.method,file_id:b.file_id,index:b.index,digest:b.digest})||used.has(b.nonce))fail('unauthenticated');
  if(!session.grants.some((g:any)=>g.method===b.method&&g.file_id===b.file_id&&Number.isSafeInteger(g.chunks)&&g.chunks>=1&&g.chunks<=1600&&b.index<g.chunks))fail('forbidden');
  if(!await verify(unhex(pk),cat(domain('blob-auth'),C(b)),unhex(proof.signature)))fail('unauthenticated');
  used.add(b.nonce);return 'authorized';
}
export class MembershipPrepares {
  receipts=new Map<string,{fingerprint:string;plan_id:string;state:string}>();
  prepare(request:any,planId:string){
    exact(request,['clientActionId','expectedEpoch','remove','pair_id']);h(request.clientActionId,16);h(planId,16);
    const fingerprint=canonical(request),old=this.receipts.get(request.clientActionId);
    if(old){if(old.fingerprint!==fingerprint)fail('idempotency_conflict');return {plan_id:old.plan_id,state:old.state};}
    if([...this.receipts.values()].some(r=>r.plan_id===planId))fail('idempotency_conflict');
    this.receipts.set(request.clientActionId,{fingerprint,plan_id:planId,state:'staging'});return {plan_id:planId,state:'staging'};
  }
  cancel(planId:string){const r=[...this.receipts.values()].find(r=>r.plan_id===planId);if(!r)fail('revision_conflict');r.state='cancelled';}
}
export class MembershipPlan {
  cancelled=false;committed?:string;
  constructor(public plan:any){exact(plan,['plan_id','clientActionId','previous','next_epoch','candidate_hash']);}
  commit(planId:string,listHash:string){if(this.cancelled||planId!==this.plan.plan_id||listHash!==this.plan.candidate_hash)fail('revision_conflict');if(this.committed)return 'duplicate';this.committed=listHash;return 'committed';}
  cancel(planId:string){if(planId!==this.plan.plan_id||this.committed)fail('revision_conflict');this.cancelled=true;}
}
export class MediaIntents {
  receipts=new Map<string,string>();
  accept(intent:any){h(intent.mediaActionId,16);const fingerprint=canonical(intent);const old=this.receipts.get(intent.mediaActionId);if(old&&old!==fingerprint)fail('idempotency_conflict');this.receipts.set(intent.mediaActionId,fingerprint);return old?'duplicate':'allocated';}
}
// Shared-vector harness; each invocation starts with the supplied durable state.
export async function contractCase(v:any,list:DeviceList):Promise<any> {
  const x=v.input;
  switch(v.kind){
    case 'approval': {const p=new PromptStore();p.publish(x.review,x.version);for(const e of x.edits)p.publish(e.review,e.version);const result=p.accept(x.answer);if(x.again)p.accept({...x.answer,answerId:'other'});return result;}
    case 'recovery':return checkRecovery(x.hint,list,new Set(x.seen));
    case 'recovery_exchange':{let store=new RecoveryStore(list);const results=[];for(const frame of x.frames){results.push(await store.accept(frame));if(x.reload)store=new RecoveryStore(list,store.save());}return results;}
    case 'continuation':if(x.strategy!=='seed')fail('unsupported_operation');return 'seed_only';
    case 'restore':return restoreAllowed(x.checkpoint,x.restored);
    case 'scope':return scopedSender(x.sender,x.scope,x.mapping);
    case 'preview':{const p=new PreviewCache();const seq=x.seq??2;p.preview(seq,x.payload);if(x.foreground)p.foreground(seq,x.payload);return {through:p.through,appAck:p.appAck,cached:p.cache.has(seq)};}
    case 'budget':{const b=new WorkBudget();return x.calls.map((c:any)=>c.fail?(b.failed(c.now),true):b.take(c.now,c.hint,c.fetch,c.checks,c.decrypt));}
    case 'cleanup':return pairCleanup(x.state,x.secret);
    case 'blob':return checkBlob(x.proof,x.session,x.request,x.pk,new Set(x.used),x.now);
    case 'membership_prepare':{const p=new MembershipPrepares();return x.calls.map((c:any)=>{if(c.cancel){p.cancel(c.plan_id);return 'cancelled';}return p.prepare(c.request,c.plan_id);});}
    case 'membership':{const p=new MembershipPlan(x.plan);if(x.cancel)p.cancel(x.plan.plan_id);return x.commits.map((c:any)=>p.commit(c.plan_id,c.hash));}
    case 'media_identity':{const m=new MediaIntents();return x.intents.map((i:any)=>m.accept(i));}
    default:fail('invalid_shape');
  }
}
