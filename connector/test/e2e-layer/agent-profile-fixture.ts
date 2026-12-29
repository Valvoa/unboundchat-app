// SPDX-License-Identifier: MIT
import { Database } from 'bun:sqlite';
import { mkdtempSync, rmSync } from 'node:fs';
import { join } from 'node:path';
import { DeliveryStore } from '../../src/core/store';
import { Application } from '../../src/core/application';
import { MediaService } from '../../src/core/media';
import { OpenClawBindings } from '../../src/core/engines';
import { E2EStore } from '../../src/e2e/store';
import { E2EAppTransport } from '../../src/e2e/transport';
import { createIdentity, saveIdentity } from '../../src/e2e/pairing';
import { C, hex, publicKey, random } from '../../src/e2e/crypto';
import { buildEnvelope, newHeader, openEnvelope, signList } from '../../src/e2e/wire';
import { bindingAgentProfile } from '../../src/e2e/agent-profile';
import { FakeGateway } from '../openclaw/fake-gateway';

export async function profileFixture(openclaw = false, olderPeer = false) {
  const dir = mkdtempSync(join(import.meta.dir, '.profile-'));
  const core = new DeliveryStore(dir), gateway = openclaw ? new FakeGateway() : undefined;
  if (gateway) gateway.paired = false;
  const binding = core.createBinding(gateway ? 'local-openclaw-alias' : 'Hermes profile canary').binding.id;
  if (gateway) core.db.query('INSERT INTO binding_engines(binding_id,gateway_url) VALUES(?,?)').run(binding, gateway.url);
  const store = new E2EStore(core.db, random(32)), self = createIdentity(), phone = createIdentity(true), older = createIdentity();
  const owner = random(32), list = signList({ v: 1, binding, epoch: 1, previous: '00'.repeat(32), owner_key: hex(publicKey('Ed25519', owner)), connector: self.device, devices: [phone.device, ...(olderPeer ? [older.device] : [])].sort((a, b) => a.id.localeCompare(b.id)) }, 'owner', owner);
  saveIdentity(store, binding, self); store.install(list, list.body.owner_key);
  const codes: string[] = [];
  const transport = new E2EAppTransport(store, binding, self, { send: async () => {}, receive: async () => null, close: async () => {} }, code => codes.push(code));
  const media = new MediaService(core), app = new Application(core, transport, media, () => {});
  const engines = new OpenClawBindings(core, media, transport); app.engines = engines;
  transport.attach(app); const scope = transport.enrollScope(phone.device.id);
  if (olderPeer) transport.enrollScope(older.device.id);
  let hermesConnected = true, helper = true;
  transport.services.agentProfile = () => bindingAgentProfile(core, binding, engines, hermesConnected, helper);
  if (gateway) engines.sync();
  const opened = () => store.outgoing(binding, self.device.id).map(e => openEnvelope(e, phone.device.id, phone.encryption, list));
  let sequence = 0;
  const send = async (operation: string, body: unknown, messageScope: unknown = operation === 'agent_profile_v1' ? null : scope) => {
    const id = hex(random(16)), payload = { kind: 'app_v3', operation, request_id: id, scope: messageScope, body, preview: null };
    await transport.receive(buildEnvelope(newHeader(list, phone.device.id, ++sequence, payload), payload, list, phone.signing));
    return opened().find(p => p.request_id === id)!;
  };
  return { dir, core, owner, store, transport, binding, phone, older, self, list, scope, engines, gateway, codes, send, opened,
    setHermesConnected(value: boolean) { hermesConnected = value; },
    setHelper(value: boolean) { helper = value; },
    async close() { await engines.close(); await transport.close(); await gateway?.close(); store.destroy(); core.close(); rmSync(dir, { recursive: true, force: true }); },
  };
}
export async function until(check: () => boolean) {
  const start = performance.now();
  while (!check()) { if (performance.now() - start > 5000) throw Error('fixture_timeout'); await Bun.sleep(5); }
}
