// SPDX-License-Identifier: MIT
import { expect, test } from 'bun:test';
import { DesktopInputGate } from '../../src/desktop/rfb-input';
import { cat, unhex, utf8 } from '../../src/e2e/crypto';
const handshake = cat(utf8('RFB 003.008\n'), Uint8Array.of(1, 1));
const key = unhex('0401000000000041');
test('view-only input drop red-green proof', () => {
  const gate = new DesktopInputGate(() => undefined);
  expect(gate.feed(handshake)).toEqual(handshake);
  expect(gate.feed(key)).toEqual(new Uint8Array());
});
test('split and coalesced RFB input types are gated; watch requests pass', () => {
  let lease: number | undefined;
  const gate = new DesktopInputGate(() => lease);
  for (const b of handshake) gate.feed(Uint8Array.of(b));
  const inputs = [key, unhex('050000000000'), unhex('ff0000000000000000000000'), unhex('fb00032002580000'), unhex('060000000000000161')];
  const request = unhex('03010000000003200258');
  expect(gate.feed(cat(...inputs, request))).toEqual(request);
  lease = 1;
  expect(gate.feed(key.slice(0, 4))).toHaveLength(0);
  lease = undefined; expect(gate.feed(key.slice(4))).toHaveLength(0);
  gate.feed(key.slice(0, 4)); lease = 2;
  expect(gate.feed(key.slice(4))).toHaveLength(0);
  expect(gate.feed(key)).toEqual(key);
  expect(gate.feed(inputs[4]!)).toHaveLength(0);
  expect(() => gate.feed(Uint8Array.of(99))).toThrow('rfb_unknown_message');
});
