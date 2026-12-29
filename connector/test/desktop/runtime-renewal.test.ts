// SPDX-License-Identifier: MIT
import { expect, test } from 'bun:test';
import { mkdirSync, mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { join } from 'node:path';
import { createConnectorCore } from '../../src/core';
import { E2ERuntime } from '../../src/e2e/runtime';
import { ControlPairingProvider } from '../../src/e2e/cli-provider';
import { connectStockDisplay } from '../../src/desktop/stock';
import { AppDevice } from '../support/app-device';
import { help, livePhone, takeOver } from './live-fixture';
import { fakeStock } from './fake-stock';
import type { DesktopSetup } from '../../../protocol/reference/ts/desktop-stream';

test('real runtime renewal keeps human lease recovery and checks current phone authority', async () => {
  const scratch = join(import.meta.dir, '.scratch'); mkdirSync(scratch, { recursive: true, mode: 0o700 });
  const root = mkdtempSync(join(scratch, 'desktop-renewal-')), tlsKey = join(root, 'key.pem'), tlsCert = join(root, 'cert.pem');
  const stock = fakeStock();
  let runtime!: E2ERuntime;
  const config = { dataDir: join(root, 'connector'), listen: { host: '127.0.0.1', port: 0 }, e2e: { port: 0, tlsKey, tlsCert } };
  const generated = Bun.spawnSync(['openssl', 'req', '-new', '-x509', '-newkey', 'rsa:2048', '-nodes', '-config', '/dev/null', '-keyout', tlsKey, '-out', tlsCert, '-days', '1', '-subj', '/CN=127.0.0.1', '-addext', 'subjectAltName=IP:127.0.0.1'], { stdout: 'ignore', stderr: 'ignore' });
  expect(generated.exitCode).toBe(0);
  const core = createConnectorCore({ transport: async store => runtime = await E2ERuntime.start(config, store) });
  const created = await core.createBinding(config, 'fixture'), binding = created.binding.id;
  const running = await core.startConnector(config);
  let app: AppDevice | undefined, phone: Awaited<ReturnType<typeof livePhone>> | undefined;
  try {
    const provider = new ControlPairingProvider(), offer = await provider.payload(config.dataDir);
    app = await new AppDevice(offer.url as string, readFileSync(tlsCert, 'utf8'), binding).init();
    const finish = provider.finish(config.dataDir, async () => true);
    await app.pair(offer, async () => {}); await finish;
    await app.connect(); await app.wait(message => message.operation === 'device_scope');
    const entry = runtime.entries.get(binding)!, desktop = entry.desktop!;
    runtime.hermesConnection(binding, true);
    expect(entry.transport!.services.agentProfile!()).toMatchObject({ state: 'ready', capabilities: { modelAccess: true } });
    runtime.hermesConnection(binding, false);
    expect(entry.transport!.services.agentProfile!().state).toBe('unreachable');
    runtime.hermesConnection(binding, true);
    desktop.options.stock = () => connectStockDisplay(stock.origin, 'fixture', 'public-test-token');
    desktop.options.help = id => [help(id, binding)];
    const self = { device: app.device, signing: app.signing, encryption: app.encryption };
    phone = await livePhone(runtime.mailbox, binding, self, entry.self, runtime.store.list(binding));
    await phone.call('help', { generation: 1 });
    const watch = await phone.call('request', { help: 'fixture-help', generation: 1, control: false, previous: null, proof: null });
    expect(watch.ok).toBe(true);
    const control = await takeOver(phone, self, watch.result as DesktopSetup);
    expect(stock.lease.holder).toBe('human');
    const connection = stock.connections;
    // Expire the monotonic renewal deadline, then run the same pump as the timer.
    entry.reconnectAt = 0;
    const scheduled = runtime as unknown as { schedule(work: () => Promise<void>): void; pump(): Promise<void>; chain: Promise<void> };
    scheduled.schedule(() => scheduled.pump()); await scheduled.chain;
    expect(runtime.entries.get(binding)!.desktop).toBe(desktop);
    expect(entry.transport!.services.agentProfile!()).toMatchObject({ state: 'ready', capabilities: { modelAccess: true } });
    expect(stock.connections).toBe(connection);
    expect(stock.lease.holder).toBe('human');
    expect(stock.calls.filter(call => call.method === 'display.lease.release')).toHaveLength(0);
    const codes = runtime.core.logs(100).map(line => JSON.parse(line).code);
    expect(codes).toContain('desktop_mailbox_renewal_started');
    expect(codes).toContain('desktop_mailbox_renewal_ok');
    expect(codes).toContain('desktop_live_renewal_ok');
    let refusedClosed = false;
    await expect(desktop.renewMailbox({ send: async () => {}, receive: async () => ({ type: 'error' }), close: async () => { refusedClosed = true; throw Error('private_cleanup_detail'); } })).rejects.toThrow('desktop_live_unavailable');
    expect(refusedClosed).toBe(true);
    expect(runtime.core.logs(100).some(line => JSON.parse(line).code === 'desktop_live_close_failed')).toBe(true);
    expect(runtime.core.logs(100).join()).not.toContain('private_cleanup_detail');
    expect(stock.lease.holder).toBe('human');
    expect(runtime.core.logs(100).some(line => JSON.parse(line).code === 'desktop_live_renewal_failed')).toBe(true);
    expect(runtime.core.logs(100).some(line => JSON.parse(line).code === 'desktop_error_type_native')).toBe(true);
    await expect(desktop.renewMailbox({ send: async () => {}, receive: async () => { throw Error('stock_timeout_unknown'); }, close: async () => { throw Error('stock_timeout_unknown'); } })).rejects.toThrow('stock_timeout_unknown');
    expect(runtime.core.logs(100).some(line => JSON.parse(line).code === 'desktop_live_renewal_unknown')).toBe(true);
    expect(runtime.core.logs(100).some(line => JSON.parse(line).code === 'desktop_live_close_unknown')).toBe(true);
    expect(stock.lease.holder).toBe('human');
    await desktop.renewMailbox(await runtime.mailbox.connect(binding, entry.self));
    // Failure of the ordinary mailbox renewal also leaves recovery intact.
    const connect = runtime.mailbox.connect.bind(runtime.mailbox);
    try {
      runtime.mailbox.connect = async () => { throw Error('private_transport_detail'); };
      entry.reconnectAt = 0;
      scheduled.schedule(() => scheduled.pump()); await scheduled.chain;
      expect(runtime.core.logs(100).some(line => JSON.parse(line).code === 'desktop_mailbox_renewal_failed')).toBe(true);
      expect(runtime.core.logs(100).join()).not.toContain('private_transport_detail');
      expect(stock.lease.holder).toBe('human');
    } finally { runtime.mailbox.connect = connect; }
    scheduled.schedule(() => scheduled.pump()); await scheduled.chain;
    // A stale authority decision cannot use the retained recovery handle.
    const currentList = runtime.store.list(binding);
    runtime.store.put(binding, 'list', 'current', { ...currentList, body: { ...currentList.body, devices: [] } });
    await phone.client.send({ type: 'live_send', recipient: entry.self.device.id, packet: phone.packet('release', { stream: control.body.stream_id }) }); await phone.client.receive();
    await Bun.sleep(60);
    expect(stock.lease.holder).toBe('human');
    expect(stock.calls.filter(call => call.method === 'display.lease.release')).toHaveLength(0);
    expect(runtime.core.logs(100).some(line => JSON.parse(line).code === 'desktop_reason_wrong_phone')).toBe(true);
    runtime.store.put(binding, 'list', 'current', currentList);
    // The denied packet spent no sequence. A new signed channel keeps recovery.
    await phone.client.close();
    phone = await livePhone(runtime.mailbox, binding, self, entry.self, runtime.store.list(binding));
    await phone.call('help', { generation: 2 });
    expect((await phone.call('release', { stream: control.body.stream_id })).ok).toBe(true);
    expect(stock.lease.holder).toBe('agent');
    expect(stock.connections).toBe(connection);
  } finally { await phone?.client.close(); app?.close(); await running.stop(); stock.close(); rmSync(root, { recursive: true, force: true }); }
}, 15000);
