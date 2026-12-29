// SPDX-License-Identifier: MIT
import { env, runInDurableObject, evictDurableObject } from 'cloudflare:test';
import { afterEach,beforeEach,expect,it,vi } from 'vitest';
import vectors from '../../protocol/vectors/trusted-add-auto-v1-r7-adapter.json';
import { AddAutoRendezvous } from '../src/mailbox/add-auto';
import { AutoTicketTransport } from '../src/mailbox/add-auto-tickets';
import { MemoryMailboxStorage,SqlMailboxStorage } from '../src/mailbox/storage';
import { C,digest,canonical } from '../src/mailbox/wire';
import type { AutoPacket } from '../src/mailbox/add-auto-wire';
const v=vectors.group_terminal, route=v.route, origin=route.r7.header.origin;
const principal={binding:route.binding,endpoint:vectors.route.survivors[0]!.id,connector:true,admin:false,ip:'synthetic'};
let logs: ReturnType<typeof vi.spyOn>;
beforeEach(()=>{logs=vi.spyOn(console,'log').mockImplementation(()=>{});});
afterEach(()=>vi.restoreAllMocks());
for(const scenario of v.scenarios) it(`SQL restart: ${scenario.state} before any admission; immutable notice and exact saved opaque packet`,async()=>{
  const stub=env.GATEWAY_RELAY.getByName(`r10-terminal-${scenario.state}`);
  const apply=async(op:string,input:any,now=route.issued):Promise<any>=>{
    const result=await runInDurableObject(stub,async(_instance,state)=>{
      const box=new AddAutoRendezvous(new SqlMailboxStorage(state.storage.sql,fn=>state.storage.transactionSync(fn)),()=>now);
      if(op==='observe')return box.terminalObservation(input,origin,'reader');
      if(op==='ticket')return box.ticketAuto(input,origin,'reader');
      if(op==='sweep'){box.sweep();return;}
      if(op==='dump')return box.store.get<any>(`adc:route:${route.r6.ticket_id}`);
      return box.member(input,principal,origin);
    });await evictDurableObject(stub);return result;
  };
  await apply('member',{type:'add_auto_group_register',route});
  const packet=v.anchor.packet as AutoPacket;
  expect((await apply('observe',packet)).response).toEqual({pending:true});
  expect((await apply('dump',null)).group.high).toBe(0);
  await expect(apply('member',scenario.store.value,scenario.now)).rejects.toThrow('idempotency_conflict');
  expect(await apply('member',v.fence_request.value,scenario.now)).toEqual(v.fence.value);
  await apply('member',{type:'add_auto_group_close',group_id:route.group_id,route_hash:v.fence.value.route_hash,completed:true},scenario.now);
  expect(await apply('member',scenario.store.value,scenario.now)).toEqual(scenario.ack.value);
  expect((await apply('observe',packet,scenario.now)).response).toEqual(scenario.response.value);
  const changed=structuredClone(scenario.store.value);changed.notice.signature='01'.repeat(64);
  await expect(apply('member',changed,scenario.now)).rejects.toThrow('invalid_signature');
  expect(await apply('member',scenario.store.value,scenario.now)).toEqual(scenario.ack.value);
  await expect(apply('ticket',packet,scenario.now)).rejects.toThrow();
  await apply('sweep',null,route.expires);
  expect(await apply('member',v.fence_request.value,route.expires)).toEqual(v.fence.value);
  expect((await apply('observe',packet,route.expires+599999)).response).toEqual(scenario.response.value);
  await expect(apply('observe',packet,route.expires+600000)).rejects.toThrow('unavailable');
});
it.each([6,7])('retains a nonempty lifetime fence after Close/expiry/cleanup for revision %s',async revision=>{
  let now=route.issued;const store=new MemoryMailboxStorage(),open=()=>new AddAutoRendezvous(store,()=>now);
  await open().member({type:'add_auto_group_register',route},principal,origin);
  // Synthetic publication reserves ordinary immutable records before admission.
  const row=store.get<any>(`adc:route:${route.r6.ticket_id}`)!;row.group.state='published';store.put(`adc:route:${route.r6.ticket_id}`,row,route.expires+600000);
  const packet=structuredClone(v.anchor.packet);
  if(revision===6){const p={...packet,header:{extension:'trusted_add_code_v1',revision:6,origin,ticket_id:route.r6.ticket_id,request_id:packet.header.request_id}};await open().ticket(p,origin,'reader');}
  else await open().ticketAuto(packet,origin,'reader');
  await open().member({type:'add_auto_group_close',group_id:route.group_id,route_hash:v.fence.value.route_hash,completed:true},principal,origin);
  now=route.expires;open().sweep();
  const ack=await open().member(v.fence_request.value,principal,origin) as any;
  expect(ack.through).toBe(1);expect(ack.inbox_hash).not.toBe(v.fence.value.inbox_hash);
  await expect(open().member(v.scenarios[0]!.store.value,principal,origin)).rejects.toThrow('idempotency_conflict');
  expect((await open().terminalObservation(v.anchor.packet as AutoPacket,origin,'reader')).response).toEqual({pending:true});
});
it('HTTP and socket wait attach before Store, share admission-free wake and diagnose invalid cross-group replay',async()=>{
  const store=new MemoryMailboxStorage(),now=()=>route.issued+1000,open=()=>new AddAutoRendezvous(store,now);
  await open().member({type:'add_auto_group_register',route},principal,origin);
  const transport=new AutoTicketTransport(open,{sockets:()=>[],accept(){},async alarm(){}},now);
  const wait=transport.wait(v.anchor.packet as AutoPacket,25000,origin,'reader',false,undefined,true);
  await new Promise(resolve=>setTimeout(resolve,10));
  await open().member(v.fence_request.value,principal,origin);await open().member(v.scenarios[0]!.store.value,principal,origin);transport.deliver();
  expect(await wait).toEqual(v.scenarios[0]!.response.value);
  expect(JSON.stringify(logs.mock.calls)).toContain('add_auto.notice.ok');
  const packet=structuredClone(v.anchor.packet);packet.header.group_id='01'.repeat(16);
  await expect(open().terminalObservation(packet as AutoPacket,origin,'reader')).rejects.toThrow('unavailable');
  expect(JSON.stringify(logs.mock.calls)).toContain('add_auto.read.blocked');
  expect(JSON.stringify(logs.mock.calls)).not.toContain(v.ticket.ticket_key);
});
it('socket terminal wait survives hibernation with only the public header and lifetime empty fence',async()=>{
  const store=new MemoryMailboxStorage(),now=()=>route.issued+1000,open=()=>new AddAutoRendezvous(store,now);
  await open().member({type:'add_auto_group_register',route},principal,origin);
  let attachment:any={role:'auto-ticket',ip:'reader',phase:'first',deadline:now()+5000,seen:now()};const replies:any[]=[];
  const socket={deserializeAttachment:()=>structuredClone(attachment),serializeAttachment:(a:any)=>{attachment=structuredClone(a);},send:(value:string)=>replies.push(JSON.parse(value)),close:()=>{}} as unknown as WebSocket;
  const host={sockets:()=>[socket],accept(){},async alarm(){}};
  await new AutoTicketTransport(open,host,now).message(socket,canonical({type:'add_auto_ticket_terminal_wait',packet:v.anchor.packet,wait_ms:25000}),origin,false);
  expect(attachment.phase).toBe('waiting');expect(replies).toEqual([]);
  expect(attachment.terminalHeader).toEqual(v.anchor.packet.header);expect(attachment).not.toHaveProperty('packet');
  expect(JSON.stringify(attachment)).not.toContain(v.anchor.packet.ciphertext);
  await open().member(v.fence_request.value,principal,origin);await open().member(v.scenarios[0]!.store.value,principal,origin);
  new AutoTicketTransport(open,host,now).deliver();
  expect(replies).toEqual([v.scenarios[0]!.response.value]);expect(attachment.phase).toBe('idle');expect(attachment.terminalHeader).toBeUndefined();
  expect(store.get<any>(`adc:route:${route.r6.ticket_id}`)!.group.high).toBe(0);
});

import { AddAutoBinding } from '../src/mailbox/add-auto-binding';
it('terminal observation ignores exhausted ticket attempts and spends the existing shared status allowance',async()=>{
  const store=new MemoryMailboxStorage(),bindingStore=new MemoryMailboxStorage(),now=()=>route.issued+1000;
  const binding=new AddAutoBinding(bindingStore,now);
  bindingStore.put(`adc7-bind:group:${route.group_id}`,{route,hash:v.fence.value.route_hash,connector:principal,phase:'registered'});
  let enabled=true;
  const open=()=>new AddAutoRendezvous(store,now,undefined,()=>enabled,async(group,_binding,origin)=>binding.terminalStatus(group,origin));
  await open().member({type:'add_auto_group_register',route},principal,origin,true);enabled=false;
  const row=store.get<any>(`adc:route:${route.r6.ticket_id}`)!;row.attempts=30;store.put(`adc:route:${route.r6.ticket_id}`,row,route.expires+600000);
  await open().member(v.fence_request.value,principal,origin);await open().member(v.scenarios[0]!.store.value,principal,origin);
  expect((await open().terminalObservation(v.anchor.packet as AutoPacket,origin,'reader')).response).toEqual(v.scenarios[0]!.response.value);
  expect(store.get<any>(`adc:route:${route.r6.ticket_id}`)!.attempts).toBe(30);
  // Ordinary status and public terminal reads debit this same binding counter.
  for(let i=1;i<64;i++)binding.charge(`status-pair:${route.group_id}`,[[64,600000]],'status_pair');
  await expect(open().terminalObservation(v.anchor.packet as AutoPacket,origin,'reader')).rejects.toThrow('quota_exceeded');
  expect(store.get<any>(`adc:route:${route.r6.ticket_id}`)!.group.high).toBe(0);
  expect(JSON.stringify(logs.mock.calls)).toContain('add_auto.read.blocked');
});

it('round11 packet proof persists through Close, expiry and restart, within existing status budget',async()=>{
  let now=route.issued; const store=new MemoryMailboxStorage(),open=()=>new AddAutoRendezvous(store,()=>now);
  await open().member({type:'add_auto_group_register',route},principal,origin);
  const row=store.get<any>(`adc:route:${route.r6.ticket_id}`)!;row.group.state='published';store.put(`adc:route:${route.r6.ticket_id}`,row,route.expires+600000);
  const packet=v.anchor.packet as AutoPacket;
  await open().ticketAuto(packet,origin,'reader');
  const poll={type:'add_auto_packet_poll',group_id:route.group_id,after:0,limit:8};
  const page=await open().member(poll,principal,origin) as any;
  expect(page.jobs[0]).toMatchObject({admission:1,revision:7,packet_hash:v.anchor.packet_hash,header:packet.header,packet,withdrawal:null});
  const result=vectors.packet_terminal.results[0]!.value;
  const frame={type:'add_auto_packet_terminal_store',group_id:route.group_id,route_hash:v.fence.value.route_hash,result};
  const wrong=structuredClone(frame);wrong.result.signature='01'.repeat(64);
  await expect(open().member(wrong,principal,origin)).rejects.toThrow('invalid_signature');
  expect(JSON.stringify(logs.mock.calls)).toContain('invalid_signature');
  await open().member(frame,principal,origin);await open().member(frame,principal,origin);
  expect((await open().terminalObservation(packet,origin,'reader')).response).toEqual(result);
  await open().member({type:'add_auto_group_close',group_id:route.group_id,route_hash:frame.route_hash,completed:true},principal,origin);
  now=route.expires;open().sweep();
  expect((await open().member(poll,principal,origin) as any).jobs[0].packet).toBeNull();
  expect((await open().terminalObservation(packet,origin,'reader')).response).toEqual(result);
  now+=600000;
  await expect(open().terminalObservation(packet,origin,'reader')).rejects.toThrow('unavailable');
});
it('round11 withdrawal admission queues exact negative bytes before wake and never refunds attempts',async()=>{
  const store=new MemoryMailboxStorage();let wakes=0;
  const open=()=>new AddAutoRendezvous(store,()=>route.issued,async()=>{wakes++;const page=await open().member({type:'add_auto_packet_poll',group_id:route.group_id,after:0,limit:8},principal,origin) as any;expect(page.jobs[0].withdrawal).toBe(vectors.packet_terminal.withdrawal.signature);});
  await open().member({type:'add_auto_group_register',route},principal,origin);
  const row=store.get<any>(`adc:route:${route.r6.ticket_id}`)!;row.group.state='published';store.put(`adc:route:${route.r6.ticket_id}`,row,route.expires+600000);
  const w=vectors.packet_terminal.withdrawal;
  await open().withdrawAuto(w.packet as AutoPacket,w.signature,origin,'reader',true);
  expect(wakes).toBe(1);
  const attempts=store.get<any>(`adc:route:${route.r6.ticket_id}`)!.attempts;
  await open().withdrawAuto(w.packet as AutoPacket,w.signature,origin,'reader',false);
  expect(store.get<any>(`adc:route:${route.r6.ticket_id}`)!.attempts).toBe(attempts);
  expect(store.get<any>(`adc:route:${route.r6.ticket_id}`)!.group.high).toBe(1);
});
it('round11 closes an already waiting positive ticket read immediately with the distinct negative proof',async()=>{
  const store=new MemoryMailboxStorage(),now=()=>route.issued,open=()=>new AddAutoRendezvous(store,now);
  await open().member({type:'add_auto_group_register',route},principal,origin);
  const row=store.get<any>(`adc:route:${route.r6.ticket_id}`)!;row.group.state='published';store.put(`adc:route:${route.r6.ticket_id}`,row,route.expires+600000);
  const transport=new AutoTicketTransport(open,{sockets:()=>[],accept(){},async alarm(){}},now);
  let delivered=false;
  const wait=transport.wait(v.anchor.packet as AutoPacket,1000,origin,'reader',true).then(value=>{delivered=true;return value;});
  await new Promise(resolve=>setTimeout(resolve,10));
  const result=vectors.packet_terminal.results[0]!.value;
  await open().member({type:'add_auto_packet_terminal_store',group_id:route.group_id,route_hash:v.fence.value.route_hash,result},principal,origin);
  transport.deliver();await new Promise(resolve=>setTimeout(resolve,10));
  expect(delivered).toBe(true);expect(await wait).toEqual(result);
});
