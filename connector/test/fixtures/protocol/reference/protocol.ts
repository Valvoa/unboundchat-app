// SPDX-License-Identifier: MIT
// @ts-nocheck -- frozen app-side interoperability fixture, not production code.
import {C, canonical, parseCanonical, utf8, hex, unhex, cat, u32, random, sha, hmac, extract, expand, sign, verify, hpkeSeal, hpkeOpen, aesSeal, aesOpen} from './crypto';
export const domain = (s: string) => utf8(`UnboundChat/e2e_v1/${s}\0`);
export function exact(o: any, keys: string[]) {
  if (!o || typeof o !== 'object' || Array.isArray(o) || Object.keys(o).sort().join(',') !== keys.sort().join(',')) throw Error('invalid_shape');
}
function bytes(s: string, n: number) { if (typeof s !== 'string' || unhex(s).length !== n) throw Error('invalid_shape'); }
function integer(n: number, min = 0) { if (!Number.isSafeInteger(n) || n < min) throw Error('invalid_shape'); }
function id(s: string) { bytes(s, 16); }
function binding(s: string) { if (typeof s !== 'string' || !/^gw-[a-zA-Z0-9_-]{1,80}$/.test(s)) throw Error('invalid_shape'); }
export interface Device {id: string; key_id: string; sign_key: string; enc_key: string; admin: boolean}
export interface Header {v: 1; mode: 'e2e_v1'; binding: string; epoch: number; sender: string; seq: number; id: string; time: number; notify_class: 'silent' | 'answer' | 'attention'; bucket: number; nonce: string; recipients: {id: string; key_id: string}[]}
export interface Envelope {header: Header; wraps: {id: string; enc: string; ct: string}[]; ciphertext: string; signature: string}
export interface DeviceList {body: {v: 1; binding: string; epoch: number; previous: string; owner_key: string; connector: Device; devices: Device[]}; signer: string; signature: string}
export function checkMode(pinned: string, offered: string) {
  if (pinned !== 'e2e_v1' || offered !== pinned) throw Error('downgrade_refused');
}
function device(d: Device) {
  exact(d, ['id','key_id','sign_key','enc_key','admin']); id(d.id); id(d.key_id); bytes(d.sign_key,32); bytes(d.enc_key,32);
  if (typeof d.admin !== 'boolean') throw Error('invalid_shape');
}
function listBody(b: DeviceList['body']) {
  exact(b, ['v','binding','epoch','previous','owner_key','connector','devices']);
  if (b.v !== 1) throw Error('unsupported_version'); binding(b.binding); integer(b.epoch,1); bytes(b.previous,32); bytes(b.owner_key,32); device(b.connector);
  if (b.connector.admin) throw Error('invalid_shape');
  if (!Array.isArray(b.devices) || b.devices.length < 1 || b.devices.length > 32) throw Error('limit_exceeded');
  b.devices.forEach(device);
  const all = [b.connector, ...b.devices];
  for (const field of ['id','key_id','sign_key','enc_key'] as const) if (new Set(all.map(x=>x[field])).size !== all.length) throw Error('invalid_shape');
  if (b.devices.map(x=>x.id).join() !== [...b.devices].sort((a,b)=>a.id<b.id?-1:a.id>b.id?1:0).map(x=>x.id).join()) throw Error('invalid_encoding');
  if (C(b).length > 32768) throw Error('limit_exceeded');
}
export async function signList(body: DeviceList['body'], signer: string, sk: Uint8Array): Promise<DeviceList> {
  listBody(body); return {body, signer, signature: hex(await sign(sk, cat(domain('device-list'), C({body,signer}))))};
}
export async function verifyList(list: DeviceList, pinnedOwner: string, previous?: DeviceList): Promise<void> {
  exact(list,['body','signer','signature']); listBody(list.body); bytes(list.signature,64);
  if (C(list).length > 32768) throw Error('limit_exceeded');
  const b = list.body; if (b.owner_key !== pinnedOwner) throw Error('untrusted_signer');
  let pk = pinnedOwner;
  if (!previous) {
    if (b.epoch !== 1 || b.previous !== '00'.repeat(32) || list.signer !== 'owner') throw Error('list_rollback');
  } else {
    if (b.binding !== previous.body.binding || b.epoch !== previous.body.epoch + 1 || b.previous !== hex(await sha(C(previous)))) throw Error('list_rollback');
    // All surviving endpoints rotate encryption keys across every epoch.
    for (const old of [previous.body.connector,...previous.body.devices]) {
      const next = [b.connector,...b.devices].find(d=>d.id===old.id);
      if (next && next.sign_key !== old.sign_key) throw Error('untrusted_signer');
      if (next && (next.enc_key===old.enc_key || next.key_id===old.key_id)) throw Error('rotation_required');
    }
    if (list.signer !== 'owner') throw Error('untrusted_signer');
  }
  if (!await verify(unhex(pk),cat(domain('device-list'),C({body:b,signer:list.signer})),unhex(list.signature))) throw Error('invalid_signature');
}
function header(h: Header) {
  exact(h,['v','mode','binding','epoch','sender','seq','id','time','notify_class','bucket','nonce','recipients']);
  checkMode('e2e_v1',h.mode); if(h.v!==1) throw Error('unsupported_version');
  binding(h.binding); integer(h.epoch,1); id(h.sender); integer(h.seq,1); id(h.id); integer(h.time); bytes(h.nonce,12);
  if (!['silent','answer','attention'].includes(h.notify_class)) throw Error('invalid_shape');
  if (!Number.isInteger(h.bucket) || h.bucket < 1024 || h.bucket > 262144 || (h.bucket & (h.bucket-1)) !== 0) throw Error('limit_exceeded');
  if (!Array.isArray(h.recipients) || h.recipients.length < 1 || h.recipients.length > 32) throw Error('limit_exceeded');
  if (C(h).length > 8192) throw Error('limit_exceeded');
  let last=''; for (const r of h.recipients) {exact(r,['id','key_id']);id(r.id);id(r.key_id);if(r.id<=last)throw Error('invalid_shape');last=r.id;}
}
function expectedRecipients(list: DeviceList, sender: string) {
  const b=list.body;
  if(sender===b.connector.id) return b.devices;
  if(!b.devices.some(d=>d.id===sender)) throw Error('untrusted_signer');
  return [b.connector];
}
export function authorizeHeader(h: Header,list: DeviceList) {
  header(h); const b=list.body;
  if(h.binding!==b.binding || h.epoch!==b.epoch) throw Error('stale_epoch');
  const expected=expectedRecipients(list,h.sender).map(d=>({id:d.id,key_id:d.key_id}));
  if(canonical(h.recipients)!==canonical(expected)) throw Error('recipient_mismatch');
  if(h.sender!==b.connector.id && h.notify_class!=='silent') throw Error('invalid_shape');
}
const wrapInfo = async (h: Header) => cat(domain('wrap'), await sha(C(h)));
const wrapAad = (h: Header, recipient: string) => C({header:h,recipient});
export function padded(payload: unknown, bucket: number) {
  const b=C(payload); if(b.length+4>bucket)throw Error('limit_exceeded');
  const p=new Uint8Array(bucket);p.set(u32(b.length));p.set(b,4);return p;
}
export function unpad(p: Uint8Array) {
  if(p.length<4)throw Error('invalid_shape');
  const n=new DataView(p.buffer,p.byteOffset,4).getUint32(0);
  if(n>p.length-4 || p.slice(4+n).some(x=>x!==0))throw Error('invalid_shape');
  return parseCanonical(p.slice(4,4+n));
}
// Fixed material is supplied ONLY by vector generation. Live callers omit it.
export async function buildEnvelope(h: Header,payload: unknown,list: DeviceList,signing: Uint8Array,fixed?: {key: Uint8Array; ephemeral: Uint8Array[]}): Promise<Envelope> {
  authorizeHeader(h,list); const key=fixed?.key??random(32);const info=await wrapInfo(h);
  const targets=expectedRecipients(list,h.sender);
  const wraps=[];
  for(let i=0;i<targets.length;i++) {
    const r=targets[i];const w=await hpkeSeal(unhex(r.enc_key),info,wrapAad(h,r.id),key,fixed?.ephemeral[i]);
    wraps.push({id:r.id,enc:hex(w.enc),ct:hex(w.ct)});
  }
  const unsigned={header:h,wraps,ciphertext:hex(await aesSeal(key,unhex(h.nonce),C(h),padded(payload,h.bucket)))};
  return {...unsigned,signature:hex(await sign(signing,cat(domain('envelope'),C(unsigned))))};
}
export async function openEnvelope(e: Envelope,recipient: string,sk: Uint8Array,list: DeviceList) {
  exact(e,['header','wraps','ciphertext','signature']);
  if (C(e).length > 600000) throw Error('limit_exceeded');
  authorizeHeader(e.header,list);
  if(!Array.isArray(e.wraps)||e.wraps.length!==e.header.recipients.length)throw Error('recipient_mismatch');
  bytes(e.ciphertext,e.header.bucket+16);bytes(e.signature,64);
  e.wraps.forEach((w,i)=>{exact(w,['id','enc','ct']);if(w.id!==e.header.recipients[i].id)throw Error('recipient_mismatch');bytes(w.enc,32);bytes(w.ct,48);});
  const {signature,...unsigned}=e;
  const d=[list.body.connector,...list.body.devices].find(d=>d.id===e.header.sender)!;
  if(!await verify(unhex(d.sign_key),cat(domain('envelope'),C(unsigned)),unhex(signature)))throw Error('invalid_signature');
  const w=e.wraps.find(w=>w.id===recipient);if(!w)throw Error('recipient_mismatch');
  const key=await hpkeOpen(sk,unhex(w.enc),await wrapInfo(e.header),wrapAad(e.header,recipient),unhex(w.ct));
  if(key.length!==32)throw Error('invalid_key');
  return unpad(await aesOpen(key,unhex(e.header.nonce),C(e.header),unhex(e.ciphertext)));
}
export interface PairTranscript {v: 1; url: string; binding: string; mode: 'e2e_v1'; pair_id: string; issued: number; expires: number; connector_id: string; connector_key_id: string; connector_sign: string; connector_enc: string; owner_key: string; device: Device; device_nonce: string; connector_nonce: string}
export async function pairing(t: PairTranscript,secret: Uint8Array,now: number) {
  exact(t,['v','url','binding','mode','pair_id','issued','expires','connector_id','connector_key_id','connector_sign','connector_enc','owner_key','device','device_nonce','connector_nonce']);
  checkMode('e2e_v1',t.mode); if(t.v!==1)throw Error('unsupported_version');binding(t.binding);id(t.pair_id);integer(t.issued);integer(t.expires);integer(now);
  if(t.expires<=t.issued || t.expires-t.issued>600000 || now<t.issued || now>=t.expires)throw Error('pair_expired');
  const url=new URL(t.url); if(!['https:','wss:'].includes(url.protocol)||url.username||url.password||url.hash||url.search||url.href!==t.url||t.url.length>2048)throw Error('invalid_shape');
  id(t.connector_id);id(t.connector_key_id);
  if(t.connector_id===t.device.id || t.connector_key_id===t.device.key_id)throw Error('invalid_shape');
  bytes(t.connector_sign,32);bytes(t.connector_enc,32);bytes(t.owner_key,32);device(t.device);bytes(t.device_nonce,32);bytes(t.connector_nonce,32);
  if(secret.length!==32)throw Error('invalid_key');
  if(C(t).length>8192)throw Error('limit_exceeded');
  const digest=await sha(C(t));
  const prk=await extract(digest,secret);
  const sasBytes=await expand(prk,cat(domain('sas'),digest),6);
  return {hash:hex(digest),device_proof:hex(await hmac(secret,cat(domain('pair-device'),digest))),connector_proof:hex(await hmac(secret,cat(domain('pair-connector'),digest))),sas:hex(sasBytes).match(/.{4}/g)!.join('-')};
}
// A single authenticated stream; caller persists this state with content, atomically.
// There is no out-of-order execution. Buffer elsewhere, then retry the missing prefix.
export class ReplayChecker {
  constructor(public epoch: number,public through=0,public lastId='',public lastHash='',public ids=new Map<string,{epoch:number;seq:number;hash:string}>()) {
    integer(epoch,1);integer(through);if(through>0){id(lastId);bytes(lastHash,32);const old=ids.get(lastId);if(old&&(old.epoch!==epoch||old.seq!==through||old.hash!==lastHash))throw Error('idempotency_conflict');ids.set(lastId,{epoch,seq:through,hash:lastHash});}
  }
  accept(epoch: number,seq: number,messageId: string,digest: string): 'new'|'duplicate' {
    integer(seq,1);id(messageId);bytes(digest,32);
    if(epoch!==this.epoch)throw Error('stale_epoch');
    if(seq===this.through && messageId===this.lastId) {
      if(digest!==this.lastHash)throw Error('idempotency_conflict');return 'duplicate';
    }
    const known=this.ids.get(messageId);
    if(known && (known.epoch!==epoch||known.seq!==seq||known.hash!==digest))throw Error('idempotency_conflict');
    if(seq<=this.through)throw Error('replay_rejected');
    if(seq!==this.through+1)throw Error('sequence_gap');
    this.ids.set(messageId,{epoch,seq,hash:digest});
    this.through=seq;this.lastId=messageId;this.lastHash=digest;return 'new';
  }
}
export interface MediaManifest {v: 1; binding: string; epoch: number; file_id: string; key: string; nonce_prefix: string; size: number; chunk_size: 65536; chunks: number; sha256: string; filename: string; mime: string}
function manifest(m: MediaManifest) {
  exact(m,['v','binding','epoch','file_id','key','nonce_prefix','size','chunk_size','chunks','sha256','filename','mime']);
  if(m.v!==1||m.chunk_size!==65536)throw Error('invalid_shape');binding(m.binding);integer(m.epoch,1);id(m.file_id);bytes(m.key,32);bytes(m.nonce_prefix,8);integer(m.size);bytes(m.sha256,32);
  if(m.size>104857600||m.chunks!==Math.max(1,Math.ceil(m.size/65536)))throw Error('limit_exceeded');
  if(typeof m.filename!=='string'||utf8(m.filename).length>1024||typeof m.mime!=='string'||utf8(m.mime).length>255||!/^[\x20-\x7e]+$/.test(m.mime))throw Error('invalid_shape');
}
function chunkAad(m: MediaManifest,i: number) {
  manifest(m);integer(i);if(i>=m.chunks)throw Error('invalid_shape');
  return C({binding:m.binding,epoch:m.epoch,file_id:m.file_id,index:i,chunks:m.chunks,size:m.size});
}
export async function mediaSeal(m: MediaManifest,i: number,plain: Uint8Array) {
  const aad=chunkAad(m,i); const length=i===m.chunks-1?m.size-i*65536:65536;
  if(plain.length!==length)throw Error('invalid_shape');
  const padded=new Uint8Array(65536);padded.set(plain);
  return aesSeal(unhex(m.key),cat(unhex(m.nonce_prefix),u32(i)),cat(domain('media'),aad),padded);
}
export async function mediaOpen(m: MediaManifest,i: number,ct: Uint8Array) {
  const aad=chunkAad(m,i);if(ct.length!==65552)throw Error('invalid_shape');
  const p=await aesOpen(unhex(m.key),cat(unhex(m.nonce_prefix),u32(i)),cat(domain('media'),aad),ct);
  const n=i===m.chunks-1?m.size-i*65536:65536;
  if(p.slice(n).some(x=>x!==0))throw Error('invalid_shape');return p.slice(0,n);
}
