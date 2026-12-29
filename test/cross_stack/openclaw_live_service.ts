// SPDX-License-Identifier: MIT
import { readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { createConnectorCore } from '../../connector/src/core';
import { RemoteEndpoint } from '../../connector/test/cross-stack/remote';
import { bootstrap, launch, until } from '../../connector/test/openclaw-live/harness';

const [root, url, port, controlPort] = process.argv.slice(2);
if (!root || !url || !port || !controlPort) throw Error('harness_inputs_missing');
const h = await launch('e2ewire', 10);
process.env.UNBOUND_OPENCLAW_TOKEN = bootstrap;
let running: Awaited<ReturnType<ReturnType<typeof createConnectorCore>['startConnector']>> | undefined;
let server: ReturnType<typeof Bun.serve> | undefined;
let closing = false;
async function close() {
  if (closing) return;
  closing = true;
  console.log(`E2EWIRE OpenRouter calls: ${h.calls()}`);
  // Drop the owned container first so pending gateway RPCs wake before joining.
  try { await h.close(); }
  finally { await server?.stop(true); await running?.stop(); }
}
process.on('SIGTERM', () => { void close().then(() => process.exit(0), () => { console.log('E2EWIRE cleanup: code=live_cleanup_failed'); process.exit(1); }); });
try {
  let endpoint!: RemoteEndpoint;
  const core = createConnectorCore({ transport: store => endpoint = new RemoteEndpoint(store, store.bindings()[0]!.id, root, url, readFileSync(join(root, 'tls.crt'), 'utf8'), JSON.parse(readFileSync(join(root, 'witness.json'), 'utf8'))) });
  const config = { dataDir: join(root, 'connector'), listen: { host: '127.0.0.1', port: Number(port) } };
  const binding = await core.createOpenClawBinding!(config, 'e2ewire', h.url);
  running = await core.startConnector(config);
  await until(async () => {
    const devices = JSON.parse(await h.exec(['openclaw', 'devices', 'list', '--json']));
    if (!devices.pending.length) return false;
    if (devices.pending.length !== 1) throw Error('isolated_owner_approval_ambiguous');
    await h.exec(['openclaw', 'devices', 'approve', devices.pending[0].requestId, '--json']);
    return true;
  });
  await until(() => running!.status().bindings[0]?.openclawState === 'connected');
  server = Bun.serve({ hostname: '127.0.0.1', port: Number(controlPort), async fetch(request) {
    try {
      switch (new URL(request.url).pathname) {
        case '/health': return Response.json({ instance: process.env.CROSS_STACK_INSTANCE });
        case '/list': return Response.json(endpoint.store.list(binding.id));
        case '/qr': return Response.json(await endpoint.offer());
        case '/confirm': { const body = await request.json() as any; await endpoint.confirm(body.id, body.sas); return Response.json({ confirmed: true }); }
        case '/state': return Response.json({ actions: endpoint.store.entries<any>(binding.id, 'ledger_action').map(r => ({ id: r.value.identity.id, state: r.value.state })), calls: h.calls() });
        case '/root': return Response.json({ channelId: endpoint.core.binding(binding.id).root_id });
        case '/active': {
          const action = new URL(request.url).searchParams.get('action') ?? '';
          const runId = h.runs.get(action), outcome = runId ? h.runStates.get(runId) : undefined;
          // chat.send accepts queued work too; Stop must be checked against an
          // agent that has actually entered execution, not just its send ACK.
          return Response.json({ active: !!runId && h.executing.has(runId) && (outcome === 'started' || outcome === 'delta'), outcome: outcome ?? 'unknown', confirmedAbort: runId ? h.aborted.has(runId) : false });
        }
        case '/effect': return Response.json({ once: (await h.exec(['sh', '-c', 'test ! -f /home/node/workspace/once.txt || cat /home/node/workspace/once.txt'])) === 'once\n' });
        case '/diagnostics': return Response.json({ phase: endpoint.phase, code: endpoint.lastCode, models: h.modelOutcomes, rpc: h.errors, flow: h.flow, logs: endpoint.core.logs(20).map(line => JSON.parse(line).code) });
        default: return new Response(null, { status: 404 });
      }
    } catch (error) { console.log(`E2EWIRE control: code=live_control_unknown errorType=${error instanceof Error ? 'Error' : 'unknown'}`); return Response.json({ code: 'live_control_unknown' }, { status: 503 }); }
  } });
  writeFileSync(join(root, 'openclaw-ready'), 'ready', { mode: 0o600 });
} catch (error) {
  console.log(`E2EWIRE startup: code=live_startup_failed errorType=${error instanceof Error ? 'Error' : 'unknown'}`);
  await close(); process.exitCode = 1;
}
