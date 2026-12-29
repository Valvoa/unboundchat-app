// SPDX-License-Identifier: MIT
import { describe, expect, it } from 'vitest';
import { VolatileLiveLane } from '../src/mailbox/live';
const packet = (bytes = 16) => JSON.stringify({ header: { v: 1, extension: 'desktop_stream_v1', binding: 'gw-one', epoch: 1, list_hash: '00'.repeat(32), sender: 'connector', recipient: 'phone' }, enc: '00'.repeat(32), ciphertext: '42'.repeat(bytes), signature: '00'.repeat(64) });
describe('volatile desktop lane', () => {
  it('requires negotiation, routes within one binding, drains and erases', () => {
    const lane = new VolatileLiveLane();
    expect(() => lane.send('c', 'phone', packet())).toThrow('live_closed');
    lane.open('c', 'gw-one', 'connector'); lane.open('p', 'gw-one', 'phone'); lane.open('foreign', 'gw-two', 'phone');
    lane.send('c', 'phone', packet());
    expect(lane.pull('foreign')).toBeNull(); expect(lane.pull('p')).toBe(packet()); expect(lane.pull('p')).toBeNull();
    lane.send('c', 'phone', packet()); lane.close('p');
    lane.open('p2', 'gw-one', 'phone'); expect(lane.pull('p2')).toBeNull();
    expect(() => lane.open('p3', 'gw-one', 'phone')).toThrow('live_busy');
  });
  it('rejects plaintext, caps queue bytes and drops on overflow', () => {
    const lane = new VolatileLiveLane(); lane.open('c', 'gw-one', 'connector'); lane.open('p', 'gw-one', 'phone');
    expect(() => lane.send('c', 'phone', 'RFB 003.008\n')).toThrow();
    expect(() => lane.send('c', 'phone', packet(150000))).toThrow('live_limit');
    lane.send('c', 'phone', packet(140000));
    expect(() => lane.send('c', 'phone', packet(140000))).toThrow('live_overflow');
    expect(lane.has('c')).toBe(false);
    lane.close('p'); expect(() => lane.pull('p')).toThrow('live_closed');
  });
});

import { env, SELF, runInDurableObject } from 'cloudflare:test';
import { canonical, type AuthChallenge } from '../src/mailbox/wire';
import { fixture, signature, type Identity } from './mailbox-fixture';
import { SocketDriver } from './helpers';
import { SqlMailboxStorage } from '../src/mailbox/storage';
it('real Worker negotiates a separate socket and never stores live ciphertext', async () => {
  const f = await fixture(), stub = env.GATEWAY_RELAY.getByName(f.binding);
  await stub.initializeMailbox({ binding: f.binding, connector: f.connector.device, expires: Date.now() + 600000 });
  async function connect(who: Identity) {
    const response = await SELF.fetch(`https://relay.test/e2e/v1?binding=${f.binding}&endpoint=${who.device.id}`, { headers: { upgrade: 'websocket' } });
    expect(response.status).toBe(101); response.webSocket!.accept();
    const socket = new SocketDriver(response.webSocket!);
    const first = await socket.next() as { body: AuthChallenge };
    socket.socket.send(canonical({ type: 'auth', provider: 'device-key', token: null, challenge: first.body, signature: await signature(who.signing, 'transport-auth', first.body) }));
    expect(await socket.next()).toMatchObject({ type: 'authenticated' });
    return socket;
  }
  const boot = await connect(f.connector);
  boot.socket.send(canonical({ type: 'register', list: f.list })); await boot.closed();
  const connector = await connect(f.connector), phone = await connect(f.a), chat = await connect(f.a);
  try {
    for (const socket of [connector, phone]) {
      socket.socket.send(canonical({ type: 'live_open', extension: 'desktop_stream_v1' }));
      expect(await socket.next()).toEqual({ type: 'live_ready', extension: 'desktop_stream_v1' });
    }
    const packet = canonical({ header: { v: 1, extension: 'desktop_stream_v1', binding: f.binding, epoch: 1, list_hash: '00'.repeat(32), sender: f.connector.device.id, recipient: f.a.device.id }, enc: '00'.repeat(32), ciphertext: 'fe'.repeat(1234), signature: '00'.repeat(64) });
    connector.socket.send(canonical({ type: 'live_send', recipient: f.a.device.id, packet }));
    expect(await connector.next()).toEqual({ type: 'live_sent' });
    phone.socket.send(canonical({ type: 'live_pull' }));
    expect(await phone.next()).toEqual({ type: 'live_packet', packet });
    phone.socket.send(canonical({ type: 'live_pull' }));
    expect(await phone.next()).toEqual({ type: 'live_packet', packet: null });
    chat.socket.send(canonical({ type: 'fetch', epoch: 1, sender: f.connector.device.id, after: 0, limit: 10 }));
    expect(await chat.next()).toEqual({ type: 'batch', envelopes: [], more: false });
    await runInDurableObject(stub, (_instance, state) => {
      const store = new SqlMailboxStorage(state.storage.sql, work => state.storage.transactionSync(work));
      expect(JSON.stringify(store.scan('', 4096))).not.toContain('fe'.repeat(1234));
      expect(store.scan('wake:', 100)).toEqual([]);
    });
    phone.socket.send(canonical({ type: 'fetch', epoch: 1, sender: f.connector.device.id, after: 0, limit: 10 }));
    expect(await phone.next()).toMatchObject({ type: 'error' });
  } finally {
    for (const socket of [connector, phone, chat]) { socket.close(); await socket.closed(); }
  }
});
