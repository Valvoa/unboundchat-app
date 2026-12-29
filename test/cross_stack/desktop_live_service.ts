// SPDX-License-Identifier: MIT
import { desktopHelpRequests } from "../../connector/src/desktop/help-store";
import { readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { createConnectorCore } from '../../connector/src/core';
import { RemoteEndpoint } from '../../connector/test/cross-stack/remote';
import { WssMailboxClient } from '../../connector/src/e2e/mailbox';
import { DesktopLiveEndpoint } from '../../connector/src/desktop/live-endpoint';
import { connectStockDisplay } from '../../connector/src/desktop/stock';
import { PhoneBroker } from '../../connector/src/mcp/broker';
import { PhoneStore } from '../../connector/src/mcp/store';

const [root, url, port, controlPort] = process.argv.slice(2) as [string, string, string, string];
let endpoint!: RemoteEndpoint, desktop: DesktopLiveEndpoint | undefined, broker: PhoneBroker | undefined;
const core = createConnectorCore({ transport: store => endpoint = new RemoteEndpoint(store, store.bindings()[0]!.id, root, url, readFileSync(join(root, 'tls.crt'), 'utf8'), JSON.parse(readFileSync(join(root, 'witness.json'), 'utf8'))) });
const config = { dataDir: join(root, 'connector'), listen: { host: '127.0.0.1', port: Number(port) } };
const binding = (await core.createBinding(config, 'fixture')).binding;
const running = await core.startConnector(config);
const stock = JSON.parse(readFileSync(join(root, 'desktop-stock.json'), 'utf8'));
const server = Bun.serve({ hostname: '127.0.0.1', port: Number(controlPort), async fetch(request) {
  try {
    switch (new URL(request.url).pathname) {
      case '/health': return Response.json({ instance: process.env.CROSS_STACK_INSTANCE });
      case '/qr': return Response.json(await endpoint.offer());
      case '/confirm': { const b = await request.json() as any; await endpoint.confirm(b.id, b.sas); return Response.json({ confirmed: true }); }
      case '/list': return Response.json(endpoint.store.list(binding.id));
      case '/desktop': {
        if (!desktop) {
          const list = endpoint.store.list(binding.id), phone = list.body.devices[0]!;
          const phoneStore = new PhoneStore(endpoint.core, binding.id);
          phoneStore.setEnabled('desktop_request_help', true);
          broker = new PhoneBroker(phoneStore, undefined, 10, Date.now);
          await broker.call('desktop_request_help', { phone_id: phone.id, operation_id: 'fixture-help', conversation_id: null, desktop_id: 'fixture-desktop', reason: 'login', expires_at_ms: Date.now() + 300000 });
          const client = await WssMailboxClient.connect(url, binding.id, endpoint.self, undefined, readFileSync(join(root, 'tls.crt'), 'utf8'));
          desktop = new DesktopLiveEndpoint({ binding: binding.id, self: endpoint.self, store: endpoint.store, mailbox: client,
            help: phone => desktopHelpRequests(endpoint.core, binding.id, phone), current: () => { if (endpoint.store.list(binding.id).body.epoch !== list.body.epoch) throw Error('stale_epoch'); },
            stock: () => connectStockDisplay(stock.origin, 'fixture', 'fixture-loopback-token'), log: (code, count) => endpoint.core.log(code, count) });
          await desktop.start();
        }
        return Response.json({ ready: true });
      }
      case '/renew-desktop': {
        if (!desktop) throw Error('desktop_not_ready');
        const client = await WssMailboxClient.connect(url, binding.id, endpoint.self, undefined, readFileSync(join(root, 'tls.crt'), 'utf8'));
        await desktop.renewMailbox(client);
        return Response.json({ renewed: true });
      }
      case '/stock': return Response.json(await (await fetch(stock.origin + '/state')).json());
      case '/next-help': {
        if (!broker) throw Error('desktop_not_ready');
        const phone = endpoint.store.list(binding.id).body.devices[0]!;
        await broker.call('desktop_request_help', { phone_id: phone.id, operation_id: 'fixture-next-help', conversation_id: null, desktop_id: 'fixture-desktop', reason: 'login', expires_at_ms: Date.now() + 300000 });
        return Response.json({ ready: true });
      }
      case '/diagnostics': return Response.json({ codes: endpoint.core.logs(30).map(line => JSON.parse(line).code) });
      default: return new Response(null, { status: 404 });
    }
  } catch (error) { console.log(JSON.stringify({ code: 'desktop_harness_failed', errorType: 'Error' })); return Response.json({ code: 'desktop_harness_failed' }, { status: 503 }); }
} });
writeFileSync(join(root, 'desktop-ready'), 'ready', { mode: 0o600 });
let closing = false;
process.on('SIGTERM', () => { if (closing) return; closing = true; void (async () => { await desktop?.close(); broker?.stop(); await server.stop(true); await running.stop(); })().then(() => process.exit(0), () => { console.log('DESKTOP cleanup_failed'); process.exit(1); }); });
