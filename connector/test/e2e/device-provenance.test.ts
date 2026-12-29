// SPDX-License-Identifier: MIT
import { expect, spyOn, test } from 'bun:test';
import { Database } from 'bun:sqlite';
import { E2EStore } from '../../src/e2e/store';
import { createIdentity } from '../../src/e2e/pairing';
import { hex, publicKey, random } from '../../src/e2e/crypto';
import { signList } from '../../src/e2e/wire';
import { TrustedAddCodeSessions } from '../../src/e2e/trusted-add-code';

test('restoring a signed list cannot invent enrollment time without authenticated time evidence', () => {
  const db = new Database(':memory:'), store = new E2EStore(db, random(32));
  const owner = random(32), connector = createIdentity(), admin = createIdentity(true);
  const list = signList({ v: 1, binding: 'gw-provenance', epoch: 1, previous: '00'.repeat(32), owner_key: hex(publicKey('Ed25519', owner)), connector: connector.device, devices: [admin.device] }, 'owner', owner);
  try {
    store.install(list, list.body.owner_key);
    expect(store.deviceProfiles(list.body.binding)).toEqual([{ id: admin.device.id }]);
    store.put(list.body.binding, 'device_profile', admin.device.id, { name: 'Existing device', added_at: 1700000000000 });
    expect(store.deviceProfiles(list.body.binding)).toEqual([{ id: admin.device.id, name: 'Existing device' }]);
  } finally { store.destroy(); db.close(); }
});

test('a failed idle-sweep read preserves a fixed failure diagnostic', () => {
  const db = new Database(':memory:'), store = new E2EStore(db, random(32)), logs: string[] = [];
  const code = new TrustedAddCodeSessions(store, 'gw-idle', createIdentity(), code => logs.push(code));
  const read = spyOn(store, 'entries').mockImplementation(() => { throw Error('PRIVATE_PATH_CANARY'); });
  try {
    expect(() => code.sweep()).toThrow('PRIVATE_PATH_CANARY');
    expect(logs).toContain('trusted_add_code_sweep_failed');
    expect(logs).toContain('trusted_add_code_error_type_native');
    expect(logs).toContain('trusted_add_code_error_invalid');
    expect(logs.join()).not.toContain('PRIVATE');
  } finally { read.mockRestore(); store.destroy(); db.close(); }
});

test('idle code sweeps do not start transactions or crowd operation diagnostics', () => {
  const db = new Database(':memory:'), store = new E2EStore(db, random(32)), logs: string[] = [];
  const transaction = store.transaction.bind(store);
  let transactions = 0;
  store.transaction = work => { transactions++; return transaction(work); };
  try {
    const code = new TrustedAddCodeSessions(store, 'gw-idle', createIdentity(), code => logs.push(code));
    code.sweep();
    expect(transactions).toBe(0);
    expect(logs).toEqual([]);
  } finally { store.destroy(); db.close(); }
});
