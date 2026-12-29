// SPDX-License-Identifier: MIT
import { expect, test } from 'bun:test';
import { mkdtempSync, rmSync } from 'node:fs';
import { join } from 'node:path';
import { Application } from '../../src/core/application';
import { MediaService } from '../../src/core/media';
import { DeliveryStore } from '../../src/core/store';
import { C, hex, publicKey, random } from '../../src/e2e/crypto';
import { createIdentity } from '../../src/e2e/pairing';
import { E2EStore } from '../../src/e2e/store';
import { E2EAppTransport } from '../../src/e2e/transport';
import { buildEnvelope, newHeader, openEnvelope, signList, type Envelope, type Identity } from '../../src/e2e/wire';

// Frozen 0.3.4 bytes/order; deliberately independent of production constants.
const legacyCapabilities = '["typed_text_actions","typed_text_events","history_gaps","conversation_threads","reply_references","private_media","interactive_prompts","live_stop"]';
const accept = { maxVersion: 3, accept: ['device_profiles_v1'] };

test('a non-negotiating peer receives only 0.3.4 vocabulary, including durable replay', async () => {
  const dir = mkdtempSync(join(import.meta.dir, '.compat-'));
  const key = random(32), owner = random(32);
  const self = createIdentity(), modern = createIdentity(true), legacy = createIdentity();
  let core = new DeliveryStore(dir);
  const binding = core.createBinding('Compatibility fixture').binding.id;
  const list = signList({ v: 1, binding, epoch: 1, previous: '00'.repeat(32), owner_key: hex(publicKey('Ed25519', owner)), connector: self.device, devices: [modern.device, legacy.device].sort((a, b) => a.id.localeCompare(b.id)) }, 'owner', owner);
  let store = new E2EStore(core.db, key);
  store.install(list, list.body.owner_key);
  const codes: string[] = [], published: Envelope[] = [];
  function connect() {
    const transport = new E2EAppTransport(store, binding, self, {
      send: async frame => { if (frame.type === 'publish') published.push(frame.envelope as Envelope); },
      receive: async () => null, close: async () => {},
    }, code => codes.push(code));
    transport.attach(new Application(core, transport, new MediaService(core), () => {}));
    transport.reconcileScopes();
    return transport;
  }
  let transport = connect();
  const sequences = new Map<string, number>();
  async function send(sender: Identity, operation: string, body: unknown) {
    const seq = (sequences.get(sender.device.id) ?? 0) + 1;
    sequences.set(sender.device.id, seq);
    const payload = { kind: 'app_v3', operation, request_id: hex(random(16)), scope: transport.enrollScope(sender.device.id), body, preview: null };
    const envelope = buildEnvelope(newHeader(list, sender.device.id, seq, payload), payload, list, sender.signing);
    await transport.receive(envelope);
    const reply = store.outgoing(binding, self.device.id).map(e => openEnvelope(e, sender.device.id, sender.encryption, list)).find(p => p.request_id === payload.request_id);
    return { envelope, reply };
  }
  function assertLegacy(wires: Envelope[]) {
    const payloads = wires.map(e => openEnvelope(e, legacy.device.id, legacy.encryption, list));
    expect(payloads.filter(p => p.operation?.startsWith('device_profile'))).toEqual([]);
    const replies = payloads.filter(p => p.operation === 'protocol_result');
    expect(replies.length).toBeGreaterThan(0);
    for (const p of replies) expect(C(p.body.capabilities)).toEqual(new TextEncoder().encode(legacyCapabilities));
  }
  try {
    await send(legacy, 'protocol', { maxVersion: 3, accept: [] });
    const negotiated = await send(modern, 'protocol', accept);
    expect(negotiated.reply.body.capabilities).not.toContain('device_profiles_v1');
    for (const sender of [legacy, modern]) {
      for (const [op, body] of [['device_profile_set', { name: 'Private label', platform: 'linux' }], ['device_profiles', {}]] as const) {
        expect((await send(sender, op, body)).reply.operation).toBe('error');
      }
    }
    expect(codes).toContain('device_profiles_peers_upgrade_required');
    await transport.flush();
    assertLegacy(published);
    published.length = 0;

    // A new mailbox connection replays unacknowledged seals verbatim.
    await transport.close(); transport = connect();
    await transport.receive(negotiated.envelope);
    await send(legacy, 'protocol', { maxVersion: 3, accept: [] });
    await transport.flush();
    assertLegacy(published);
    const retained = store.outgoing(binding, self.device.id);
    published.length = 0;

    // Reopen the actual encrypted SQLite records, including opt-in and inbox.
    await transport.close(); store.destroy(); core.close();
    core = new DeliveryStore(dir); store = new E2EStore(core.db, key); transport = connect();
    expect(store.get(binding, 'device_profiles_capable', modern.device.id)).toBe(true);
    expect(store.get(binding, 'device_profiles_capable', legacy.device.id)).toBe(false);
    await transport.receive(negotiated.envelope);
    await transport.drain(); await transport.flush();
    expect(published.slice(0, retained.length)).toEqual(retained);
    assertLegacy(published);
    expect((await send(modern, 'device_profile_set', { name: 'Private label', platform: 'linux' })).reply.operation).toBe('error');
    assertLegacy(store.outgoing(binding, self.device.id));
  } finally {
    await transport.close(); store.destroy(); core.close(); key.fill(0);
    rmSync(dir, { recursive: true, force: true });
  }
});
