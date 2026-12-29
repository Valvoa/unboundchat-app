// SPDX-License-Identifier: MIT
import { expect, test } from 'bun:test';
import { Database } from 'bun:sqlite';
import { mkdirSync, mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { join } from 'node:path';
import { setup } from '../support/add-auto-fixture';
import { LocalMailbox, WssMailboxClient } from '../../src/e2e/mailbox';
import { startLocalMailbox } from '../../src/e2e/local-server';
import { E2EAppTransport } from '../../src/e2e/transport';
import { E2EStore } from '../../src/e2e/store';
import { hex, random } from '../../src/e2e/crypto';
import { savedWait } from '../../src/shared/clock';

async function until(check: () => boolean) {
  const deadline = performance.now() + 3000;
  while (!check()) { if (performance.now() >= deadline) throw Error('fixture_timeout'); await Bun.sleep(2); }
}

async function fixture() {
  const f = setup(), db = new Database(':memory:'), peerDb = new Database(':memory:');
  const scratch = join(import.meta.dir, '.scratch'); mkdirSync(scratch, { recursive: true });
  const root = mkdtempSync(join(scratch, 'ack-overlap-'));
  const key = join(root, 'key.pem'), cert = join(root, 'cert.pem');
  const tlsResult = Bun.spawnSync(['openssl', 'req', '-new', '-x509', '-newkey', 'rsa:2048', '-nodes', '-config', '/dev/null', '-keyout', key, '-out', cert, '-days', '1', '-subj', '/CN=127.0.0.1', '-addext', 'subjectAltName=IP:127.0.0.1'], { stdout: 'ignore', stderr: 'ignore' });
  expect(tlsResult.exitCode).toBe(0);
  const tls = { key: readFileSync(key, 'utf8'), cert: readFileSync(cert, 'utf8') };
  const options = { mailbox: new LocalMailbox(db), port: 0, tls, route: (request: Request) => JSON.parse(Buffer.from(request.headers.get('unbound-route')!, 'base64url').toString()) };
  const server = startLocalMailbox(options), url = `wss://127.0.0.1:${server.port}/e2e/v1`;
  const relay = options.mailbox = new LocalMailbox(db, `https://127.0.0.1:${server.port}`);
  relay.provision({ binding: f.binding, connector: f.self.device, expires: Date.now() + 600000 });
  let write!: (frame: any) => void;
  const subscribe = relay.subscribePairOffers.bind(relay);
  relay.subscribePairOffers = (session, receive) => { write = receive; return subscribe(session, receive); };
  const held: any[] = [], sent: string[] = [];
  let hold = true;
  const frame = relay.frame.bind(relay);
  relay.frame = (session, input) => {
    sent.push(input.type);
    const response = frame(session, input);
    if (input.type === 'publish' && hold) { held.push(response); return null; }
    return response;
  };
  const boot = await WssMailboxClient.connect(url, f.binding, f.self, undefined, tls.cert);
  await boot.send({ type: 'register', list: f.list }); await boot.receive(); await boot.close();
  const client = await WssMailboxClient.connect(url, f.binding, f.self, undefined, tls.cert);
  const peer = new E2EStore(peerDb, random(32)); peer.install(f.list, f.list.body.owner_key);
  const channel: any = { ready: true, async metadata() {}, async terminalReads() {}, async foregroundTickets() {}, async notices() {}, async synchronize() {} };
  const services = { pairing: f.pairing, clock: f.clock, trustedAddAutoEnabled: true, trustedAddAuto: channel };
  const actor = new E2EAppTransport(f.store, f.binding, f.self, client, code => f.logs.push(code), services);
  const ack = () => {
    const envelope = peer.enqueue(f.binding, f.a, { kind: 'app_v3', operation: 'protocol', request_id: hex(random(16)), scope: null, body: { maxVersion: 3, accept: [] }, preview: null });
    const admitted = f.store.receive(envelope, f.self);
    f.store.put(f.binding, 'ack_pending', f.a.device.id, { ack: admitted.ack, count: 32, wait: savedWait(f.clock, 1000) });
    return admitted.ack;
  };
  const release = () => { hold = false; for (const receipt of held.splice(0)) write(receipt); };
  return { ...f, actor, client, services, held, sent, ack, write: (frame: any) => write(frame), release,
    async close() { release(); await actor.close(); await server.stop(true); peerDb.close(); db.close(); f.db.close(); rmSync(root, { recursive: true, force: true }); },
  };
}

test('ACK Stored wait does not hold the next ordinary fetch', async () => {
  const f = await fixture(); let flushed: Promise<void> | undefined, fetched: Promise<boolean> | undefined;
  try {
    f.ack(); flushed = f.actor.flushForeground();
    await until(() => f.held.length === 1);
    fetched = f.actor.poll(f.a.device.id);
    await Bun.sleep(30);
    expect(f.sent.filter(type => type === 'fetch')).toHaveLength(1);
    expect(f.store.pendingOutgoing(f.binding, f.self.device.id, 0)).toHaveLength(1);
    f.release(); await flushed; await fetched;
  } finally { f.release(); await flushed; await fetched; await f.close(); }
});

test('retired WSS cannot return a previously queued batch', async () => {
  const f = await fixture();
  try {
    f.write({ type: 'batch', envelopes: [], more: false }); await Bun.sleep(20);
    await f.client.close();
    await expect(f.client.receive()).rejects.toThrow('mailbox_closed');
  } finally { await f.close(); }
});


test('ordinary publication joins all outstanding ACK receipts', async () => {
  const f = await fixture(); let flush: Promise<void> | undefined;
  try {
    f.ack(); await f.actor.flushForeground(); await until(() => f.held.length === 1);
    f.store.enqueue(f.binding, f.self, { kind: 'app_v3', operation: 'protocol', request_id: hex(random(16)), scope: null, body: { maxVersion: 3, accept: [] }, preview: null });
    flush = f.actor.flushForeground(); await Bun.sleep(30);
    expect(f.sent.filter(type => type === 'publish')).toHaveLength(1);
    f.release(); await flush;
    expect(f.sent.filter(type => type === 'publish')).toHaveLength(2);
  } finally { f.release(); await flush; await f.close(); }
});

for (const mode of ['disabled', 'unsupported', 'unclassified']) test(`ACK stays strict when ${mode}`, async () => {
  const f = await fixture(); let flush: Promise<void> | undefined;
  try {
    const ack = f.ack();
    if (mode === 'disabled') f.services.trustedAddAutoEnabled = false;
    if (mode === 'unsupported') (f.client as any).sendBufferedAcknowledgement = undefined;
    if (mode === 'unclassified') {
      f.store.remove(f.binding, 'ack_pending', f.a.device.id);
      f.store.enqueue(f.binding, f.self, ack);
    }
    let done = false; flush = f.actor.flushForeground().then(() => { done = true; });
    await until(() => f.held.length === 1); await Bun.sleep(20);
    expect(done).toBe(false); expect(f.logs).not.toContain('mailbox_ack_publish_started');
    f.release(); await flush; expect(done).toBe(true);
  } finally { f.release(); await flush; await f.close(); }
});

test('bad buffered ACK receipt retires socket and retains immutable outbox', async () => {
  const f = await fixture();
  try {
    f.ack(); await f.actor.flushForeground(); await until(() => f.held.length === 1);
    const before = f.store.pendingOutgoing(f.binding, f.self.device.id, 0);
    f.write({ ...f.held[0], hash: '00'.repeat(32) }); await Bun.sleep(20);
    await expect(f.client.receive()).rejects.toThrow('mailbox_receipt_mismatch');
    await expect(f.client.joinBufferedAcknowledgements()).rejects.toThrow('mailbox_receipt_mismatch');
    expect(f.store.pendingOutgoing(f.binding, f.self.device.id, 0)).toEqual(before);
    expect(f.logs).toContain('mailbox_ack_publish_unknown');
    expect(f.logs).toContain('mailbox_ack_error_type_native');
    f.write({ type: 'batch', envelopes: [], more: false }); await Bun.sleep(10);
    await expect(f.client.receive()).rejects.toThrow('mailbox_receipt_mismatch');
  } finally { await f.close(); }
});
