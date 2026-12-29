// SPDX-License-Identifier: MIT
import { expect, test } from 'bun:test';
import { DesktopOutputGate } from '../../src/desktop/rfb-output';
import { DesktopInputGate } from '../../src/desktop/rfb-input';
import { cat, unhex, utf8 } from '../../src/e2e/crypto';
import { clientHandshake, serverHandshake } from './fake-stock';
test('output parser handles split clipboard and large raw rectangles without byte loss', () => {
  const gate = new DesktopOutputGate();
  const init: Uint8Array[] = [];
  for (const byte of serverHandshake) init.push(gate.feed(Uint8Array.of(byte)));
  expect(cat(...init)).toEqual(serverHandshake);
  const clipboard = utf8('CLIPBOARD_SECRET'), cut = new Uint8Array(8); cut[0] = 3; new DataView(cut.buffer).setInt32(4, -clipboard.length);
  expect(gate.feed(cut.slice(0, 3))).toHaveLength(0);
  expect(gate.feed(cat(cut.slice(3), clipboard.slice(0, 4)))).toHaveLength(0);
  expect(gate.feed(clipboard.slice(4))).toHaveLength(0);
  const frame = new Uint8Array(16); frame[3] = 1; const rect = new DataView(frame.buffer); rect.setUint16(8, 128); rect.setUint16(10, 256);
  const pixels = new Uint8Array(128 * 256 * 4).fill(19);
  expect(gate.feed(frame)).toEqual(frame);
  for (let i = 0; i < pixels.length; i += 65536) expect(gate.feed(pixels.subarray(i, i + 65536))).toEqual(pixels.subarray(i, i + 65536));
  expect(gate.feed(cat(Uint8Array.of(3, 0, 0, 0, 0, 0, 0, 0), Uint8Array.of(2)))).toEqual(Uint8Array.of(2));
  expect(() => gate.feed(Uint8Array.of(99))).toThrow('rfb_unknown_message');
});
test('only supported encodings pass; pixel format and unknown framing fail closed', () => {
  const gate = new DesktopInputGate(() => 1); gate.feed(clientHandshake);
  expect(gate.feed(unhex('020000040000000000000007c0a1e5ceffffff21'))).toEqual(unhex('0200000200000000ffffff21'));
  const pixel = new Uint8Array(20); pixel[4] = 16;
  expect(() => gate.feed(pixel)).toThrow('rfb_format');
});
test('oversized framebuffer dimensions fail before they reach the phone', () => {
  const gate = new DesktopOutputGate(), hello = serverHandshake.slice();
  new DataView(hello.buffer).setUint16(18, 10000);
  expect(() => gate.feed(hello)).toThrow('rfb_resolution');
});
