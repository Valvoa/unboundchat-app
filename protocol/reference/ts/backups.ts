// SPDX-License-Identifier: MIT
import {C, aesOpen, aesSeal, cat, expand, extract, hex, hpkeOpen, hpkeSeal, parseCanonical, random, sha, unhex, u32} from './crypto';
import {binding, bounded, bytes, checked, exact, fail, label, signed, uint, window, type Signed} from './cloud-common';

export const CHUNK = 65536;
export const MAX_CHUNKS = 1048576; // 64 GiB plaintext, streamed, never allocated from this count.
export type BackupKey = {v: 1; type: 'backup_key_v1'; binding: string; owner_key: string; key_id: string; enc_key: string; generation: number; previous: string};
export async function verifyBackupKey(key: Signed<BackupKey>, owner: string, route: string, previous?: Signed<BackupKey>) {
  const b = key.body;
  exact(b, ['v','type','binding','owner_key','key_id','enc_key','generation','previous']);
  binding(b.binding); bytes(b.owner_key,32); bytes(b.key_id,16); bytes(b.enc_key,32); bytes(b.previous,32); uint(b.generation,1);
  if (b.v!==1 || b.type!=='backup_key_v1' || b.binding!==route || b.owner_key!==owner) fail('wrong_scope');
  await checked('backup-key',key,owner,2048);
  if (b.generation!==(previous?.body.generation??0)+1 || b.previous!==(previous?hex(await sha(C(previous))):'00'.repeat(32))) fail('rollback');
  if (previous && (previous.body.owner_key!==owner || previous.body.binding!==route || previous.body.enc_key===b.enc_key || previous.body.key_id===b.key_id)) fail('rotation_required');
}
export type BackupHeader = {v: 1; type: 'backup_archive_v1'; archive_id: string; binding: string; owner_key: string; backup_key_id: string; source_connector: string; created: number; chunk_size: 65536; chunks: number};
export type Manifest = {v: 1; type: 'backup_manifest_v1'; header_hash: string; chunk_chain: string; plain_bytes: number; format: 'ustar_profile_v1'};
export type Descriptor = {header: BackupHeader; key: Signed<BackupKey>; wrap: {enc: string; ct: string}; manifest: string; signature: string};
export type RestoreApproval = {v: 1; type: 'backup_restore_v1'; archive_id: string; descriptor_hash: string; source_binding: string; target_binding: string; target_owner: string; target_sign: string; target_enc: string; nonce: string; issued: number; expires: number};
export type RestoreTarget = {binding: string; owner: string; sign: string; enc: string; nonce: string};
export type BackupSource = {binding: string; owner: string; connector: string};
export type BackupCaptureContext = {binding: string; ownerKey: string; connectorKey: string;
  connectorSigner: (bytes: Uint8Array) => Promise<Uint8Array>; backupKey: Signed<BackupKey>; created: number};
// Ops owns streaming I/O and cancellation. Completion is the publish/activation barrier.
export interface BackupCipher {
  encrypt(source: AsyncIterable<Uint8Array>, plainBytes: number, context: BackupCaptureContext): Promise<{
    chunks: AsyncIterable<{index: number; ciphertext: Uint8Array}>; descriptor: Promise<Descriptor>;
  }>;
  decrypt(descriptor: Descriptor, chunks: AsyncIterable<Uint8Array>, master: Uint8Array,
    source: BackupSource): {plain: AsyncIterable<Uint8Array>; verified: Promise<void>};
}

export function header(h: BackupHeader) {
  exact(h, ['v','type','archive_id','binding','owner_key','backup_key_id','source_connector','created','chunk_size','chunks']);
  if (h.v!==1 || h.type!=='backup_archive_v1' || h.chunk_size!==CHUNK) fail('invalid_shape');
  bytes(h.archive_id,16); binding(h.binding); bytes(h.owner_key,32); bytes(h.backup_key_id,16); bytes(h.source_connector,32); uint(h.created); uint(h.chunks,1);
  if (h.chunks>MAX_CHUNKS) fail('limit_exceeded');
}
async function keyFor(master: Uint8Array, h: BackupHeader, name: string) {
  if (master.length!==32) fail('invalid_key');
  const digest = await sha(C(h));
  return expand(await extract(digest,master),cat(label(name),digest),32);
}
const nonce = (index: number) => cat(new Uint8Array(8),u32(index));
function indexOf(h: BackupHeader, index: number) {
  header(h); uint(index); if (index>=h.chunks) fail('invalid_shape');
}
export async function sealChunk(master: Uint8Array, h: BackupHeader, index: number, padded: Uint8Array) {
  indexOf(h,index); if (padded.length!==CHUNK) fail('invalid_shape');
  return aesSeal(await keyFor(master,h,'backup-chunk-key'),nonce(index),cat(label('backup-chunk'),C(h),u32(index)),padded);
}
export async function openChunk(master: Uint8Array, h: BackupHeader, index: number, ct: Uint8Array) {
  indexOf(h,index); if (ct.length!==CHUNK+16) fail('invalid_shape');
  return aesOpen(await keyFor(master,h,'backup-chunk-key'),nonce(index),cat(label('backup-chunk'),C(h),u32(index)),ct);
}
export const chainChunk = async (chain: Uint8Array, index: number, ct: Uint8Array) => {
  bytes(hex(chain),32); uint(index); if (index>=MAX_CHUNKS || ct.length!==CHUNK+16) fail('invalid_shape');
  return sha(cat(chain,u32(index),await sha(ct)));
};
function manifest(m: Manifest, h: BackupHeader) {
  exact(m, ['v','type','header_hash','chunk_chain','plain_bytes','format']);
  bytes(m.header_hash,32); bytes(m.chunk_chain,32); uint(m.plain_bytes);
  if (m.v!==1 || m.type!=='backup_manifest_v1' || m.format!=='ustar_profile_v1' || Math.max(1,Math.ceil(m.plain_bytes/CHUNK))!==h.chunks) fail('invalid_shape');
}
export async function sealManifest(master: Uint8Array, h: BackupHeader, m: Manifest) {
  header(h); manifest(m,h); if (m.header_hash!==hex(await sha(C(h)))) fail('wrong_scope');
  const data=C(m); if (data.length>CHUNK-4) fail('limit_exceeded');
  const padded=new Uint8Array(CHUNK); padded.set(u32(data.length)); padded.set(data,4);
  return aesSeal(await keyFor(master,h,'backup-manifest-key'),nonce(0),cat(label('backup-manifest'),C(h)),padded);
}
export async function openManifest(master: Uint8Array, h: BackupHeader, ct: Uint8Array): Promise<Manifest> {
  header(h); if (ct.length!==CHUNK+16) fail('invalid_shape');
  const plain=await aesOpen(await keyFor(master,h,'backup-manifest-key'),nonce(0),cat(label('backup-manifest'),C(h)),ct);
  const n=new DataView(plain.buffer,plain.byteOffset,4).getUint32(0);
  if (n>CHUNK-4 || plain.subarray(4+n).some(x=>x!==0)) fail('invalid_shape');
  const m=parseCanonical(plain.subarray(4,4+n)); manifest(m,h);
  if (m.header_hash!==hex(await sha(C(h)))) fail('wrong_scope');
  return m;
}
export async function wrapMaster(master: Uint8Array, h: BackupHeader, key: Signed<BackupKey>, ephemeral = random(32)) {
  header(h); if (master.length!==32) fail('invalid_key');
  if (h.backup_key_id!==key.body.key_id || h.owner_key!==key.body.owner_key || h.binding!==key.body.binding) fail('wrong_scope');
  // The caller verifies and pins the full backup-key chain before capture.
  const w=await hpkeSeal(unhex(key.body.enc_key),cat(label('backup-wrap'),await sha(C(h))),C(h),master,ephemeral);
  return {enc:hex(w.enc),ct:hex(w.ct)};
}
export async function signDescriptor(unsigned: Omit<Descriptor,'signature'>, connectorSeed: Uint8Array): Promise<Descriptor> {
  return {...unsigned,signature:(await signed('backup-descriptor',unsigned,connectorSeed)).signature};
}
export async function verifyDescriptor(d: Descriptor, expected: BackupSource) {
  bounded(d, 140000); exact(d, ['header','key','wrap','manifest','signature']); header(d.header);
  const h=d.header;
  if (h.binding!==expected.binding || h.owner_key!==expected.owner || h.source_connector!==expected.connector) fail('wrong_scope');
  exact(d.wrap,['enc','ct']); bytes(d.wrap.enc,32); bytes(d.wrap.ct,48); bytes(d.manifest,CHUNK+16);
  const {signature,...body}=d; await checked('backup-descriptor',{body,signature},expected.connector,140000);
  // Historical certificates remain valid for reading old archives. Creation uses the latest chain pin.
  const k=d.key.body;
  exact(k,['v','type','binding','owner_key','key_id','enc_key','generation','previous']);
  bytes(k.key_id,16); bytes(k.enc_key,32); bytes(k.previous,32); uint(k.generation,1);
  if (k.v!==1 || k.type!=='backup_key_v1' || k.binding!==h.binding || k.owner_key!==h.owner_key || k.key_id!==h.backup_key_id) fail('wrong_scope');
  await checked('backup-key',d.key,expected.owner,2048);
}
export async function unwrapMaster(d: Descriptor, backupSeed: Uint8Array) {
  // Descriptor authentication is required before this low-level cipher operation.
  const master=await hpkeOpen(backupSeed,unhex(d.wrap.enc),cat(label('backup-wrap'),await sha(C(d.header))),C(d.header),unhex(d.wrap.ct));
  if (master.length!==32) fail('invalid_key'); return master;
}

// Verify into private staging only. No plaintext goes to the agent before finish().
export class BackupVerifier {
  private chain=new Uint8Array(32); private through=0;
  constructor(private master: Uint8Array, private h: BackupHeader, private m: Manifest) {
    header(h); manifest(m,h); this.master=master.slice(); this.h=structuredClone(h); this.m=structuredClone(m);
  }
  async chunk(index: number, ct: Uint8Array) {
    if (index!==this.through) fail('sequence_gap');
    const plain=await openChunk(this.master,this.h,index,ct);
    const length=index===this.h.chunks-1?this.m.plain_bytes-index*CHUNK:CHUNK;
    if (plain.subarray(length).some(x=>x!==0)) fail('invalid_padding');
    this.chain=await chainChunk(this.chain,index,ct); this.through++;
    return plain.slice(0,length);
  }
  async finish() {
    if (this.through!==this.h.chunks || this.m.header_hash!==hex(await sha(C(this.h))) || hex(this.chain)!==this.m.chunk_chain) fail('integrity_failed');
    return 'verified';
  }
}
export async function verifyRestore(approval: Signed<RestoreApproval>, d: Descriptor, source: BackupSource, target: RestoreTarget, now: number) {
  // Trust comes from the owner's independent catalog, never keys inside storage objects.
  await verifyDescriptor(d,source);
  const b=approval.body;
  exact(b,['v','type','archive_id','descriptor_hash','source_binding','target_binding','target_owner','target_sign','target_enc','nonce','issued','expires']);
  bytes(b.archive_id,16); bytes(b.descriptor_hash,32); binding(b.source_binding); binding(b.target_binding);
  for (const k of ['target_owner','target_sign','target_enc','nonce'] as const) bytes(b[k],32);
  if (b.v!==1 || b.type!=='backup_restore_v1' || b.archive_id!==d.header.archive_id ||
    b.descriptor_hash!==hex(await sha(C(d))) || b.source_binding!==d.header.binding ||
    b.target_binding!==target.binding || b.target_owner!==target.owner || b.target_sign!==target.sign || b.target_enc!==target.enc || b.nonce!==target.nonce) fail('wrong_scope');
  if (b.target_binding===b.source_binding || b.target_sign===d.header.source_connector || b.target_owner===d.header.owner_key) fail('fresh_identity_required');
  window(b.issued,b.expires,now,600000); await checked('backup-restore',approval,d.header.owner_key,2048);
}
export type RestoreKey = {approval: Signed<RestoreApproval>; enc: string; ct: string; signature: string};
export async function releaseRestoreKey(master: Uint8Array, approval: Signed<RestoreApproval>, ownerSeed: Uint8Array, ephemeral=random(32)): Promise<RestoreKey> {
  if (master.length!==32) fail('invalid_key');
  const w=await hpkeSeal(unhex(approval.body.target_enc),cat(label('restore-wrap'),await sha(C(approval))),C(approval),master,ephemeral);
  const body={approval,enc:hex(w.enc),ct:hex(w.ct)};
  return {...body,signature:(await signed('restore-key',body,ownerSeed)).signature};
}
export async function receiveRestoreKey(message: RestoreKey, d: Descriptor, source: BackupSource, target: RestoreTarget, now: number, targetSeed: Uint8Array, used: Set<string>) {
  bounded(message,4096); exact(message,['approval','enc','ct','signature']); bytes(message.enc,32); bytes(message.ct,48);
  await verifyRestore(message.approval,d,source,target,now);
  const {signature,...body}=message; await checked('restore-key',{body,signature},d.header.owner_key,4096);
  const nonce=message.approval.body.nonce;
  if (used.has(nonce)) fail('replay_rejected');
  const master=await hpkeOpen(targetSeed,unhex(message.enc),cat(label('restore-wrap'),await sha(C(message.approval))),C(message.approval),unhex(message.ct));
  if (master.length!==32) fail('invalid_key');
  if (used.has(nonce)) fail('replay_rejected');
  used.add(nonce);
  return master; // Caller atomically consumes the durable challenge before any install.
}
