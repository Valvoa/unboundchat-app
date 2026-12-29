// SPDX-License-Identifier: MIT
import { Database } from 'bun:sqlite';
import { DeliveryStore } from '../../src/core/store';
import { E2EStore } from '../../src/e2e/store';
import { E2EAppTransport } from '../../src/e2e/transport';
import { LocalMailbox } from '../../src/e2e/mailbox';
import { createIdentity, saveIdentity } from '../../src/e2e/pairing';
import { C, cat, hex, publicKey, random, sha, sign } from '../../src/e2e/crypto';
import { buildEnvelope, domain, newHeader, openEnvelope, signList } from '../../src/e2e/wire';
import { ActionLedger, type Checkpoint } from '../../src/e2e/ledger';
import type { ActionIdentity } from '../../src/e2e/ledger';

/** Real E2E envelopes, prompt CAS and witnessed dispatch on the core database. */
export async function approvalTransport(core: DeliveryStore) {
  const binding = core.bindings()[0]!.id, encrypted = new E2EStore(core.db, random(32));
  const self = createIdentity(), device = createIdentity(true), owner = random(32), witness = random(32);
  const list = signList({ v: 1, binding, epoch: 1, previous: '00'.repeat(32), owner_key: hex(publicKey('Ed25519', owner)), connector: self.device, devices: [device.device] }, 'owner', owner);
  encrypted.install(list, list.body.owner_key); saveIdentity(encrypted, binding, self); core.encryptReceipts(encrypted);
  const mailboxDb = new Database(':memory:'), mailbox = new LocalMailbox(mailboxDb);
  mailbox.provision({ binding, connector: self.device, expires: Date.now() + 600000 });
  const registration = await mailbox.connect(binding, self); await registration.send({ type: 'register', list }); await registration.close();
  let checkpoint: Checkpoint;
  const ledger = new ActionLedger(encrypted, binding, {
    async mirror(record, previous, hash) {
      const body = { v: 1 as const, binding, ledgerThrough: record.seq, ledgerHash: hash, list_hash: hex(sha(C(list))), epoch: 1 };
      return checkpoint = { body, signature: hex(sign(witness, cat(domain('ledger-checkpoint'), C(body)))) };
    },
    async latest() { return checkpoint; },
  }, hex(publicKey('Ed25519', witness)));
  const transport = new E2EAppTransport(encrypted, binding, self, await mailbox.connect(binding, self), code => core.log(code), {
    ledger, requireWitness: true, ownerId: core.binding(binding).owner_id,
  });
  Object.assign(transport, {
    async dispatchSecure(id: string, buffer: string, send: () => void) {
      const identity = encrypted.get<ActionIdentity>(id, 'dispatch', buffer)!;
      if (!await ledger.beginDispatch(identity)) { core.acknowledgeInbound(id, buffer); return false; }
      send(); return true;
    },
    async acknowledgeSecure(id: string, buffer: string) {
      const identity = encrypted.get<ActionIdentity>(id, 'dispatch', buffer)!;
      core.transaction(() => { ledger.transition(identity, 'acknowledged'); core.acknowledgeInbound(id, buffer); });
      await ledger.mirror();
    },
  });
  let sequence = 0;
  return { transport, encrypted, ledger, binding, self, device, list,
    scope() { return transport.enrollScope(device.device.id); },
    async send(operation: string, body: unknown) {
      const payload = { kind: 'app_v3', operation, request_id: hex(random(16)), scope: this.scope(), body, preview: null };
      await transport.receive(buildEnvelope(newHeader(list, device.device.id, ++sequence, payload), payload, list, device.signing));
      return encrypted.outgoing(binding, self.device.id).map(e => openEnvelope(e, device.device.id, device.encryption, list)).find(m => m.request_id === payload.request_id)!;
    },
    events() { return core.db.query<{ json: string }, []>('SELECT json FROM events ORDER BY sequence').all().map(r => JSON.parse(r.json)); },
    phoneEvents() { return encrypted.outgoing(binding, self.device.id).map(e => openEnvelope(e, device.device.id, device.encryption, list)).filter((m: any) => m.operation === 'event').map((m: any) => m.body); },
    codes() { return core.logs(1000).map(s => JSON.parse(s).code as string); },
    async close() { await transport.close(); encrypted.destroy(); mailboxDb.close(); },
  };
}
