// SPDX-License-Identifier: MIT
import { expect, spyOn, test } from 'bun:test';
import { profileFixture } from '../e2e-layer/agent-profile-fixture';
import { C, hex, sha, random, publicKey } from '../../src/e2e/crypto';
import { buildEnvelope, newHeader, signList } from '../../src/e2e/wire';

const capability = { maxVersion: 3, accept: ['device_profiles_v1'] };

async function negotiatePeer(f: Awaited<ReturnType<typeof profileFixture>>) {
  const payload = { kind: 'app_v3', operation: 'protocol', request_id: hex(random(16)), scope: f.transport.enrollScope(f.older.device.id), body: capability, preview: null };
  await f.transport.receive(buildEnvelope(newHeader(f.list, f.older.device.id, 1, payload), payload, f.list, f.older.signing));
}

test('profiles negotiate, label only the authenticated sender, and never log names', async () => {
  const f = await profileFixture(false, true);
  try {
    expect((await f.send('device_profiles', {})).body.code).toBe('unsupported_operation');
    await negotiatePeer(f);
    expect((await f.send('protocol', capability)).body.capabilities).toContain('device_profiles_v1');
    expect(f.store.get(f.binding, 'device_profiles_capable', f.phone.device.id)).toBe(true);
    expect((await f.send('device_profile_set', { name: '  PRIVATE\nHOST  ', platform: 'linux' })).operation).toBe('device_profile_set_result');
    const profiles = (await f.send('device_profiles', {})).body.devices;
    expect(profiles.find((d: any) => d.id === f.phone.device.id).name).toBe('PRIVATEHOST');
    expect(profiles.find((d: any) => d.id === f.older.device.id).name).toBeUndefined();
    for (const body of [
      { id: f.older.device.id, name: 'foreign', platform: 'linux' },
      { name: 'x'.repeat(65), platform: 'linux' },
      { name: 'name', platform: 'plan9' }, { name: '\n ', platform: 'ios' },
    ]) expect((await f.send('device_profile_set', body)).operation).toBe('error');
    expect((await f.send('device_profile_set', { name: '😀'.repeat(64), platform: 'ios' })).operation).toBe('device_profile_set_result');
    expect(f.codes.join()).not.toContain('PRIVATE');
    expect(f.core.logs(100).join()).not.toContain('PRIVATE');
    await f.send('protocol', { maxVersion: 3, accept: [] });
    expect(f.store.get(f.binding, 'device_profiles_capable', f.phone.device.id)).toBe(false);
    expect((await f.send('device_profiles', {})).operation).toBe('error');
  } finally { await f.close(); }
});

test('activity is minute-throttled, legacy enrollment remains unknown, removal erases metadata', async () => {
  const f = await profileFixture(false, true);
  try {
    const id = f.phone.device.id;
    // An existing pre-release member has no profile record; migration must not invent one.
    f.store.remove(f.binding, 'device_profile', id);
    const now = 1800000000000;
    f.store.touchDevice(f.binding, id, now);
    const revision = () => (f.store.db.query('SELECT revision FROM e2e_state WHERE binding=? AND kind=? AND id=?').get(f.binding, 'device_profile', id) as any).revision;
    const first = revision();
    f.store.touchDevice(f.binding, id, now + 59999);
    expect(revision()).toBe(first);
    f.store.touchDevice(f.binding, id, now + 60000);
    expect(revision()).toBe(first + 1);
    expect(f.store.get<any>(f.binding, 'device_profile', id).added_at).toBeUndefined();
    await negotiatePeer(f);
    await f.send('protocol', capability);
    await f.send('device_profile_set', { name: 'Private machine', platform: 'linux' });
    const foreign = hex(random(16));
    f.store.put(f.binding, 'device_profile', foreign, { name: 'forbidden' });
    const rows = (await f.send('device_profiles', {})).body.devices;
    expect(rows.map((d: any) => d.id).sort()).toEqual(f.list.body.devices.map(d => d.id).sort());
    expect(rows.find((d: any) => d.id === id).last_seen_at).toBeDefined();
    expect(rows.find((d: any) => d.id === id).added_at).toBeUndefined();
    const next = signList({ ...f.list.body, epoch: 2, previous: hex(sha(C(f.list))), connector: { ...f.self.device, key_id: hex(random(16)), enc_key: hex(publicKey('X25519', random(32))) }, devices: [{ ...f.older.device, key_id: hex(random(16)), enc_key: hex(publicKey('X25519', random(32))) }] }, 'owner', f.owner);
    f.store.install(next, next.body.owner_key);
    expect(f.store.get(f.binding, 'device_profile', id)).toBeNull();
    expect(f.store.get(f.binding, 'device_profiles_capable', id)).toBeNull();
  } finally { await f.close(); }
});

test('authenticated traffic records activity without inventing enrollment time from a signed list', async () => {
  const f = await profileFixture();
  try {
    const first = f.store.get<any>(f.binding, 'device_profile', f.phone.device.id);
    expect(first).toBeNull();
    const received = Date.now();
    await f.send('protocol', capability);
    const activity = f.store.get<any>(f.binding, 'device_profile', f.phone.device.id);
    expect(activity.last_seen_at).toBeGreaterThanOrEqual(received);
    expect(activity.added_at).toBeUndefined();
    expect((await f.send('device_profiles', { extra: true })).operation).toBe('error');
    expect((await f.send('device_profile_set', { name: 'good', platform: 'linux' }, { ...f.scope, capabilityRevision: 99 })).operation).toBe('error');
    expect(f.store.get<any>(f.binding, 'device_profile', f.phone.device.id).name).toBeUndefined();
  } finally { await f.close(); }
});

test('profile gate reports counts and re-evaluates capability and membership changes', async () => {
  const f = await profileFixture(false, true), events = spyOn(f.transport, 'onError');
  try {
    await f.send('protocol', capability);
    expect(events).toHaveBeenCalledWith('device_profiles_member_count', 2);
    expect(events).toHaveBeenCalledWith('device_profiles_capable_count', 1);
    expect(events).toHaveBeenCalledWith('device_profiles_unknown_count', 1);
    expect(events).toHaveBeenCalledWith('device_profiles_gate_unnegotiated');
    await negotiatePeer(f);
    expect(events).toHaveBeenCalledWith('device_profiles_capable_count', 2);
    expect(events).toHaveBeenCalledWith('device_profiles_gate_enabled');
    await f.send('protocol', { maxVersion: 3, accept: [] });
    expect(events).toHaveBeenCalledWith('device_profiles_gate_peer_unsupported');
    await f.send('protocol', capability);
    events.mockClear();
    const next = signList({ ...f.list.body, epoch: 2, previous: hex(sha(C(f.list))),
      connector: { ...f.self.device, key_id: hex(random(16)), enc_key: hex(publicKey('X25519', random(32))) },
      devices: [{ ...f.phone.device, key_id: hex(random(16)), enc_key: hex(publicKey('X25519', random(32))) }] }, 'owner', f.owner);
    f.store.install(next, next.body.owner_key);
    f.transport.reconcileScopes();
    expect(events).toHaveBeenCalledWith('device_profiles_member_count', 1);
    expect(events).toHaveBeenCalledWith('device_profiles_capable_count', 1);
    expect(events).toHaveBeenCalledWith('device_profiles_unknown_count', 0);
    expect(events).toHaveBeenCalledWith('device_profiles_gate_enabled');
  } finally { events.mockRestore(); await f.close(); }
});
