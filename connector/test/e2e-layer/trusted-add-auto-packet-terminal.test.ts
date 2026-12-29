// SPDX-License-Identifier: MIT
import { expect, test } from 'bun:test';
import vectors from '../../../protocol/vectors/trusted-add-auto-v1-r7-adapter.json';
import core from '../../../protocol/vectors/trusted-add-auto-v1-r7.json';
import * as packetTerminal from '../../src/e2e/trusted-add-auto-packet-terminal';
import { C, hex, unhex } from '../../src/e2e/crypto';
const v = vectors.packet_terminal, anchor = vectors.group_terminal.anchor;
test('round11 exact packet terminal vectors verify after all bearer keys are erased', () => {
  const authority = packetTerminal.packetAuthority(vectors.group_terminal.ticket, unhex(vectors.group_terminal.seed), unhex(v.identity_seed));
  const {delegate_sign,...scope}=authority.body;
  expect(hex(packetTerminal.packetSigningSeed(scope,unhex(v.identity_seed)))).toBe(v.delegate_seed);
  expect<unknown>(authority).toEqual(v.authority);
  expect(packetTerminal.withdrawal(anchor.packet, unhex(core.seeds.device))).toEqual(v.withdrawal);
  packetTerminal.verifyWithdrawal(v.withdrawal, vectors.group_terminal.request.body.device.sign_key);
  for (const entry of v.results) {
    expect(hex(C(entry.value))).toBe(entry.canonical);
    expect(packetTerminal.packetTerminal(authority, anchor.packet.header, anchor.packet_hash, entry.value.body.state as 'cancelled'|'expired', unhex(v.delegate_seed))).toEqual(entry.value);
    expect(packetTerminal.verifyPacketTerminal(entry.value, anchor)).toEqual(entry.value.body);
    const wrong = structuredClone(entry.value); wrong.body.packet_hash = '01'.repeat(32);
    expect(() => packetTerminal.verifyPacketTerminal(wrong, anchor)).toThrow();
    const other = structuredClone(anchor); other.packet_hash = '01'.repeat(32);
    expect(() => packetTerminal.verifyPacketTerminal(entry.value, other)).toThrow();
  }
});
test('withdrawal requires the original encrypted packet author, not another code holder', () => {
  const wrong = packetTerminal.withdrawal(anchor.packet, unhex(v.delegate_seed));
  expect(() => packetTerminal.verifyWithdrawal(wrong, vectors.group_terminal.request.body.device.sign_key)).toThrow('invalid_signature');
  const replay = structuredClone(v.withdrawal); replay.packet.header.request_id = '01'.repeat(16);
  expect(() => packetTerminal.verifyWithdrawal(replay, vectors.group_terminal.request.body.device.sign_key)).toThrow('invalid_signature');
});
