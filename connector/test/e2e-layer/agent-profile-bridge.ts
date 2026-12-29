// SPDX-License-Identifier: MIT
import { createInterface } from 'node:readline';
import { DeliveryStore } from '../../src/core/store';
import { E2EStore } from '../../src/e2e/store';
import { E2EAppTransport, type SecureAppPort } from '../../src/e2e/transport';
import { bindingAgentProfile } from '../../src/e2e/agent-profile';
import { unhex } from '../../src/e2e/crypto';

let core: DeliveryStore | undefined, store: E2EStore | undefined, transport: E2EAppTransport | undefined;
try {
  for await (const line of createInterface({ input: process.stdin })) {
    const input = JSON.parse(line);
    if (input.fixture) {
      const { fixture, directory, scope } = input, binding = fixture.list.body.binding;
      core = new DeliveryStore(directory); core.createBinding('local-alias', binding);
      core.db.query('INSERT INTO binding_engines(binding_id,gateway_url) VALUES(?,?)').run(binding, 'ws://127.0.0.1:1');
      store = new E2EStore(core.db, new Uint8Array(32).fill(42));
      store.install(fixture.list, fixture.list.body.owner_key);
      for (const device of fixture.list.body.devices) store.put(binding, 'agent_profile_capable', device.id, true);
      const self = { device: fixture.list.body.connector, signing: unhex(fixture.keys.connector_sign_seed), encryption: unhex(fixture.keys.connector_enc_seed) };
      transport = new E2EAppTransport(store, binding, self,
        { send: async () => {}, receive: async () => null, close: async () => {} }, () => {},
        { agentProfile: () => bindingAgentProfile(core!, binding, undefined, false, false) });
      transport.attach({ authorize: () => {} } as unknown as SecureAppPort);
      const endpoint = fixture.list.body.devices[0].id;
      store.put(binding, 'scope', endpoint, { endpoint, scope, accept: '' });
      process.stdout.write('{"ready":true}\n');
    } else {
      await transport!.receive(input.envelope);
      process.stdout.write(JSON.stringify({ envelopes: store!.outgoing(transport!.binding, transport!.self.device.id) }) + '\n');
    }
  }
} finally { await transport?.close(); store?.destroy(); core?.close(); }
