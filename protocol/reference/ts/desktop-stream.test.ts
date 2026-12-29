// SPDX-License-Identifier: MIT
import { expect, test } from 'bun:test';
import { C, hex, sha, unhex } from './desktop-stream-crypto';
import { DesktopCipher, desktopAck, desktopKeys, desktopNonce, openDesktopSetup, verifyDesktopAck } from './desktop-stream';
import { desktopVectors } from './desktop-stream-vectors';
const v = await desktopVectors();
test('desktop replay rejection red-green proof', async () => {
  const receiver = await DesktopCipher.create(v.setup.body, unhex(v.seeds.stream_key), 'phone');
  await receiver.open(v.frames[0]!.frame, v.context);
  await expect(receiver.open(v.frames[0]!.frame, v.context)).rejects.toThrow('replay_rejected');
});
test('desktop deterministic vectors round-trip both directions and match bytes', async () => {
  const saved = await Bun.file(new URL('../../vectors/desktop-stream-v1.json', import.meta.url)).json();
  expect(v).toEqual(saved);
  const key = await openDesktopSetup(v.setup, v.context, unhex(v.seeds.phone_enc));
  expect(hex(key)).toBe(v.seeds.stream_key);
  expect(hex(await sha(C(v.setup)))).toBe(v.setup_hash);
  await verifyDesktopAck(v.setup, v.ack, v.context.phone);
  const c = await DesktopCipher.create(v.setup.body, key, 'connector'), p = await DesktopCipher.create(v.setup.body, key, 'phone');
  for (const item of v.frames) {
    const sender = item.frame.header.direction === 'connector_to_phone' ? c : p;
    const receiver = sender === c ? p : c;
    expect(await sender.seal(unhex(item.plain), v.context)).toEqual(item.frame);
    expect(hex(await receiver.open(item.frame, v.context))).toBe(item.plain);
  }
  for (const direction of v.directions) {
    const k = await desktopKeys(key, v.setup.body, direction.direction);
    expect(hex(k.key)).toBe(direction.key); expect(hex(k.nonce)).toBe(direction.base_nonce);
    expect(hex(desktopNonce(k.nonce, 1))).toBe(direction.first_nonce);
  }
  expect(v.directions[0]!.key).not.toBe(v.directions[1]!.key);
});
for (const negative of v.negatives) test(`desktop negative vector: ${negative.name}`, async () => {
  const cipher = await DesktopCipher.create(v.setup.body, unhex(v.seeds.stream_key), 'phone');
  if (negative.accept_first) await cipher.open(v.frames[0]!.frame, v.context);
  await expect(cipher.open(negative.frame, negative.context ?? v.context)).rejects.toThrow(negative.error);
});
test('desktop setup rejects wrong recipient, signature, key, ack and stale list', async () => {
  await expect(openDesktopSetup(v.setup, { ...v.context, phone: { ...v.context.phone, id: '00'.repeat(16) } }, unhex(v.seeds.phone_enc))).rejects.toThrow('wrong_phone');
  await expect(openDesktopSetup({ ...v.setup, signature: '00'.repeat(64) }, v.context, unhex(v.seeds.phone_enc))).rejects.toThrow('invalid_signature');
  await expect(openDesktopSetup(v.setup, v.context, new Uint8Array(32).fill(99))).rejects.toThrow('invalid_wrap');
  await expect(openDesktopSetup(v.setup, { ...v.context, list_hash: '00'.repeat(32) }, unhex(v.seeds.phone_enc))).rejects.toThrow('stale_epoch');
  await expect(verifyDesktopAck(v.setup, await desktopAck(v.setup, new Uint8Array(32).fill(99)), v.context.phone)).rejects.toThrow('invalid_ack');
});
test('desktop header is authenticated; failed tags do not spend the next sequence', async () => {
  const r = await DesktopCipher.create(v.setup.body, unhex(v.seeds.stream_key), 'phone');
  const changed = structuredClone(v.frames[0]!.frame); changed.header.length--;
  changed.ciphertext = changed.ciphertext.slice(2);
  await expect(r.open(changed, v.context)).rejects.toThrow('invalid_frame');
  expect(hex(await r.open(v.frames[0]!.frame, v.context))).toBe(v.frames[0]!.plain);
  r.destroy(); await expect(r.open(v.frames[1]!.frame, v.context)).rejects.toThrow('stream_closed');
});
test('desktop vectors open with the independent Phase 2 WebCrypto reference', async () => {
  const ref = await import('./crypto');
  const body = v.setup.body, domain = (label: string) => ref.utf8(`UnboundChat/desktop_stream_v1/${label}\0`);
  const key = await ref.hpkeOpen(ref.unhex(v.seeds.phone_enc), ref.unhex(v.setup.wrap.enc), ref.cat(domain('wrap'), await ref.sha(ref.C(body))), ref.C(body), ref.unhex(v.setup.wrap.ct));
  expect(ref.hex(key)).toBe(v.seeds.stream_key);
  const prk = await ref.extract(await ref.sha(ref.C(body)), key);
  for (const item of v.frames) {
    const d = item.frame.header.direction;
    const directionKey = await ref.expand(prk, domain(`key/${d}`), 32), baseNonce = await ref.expand(prk, domain(`nonce/${d}`), 12);
    const nonce = ref.hpkeNonce(baseNonce, BigInt(item.frame.header.sequence));
    expect(ref.hex(await ref.aesOpen(directionKey, nonce, ref.cat(domain('frame'), ref.C(item.frame.header)), ref.unhex(item.frame.ciphertext)))).toBe(item.plain);
  }
});
test('concurrent open cannot admit the same sequence twice', async () => {
  const cipher = await DesktopCipher.create(v.setup.body, unhex(v.seeds.stream_key), 'phone');
  const results = await Promise.allSettled([cipher.open(v.frames[0]!.frame, v.context), cipher.open(v.frames[0]!.frame, v.context)]);
  expect(results.filter(result => result.status === 'fulfilled')).toHaveLength(1);
  expect(results.filter(result => result.status === 'rejected')).toHaveLength(1);
});
