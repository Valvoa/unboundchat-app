// SPDX-License-Identifier: MIT
import { expect, test } from 'bun:test';
import { Database } from 'bun:sqlite';
import { E2EStore } from '../../src/e2e/store';
import { E2EAppTransport } from '../../src/e2e/transport';
import { createIdentity } from '../../src/e2e/pairing';
import { hex, publicKey, random } from '../../src/e2e/crypto';
import { signList, type Envelope } from '../../src/e2e/wire';
import type { MailboxClient } from '../../src/e2e/mailbox';

function fixture() {
  const db = new Database(':memory:'), store = new E2EStore(db, random(32));
  const self = createIdentity(), phone = createIdentity(true), owner = random(32), binding = 'gw-expiry';
  const list = signList({ v: 1, binding, epoch: 1, previous: '00'.repeat(32), owner_key: hex(publicKey('Ed25519', owner)), connector: self.device, devices: [phone.device] }, 'owner', owner);
  store.install(list, list.body.owner_key);
  const wire = store.enqueue(binding, self, { kind: 'fixture' });
  const logs: string[] = [], attempts: Envelope[] = [], frames: any[] = [];
  let code: string | undefined = 'temporarily_unavailable', now = 0;
  const mailbox: MailboxClient = {
    publishReceipts: true,
    async send(frame) {
      if (frame.type !== 'publish') throw Error('unexpected_operation');
      const envelope = frame.envelope as Envelope;
      attempts.push(envelope);
      frames.push(code ? { type: 'error', code } : { type: 'stored', id: envelope.header.id, hash: store.fingerprint(envelope), expires: 9999999999999 });
    },
    async receive() { return frames.shift(); },
    async close() { frames.length = 0; },
  };
  const make = () => new E2EAppTransport(store, binding, self, mailbox, code => logs.push(code), { clock: { id: 'fixture', now: () => now }, maintenanceAllowed: () => false });
  return { store, binding, self, wire, logs, attempts, make, code(value?: string) { code = value; }, advance() { now += 300001; }, close() { store.destroy(); db.close(); } };
}

test('expired receipt conflict is terminal across the retry loop and restart', async () => {
  const f = fixture();
  try {
    let transport = f.make();
    await transport.flush(); // Unknown original delivery: retry the exact seal.
    expect(f.attempts).toHaveLength(1);
    f.advance(); f.code('idempotency_conflict');
    await expect(transport.flush()).rejects.toMatchObject({ code: 'idempotency_conflict' });
    expect(f.logs).toContain('mailbox_publish_idempotency_conflict');
    expect(f.store.get(f.binding, 'publish_retry_at')).toBeNull();
    f.advance(); await transport.flush();
    transport = f.make(); await transport.flush();
    expect(f.attempts).toHaveLength(2);
    expect(f.attempts[0]).toEqual(f.attempts[1]);
  } finally { f.close(); }
});

test('transient refusal retains bounded backoff and retries the exact seal', async () => {
  const f = fixture();
  try {
    const transport = f.make();
    await transport.flush(); await transport.flush();
    expect(f.attempts).toHaveLength(1);
    expect(f.logs).toContain('mailbox_publish_backoff');
    f.advance(); f.code(); await transport.flush();
    expect(f.attempts).toHaveLength(2);
    expect(f.attempts[1]).toEqual(f.wire);
    expect(f.logs).not.toContain('mailbox_publish_idempotency_conflict');
  } finally { f.close(); }
});


test('an uncorrelated window conflict isolates seals before retiring any', async () => {
  const f = fixture();
  try {
    const second = f.store.enqueue(f.binding, f.self, { kind: 'second_fixture' });
    f.code('idempotency_conflict');
    await expect(f.make().flushBootstrapSnapshot()).rejects.toMatchObject({ code: 'idempotency_conflict' });
    expect(f.logs).toContain('mailbox_publish_conflict_unattributed');
    expect(f.store.get(f.binding, 'mailbox_publish_failure', f.wire.header.id)).toBeNull();
    expect(f.store.get(f.binding, 'mailbox_publish_failure', second.header.id)).toBeNull();
    await expect(f.make().flush()).rejects.toMatchObject({ code: 'idempotency_conflict' });
    expect(f.store.get(f.binding, 'mailbox_publish_failure', f.wire.header.id)).toMatchObject({ code: 'idempotency_conflict' });
    expect(f.store.get(f.binding, 'mailbox_publish_failure', second.header.id)).toBeNull();
    await expect(f.make().flush()).rejects.toMatchObject({ code: 'idempotency_conflict' });
    await f.make().flush();
    expect(f.attempts).toHaveLength(4);
  } finally { f.close(); }
});
