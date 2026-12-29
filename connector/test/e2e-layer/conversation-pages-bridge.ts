// SPDX-License-Identifier: MIT
import { writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { createInterface } from 'node:readline';
import { Application } from '../../src/core/application';
import type { AppTransport } from '../../src/core/app-transport';
import { OpenClawBindings } from '../../src/core/engines';
import { HermesActions } from '../../src/core/hermes-actions';
import { MediaService } from '../../src/core/media';
import { DeliveryStore } from '../../src/core/store';
import { hex, publicKey, random } from '../../src/e2e/crypto';
import { createIdentity } from '../../src/e2e/pairing';
import { queueAppSnapshot } from '../../src/e2e/state-snapshot';
import { E2EStore } from '../../src/e2e/store';
import { E2EAppTransport } from '../../src/e2e/transport';
import { openEnvelope, signList } from '../../src/e2e/wire';
import { FakeGateway } from '../openclaw/fake-gateway';

let emptySchema: Uint8Array | undefined;

/** Prepare schema outside a paging assertion's budget. Each fixture still opens
 * its own FULL-synchronous database and commits real identities and seals. */
export function prepareConversationPagesSchema(directory: string) {
  const core = new DeliveryStore(directory);
  const store = new E2EStore(core.db, random(32));
  try { emptySchema = core.db.serialize(); }
  finally { store.destroy(); core.close(); }
}

/** Real connector paging/encryption with stock Hermes actions or a loopback
 * OpenClaw gateway. Counts include the advertised legacy root. */
export async function conversationPages(directory: string, engine: 'hermes' | 'openclaw', count: number) {
  if (emptySchema) writeFileSync(join(directory, 'delivery.sqlite'), emptySchema, { mode: 0o600, flag: 'wx' });
  const core = new DeliveryStore(directory);
  const gateway = engine === 'openclaw' ? new FakeGateway() : undefined;
  const binding = 'gw-0123456789abcdef0123456789abcdef';
  if (gateway) {
    gateway.sessions.splice(0, gateway.sessions.length, ...Array.from({ length: count - 1 }, (_, i) => ({
      key: `agent:main:fixture-${i}`, agentId: 'main', sessionId: `generation-${i}`, label: `Session ${i}`,
    })));
    core.createOpenClawBinding('fixture', gateway.url, binding);
  } else core.createBinding('fixture', binding);
  const store = new E2EStore(core.db, random(32)), self = createIdentity(), phone = createIdentity(true), owner = random(32);
  const list = signList({ v: 1, binding, epoch: 1, previous: '00'.repeat(32), owner_key: hex(publicKey('Ed25519', owner)), connector: self.device, devices: [phone.device] }, 'owner', owner);
  store.install(list, list.body.owner_key);
  const diagnostics: string[] = [];
  const transport = new E2EAppTransport(store, binding, self, { send: async () => {}, receive: async () => null, close: async () => {} }, code => {
    diagnostics.push(code); core.log(code);
  });
  const local: AppTransport = { attach() {}, publish: d => transport.publish(d), transient() {}, async close() {} };
  const media = new MediaService(core), app = new Application(core, local, media, () => {});
  const engines = new OpenClawBindings(core, media, local);
  app.engines = engines; transport.attach(app);
  const scope = transport.enrollScope(phone.device.id);
  const close = async () => { await engines.close(); await transport.close(); await gateway?.close(); store.destroy(); core.close(); };
  try {
    if (gateway) {
      engines.sync();
      // Join the actual startup/import task, not a five-second disk budget.
      // This test-only view leaves the production binding API unchanged.
      const fixtureEngines = engines as unknown as {
        entries: Map<string, { task: Promise<void>; adapter: { store: { save(): void } } }>;
        import(entry: unknown): void;
      };
      const entry = fixtureEngines.entries.get(binding)!;
      // As with Hermes seed actions below, fixture startup commits once. The
      // property under test is paging/encryption, not per-session crash recovery.
      // Keep real sessions.list RPCs, import handlers and durable final state.
      const seedLogs: [string, number | undefined][] = [];
      const log = core.log;
      core.log = (code, count) => { seedLogs.push([code, count]); };
      const persist = entry.adapter.store.save;
      const importEntry = fixtureEngines.import;
      entry.adapter.store.save = () => {};
      fixtureEngines.import = value => core.transaction(() => importEntry.call(engines, value));
      try { await entry.task; }
      finally { entry.adapter.store.save = persist; fixtureEngines.import = importEntry; core.log = log; }
      core.transaction(() => { for (const [code, count] of seedLogs) core.log(code, count); });
      entry.adapter.store.save();
      if (engines.state(binding) !== 'connected' || core.conversations(binding).length !== count)
        throw Error('fixture_import_incomplete');
    } else {
      const root = core.conversations(binding)[0]!;
      const stock = new HermesActions(core, media, local);
      // Paging needs the resulting threads, not a separate disk flush for
      // every seed action. Keep the real handlers and FULL durability while
      // committing fixture setup once instead of hundreds of times.
      core.transaction(() => {
        for (let i = 1; i < count; i++) stock.handle(binding, crypto.randomUUID(), {
          op: 'thread_create', chat_id: root.channelId, thread_name: `Session ${i}`, metadata: {},
        });
      });
    }
    return {
      core, store, self, phone, transport, app, scope, binding, diagnostics, gateway,
      pages: () => store.outgoing(binding, self.device.id)
        .map(e => openEnvelope(e, phone.device.id, phone.encryption, list))
        .filter(p => p.operation === 'conversations_result').map(p => p.body),
      snapshot: () => queueAppSnapshot(store, binding, self, transport, app),
      close,
    };
  } catch (error) { await close(); throw error; }
}

if (import.meta.main) {
  for await (const line of createInterface({ input: process.stdin })) {
    const input = JSON.parse(line);
    const fixture = await conversationPages(input.directory, input.engine, input.count);
    try {
      fixture.snapshot();
      process.stdout.write(JSON.stringify({ pages: fixture.pages(), scope: fixture.scope, binding: fixture.binding }) + '\n');
    } finally { await fixture.close(); }
  }
}
