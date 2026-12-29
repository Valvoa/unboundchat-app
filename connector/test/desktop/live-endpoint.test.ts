// SPDX-License-Identifier: MIT
import { expect, test } from 'bun:test';
import { Database } from 'bun:sqlite';
import { DesktopLiveEndpoint } from '../../src/desktop/live-endpoint';
import { connectStockDisplay } from '../../src/desktop/stock';
import { LocalMailbox } from '../../src/e2e/mailbox';
import { E2EStore } from '../../src/e2e/store';
import { createIdentity } from '../../src/e2e/pairing';
import { C, hex, publicKey, random } from '../../src/e2e/crypto';
import { signList } from '../../src/e2e/wire';
import { desktopAck, type DesktopSetup } from '../../../protocol/reference/ts/desktop-stream';
import { fakeStock } from './fake-stock';

import { help, livePhone } from './live-fixture';

for (const offline of [false, true]) {
test(offline ? 'B leaving before its reply must not close A shared route' : 'B bad packets never close A Watch or the shared mailbox route', async () => {
  const db = new Database(':memory:'), store = new E2EStore(db, random(32)), box = new LocalMailbox(db), stock = fakeStock();
  const self = createIdentity(), a = createIdentity(), b = createIdentity(), owner = random(32), binding = 'gw-desktop-isolation';
  const list = signList({ v: 1, binding, epoch: 1, previous: '00'.repeat(32), owner_key: hex(publicKey('Ed25519', owner)), connector: self.device, devices: [a.device, b.device].sort((a, b) => a.id.localeCompare(b.id)) }, 'owner', owner);
  store.install(list, list.body.owner_key);
  box.provision({ binding, connector: self.device, expires: Date.now() + 60000 });
  const boot = await box.connect(binding, self); await boot.send({ type: 'register', list }); await boot.close();
  const logs: string[] = [];
  const endpoint = new DesktopLiveEndpoint({ binding, self, store, mailbox: await box.connect(binding, self), current() {}, help: phone => phone === a.device.id ? [help(phone, binding)] : [], stock: () => connectStockDisplay(stock.origin, 'fixture', 'public-test-token'), log: code => logs.push(code) });
  const pa = await livePhone(box, binding, a, self, list), pb = await livePhone(box, binding, b, self, list);
  try {
    await endpoint.start();
    expect((await pa.call('help', { generation: 1 })).ok).toBe(true);
    const opened = await pa.call('request', { help: 'fixture-help', generation: 1, control: false, previous: null, proof: null });
    expect(opened.ok).toBe(true);
    const setup = opened.result as DesktopSetup;
    await pa.call('ack', { stream: setup.body.stream_id, ack: await desktopAck(setup, a.signing) });
    const bad = JSON.parse(pb.packet('help', { generation: 1 })); bad.signature = '00'.repeat(64);
    await pb.client.send({ type: 'live_send', recipient: self.device.id, packet: new TextDecoder().decode(C(bad)) }); await pb.client.receive();
    await Bun.sleep(80);
    expect(logs).toContain('desktop_packet_blocked');
    expect(logs).toContain('desktop_reason_invalid_signature');
    expect(logs).toContain('desktop_error_type_native');
    expect(logs).not.toContain('desktop_live_retired');
    if (offline) {
    // Even an authenticated B disappearing before its reply is phone-local.
    await pb.client.close();
    const lostB = await livePhone(box, binding, b, self, list);
    await lostB.client.send({ type: 'live_send', recipient: self.device.id, packet: lostB.packet('help', { generation: 1 }) }); await lostB.client.receive();
    await lostB.client.close(); await Bun.sleep(80);
    expect(logs).toContain('desktop_reply_failed');
    expect(logs).toContain('desktop_reason_live_offline');
    expect(logs).not.toContain('desktop_live_retired');
    }
    const read = await pa.call('read', { stream: setup.body.stream_id });
    expect(read.ok).toBe(true); expect(read.result.header.type).toBe('rfb');
    expect((await pa.call('help', { generation: 1 })).ok).toBe(true);
    expect(stock.connections).toBe(1);
  } finally { await endpoint.close(); await pa.client.close(); await pb.client.close(); stock.close(); store.destroy(); db.close(); }
});
}
