// SPDX-License-Identifier: MIT
import {expect,test} from 'bun:test';
import v from '../../vectors/trusted-add-auto-v1-r7-adapter.json';
import {C,hex} from './crypto';
import * as adapter from './trusted-add-auto-adapter';
import * as r7 from './trusted-add-auto';
import {verifyPacketTerminal,verifyWithdrawal} from './trusted-add-auto-packet-terminal';
test('Round 11 independent reference verifies every new vector without positive secrets',async()=>{
  await verifyWithdrawal(v.packet_terminal.withdrawal,v.group_terminal.request.body.device.sign_key);
  for(const row of v.packet_terminal.results){
    expect(hex(C(row.value))).toBe(row.canonical);expect(await r7.hash(row.value)).toBe(row.hash);
    expect(await verifyPacketTerminal(row.value,v.group_terminal.anchor)).toEqual(row.value.body);
    const bad=structuredClone(row.value);bad.authority.signature='00'.repeat(64);
    await expect(verifyPacketTerminal(bad,v.group_terminal.anchor)).rejects.toThrow('invalid_signature');
    const other=structuredClone(v.group_terminal.anchor);other.packet.header.request_id='01'.repeat(16);
    await expect(verifyPacketTerminal(row.value,other)).rejects.toThrow('scope_mismatch');
  }
});

test('Round 11 closed frames, canonical bytes and recovery authority',async()=>{
  for(const row of v.packet_terminal.frames){
    expect(hex(C(row.value))).toBe(row.canonical);expect(await r7.hash(row.value)).toBe(row.hash);
    adapter.checkFrame(row.value);
    expect(()=>adapter.checkFrame({...row.value,extra:true})).toThrow();
  }
  const store=v.packet_terminal.frames.find(row=>row.value.type==='add_auto_packet_terminal_store')!.value;
  expect(()=>adapter.checkRecoveryCommand(store,{group:true})).toThrow('not_found');
  expect(()=>adapter.checkRecoveryCommand(store,{group:true,admittedPacket:true,savedTerminal:true})).not.toThrow();
});

function terminalReady(enabled=true) {
  const socket=new adapter.TerminalReadiness(enabled);
  socket.accept(enabled?r7.RELAY_READY:adapter.RECOVERY_READY);
  socket.subscribeWork('a1'.repeat(16));
  socket.acceptWork({type:'add_auto_work_ready',request_id:'a1'.repeat(16)});
  socket.terminalProbe();
  socket.acceptTerminal({type:'add_auto_terminal_ready',revision:7,disposition:'no_admissions'});
  return socket;
}
const packetAck=(request_id:string,response:any={type:'add_auto_packet_ready',revision:7})=>({type:'add_auto_rpc_result',request_id,response});
test('Round 11 TerminalReady alone cannot create; PacketReady is correlated and socket-bound',()=>{
  const socket=terminalReady();
  expect(socket.permitsAdapterCreation).toBe(false);
  const request=socket.packetProbe('a2'.repeat(16));
  expect(request).toEqual({type:'add_auto_rpc',request_id:'a2'.repeat(16),frame:{type:'add_auto_packet_probe',revision:7}});
  socket.acceptPacket(packetAck(request.request_id));
  expect(socket.permitsAdapterCreation).toBe(true);
  socket.retire();expect(socket.permitsAdapterCreation).toBe(false);
  const reconnect=terminalReady();
  expect(()=>reconnect.acceptPacket(packetAck(request.request_id))).toThrow('forbidden');
  expect(reconnect.permitsAdapterCreation).toBe(false);
  expect(()=>reconnect.requireRpc()).toThrow('forbidden');
  const fresh=terminalReady();fresh.packetProbe('a3'.repeat(16));fresh.acceptPacket(packetAck('a3'.repeat(16)));
  expect(fresh.permitsAdapterCreation).toBe(true);
  expect(()=>fresh.acceptPacket(packetAck('a3'.repeat(16)))).toThrow('forbidden');
  expect(fresh.permitsAdapterCreation).toBe(false);
});
for(const code of ['unknown_operation','unsupported_operation','not_found','invalid_shape'])test(`Round 11 packet refusal ${code} preserves recovery only`,()=>{
  const socket=terminalReady();socket.packetProbe('a2'.repeat(16));
  socket.acceptPacket(packetAck('a2'.repeat(16),{type:'error',code}));
  expect(socket.permitsAdapterCreation).toBe(false);
  expect(()=>socket.requireRpc()).not.toThrow();
});
for(const bad of ['wrong_id','wrong_revision','malformed','timeout'])test(`Round 11 packet ${bad} retires socket`,()=>{
  const socket=terminalReady();socket.packetProbe('a2'.repeat(16));
  if(bad==='timeout')expect(()=>socket.packetTimeout()).toThrow('outcome_unknown');
  else {
    const response=bad==='wrong_revision'?{type:'add_auto_packet_ready',revision:6}:bad==='malformed'?{type:'add_auto_packet_ready',revision:7,extra:true}:undefined;
    expect(()=>socket.acceptPacket(packetAck((bad==='wrong_id'?'a3':'a2').repeat(16),response))).toThrow();
  }
  expect(socket.permitsAdapterCreation).toBe(false);expect(()=>socket.requireRpc()).toThrow('forbidden');
});
test('Round 11 packet probe cannot precede TerminalReady or promote recovery mode',()=>{
  const fresh=new adapter.TerminalReadiness(true);
  expect(()=>fresh.packetProbe('a2'.repeat(16))).toThrow('forbidden');
  const recovery=terminalReady(false);recovery.packetProbe('a2'.repeat(16));recovery.acceptPacket(packetAck('a2'.repeat(16)));
  expect(recovery.permitsAdapterCreation).toBe(false);
});
