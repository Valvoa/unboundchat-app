// SPDX-License-Identifier: MIT
import { expect, spyOn, test } from 'bun:test';
import vectors from '../../../protocol/vectors/trusted-add-auto-v1-r7-adapter.json';
import { setup, packet } from '../support/add-auto-fixture';
import * as r7 from '../../src/e2e/trusted-add-auto-wire';
import * as terminal from '../../src/e2e/trusted-add-auto-terminal';
import { ticketFence } from '../../src/e2e/trusted-add-auto-loser';
import { codeHash } from '../../src/e2e/trusted-add-code-wire';
import { unhex, hex, C } from '../../src/e2e/crypto';
const v = vectors.group_terminal;
for (const scenario of v.scenarios) test(`terminal ${scenario.state}: exact signed vector and post-erasure verification`, () => {
  const notice = terminal.prepareTerminalNotice(v.ticket,unhex(v.seed),scenario.state as 'cancelled'|'expired',scenario.now);
  expect<unknown>(notice).toEqual(scenario.notice.value); expect(hex(C(notice))).toBe(scenario.notice.canonical);
  expect(terminal.verifyGroupTerminal(scenario.response.value,v.anchor)).toEqual(notice);
  const wrong = structuredClone(scenario.response.value); wrong.header.group_id = '01'.repeat(16);
  expect(() => terminal.verifyGroupTerminal(wrong,v.anchor)).toThrow();
});
async function offered() {
  const f = setup(); f.auto.configure(true,true); f.accept(); const creation = await f.creation();
  const bundle = f.auto.offer(f.a.device.id,creation,'wss://mail.test/e2e/v1'), group=creation.group_id;
  f.auto.published(group,{type:'add_auto_group_state',group_id:group,route_hash:bundle.route_hash,state:'published',r6_record_hash:'01'.repeat(32),r7_record_hash:'02'.repeat(32)});
  return {...f, get auto(){return f.auto;},bundle,group};
}
async function cancel(f: Awaited<ReturnType<typeof offered>>) {
  const request = await r7.signMessage('cancel',{...r7.MODE,group_id:f.group,binding:f.binding,pair_id:null,transcript_hash:null,requester:f.a.device.id,request_id:'01'.repeat(16),reason:'user_cancelled'},f.a.signing);
  f.auto.cancel(f.a.device.id,request);
}
for (const expiry of [false,true]) test(`never admitted ${expiry?'expiry':'cancel'}: private candidate, erasure before fence, restart and immutable release`,async () => {
  const f = await offered();
  try {
    const request=await packet(f,f.bundle), ticket=f.bundle.ticket;
    expect(ticket.ticket_id).toBe(terminal.terminalTicketId(f.group,ticket.origin,hex((await import('../../src/e2e/crypto')).publicKey('Ed25519',unhex(f.auto.load(f.group).terminal_seed!)))));
    if (expiry) { f.time.wall+=120000; f.time.mono+=120000; f.auto.sweep(); } else await cancel(f);
    let s=f.auto.load(f.group); const notice=s.terminal_candidate!;
    expect(s.disposition).toBe('no_admissions'); expect(s.terminal_released).toBe(false);
    expect(s.terminal_seed).toBeNull(); expect(s.ticket_seed).toBeNull(); expect(s.bundle).toBeNull();
    expect(() => f.auto.admitRpc({type:'add_auto_group_terminal',group_id:f.group,route_hash:s.route_hash,notice},true)).toThrow('idempotency_conflict');
    f.restart(); s=f.auto.load(f.group); expect(s.terminal_candidate).toEqual(notice);
    expect(() => f.auto.observeAdmissions(f.group,[request])).toThrow();
    expect(f.auto.load(f.group).disposition).toBe('no_admissions');
    const fence={type:'add_auto_terminal_fenced',group_id:f.group,route_hash:s.route_hash,through:0,inbox_hash:codeHash([])};
    f.auto.terminalFence(f.group,fence); expect(f.auto.load(f.group).terminal_released).toBe(true);
    terminal.verifyGroupTerminal(terminal.terminalResponse(notice,request,f.time.wall),terminal.saveTerminalAnchor(ticket,request));
    expect(notice.body.state).toBe(expiry?'expired':'cancelled');
    expect(f.logs).toContain('add_auto.notice.progress'); expect(f.logs).toContain('add_auto_error_type_native');
    expect(f.logs.join()).not.toContain(ticket.ticket_key);
  } finally { f.db.close(); }
});
for (const expiry of [false,true]) test(`withheld admitted loser cannot become group terminal on ${expiry?'expiry':'cancel'}`,async () => {
  const f=await offered();
  try {
    const first=await packet(f,f.bundle), second=await packet(f,f.bundle,7,f.c);
    const entries=[first,second].map((packet,i)=>({admission:i+1,revision:7,packet_hash:codeHash(packet),packet}));
    f.auto.observeAdmissions(f.group,[first,second]); f.auto.candidate(f.group,entries[0]!); f.auto.selectFrozen(f.group,ticketFence(f.auto.load(f.group).route,entries),entries);
    expect(f.store.get(f.binding,'auto_ticket_outbox',`${f.group}_${codeHash(second)}`)).not.toBeNull();
    if(expiry){f.time.wall+=120000;f.time.mono+=120000;f.auto.sweep();}else await cancel(f);
    const s=f.auto.load(f.group); expect(s.disposition).toBe('packet_outcomes'); expect(s.terminal_candidate).toBeNull(); expect(s.terminal_seed).toBeNull();
    expect(f.logs).toContain('add_auto_error_packet_outcome_exists'); expect(f.logs).toContain('add_auto.ticket.blocked');
    f.restart();expect(f.auto.load(f.group).terminal_candidate).toBeNull();
  }finally{f.db.close();}
});
test('terminal transaction rollback leaves live disposition and secrets; retry erases atomically',async()=>{
  const f=await offered();
  try {
    const original=f.store.put.bind(f.store); const fail=spyOn(f.store,'put').mockImplementation((binding,kind,id,value)=>{
      if(kind==='auto_group' && (value as any).disposition==='no_admissions')throw Error('disk_full');
      return original(binding,kind,id,value);
    });
    await expect(cancel(f)).rejects.toThrow('disk_full');fail.mockRestore();
    expect(f.auto.load(f.group).disposition).toBe('undecided');expect(f.auto.load(f.group).terminal_seed).not.toBeNull();
    await cancel(f);expect(f.auto.load(f.group).terminal_seed).toBeNull();
    expect(f.logs).toContain('add_auto.cancel.failed');
  }finally{f.db.close();}
});
test('a lifetime admission withheld from C blocks release and reports the packet-outcome branch',async()=>{
  const f=await offered();
  try {
    await cancel(f);const s=f.auto.load(f.group),notice=s.terminal_candidate;
    f.auto.terminalFence(f.group,{type:'add_auto_terminal_fenced',group_id:f.group,route_hash:s.route_hash,through:1,inbox_hash:'01'.repeat(32)});
    expect(f.auto.load(f.group).terminal_released).toBe(false);
    expect(f.auto.load(f.group).terminal_candidate).toEqual(notice);
    expect(f.auto.load(f.group).terminal_seed).toBeNull();
    expect(f.logs).toContain('add_auto_error_packet_outcome_exists');expect(f.logs).toContain('add_auto.ticket.blocked');
  }finally{f.db.close();}
});

import { MailboxTrustedAddAutoChannel } from '../../src/e2e/trusted-add-auto-channel';
import * as adapter from '../../src/e2e/trusted-add-auto-adapter-wire';
for (const support of ['ready','unknown_operation','unsupported_operation','not_found','invalid_shape','old_policy','wrong_id','timeout']) test(`terminal probe ${support}: correlated support gates creation and preserves recovery`,async()=>{
  const logs:string[]=[];let aborts=0;let channel:MailboxTrustedAddAutoChannel;
  channel=new MailboxTrustedAddAutoChannel(async outer=>{
    if(outer.type==='add_auto_subscribe'){channel.receive(r7.RELAY_READY);return;}
    if(outer.type==='add_auto_work_subscribe'){channel.receive({type:'add_auto_work_ready',request_id:outer.request_id});return;}
    if(outer.frame.type==='add_auto_packet_probe'){channel.receive({type:'add_auto_rpc_result',request_id:outer.request_id,response:{type:'add_auto_packet_ready',revision:7}});return;}
    expect(outer.frame).toEqual({type:'add_auto_terminal_probe',revision:7,disposition:'no_admissions'});
    if(support==='timeout')return;
    const response:any=['unknown_operation','unsupported_operation','not_found','invalid_shape'].includes(support)
      ? {type:'error',code:support} : {type:'add_auto_terminal_ready',revision:7,disposition:'no_admissions'};
    if(support==='old_policy')delete response.disposition;
    channel.receive({type:'add_auto_rpc_result',request_id:support==='wrong_id'?'00'.repeat(16):outer.request_id,response});
  },code=>logs.push(code),()=>aborts++,20);
  try{
    if(['old_policy','wrong_id','timeout'].includes(support)){
      await expect(channel.initialize(true,()=>{})).rejects.toThrow();expect(channel.ready).toBe(false);expect(aborts).toBe(1);
      expect(logs).toContain(support==='timeout'?'add_auto.read.timedOut':'add_auto.read.degraded');
    }else{
      expect(await channel.initialize(true,()=>{})).toBe(true);expect(channel.ready).toBe(true);expect(channel.creationReady).toBe(support==='ready');expect(aborts).toBe(0);
      if(support!=='ready')expect(logs).toContain('add_auto.negotiate.degraded');
    }
    channel.close();expect(channel.creationReady).toBe(false);
  }finally{channel.close();}
});
test('keyless terminal mirror retries exact Store after lost ACK and restart with creation flags off',async()=>{
  const f=await offered();let channel:MailboxTrustedAddAutoChannel;const sent:any[]=[];let lose=true;
  try{
    await cancel(f);const candidate=f.auto.load(f.group).terminal_candidate;
    const connect=async()=>{
      channel=new MailboxTrustedAddAutoChannel(async outer=>{
        if(outer.type==='add_auto_recovery_subscribe'){channel.receive(adapter.RECOVERY_READY);return;}
        if(outer.type==='add_auto_work_subscribe'){channel.receive({type:'add_auto_work_ready',request_id:outer.request_id});return;}
        const frame=outer.frame;let response:any;
        if(frame.type==='add_auto_terminal_probe')response={type:'add_auto_terminal_ready',revision:7,disposition:'no_admissions'};
        else if(frame.type==='add_auto_packet_probe')response={type:'add_auto_packet_ready',revision:7};
        else{
          sent.push(structuredClone(frame));const saved=f.auto.load(f.group);
          expect(saved.terminal_seed).toBeNull();expect(saved.ticket_seed).toBeNull();expect(saved.bundle).toBeNull();
          if(frame.type==='add_auto_terminal_fence')response={type:'add_auto_terminal_fenced',group_id:f.group,route_hash:saved.route_hash,through:0,inbox_hash:codeHash([])};
          else{
            expect(frame.notice).toEqual(candidate);expect(saved.terminal_released).toBe(true);
            if(lose){lose=false;channel.close(Error('mailbox_closed'));return;}
            response={type:'add_auto_group_terminal_stored',group_id:f.group,route_hash:saved.route_hash,notice_hash:codeHash(candidate)};
          }
        }
        channel.receive({type:'add_auto_rpc_result',request_id:outer.request_id,response});
      },code=>f.logs.push(code));
      await channel.initialize(false,()=>{});
    };
    await connect();await expect(channel!.groupTerminals(f.auto)).rejects.toThrow('mailbox_closed');
    expect(f.auto.load(f.group).terminal_sent).toBe(false);
    f.restart();f.auto.configure(false,false,true);await connect();await channel!.groupTerminals(f.auto);
    expect(sent.map(frame=>frame.type)).toEqual(['add_auto_terminal_fence','add_auto_group_terminal','add_auto_group_terminal']);
    expect(sent[1]).toEqual(sent[2]);expect(f.auto.load(f.group).terminal_sent).toBe(true);
    expect(f.logs).toContain('add_auto.read.blocked');
  }finally{channel!.close();f.db.close();}
});

import * as packetTerminal from '../../src/e2e/trusted-add-auto-packet-terminal';
test('packet closure authority never publishes the stable connector identity key',async()=>{
  const f=await offered();
  try {
    const first=f.auto.load(f.group).packet_authority!;
    expect(first.body.delegate_sign).not.toBe(f.self.device.sign_key);
    const {delegate_sign,...scope}=first.body;
    expect(hex(packetTerminal.packetSigningSeed(scope,f.self.signing))).toHaveLength(64);
    const changed={...scope,group_id:'ff'.repeat(16)};
    expect(packetTerminal.packetSigningSeed(changed,f.self.signing)).not.toEqual(packetTerminal.packetSigningSeed(scope,f.self.signing));
  }finally{f.db.close();}
});
for (const support of ['ready','unknown_operation','unsupported_operation','not_found','invalid_shape','wrong_revision','wrong_id','timeout']) test(`packet probe ${support}: old relays cannot create round11 work`,async()=>{
  const logs:string[]=[];let aborts=0;let channel:MailboxTrustedAddAutoChannel;
  channel=new MailboxTrustedAddAutoChannel(async outer=>{
    if(outer.type==='add_auto_subscribe'){channel.receive(r7.RELAY_READY);return;}
    if(outer.type==='add_auto_work_subscribe'){channel.receive({type:'add_auto_work_ready',request_id:outer.request_id});return;}
    if(outer.frame.type==='add_auto_terminal_probe'){
      channel.receive({type:'add_auto_rpc_result',request_id:outer.request_id,response:{type:'add_auto_terminal_ready',revision:7,disposition:'no_admissions'}});return;
    }
    expect(outer.frame).toEqual({type:'add_auto_packet_probe',revision:7});
    if(support==='timeout')return;
    const response=['unknown_operation','unsupported_operation','not_found','invalid_shape'].includes(support)
      ? {type:'error',code:support} : {type:'add_auto_packet_ready',revision:support==='wrong_revision'?6:7};
    channel.receive({type:'add_auto_rpc_result',request_id:support==='wrong_id'?'00'.repeat(16):outer.request_id,response});
  },code=>logs.push(code),()=>aborts++,20);
  try{
    if(['wrong_revision','wrong_id','timeout'].includes(support)){
      await expect(channel.initialize(true,()=>{})).rejects.toThrow();expect(channel.ready).toBe(false);expect(aborts).toBe(1);
      expect(logs).toContain(support==='timeout'?'add_auto.read.timedOut':'add_auto.read.degraded');
    }else{
      expect(await channel.initialize(true,()=>{})).toBe(true);expect(channel.ready).toBe(true);expect(channel.creationReady).toBe(support==='ready');
      if(support!=='ready')expect(logs).toContain('add_auto.negotiate.degraded');
    }
    channel.close();expect(channel.creationReady).toBe(false);
  }finally{channel.close();}
});

for (const expiry of [false,true]) test(`admitted unhandled packet: authenticated ${expiry?'expiry':'cancel'} survives erasure/restart`,async()=>{
  const f=await offered();
  try {
    const p=await packet(f,f.bundle), anchor=terminal.saveTerminalAnchor(f.bundle.ticket,p);
    if(expiry){f.time.wall+=120000;f.time.mono+=120000;f.auto.sweep();}else await cancel(f);
    f.restart();
    const result=f.auto.closePacket(f.group,p.header,codeHash(p));
    expect(packetTerminal.verifyPacketTerminal(result,anchor).state).toBe(expiry?'expired':'cancelled');
    expect(f.auto.load(f.group).terminal_seed).toBeNull();expect(f.auto.load(f.group).ticket_seed).toBeNull();
    expect(f.auto.closePacket(f.group,p.header,codeHash(p))).toEqual(result);
    expect(()=>f.auto.observeAdmissions(f.group,[p])).toThrow();
    expect(f.logs).toContain('add_auto.ticket.ok');
  }finally{f.db.close();}
});
for(const point of ['before','candidate','reserved'])test(`exact author withdrawal ${point} reservation: owner refuses; restart/replay cannot reserve`,async()=>{
  const f=await offered();
  try{
    const p=await packet(f,f.bundle), entry={admission:1,revision:7,packet_hash:codeHash(p),packet:p};
    if(point!=='before')f.auto.candidate(f.group,entry);
    if(point==='reserved')f.auto.selectFrozen(f.group,ticketFence(f.auto.load(f.group).route,[entry]),[entry]);
    const request=packetTerminal.withdrawal(p,f.b.signing);
    f.auto.withdrawPacket(f.group,request,[entry]);
    expect(f.auto.load(f.group).state).toBe('cancelled');
    if(point==='reserved')expect(f.auto.load(f.group).context?.packet_hash).toBe(codeHash(p));
    f.restart();f.auto.withdrawPacket(f.group,request,[entry]);
    expect(()=>f.auto.candidate(f.group,entry)).toThrow();
    expect(f.store.list(f.binding).body.devices.length).toBe(1);
  }finally{f.db.close();}
});
test('third holder cannot withdraw selected packet; withdrawing a different packet does not cancel owner',async()=>{
  const f=await offered();
  try{
    const p=await packet(f,f.bundle), other=await packet(f,f.bundle,7,f.c);
    const entries=[p,other].map((packet,i)=>({admission:i+1,revision:7,packet_hash:codeHash(packet),packet}));
    f.auto.candidate(f.group,entries[0]!);
    expect(()=>f.auto.withdrawPacket(f.group,packetTerminal.withdrawal(p,f.c.signing),entries)).toThrow('invalid_signature');
    expect(f.auto.load(f.group).state).toBe('offered');expect(f.logs).toContain('add_auto.cancel.failed');
    f.auto.withdrawPacket(f.group,packetTerminal.withdrawal(other,f.c.signing),entries);
    expect(f.auto.load(f.group).state).toBe('offered');f.restart();
    expect(()=>f.auto.validateTicket(f.group,7,other)).toThrow();
    f.auto.selectFrozen(f.group,ticketFence(f.auto.load(f.group).route,entries),entries);
    expect(f.auto.load(f.group).context?.packet_hash).toBe(codeHash(p));
  }finally{f.db.close();}
});
test('an earlier r6 admission remains selected when a later r7 author withdraws before the positive scan',async()=>{
  const f=await offered();
  try{
    const first=await packet(f,f.bundle,6),second=await packet(f,f.bundle,7,f.c);
    const entries=[{admission:1,revision:6,packet_hash:codeHash(first),packet:first},{admission:2,revision:7,packet_hash:codeHash(second),packet:second}];
    f.auto.withdrawPacket(f.group,packetTerminal.withdrawal(second,f.c.signing),entries);
    expect(f.auto.load(f.group).state).toBe('offered');
    f.restart();f.auto.selectFrozen(f.group,ticketFence(f.auto.load(f.group).route,entries),entries);
    expect(f.auto.load(f.group).context?.selected_revision).toBe(6);
    expect(f.auto.load(f.group).context?.packet_hash).toBe(codeHash(first));
    expect(f.auto.load(f.group).withdrawn).toEqual([codeHash(second)]);
  }finally{f.db.close();}
});
test('a withheld loser cannot use exact-packet closure instead of its existing refusal',async()=>{
  const f=await offered();
  try{
    const packets=[await packet(f,f.bundle),await packet(f,f.bundle,7,f.c)];
    const entries=packets.map((packet,i)=>({admission:i+1,revision:7,packet_hash:codeHash(packet),packet}));
    f.auto.candidate(f.group,entries[0]!);f.auto.selectFrozen(f.group,ticketFence(f.auto.load(f.group).route,entries),entries);await cancel(f);
    expect(()=>f.auto.closePacket(f.group,packets[1]!.header,codeHash(packets[1]))).toThrow('packet_outcome_exists');
    expect(f.logs).toContain('add_auto.ticket.blocked');
  }finally{f.db.close();}
});

for(const side of ['owner','joiner'])test(`negative RPC drain ${side} cancel before storage ACK returns exact refused proof`,async()=>{
  const f=await offered();let channel:MailboxTrustedAddAutoChannel;let stored:any;
  try{
    const packet=await (await import('../support/add-auto-fixture')).packet(f,f.bundle);
    const anchor=terminal.saveTerminalAnchor(f.bundle.ticket,packet), job={admission:1,revision:7,packet_hash:codeHash(packet),header:packet.header,packet,withdrawal:side==='joiner'?packetTerminal.withdrawal(packet,f.b.signing).signature:null};
    f.store.put(f.binding,'auto_registration',f.group,{route_hash:f.auto.load(f.group).route_hash});
    if(side==='owner')await cancel(f);
    channel=new MailboxTrustedAddAutoChannel(async outer=>{
      let response:any;
      if(outer.type==='add_auto_subscribe'){channel.receive(r7.RELAY_READY);return;}
      if(outer.type==='add_auto_work_subscribe'){channel.receive({type:'add_auto_work_ready',request_id:outer.request_id});return;}
      const frame=outer.frame;
      if(frame.type==='add_auto_terminal_probe')response={type:'add_auto_terminal_ready',revision:7,disposition:'no_admissions'};
      else if(frame.type==='add_auto_packet_probe')response={type:'add_auto_packet_ready',revision:7};
      else if(frame.type==='add_auto_packet_poll')response={type:'add_auto_packet_jobs',group_id:f.group,after:0,next:1,more:false,jobs:[job]};
      else{expect(frame.type).toBe('add_auto_packet_terminal_store');stored=frame.result;response={type:'add_auto_packet_terminal_stored',group_id:f.group,packet_hash:codeHash(packet)};}
      channel.receive({type:'add_auto_rpc_result',request_id:outer.request_id,response});
    },code=>f.logs.push(code));
    await channel.initialize(true,()=>{});await channel.packetWork(f.auto);
    expect(f.auto.load(f.group).state).toBe('cancelled');expect(packetTerminal.verifyPacketTerminal(stored,anchor).disposition).toBe('packet_noncommitted');
    expect(f.store.list(f.binding).body.devices.length).toBe(1);
    channel.close();
  }finally{f.db.close();}
});

test('committed winner survives exact signed withdrawal and cannot emit packet noncommit',async()=>{
  const {commitFixture}=await import('../support/add-auto-fixture');const f=setup();
  try{
    const s=await commitFixture(f), selection=f.store.get<any>(f.binding,'auto_ticket_selection',s.group)!;
    const entry=selection.entries.find((entry:any)=>entry.packet_hash===f.auto.load(s.group).accepted_packet);
    f.auto.withdrawPacket(s.group,packetTerminal.withdrawal(entry.packet,f.b.signing),selection.entries);
    expect(f.auto.load(s.group).state).toBe('committed');
    expect(()=>f.auto.closePacket(s.group,entry.packet.header,entry.packet_hash)).toThrow('unavailable');
    expect(f.store.list(f.binding).body.devices.length).toBe(2);
  }finally{f.db.close();}
});
test('negative reservation transaction rollback cannot leave withdrawal authority',async()=>{
  const f=await offered();
  try{
    const p=await packet(f,f.bundle),entry={admission:1,revision:7,packet_hash:codeHash(p),packet:p};
    const put=f.store.put.bind(f.store);const fail=spyOn(f.store,'put').mockImplementation((binding,kind,id,value)=>{
      if(kind==='auto_group' && (value as any).state==='cancelled')throw Error('disk_full');return put(binding,kind,id,value);
    });
    expect(()=>f.auto.withdrawPacket(f.group,packetTerminal.withdrawal(p,f.b.signing),[entry])).toThrow('disk_full');fail.mockRestore();
    expect(f.auto.load(f.group).state).toBe('offered');expect(f.auto.load(f.group).withdrawn).toEqual([]);
    expect(f.store.get(f.binding,'auto_ticket_candidate',f.group)).toBeNull();expect(f.logs).toContain('add_auto.cancel.failed');
    f.auto.withdrawPacket(f.group,packetTerminal.withdrawal(p,f.b.signing),[entry]);expect(f.auto.load(f.group).state).toBe('cancelled');
  }finally{f.db.close();}
});

// The negative-work page includes metadata whose ciphertext R cannot supply.
// Dropping that entry must never transfer selection authority to a later B.
test('missing earlier r6 ciphertext blocks later r7 withdrawal group authority',async()=>{
  const f=await offered();let channel:MailboxTrustedAddAutoChannel|undefined;
  try{
    const first=await packet(f,f.bundle,6),second=await packet(f,f.bundle,7,f.c);
    const jobs=[
      {admission:1,revision:6,packet_hash:codeHash(first),header:first.header,packet:null,withdrawal:null},
      {admission:2,revision:7,packet_hash:codeHash(second),header:second.header,packet:second,withdrawal:packetTerminal.withdrawal(second,f.c.signing).signature},
    ];
    f.store.put(f.binding,'auto_registration',f.group,{route_hash:f.auto.load(f.group).route_hash});
    channel=new MailboxTrustedAddAutoChannel(async outer=>{
      let response:any;
      if(outer.type==='add_auto_subscribe'){channel!.receive(r7.RELAY_READY);return;}
      if(outer.type==='add_auto_work_subscribe'){channel!.receive({type:'add_auto_work_ready',request_id:outer.request_id});return;}
      if(outer.frame.type==='add_auto_terminal_probe')response={type:'add_auto_terminal_ready',revision:7,disposition:'no_admissions'};
      else if(outer.frame.type==='add_auto_packet_probe')response={type:'add_auto_packet_ready',revision:7};
      else if(outer.frame.type==='add_auto_packet_poll')response={type:'add_auto_packet_jobs',group_id:f.group,after:0,next:2,more:false,jobs};
      else response={type:'add_auto_packet_terminal_stored',group_id:f.group,packet_hash:outer.frame.result.body.packet_hash};
      channel!.receive({type:'add_auto_rpc_result',request_id:outer.request_id,response});
    },code=>f.logs.push(code));
    await channel.initialize(true,()=>{});await channel.packetWork(f.auto);
    expect(f.auto.load(f.group).state).toBe('offered');
    expect(f.store.get(f.binding,'auto_ticket_candidate',f.group)).toBeNull();
    expect(f.auto.load(f.group).withdrawn).toEqual([codeHash(second)]);
    expect(f.logs).toContain('add_auto.ticket.blocked');
    f.restart();
    expect(f.auto.load(f.group).state).toBe('offered');
    const entry={admission:1,revision:6,packet_hash:codeHash(first),packet:first};
    f.auto.candidate(f.group,entry);
    expect(f.store.get<any>(f.binding,'auto_ticket_candidate',f.group)?.packet_hash).toBe(codeHash(first));
  }finally{channel?.close();f.db.close();}
});

test('forged withdrawals retain ticket verification debits and limits across restart',async()=>{
  const f=await offered();
  try{
    const requests=await Promise.all(Array.from({length:8},()=>packet(f,f.bundle)));
    for(let i=0;i<requests.length;i++){
      if(i===3)f.restart();
      const p=requests[i]!,entry={admission:i+1,revision:7,packet_hash:codeHash(p),packet:p};
      expect(()=>f.auto.withdrawPacket(f.group,packetTerminal.withdrawal(p,f.c.signing),[entry]))
        .toThrow(i<6?'invalid_signature':'limit_exceeded');
    }
    f.restart();
    expect(f.store.get<any>(f.binding,'code_budget',`ticket_group_${f.group}`)?.total).toBe(6);
    expect(f.store.get<any>(f.binding,'code_budget','ticket_global')?.total).toBe(8);
    expect(f.auto.load(f.group).state).toBe('offered');
    expect(f.auto.load(f.group).withdrawn).toEqual([]);
    expect(f.store.get(f.binding,'auto_ticket_candidate',f.group)).toBeNull();
    expect(f.logs).toContain('add_auto_error_invalid_signature');
    expect(f.logs).toContain('add_auto_error_limit_exceeded');
    expect(f.logs).toContain('add_auto.cancel.failed');
  }finally{f.db.close();}
});

for(const earlier of ['cached','refused','withdrawn','candidate'])test(`missing ciphertext with durable ${earlier} evidence preserves exact selection authority`,async()=>{
  const f=await offered();
  try{
    const first=await packet(f,f.bundle,6),second=await packet(f,f.bundle,7,f.c);
    const a={admission:1,revision:6,packet_hash:codeHash(first),packet:first};
    if(earlier==='cached')f.auto.validateTicket(f.group,6,first);
    else if(earlier==='candidate')f.auto.candidate(f.group,a);
    else {
      const s=f.auto.load(f.group);
      if(earlier==='refused')s.refusals.push(a.packet_hash);else s.withdrawn=[a.packet_hash];
      f.auto.save(s);
    }
    f.restart();
    const b={admission:2,revision:7,packet_hash:codeHash(second),packet:second};
    f.auto.withdrawPacket(f.group,packetTerminal.withdrawal(second,f.c.signing),[{...a,packet:null},b]);
    expect(f.auto.load(f.group).state).toBe(['refused','withdrawn'].includes(earlier)?'cancelled':'offered');
    expect(f.store.get<any>(f.binding,'auto_ticket_candidate',f.group)?.packet_hash).toBe(['refused','withdrawn'].includes(earlier)?b.packet_hash:a.packet_hash);
  }finally{f.db.close();}
});
test('withdrawal preparation cannot replace a candidate durably chosen by another writer',async()=>{
  const f=await offered();
  try{
    const first=await packet(f,f.bundle,6),second=await packet(f,f.bundle,7,f.c);
    f.auto.validateTicket(f.group,6,first);
    const entry={admission:1,revision:7,packet_hash:codeHash(second),packet:second};
    const validate=f.auto.validateTicket.bind(f.auto);let checks=0;
    const interleave=spyOn(f.auto,'validateTicket').mockImplementation((group,revision,packet)=>{
      const result=validate(group,revision,packet);
      if(++checks===2)f.store.put(f.binding,'auto_ticket_candidate',f.group,{packet_hash:codeHash(first),revision:6});
      return result;
    });
    try{f.auto.withdrawPacket(f.group,packetTerminal.withdrawal(second,f.c.signing),[entry]);}finally{interleave.mockRestore();}
    expect(f.auto.load(f.group).state).toBe('offered');
    expect(f.store.get<any>(f.binding,'auto_ticket_candidate',f.group)?.packet_hash).toBe(codeHash(first));
  }finally{f.db.close();}
});
test('repeated forged signatures for a cached exact packet reuse only committed validation across restart',async()=>{
  const f=await offered();
  try{
    const p=await packet(f,f.bundle),entry={admission:1,revision:7,packet_hash:codeHash(p),packet:p};
    const forged=packetTerminal.withdrawal(p,f.c.signing);
    for(let i=0;i<8;i++){
      if(i===3)f.restart();
      expect(()=>f.auto.withdrawPacket(f.group,forged,[entry])).toThrow('invalid_signature');
    }
    expect(f.store.get<any>(f.binding,'code_budget',`ticket_group_${f.group}`)?.total).toBe(1);
    expect(f.store.get<any>(f.binding,'code_budget','ticket_global')?.total).toBe(1);
    expect(f.store.get<any>(f.binding,'code_budget','evidence_global')?.total).toBe(8);
    expect(f.auto.load(f.group).state).toBe('offered');
    expect(f.auto.load(f.group).withdrawn).toEqual([]);
  }finally{f.db.close();}
});
