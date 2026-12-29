// SPDX-License-Identifier: MIT
import {test,expect} from 'bun:test';
import {C, canonical, parseCanonical, utf8, hex, unhex, cat, hpkeContext, hpkeNonce, hpkeExport, aesSeal, aesOpen, hpkeOpen, verify, sign, dh, sha} from './crypto';
import {domain, verifyList, openEnvelope, pairing, ReplayChecker, checkMode, mediaOpen, mediaSeal} from './protocol';
import {contractCase,checkRecovery,checkBlob,PromptStore,RecoveryStore} from './review';
import {fixtures} from './generate';
const f=await Bun.file(new URL('../../vectors/e2e-v1.json',import.meta.url)).json();
const rfc=await Bun.file(new URL('../../vectors/rfc9180-0020-0001-0002.json',import.meta.url)).json();
test('pairing peer timestamps tolerate one minute but never extend expiry', async () => {
  const p = f.pairing, expected = await pairing(p.transcript, unhex(p.secret), p.transcript.issued);
  expect(await pairing(p.transcript, unhex(p.secret), p.transcript.issued - 800)).toEqual(expected);
  expect(await pairing(p.transcript, unhex(p.secret), p.transcript.issued - 60000)).toEqual(expected);
  await expect(pairing(p.transcript, unhex(p.secret), p.transcript.issued - 61000)).rejects.toMatchObject({ message: 'clock_skew', clockSkewMs: 61000 });
  await expect(pairing(p.transcript, unhex(p.secret), p.transcript.expires)).rejects.toThrow('pair_expired');
});
test('RFC 9180 base mode: intermediate secrets, all 257 encryptions, all exports',async()=>{
  const v=rfc.find((v:any)=>v.mode===0);expect(v).toBeDefined();
  const c=await hpkeContext(unhex(v.skEm),unhex(v.pkRm),unhex(v.enc),unhex(v.pkRm),unhex(v.info));
  for(const [actual,expected] of [[c.shared,v.shared_secret],[c.context,v.key_schedule_context],[c.secret,v.secret],[c.key,v.key],[c.nonce,v.base_nonce],[c.exporter,v.exporter_secret]])expect(hex(actual as Uint8Array)).toBe(expected);
  expect(v.encryptions.length).toBe(257);
  for(let i=0;i<v.encryptions.length;i++){
    const e=v.encryptions[i],nonce=hpkeNonce(c.nonce,BigInt(i));expect(hex(nonce)).toBe(e.nonce);
    expect(hex(await aesSeal(c.key,nonce,unhex(e.aad),unhex(e.pt)))).toBe(e.ct);
    expect(hex(await aesOpen(c.key,nonce,unhex(e.aad),unhex(e.ct)))).toBe(e.pt);
  }
  const e=v.encryptions[0];expect(hex(await hpkeOpen(unhex(v.skRm),unhex(v.enc),unhex(v.info),unhex(e.aad),unhex(e.ct)))).toBe(e.pt);
  for(const e of v.exports)expect(hex(await hpkeExport(c.exporter,unhex(e.exporter_context),e.L))).toBe(e.exported_value);
});
test('fixtures regenerate exactly',async()=>expect(await fixtures()).toEqual(f));
test('owner genesis, owner-only revocation, rollback and signer substitution',async()=>{
  await verifyList(f.list,f.list.body.owner_key);await verifyList(f.revocation,f.list.body.owner_key,f.list);
  await expect(verifyList(f.adminList,f.list.body.owner_key,f.list)).rejects.toThrow('untrusted_signer');
  await expect(verifyList(f.list,f.list.body.owner_key,f.revocation)).rejects.toThrow(f.rollback.error);
  const changed=structuredClone(f.revocation);changed.signer=f.list.body.devices[0].id;
  await expect(verifyList(changed,f.list.body.owner_key,f.list)).rejects.toThrow('untrusted_signer');
  const bad=structuredClone(f.list);bad.body.devices[0].admin=false;
  await expect(verifyList(bad,f.list.body.owner_key)).rejects.toThrow('invalid_signature');
  await expect(verifyList(f.list,'ff'.repeat(32))).rejects.toThrow('untrusted_signer');
});
test('every envelope recipient opens, old key and revoked epoch fail',async()=>{
  for(const v of f.envelopes)for(const r of v.envelope.header.recipients){
    const sk=r.id===f.list.body.connector.id?f.keys.connector_enc_seed:f.keys.devices.find((d:any)=>d.id===r.id).enc_seed;
    expect(await openEnvelope(v.envelope,r.id,unhex(sk),v.list??f.list)).toEqual(v.payload);
    await expect(openEnvelope(v.envelope,r.id,unhex(sk),f.revocation)).rejects.toThrow('stale_epoch');
    await expect(openEnvelope(v.envelope,r.id,new Uint8Array(32).fill(99),f.list)).rejects.toThrow();
  }
});
test('signed envelope binds headers, ciphertext, wraps and recipient set',async()=>{
  const v=f.envelopes[0].envelope,id=f.list.body.connector.id,sk=unhex(f.keys.connector_enc_seed);
  for(const mutate of [(e:any)=>e.header.time++,(e:any)=>e.ciphertext='ff'+e.ciphertext.slice(2),(e:any)=>e.wraps[0].ct='ff'+e.wraps[0].ct.slice(2)]){
    const bad=structuredClone(v);mutate(bad);await expect(openEnvelope(bad,id,sk,f.list)).rejects.toThrow('invalid_signature');
  }
  const bad=structuredClone(v);bad.header.recipients=[];await expect(openEnvelope(bad,id,sk,f.list)).rejects.toThrow();
  const mode=structuredClone(v);mode.header.mode='legacy';await expect(openEnvelope(mode,id,sk,f.list)).rejects.toThrow('downgrade_refused');
});
test('pairing transcript, SAS, role proofs, signatures and expiry',async()=>{
  const p=f.pairing;expect(await pairing(p.transcript,unhex(p.secret),p.now)).toEqual({hash:p.hash,device_proof:p.device_proof,connector_proof:p.connector_proof,sas:p.sas});
  for(const role of ['device','connector'])expect(await verify(unhex(role==='device'?p.transcript.device.sign_key:p.transcript.connector_sign),cat(domain('pair-transcript'),C(p.transcript)),unhex(p.signatures[role]))).toBe(true);
  const altered=structuredClone(p.transcript);altered.url='https://evil.example/';expect((await pairing(altered,unhex(p.secret),p.now)).sas).not.toBe(p.sas);
  await expect(pairing(p.transcript,unhex(p.secret),p.transcript.expires)).rejects.toThrow('pair_expired');
  const tooLong={...p.transcript,expires:p.transcript.issued+600001};await expect(pairing(tooLong,unhex(p.secret),p.now)).rejects.toThrow('pair_expired');
});
test('persisted replay checker rejects reorder, replay, epoch rollback; duplicate does no work',()=>{
  let state=new ReplayChecker(f.replay.epoch);
  for(const step of f.replay.steps){
    if(step.error)expect(()=>state.accept(step.epoch,step.seq,step.id,step.hash)).toThrow(step.error);
    else expect(state.accept(step.epoch,step.seq,step.id,step.hash)).toBe(step.result);
    state=new ReplayChecker(state.epoch,state.through,state.lastId,state.lastHash,state.ids);
  }
  expect(()=>state.accept(2,2,state.lastId,'ff'.repeat(32))).toThrow('idempotency_conflict');
  expect(()=>checkMode(f.downgrade.pinned,f.downgrade.offered)).toThrow(f.downgrade.error);
});
test('media chunks authenticate position, count and total, including empty file',async()=>{
  const m=f.media.manifest;
  for(let i=0;i<m.chunks;i++){
    const plain=await mediaOpen(m,i,unhex(f.media.ciphertexts[i]));
    expect(Array.from(plain)).toEqual(Array.from({length:plain.length},(_,j)=>(i*65536+j)%251));
  }
  await expect(mediaOpen(m,1,unhex(f.media.ciphertexts[0]))).rejects.toThrow();
  await expect(mediaOpen({...m,size:m.size+1},0,unhex(f.media.ciphertexts[0]))).rejects.toThrow();
  const empty={...m,size:0,chunks:1};expect((await mediaOpen(empty,0,await mediaSeal(empty,0,new Uint8Array(0)))).length).toBe(0);
});
test('canonical encoding rejects duplicates, whitespace, negatives, floats and lone surrogates',()=>{
  expect(canonical({b:'Ž 👋',a:1})).toBe('{"a":1,"b":"Ž 👋"}');
  for(const s of ['{"a":1,"a":1}','{ "a":1}','{"a":-1}','{"a":1.2}','{"a":"\\ud800"}'])expect(()=>parseCanonical(utf8(s))).toThrow();
});


test('GCM rejects tampered content and wrapped keys even with a valid sender signature', async()=>{
  for(const field of ['ciphertext','wrap']) {
    const e=structuredClone(f.envelopes[0].envelope);
    if(field==='ciphertext') e.ciphertext=e.ciphertext.slice(0,-2)+(e.ciphertext.endsWith('00')?'01':'00');
    else e.wraps[0].ct=e.wraps[0].ct.slice(0,-2)+(e.wraps[0].ct.endsWith('00')?'01':'00');
    const {signature,...unsigned}=e;
    e.signature=hex(await sign(unhex(f.keys.devices[0].sign_seed),cat(domain('envelope'),C(unsigned))));
    await expect(openEnvelope(e,f.list.body.connector.id,unhex(f.keys.connector_enc_seed),f.list)).rejects.toThrow();
  }
});
test('low-order X25519 input, depth and key-rotation violations fail closed',async()=>{
  await expect(dh(new Uint8Array(32).fill(17),new Uint8Array(32))).rejects.toThrow();
  expect(()=>parseCanonical(utf8('['.repeat(40)+'0'+']'.repeat(40)))).toThrow('limit_exceeded');
  const same=structuredClone(f.revocation);same.body.connector.enc_key=f.list.body.connector.enc_key;
  await expect(verifyList(same,f.list.body.owner_key,f.list)).rejects.toThrow('rotation_required');
  const fork=structuredClone(f.revocation);fork.body.previous='ff'.repeat(32);
  await expect(verifyList(fork,f.list.body.owner_key,f.list)).rejects.toThrow('list_rollback');
});

test('correctly signed envelopes still fail every scope and shape rule',async()=>{
  const recipient=f.list.body.devices[0].id,sk=unhex(f.keys.devices[0].enc_seed);
  for(const v of f.negativeEnvelopes)await expect(openEnvelope(v.envelope,recipient,sk,f.list)).rejects.toThrow(v.error);
  for(const v of f.canonicalNegative)expect(()=>parseCanonical(unhex(v.hex))).toThrow();
});
test('new epoch opens only with fresh survivor keys and exact membership',async()=>{
  const v=f.newEpoch;await verifyList(v.list,f.list.body.owner_key,f.list);
  for(const r of v.seeds)expect(await openEnvelope(v.envelope,r.id,unhex(r.seed),v.list)).toEqual(v.payload);
  for(const old of f.keys.devices)await expect(openEnvelope(v.envelope,old.id,unhex(old.enc_seed),v.list)).rejects.toThrow();
  await expect(openEnvelope(v.envelope,v.seeds[0].id,unhex(v.seeds[0].seed),f.list)).rejects.toThrow('stale_epoch');
});
test('media indices 255, 256 and 1599 use full big-endian nonces',async()=>{
  const m=f.mediaBoundaries.manifest;
  for(const v of f.mediaBoundaries.vectors){
    const p=await mediaOpen(m,v.index,unhex(v.ciphertext));
    expect(hex(await (await import('./crypto')).sha(p))).toBe(v.sha256);
    expect(Array.from(p)).toEqual(Array.from({length:65536},(_,j)=>(v.index+j)%251));
    await expect(mediaOpen(m,v.index===256?255:256,unhex(v.ciphertext))).rejects.toThrow();
  }
});
for(const v of f.review)test(v.name,async()=>{
  if(v.error)await expect(contractCase(v,f.list)).rejects.toThrow(v.error);
  else expect(await contractCase(v,f.list)).toEqual(v.expected);
});
test('recovery cannot advance an ordered stream with a missing prefix',async()=>{
  const stream=new ReplayChecker(1,9,'20'.repeat(16),'21'.repeat(32));
  const hint=f.review.find((v:any)=>v.name==='recovery passes missing prefix').input.hint;
  expect(await checkRecovery(hint,f.list,new Set())).toBe('owner_rotation_requested');
  expect(stream.through).toBe(9);
  expect(()=>stream.accept(1,20,'22'.repeat(16),'23'.repeat(32))).toThrow('sequence_gap');
});

test('lifetime envelope ID index survives epoch rotation',()=>{
  const old=new ReplayChecker(1);old.accept(1,1,'31'.repeat(16),'32'.repeat(32));
  const next=new ReplayChecker(2,0,'','',old.ids);
  expect(()=>next.accept(2,1,'31'.repeat(16),'32'.repeat(32))).toThrow('idempotency_conflict');
});


test('approval accepts once and refuses the same answer in memory and after reload',()=>{
  const x=f.review.find((v:any)=>v.name==='unchanged approval').input;
  const store=new PromptStore();store.publish(x.review,x.version);
  expect(store.accept(x.answer)).toBe('accepted');
  expect(()=>store.accept(x.answer)).toThrow('prompt_outdated');
  const loaded=PromptStore.load(JSON.parse(JSON.stringify(store.save())));
  loaded.publish(x.review,x.version);
  expect(()=>loaded.accept(x.answer)).toThrow('prompt_outdated');
  expect(()=>loaded.accept({...x.answer,answerId:'other'})).toThrow('prompt_outdated');
});
test('recovery receipt is written on first acceptance and survives reload',async()=>{
  const hint=f.recoveryFlow.hint,seen=new Set<string>();
  expect(await checkRecovery(hint,f.list,seen)).toBe('owner_rotation_requested');
  expect(seen.has(hint.body.id)).toBe(true);
  expect(await checkRecovery(hint,f.list,seen)).toBe('duplicate');
  expect(await checkRecovery(hint,f.list,new Set(JSON.parse(JSON.stringify([...seen]))))).toBe('duplicate');
});
test('blob nonce is consumed on first PUT/GET and survives reload',async()=>{
  for(const name of ['blob session proof','blob GET proof']){
    const x=f.review.find((v:any)=>v.name===name).input,used=new Set<string>();
    const check=(store:Set<string>)=>checkBlob(x.proof,x.session,x.request,x.pk,store,x.now);
    expect(await check(used)).toBe('authorized');expect(used.has(x.proof.body.nonce)).toBe(true);
    await expect(check(used)).rejects.toThrow('unauthenticated');
    await expect(check(new Set(JSON.parse(JSON.stringify([...used]))))).rejects.toThrow('unauthenticated');
  }
});
test('out-of-reservation blob cases have valid endpoint signatures',async()=>{
  for(const v of f.review.filter((v:any)=>v.name.includes('exceeds one-chunk')||v.name.includes('equals reserved chunk'))){
    const x=v.input;expect(await verify(unhex(x.pk),cat(domain('blob-auth'),C(x.proof.body)),unhex(x.proof.signature))).toBe(true);
  }
});
test('gap to recovery exchange to owner rotation to decrypted snapshot',async()=>{
  const flow=f.recoveryFlow,old=new ReplayChecker(1,9,'20'.repeat(16),'21'.repeat(32));
  old.ids.set('20'.repeat(16),{epoch:1,seq:9,hash:'21'.repeat(32)});
  expect(()=>old.accept(1,20,'22'.repeat(16),'23'.repeat(32))).toThrow('sequence_gap');
  expect(await checkRecovery(flow.hint,f.list,new Set())).toBe('owner_rotation_requested');
  let recovery=new RecoveryStore(f.list);
  for(const frame of flow.frames){
    expect(await recovery.accept(frame)).toBe(frame.body.kind==='commit'?'committed':'staged');
    expect(await recovery.accept(frame)).toBe('duplicate');
    recovery=new RecoveryStore(f.list,JSON.parse(JSON.stringify(recovery.save())));
    expect(await recovery.accept(frame)).toBe('duplicate');
    expect(old.through).toBe(9);
    if(frame.body.kind!=='commit')expect(recovery.state.committed).toBeNull();
  }
  const list=recovery.state.committed;expect(list).toEqual(f.revocation);
  let next=new ReplayChecker(list.body.epoch,0,'','',new Map(JSON.parse(JSON.stringify([...old.ids]))));
  for(const step of flow.repair){
    for(const recipient of f.newEpoch.seeds)expect(await openEnvelope(step.envelope,recipient.id,unhex(recipient.seed),list)).toEqual(step.payload);
    const h=step.envelope.header,digest=hex(await sha(C(step.envelope)));
    expect(next.accept(h.epoch,h.seq,h.id,digest)).toBe('new');
    expect(next.accept(h.epoch,h.seq,h.id,digest)).toBe('duplicate');
    next=new ReplayChecker(next.epoch,next.through,next.lastId,next.lastHash,new Map(JSON.parse(JSON.stringify([...next.ids]))));
    expect(next.accept(h.epoch,h.seq,h.id,digest)).toBe('duplicate');
  }
  expect(next.through).toBe(3);
  expect(flow.repair[1].payload.body.conversations[0].conversationId).toBe(f.envelopes[0].payload.body.conversationId);
  expect(flow.repair[2].payload.body.events[0].eventId).toBe('original-event');
  expect(flow.repair[2].payload.body.nextCursor).toBe(77);
  expect(()=>next.accept(2,4,'20'.repeat(16),'21'.repeat(32))).toThrow('idempotency_conflict');
  expect(()=>next.accept(1,10,'22'.repeat(16),'23'.repeat(32))).toThrow('stale_epoch');
});
