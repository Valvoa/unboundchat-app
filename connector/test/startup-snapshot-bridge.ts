// SPDX-License-Identifier: MIT
// Local cross-stack fixture: only public keys and sealed packets leave stdout.
import { DeliveryStore } from '../src/core/store';
import { Application } from '../src/core/application';
import { MediaService } from '../src/core/media';
import { E2EStore } from '../src/e2e/store';
import { E2EAppTransport } from '../src/e2e/transport';
import { queueAppSnapshot } from '../src/e2e/state-snapshot';
import { unhex, hex, random } from '../src/e2e/crypto';
const { fixture, directory } = JSON.parse(await Bun.stdin.text());
const core = new DeliveryStore(directory);
const store = new E2EStore(core.db, new Uint8Array(32).fill(42));
try {
  const binding = fixture.list.body.binding;
  core.createBinding('default', binding);
  store.install(fixture.list, fixture.list.body.owner_key);
  const self = { device: fixture.list.body.connector, signing: unhex(fixture.keys.connector_sign_seed), encryption: unhex(fixture.keys.connector_enc_seed) };
  const mailbox = { send: async () => {}, receive: async () => null, close: async () => {} };
  const transport = new E2EAppTransport(store, binding, self, mailbox, () => {});
  const app = new Application(core, { attach() {}, publish() {}, transient() {}, async close() {} }, new MediaService(core), () => {});
  transport.attach(app);
  store.enqueue(binding, self, { kind: 'app_v3', operation: 'membership_result', request_id: hex(random(16)), scope: null, body: { list: fixture.list }, preview: null });
  transport.reconcileScopes();
  queueAppSnapshot(store, binding, self, transport, app);
  process.stdout.write(JSON.stringify(store.outgoing(binding, self.device.id, 0)));
} finally { store.destroy(); core.close(); }
