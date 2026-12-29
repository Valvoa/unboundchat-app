// SPDX-License-Identifier: MIT
import { C, hex, publicKey, sha, unhex, utf8 } from './desktop-stream-crypto';
import { createDesktopSetup, desktopAck, desktopKeys, desktopNonce, DesktopCipher, type DesktopContext, type DesktopSetupBody } from './desktop-stream';
const seed = (n: number) => new Uint8Array(32).fill(n);
export async function desktopVectors() {
  const connector = { id: '11'.repeat(16), key_id: '12'.repeat(16), sign_key: hex(await publicKey('Ed25519', seed(1))), enc_key: hex(await publicKey('X25519', seed(2))) };
  const phone = { id: '21'.repeat(16), key_id: '22'.repeat(16), sign_key: hex(await publicKey('Ed25519', seed(3))), enc_key: hex(await publicKey('X25519', seed(4))) };
  const context: DesktopContext = { binding: 'gw-desktop-vector', membership_epoch: 7, list_hash: '31'.repeat(32), connector, phone, session_epoch: 9, now: 1800000000000 };
  const body: DesktopSetupBody = { v: 1, extension: 'desktop_stream_v1', binding: context.binding, connector: connector.id, phone: phone.id, key_id: phone.key_id, membership_epoch: 7, list_hash: context.list_hash, session_epoch: 9, stream_id: '41'.repeat(16), issued: context.now, expires: context.now + 600000, mode: 'watch', clipboard: false };
  const { setup, streamKey } = await createDesktopSetup(body, context, seed(1), seed(5), seed(6));
  const ack = await desktopAck(setup, seed(3));
  const c = await DesktopCipher.create(body, streamKey, 'connector'), p = await DesktopCipher.create(body, streamKey, 'phone');
  const plain = utf8('RFB 003.008\n'), input = unhex('0401000000000041');
  const frame = await c.seal(plain, context), next = await c.seal(unhex('0101'), context), reverse = await p.seal(input, context);
  const directions = [];
  for (const direction of ['connector_to_phone', 'phone_to_connector'] as const) {
    const k = await desktopKeys(streamKey, body, direction);
    directions.push({ direction, key: hex(k.key), base_nonce: hex(k.nonce), first_nonce: hex(desktopNonce(k.nonce, 1)) });
  }
  const tampered = structuredClone(frame); tampered.ciphertext = (tampered.ciphertext[0] === '0' ? '1' : '0') + tampered.ciphertext.slice(1);
  return { public_test_material: true, seeds: { connector_sign: hex(seed(1)), phone_sign: hex(seed(3)), phone_enc: hex(seed(4)), stream_key: hex(seed(5)), ephemeral: hex(seed(6)) }, context, setup, setup_hash: hex(await sha(C(setup))), ack, directions, frames: [{ plain: hex(plain), frame }, { plain: '0101', frame: next }, { plain: hex(input), frame: reverse }], negatives: [
    { name: 'replay', accept_first: true, frame, error: 'replay_rejected' },
    { name: 'gap', frame: next, error: 'sequence_gap' },
    { name: 'old_epoch', context: { ...context, session_epoch: 10 }, frame, error: 'stale_epoch' },
    { name: 'old_membership', context: { ...context, membership_epoch: 8 }, frame, error: 'stale_epoch' },
    { name: 'wrong_phone', context: { ...context, phone: { ...phone, id: '51'.repeat(16) } }, frame, error: 'wrong_phone' },
    { name: 'wrong_direction', frame: reverse, error: 'wrong_direction' },
    { name: 'tag', frame: tampered, error: 'invalid_frame' },
    { name: 'expiry', context: { ...context, now: body.expires }, frame, error: 'stream_expired' },
  ] };
}
if (import.meta.main) await Bun.write(new URL('../../vectors/desktop-stream-v1.json', import.meta.url), JSON.stringify(await desktopVectors(), null, 2) + '\n');
