// SPDX-License-Identifier: MIT
import { expect, spyOn, test } from 'bun:test';
import { Database } from 'bun:sqlite';
import { LocalMailbox } from '../../src/e2e/mailbox';
import { createIdentity } from '../../src/e2e/pairing';
import { C, cat, hex, publicKey, random, sha, sign } from '../../src/e2e/crypto';
import { signList } from '../../src/e2e/wire';
import { openRpc, sealRpc } from '../../src/desktop/rpc';

test('self-host mailbox negotiates the same volatile route without persistence', async () => {
  const db = new Database(':memory:'), box = new LocalMailbox(db);
  const connector = createIdentity(), phone = createIdentity(), owner = random(32), binding = 'gw-desktop-test';
  const list = signList({ v: 1, binding, epoch: 1, previous: '00'.repeat(32), owner_key: hex(publicKey('Ed25519', owner)), connector: connector.device, devices: [phone.device] }, 'owner', owner);
  box.provision({ binding, connector: connector.device, expires: Date.now() + 600000 });
  const boot = await box.connect(binding, connector); await boot.send({ type: 'register', list }); await boot.close();
  const c = await box.connect(binding, connector), p = await box.connect(binding, phone), chat = await box.connect(binding, phone);
  try {
    expect(box.activeEndpoints(binding)).toEqual([phone.device.id]);
    for (const client of [c, p]) {
      await client.send({ type: 'live_open', extension: 'desktop_stream_v1' });
      expect(await client.receive()).toEqual({ type: 'live_ready', extension: 'desktop_stream_v1' });
    }
    const pins = { binding, epoch: 1, list_hash: hex(sha(C(list))), self: connector.device, peer: phone.device };
    const rpc = { channel: hex(random(16)), sequence: 1, id: hex(random(16)), operation: 'result', body: { marker: 'private-file-canary' } };
    const packet = sealRpc(pins, connector, rpc);
    expect(packet).not.toContain('private-file-canary');
    await c.send({ type: 'live_send', recipient: phone.device.id, packet }); expect(await c.receive()).toEqual({ type: 'live_sent' });
    await p.send({ type: 'live_pull' }); const result = await p.receive();
    expect(result).toEqual({ type: 'live_packet', packet });
    expect(openRpc({ ...pins, self: phone.device, peer: connector.device }, phone, result.packet)).toEqual(rpc);
    await chat.send({ type: 'fetch', epoch: 1, sender: connector.device.id, after: 0, limit: 10 });
    expect(await chat.receive()).toEqual({ type: 'batch', envelopes: [], more: false });
    expect(db.query('SELECT COUNT(*) AS n FROM mb_envelopes').get()).toEqual({ n: 0 });
    await expect(p.send({ type: 'fetch', epoch: 1, sender: connector.device.id, after: 0, limit: 10 })).rejects.toThrow('downgrade_refused');
    await expect(p.send({ type: 'live_pull' })).rejects.toThrow('unauthenticated');
    // The durable DB survives, but opening another lane cannot replay a packet.
    await c.close(); await p.close();
    const reopened = new LocalMailbox(db), fresh = await reopened.connect(binding, phone);
    await fresh.send({ type: 'live_open', extension: 'desktop_stream_v1' }); await fresh.receive();
    await fresh.send({ type: 'live_pull' }); expect(await fresh.receive()).toEqual({ type: 'live_packet', packet: null });
    await fresh.close();
  } finally { await c.close(); await p.close(); await chat.close(); db.close(); }
});

test('live RPC rejects tampering and wrong membership before exposing plaintext', () => {
  const a = createIdentity(), b = createIdentity();
  const pins = { binding: 'gw-rpc', epoch: 1, list_hash: '11'.repeat(32), self: a.device, peer: b.device };
  const packet = sealRpc(pins, a, { channel: '22'.repeat(16), sequence: 1, id: '33'.repeat(16), operation: 'help', body: {} });
  const incoming = { ...pins, self: b.device, peer: a.device };
  expect(() => openRpc({ ...incoming, epoch: 2 }, b, packet)).toThrow('desktop_scope_rejected');
  const tampered = JSON.parse(packet); tampered.signature = '00'.repeat(64);
  expect(() => openRpc(incoming, b, new TextDecoder().decode(C(tampered)))).toThrow('invalid_signature');
});

test('a departed phone rejects only its reply and leaves the shared live route open', async () => {
  const db = new Database(':memory:'), box = new LocalMailbox(db);
  const connector = createIdentity(), a = createIdentity(), b = createIdentity(), owner = random(32), binding = 'gw-desktop-offline';
  const list = signList({ v: 1, binding, epoch: 1, previous: '00'.repeat(32), owner_key: hex(publicKey('Ed25519', owner)), connector: connector.device, devices: [a.device, b.device].sort((x, y) => x.id.localeCompare(y.id)) }, 'owner', owner);
  box.provision({ binding, connector: connector.device, expires: Date.now() + 600000 });
  const boot = await box.connect(binding, connector); await boot.send({ type: 'register', list }); await boot.close();
  const c = await box.connect(binding, connector), pa = await box.connect(binding, a), pb = await box.connect(binding, b);
  const log = spyOn(console, 'log').mockImplementation(() => {});
  const packet = (from: typeof connector, to: typeof connector) => sealRpc({ binding, epoch: 1, list_hash: hex(sha(C(list))), self: from.device, peer: to.device }, from, { channel: hex(random(16)), sequence: 1, id: hex(random(16)), operation: 'help', body: { generation: 1 } });
  try {
    for (const client of [c, pa, pb]) {
      await client.send({ type: 'live_open', extension: 'desktop_stream_v1' }); await client.receive();
    }
    // B's request is already queued when B leaves. The reply cannot be delivered.
    const request = packet(b, connector);
    await pb.send({ type: 'live_send', recipient: connector.device.id, packet: request }); await pb.receive();
    await pb.close();
    await c.send({ type: 'live_pull' }); expect(await c.receive()).toEqual({ type: 'live_packet', packet: request });
    await c.send({ type: 'live_send', recipient: b.device.id, packet: packet(connector, b) });
    expect(await c.receive()).toEqual({ type: 'error', code: 'live_offline' });
    expect(log).toHaveBeenCalledWith(JSON.stringify({ code: 'desktop_live_io_blocked', errorType: 'LivePeerOfflineError', errorCode: 'live_offline' }));
    for (let i = 0; i < 2; i++) {
      const reply = packet(connector, a);
      await c.send({ type: 'live_send', recipient: a.device.id, packet: reply }); expect(await c.receive()).toEqual({ type: 'live_sent' });
      await pa.send({ type: 'live_pull' }); expect(await pa.receive()).toEqual({ type: 'live_packet', packet: reply });
      const next = packet(a, connector);
      await pa.send({ type: 'live_send', recipient: connector.device.id, packet: next }); await pa.receive();
      await c.send({ type: 'live_pull' }); expect(await c.receive()).toEqual({ type: 'live_packet', packet: next });
    }
    // Only the offline-recipient case is recoverable; malformed packets still retire the sender.
    await expect(c.send({ type: 'live_send', recipient: b.device.id, packet: '{}' })).rejects.toThrow('live_shape');
    await expect(c.send({ type: 'live_pull' })).rejects.toThrow('unauthenticated');
    expect(log).toHaveBeenCalledWith(JSON.stringify({ code: 'desktop_live_io_blocked', errorType: 'Error', errorCode: 'live_io_rejected' }));
  } finally { log.mockRestore(); await c.close(); await pa.close(); await pb.close(); db.close(); }
});
