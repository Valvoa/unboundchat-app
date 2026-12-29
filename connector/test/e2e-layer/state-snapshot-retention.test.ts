// SPDX-License-Identifier: MIT
import { expect, spyOn, test } from 'bun:test';
import { Database } from 'bun:sqlite';
import type { AppPort } from '../../src/core/app-transport';
import { E2EStore } from '../../src/e2e/store';
import { hex, publicKey, random } from '../../src/e2e/crypto';
import { createIdentity } from '../../src/e2e/pairing';
import { openEnvelope, signList } from '../../src/e2e/wire';
import { queueAppSnapshot } from '../../src/e2e/state-snapshot';
import type { E2EAppTransport } from '../../src/e2e/transport';
import { fixture } from '../hardening/fixtures';

for (const boundary of ['outside transaction', 'raw savepoint', 'untracked writes in savepoint'] as const) {
  test(`quota admission rejects restored bytes after ${boundary} rollback`, () => {
    const db = new Database(':memory:'), key = random(32), store = new E2EStore(db, key, 400);
    const put = (id: string) => store.put('quota', 'probe', id, 'x'.repeat(100));
    const used = () => db.query<{ n: number }, []>('SELECT SUM(length(sealed)) AS n FROM e2e_state').get()!.n;
    const changes = () => db.query<{ n: number }, []>('SELECT total_changes() AS n').get()!.n;
    const reduce = () => {
      for (const id of ['a', 'b', 'c']) {
        if (boundary === 'untracked writes in savepoint') db.query('DELETE FROM e2e_state WHERE id=?').run(id);
        else store.remove('quota', 'probe', id);
      }
      put('temporary');
      expect(used()).toBe(130);
    };
    const reject = () => {
      expect(used()).toBe(390);
      expect(() => put('overflow')).toThrow('storage_overflow');
      expect(used()).toBe(390);
      expect(store.entries('quota', 'probe').map(row => row.id)).toEqual(['a', 'b', 'c']);
    };
    try {
      for (const id of ['a', 'b', 'c']) put(id);
      expect(used()).toBe(390);
      if (boundary === 'outside transaction') {
        let beforeRollback = 0;
        expect(() => db.transaction(() => {
          reduce();
          beforeRollback = changes();
          throw Error('outside_rollback');
        }).immediate()).toThrow('outside_rollback');
        expect(changes()).toBe(beforeRollback);
        store.transaction(reject);
      } else {
        store.transaction(() => {
          db.exec('SAVEPOINT outside_store');
          reduce();
          const beforeRollback = changes();
          db.exec('ROLLBACK TO outside_store; RELEASE outside_store');
          expect(changes()).toBe(beforeRollback);
          reject();
        });
      }
    } finally { store.destroy(); db.close(); key.fill(0); }
  });
}

test('every member scope precedes the first member history in a fresh snapshot', async () => {
  const f = await fixture({ peers: 3 });
  try {
    f.transport.reconcileScopes();
    const start = f.store.through(f.binding, 1, f.self.device.id);
    f.store.transaction(() => queueAppSnapshot(f.store, f.binding, f.self, f.transport, f.app));
    const packets = f.store.outgoing(f.binding, f.self.device.id, start)
      .map(envelope => openEnvelope(envelope, f.phone.device.id, f.phone.encryption, f.list));
    expect(packets.slice(0, 3).map(p => p.operation)).toEqual(['device_scope', 'device_scope', 'device_scope']);
    expect(new Set(packets.slice(0, 3).map(p => p.body.endpoint)).size).toBe(3);
    expect(packets.slice(3).every(p => p.operation !== 'device_scope')).toBe(true);
    expect(f.codes).toContain('app_snapshot_queued');
  } finally { await f.close(); }
});

test('unchanged renewal snapshots reuse durable envelopes across reopen; changed state is sent', () => {
  const db = new Database(':memory:'), key = random(32);
  let store = new E2EStore(db, key);
  const self = createIdentity(), phone = createIdentity(true), owner = random(32), binding = 'gw-snapshot';
  const list = signList({ v: 1, binding, epoch: 1, previous: '00'.repeat(32), owner_key: hex(publicKey('Ed25519', owner)), connector: self.device, devices: [phone.device] }, 'owner', owner);
  store.install(list, list.body.owner_key);
  const scope = { deviceId: crypto.randomUUID(), deviceGeneration: crypto.randomUUID(), capabilityRevision: 1 };
  store.put(binding, 'scope', phone.device.id, { scope, accept: '' });
  let revision = 1, event = 0;
  const port = {
    conversations: () => ({ topologyRevision: revision, conversations: [], nextAfter: null }),
    events: (_binding: string, _scope: unknown, after: number) => ({ kind: 'empty', events: [], nextCursor: Math.max(after, event) }),
  } as unknown as AppPort;
  const logs: string[] = [];
  const transport = { refreshAgentProfile() {}, onError: (code: string) => logs.push(code), projectPage: (p: unknown) => p } as unknown as E2EAppTransport;
  const snapshot = () => store.transaction(() => queueAppSnapshot(store, binding, self, transport, port));
  try {
    snapshot();
    const first = store.outgoing(binding, self.device.id, 0);
    expect(first).toHaveLength(3);
    // 160 planned renewals/day must not allocate 480 new encrypted envelopes.
    for (let i = 0; i < 160; i++) snapshot();
    expect(store.outgoing(binding, self.device.id, 0)).toEqual(first);
    store.destroy();
    store = new E2EStore(db, key);
    snapshot();
    expect(store.outgoing(binding, self.device.id, 0)).toEqual(first);
    expect(logs).toContain('app_snapshot_unchanged');
    revision++;
    const enqueue = store.enqueue.bind(store);
    let attempts = 0;
    const fault = spyOn(store, 'enqueue').mockImplementation((...args) => {
      if (++attempts === 2) throw Error('synthetic_commit_failure');
      return enqueue(...args);
    });
    try { expect(snapshot).toThrow('synthetic_commit_failure'); }
    finally { fault.mockRestore(); }
    expect(store.outgoing(binding, self.device.id, 0)).toEqual(first);
    expect(logs).toContain("app_snapshot_failed");
    expect(logs).toContain("app_snapshot_error_type_native");
    expect(store.entries(binding, "app_snapshot_stage")).toHaveLength(0);
    snapshot();
    const changed = store.outgoing(binding, self.device.id, 0);
    expect(changed).toHaveLength(6);
    expect(changed.slice(0, 3)).toEqual(first);
    expect(openEnvelope(changed[4]!, phone.device.id, phone.encryption, list).body.topologyRevision).toBe(2);
    event++;
    snapshot();
    expect(store.outgoing(binding, self.device.id, 0)).toHaveLength(10);
    expect(logs).toContain('app_snapshot_queued');
  } finally { store.destroy(); db.close(); key.fill(0); }
});

test('startup snapshots accept more than 1000 bounded history packets atomically', async () => {
  const f = await fixture();
  const query = f.store.db.query.bind(f.store.db);
  let quotaScans = 0;
  const scan = spyOn(f.store.db, 'query').mockImplementation(((sql: string, ...args: any[]) => {
    if (sql.includes('SUM(length(sealed))')) quotaScans++;
    return (query as any)(sql, ...args);
  }) as typeof f.store.db.query);
  try {
    const port = {
      conversations: () => ({ topologyRevision: 1, conversations: [], nextAfter: null }),
      events: (_binding: string, _scope: unknown, after: number) => ({ events: [], nextCursor: after < 1001 ? after + 1 : after }),
    } as unknown as AppPort;
    const transport = { refreshAgentProfile() {}, onError: (code: string) => f.codes.push(code), projectPage: (p: unknown) => p } as unknown as E2EAppTransport;
    const before = f.store.through(f.binding, 1, f.self.device.id);
    queueAppSnapshot(f.store, f.binding, f.self, transport, port);
    const initialScans = quotaScans;
    quotaScans = 0;
    const first = f.store.through(f.binding, 1, f.self.device.id);
    expect(first - before).toBe(1004);
    expect(f.store.entries(f.binding, "app_snapshot_stage")).toHaveLength(0);
    expect(f.store.get<any>(f.binding, "app_snapshot_complete", f.phone.device.id).packets).toBe(1004);
    queueAppSnapshot(f.store, f.binding, f.self, transport, port);
    expect(f.store.through(f.binding, 1, f.self.device.id)).toBe(first);
    expect(f.codes).toContain('app_snapshot_unchanged');
    // Admission must not rescan all retained ciphertext for every staged packet.
    expect(initialScans).toBe(1);
    expect(quotaScans).toBeLessThanOrEqual(2);
  } finally { scan.mockRestore(); await f.close(); }
// This proves packet admission and scan complexity, not host throughput. The
// unchanged 1004-packet work measured 5.8–24.0 s with ten busy CPU loops.
}, 60_000);

test('snapshot quota accounting survives rollback, reclamation and untracked writes', () => {
  const db = new Database(':memory:'), key = random(32), store = new E2EStore(db, key, 400);
  const put = (id: string) => store.put('quota', 'probe', id, 'x'.repeat(100));
  try {
    store.transaction(() => {
      put('a'); // Each encrypted record occupies 130 bytes.
      expect(() => store.transaction(() => { put('rolled-back'); throw Error('synthetic_rollback'); })).toThrow('synthetic_rollback');
      expect(store.get('quota', 'probe', 'rolled-back')).toBeNull();
      put('b');
      store.reserve('quota', 'held', 140);
      expect(() => put('overflow')).toThrow('storage_overflow');
      store.releaseReserve('quota', 'held');
      put('c');
      // Deleted bytes must be reclaimable even after charging a full batch.
      store.remove('quota', 'probe', 'a');
      put('a');
      expect(() => put('overflow')).toThrow('storage_overflow');
    });
    store.remove('quota', 'probe', 'b');
    store.remove('quota', 'probe', 'c');
    store.transaction(() => {
      put('b');
      // Another owner on the same connection must invalidate the cached bound.
      db.query('INSERT INTO e2e_reservations VALUES(?,?,?)').run('quota', 'external', 140);
      expect(() => put('overflow')).toThrow('storage_overflow');
      store.releaseReserve('quota', 'external');
      put('c');
    });
    expect(() => put('overflow')).toThrow('storage_overflow');
    expect(store.entries('quota', 'probe').map(row => row.id)).toEqual(['a', 'b', 'c']);
  } finally { store.destroy(); db.close(); key.fill(0); }
});
