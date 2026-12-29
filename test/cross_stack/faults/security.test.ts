// SPDX-License-Identifier: MIT
import { expect, test } from 'bun:test';
import { Database } from 'bun:sqlite';
import { readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { E2EStore } from '../../../connector/src/e2e/store';
import { createIdentity } from '../../../connector/src/e2e/pairing';
import { C, cat, hex, random, sign } from '../../../connector/src/e2e/crypto';
import { domain } from '../../../connector/src/e2e/wire';
import { LocalMailbox, WssMailboxClient, transportProof } from '../../../connector/src/e2e/mailbox';

const root = process.env.CROSS_STACK_FAULT_ROOT;
const origin = process.env.CROSS_STACK_FAULT_RELAY;
const fixture = (index: number) => {
  const db = new Database(':memory:');
  const store = new E2EStore(db, random(32));
  const connector = createIdentity(), phone = createIdentity(true), owner = createIdentity();
  const binding = `gw-cross-family-${index}`;
  const body = { v: 1 as const, binding, epoch: 1, previous: '00'.repeat(32),
    owner_key: owner.device.sign_key, connector: connector.device, devices: [phone.device] };
  const list = { body, signer: 'owner', signature: hex(sign(owner.signing, cat(domain('device-list'), C({ body, signer: 'owner' })))) };
  store.install(list, owner.device.sign_key);
  return { db, store, connector, phone, binding, list };
};

test.skipIf(!root || !origin)('M12 / M12.binding: all 12 cross-family routes on local hosted mailbox', async () => {
  const families = [0, 1, 2, 3].map(fixture);
  const clients: WssMailboxClient[] = [], phones: WssMailboxClient[] = [];
  const ca = readFileSync(join(root!, 'tls.crt'), 'utf8');
  const url = origin!.replace('https:', 'wss:') + '/e2e/v1';
  const envelopes: any[] = [], files: string[] = [];
  let pairs = 0, foreignContent = 0, sessionReads = 0, acceptedActions = 0, effects = 0;
  try {
    for (const f of families) {
      const provision = await fetch(origin + '/__harness/provision', { method: 'POST', body: C({ binding: f.binding, connector: f.connector.device, expires: Date.now() + 600000 }), tls: { ca } });
      expect(provision.ok).toBe(true);
      const first = await WssMailboxClient.connect(url, f.binding, f.connector, undefined, ca);
      try {
        await first.send({ type: 'register', list: f.list });
        await expect(first.receive()).rejects.toThrow('mailbox_closed');
      } finally { await first.close(); }
      const client = await WssMailboxClient.connect(url, f.binding, f.connector, undefined, ca);
      const phone = await WssMailboxClient.connect(url, f.binding, f.phone, undefined, ca);
      client.pinEpoch(1); phone.pinEpoch(1);
      clients.push(client); phones.push(phone);
      const envelope = f.store.enqueue(f.binding, f.connector, { kind: 'app_v3', operation: 'event', body: { content: 'cross-stack-private-family' } });
      envelopes.push(envelope);
      await client.send({ type: 'publish', envelope });
      expect((await client.receive()).type).toBe('stored');
      const file = hex(random(16)); files.push(file);
      await client.send({ type: 'blob_reserve', file_id: file, chunks: 1, recipients: [f.phone.device.id] });
      expect((await client.receive()).type).toBe('blob_reserved');
      await client.blob('PUT', file, 0, random(65552));
    }
    for (let index = 0; index < 4; index++) {
      expect((await phones[index]!.blob('GET', files[index]!, 0))?.length).toBe(65552);
    }
    for (let source = 0; source < 4; source++) for (let target = 0; target < 4; target++) {
      if (source === target) continue;
      pairs++;
      const src = families[source]!, dst = families[target]!;
      // Endpoint admission must refuse before projection, dispatch, or receipts.
      const before = dst.db.serialize();
      expect(() => dst.store.receive(envelopes[source], dst.phone, () => { foreignContent++; acceptedActions++; effects++; })).toThrow();
      expect(dst.db.serialize()).toEqual(before);
      await clients[target]!.send({ type: 'publish', envelope: envelopes[source] });
      const refused = await clients[target]!.receive();
      expect(refused.type).toBe('error');
      expect(refused.code).toBe('stale_epoch');
      await phones[target]!.send({ type: 'fetch', epoch: 1, sender: src.connector.device.id, after: 0, limit: 100 });
      const history = await phones[target]!.receive();
      expect(history.type).toBe('batch');
      sessionReads += history.envelopes.length;
      expect(history.envelopes).toEqual([]);
      await expect(phones[target]!.blob('GET', files[source]!, 0)).rejects.toThrow('blob_transport_refused');
      // A foreign identity cannot authenticate into the target binding.
      await expect(WssMailboxClient.connect(url, dst.binding, src.phone, undefined, ca)).rejects.toThrow();
    }
    expect({ pairs, foreignContent, sessionReads, acceptedActions, effects }).toEqual({ pairs: 12, foreignContent: 0, sessionReads: 0, acceptedActions: 0, effects: 0 });
    writeFileSync(join(root!, 'family-private.json'), JSON.stringify(families.map((f, index) => ({ binding: f.binding, list: f.list, endpoint: f.phone.device.id, encryptionSeed: hex(f.phone.encryption), signingSeed: hex(f.phone.signing), envelope: envelopes[index] }))), { mode: 0o600 });
    writeFileSync(join(root!, 'family-result.json'), JSON.stringify({ pairs, foreignContent, sessionReads, acceptedActions, effects }));
  } finally {
    for (const client of [...clients, ...phones]) await client.close();
    for (const f of families) { f.store.destroy(); f.db.close(); }
  }
}, 45000);

test.skipIf(!root)('F_clock_skew: separate connector/mailbox clocks never extend challenge expiry', async () => {
  const f = fixture(5), db = new Database(':memory:');
  let mailboxNow = 1700000000000;
  const box = new LocalMailbox(db, 'https://127.0.0.1', () => mailboxNow);
  try {
    box.provision({ binding: f.binding, connector: f.connector.device, expires: mailboxNow + 600000 });
    for (const offset of [-86400000, -300000, 300000, 86400000]) {
      const challenge = box.challenge(f.binding, f.connector.device.id);
      expect(() => transportProof(challenge, f.connector, box.origin, f.binding, mailboxNow + offset)).toThrow('unauthenticated');
    }
    let challenge = box.challenge(f.binding, f.connector.device.id);
    const proof = transportProof(challenge, f.connector, box.origin, f.binding, mailboxNow);
    mailboxNow = challenge.expires;
    expect(() => box.authenticate(proof, challenge)).toThrow('unauthenticated');
    mailboxNow -= 60000;
    challenge = box.challenge(f.binding, f.connector.device.id);
    expect(transportProof(challenge, f.connector, box.origin, f.binding, challenge.expires - 1).type).toBe('auth');
    expect(() => transportProof(challenge, f.connector, box.origin, f.binding, challenge.expires)).toThrow('unauthenticated');
    expect(() => transportProof(challenge, f.connector, box.origin, f.binding, challenge.issued - 1)).toThrow('unauthenticated');
    let futureChallengeAccepted = 0;
    for (const offset of [-300000, -86400000]) {
      const issued = mailboxNow;
      const challenge = box.challenge(f.binding, f.connector.device.id);
      const signed = transportProof(challenge, f.connector, box.origin, f.binding, issued);
      mailboxNow = issued + offset;
      try {
        const session = box.authenticate(signed, challenge);
        futureChallengeAccepted++;
        box.disconnect(session);
      } catch (error) {
        if (!(error instanceof Error) || error.message !== 'unauthenticated') throw error;
      } finally { mailboxNow = issued; }
    }
    writeFileSync(join(root!, 'clock-result.json'), JSON.stringify({ status: 'passed', futureChallengeAccepted }));
  } finally { f.store.destroy(); f.db.close(); db.close(); }
});
