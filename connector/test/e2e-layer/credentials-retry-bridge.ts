// SPDX-License-Identifier: MIT
// Local Dart-to-Bun proof. Only fixture keys, ciphertext and counts cross stdio.
import { createInterface } from 'node:readline';
import { DeliveryStore } from '../../src/core/store';
import { E2EStore } from '../../src/e2e/store';
import { E2EAppTransport, type SecureAppPort } from '../../src/e2e/transport';
import { AgentCredentials } from '../../src/e2e/agent-credentials';
import type { CredentialsProcess } from '../../src/core/hermes-credentials-process';
import { unhex } from '../../src/e2e/crypto';

let core: DeliveryStore | undefined, store: E2EStore | undefined;
let transport: E2EAppTransport | undefined, service: AgentCredentials | undefined;
let writes = 0, restarts = 0, through = 0;
try {
  for await (const line of createInterface({ input: process.stdin })) {
    const input = JSON.parse(line);
    if (input.fixture) {
      const { fixture, directory, scope } = input, binding = fixture.list.body.binding;
      core = new DeliveryStore(directory); core.createBinding('default', binding);
      store = new E2EStore(core.db, new Uint8Array(32).fill(42));
      store.install(fixture.list, fixture.list.body.owner_key);
      // The shared crypto vector has three pinned devices. This fixture models
      // their completed protocol negotiation, as the runtime does before keys.
      for (const device of fixture.list.body.devices) store.put(binding, 'credentials_capable', device.id, true);
      const self = { device: fixture.list.body.connector, signing: unhex(fixture.keys.connector_sign_seed), encryption: unhex(fixture.keys.connector_enc_seed) };
      const runner: CredentialsProcess = {
        providers: async () => [{ provider: 'openrouter', auth_types: ['api_key'], remote_oauth: false, oauth_unavailable_code: null }],
        status: async () => ({ command: 'status', providers: [], default_provider: null, default_model: null }),
        verify: async () => ({ command: 'verify', state: 'verified', provider: 'openrouter', model: 'representative/model' }),
    setKey: async () => { writes++; }, setDefault: async () => {}, remove: async () => {},
        prepareRestart: async () => {}, restart: async () => { restarts++; },
        oauth: () => { throw Error('credentials_unsupported_provider'); },
      };
      service = new AgentCredentials(core, store, binding, runner);
      transport = new E2EAppTransport(store, binding, self,
        { send: async () => {}, receive: async () => null, close: async () => {} },
        code => core!.log(code), { credentials: service });
      transport.attach({ authorize: () => {} } as unknown as SecureAppPort);
      store.put(binding, 'scope', fixture.list.body.devices[0].id, { endpoint: fixture.list.body.devices[0].id, scope, accept: '' });
      process.stdout.write('{"ready":true}\n');
    } else {
      await transport!.receive(input.envelope);
      const envelopes = store!.outgoing(transport!.binding, transport!.self.device.id, through);
      through = envelopes.at(-1)?.header.seq ?? through;
      process.stdout.write(JSON.stringify({ envelopes, writes, restarts }) + '\n');
    }
  }
} finally {
  await service?.close(); await transport?.close(); store?.destroy(); core?.close();
}
