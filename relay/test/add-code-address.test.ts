// SPDX-License-Identifier: MIT
import { env, runInDurableObject } from 'cloudflare:test';
import { afterEach, expect, it, vi } from 'vitest';
import { deviceAddressKeys, prepareDeviceAddress, preparedDeviceAddress, requestDeviceAddress, savedDeviceAddress, type DeviceAddress, type DeviceAddressKeys } from '../src/mailbox/add-code-address';
import { chargeAddCodeQuota, handOffAddressQuota, type AddressIds } from '../src/mailbox/add-code-quota';
import { AddAutoBinding } from '../src/mailbox/add-auto-binding';
import { AddAutoRendezvous } from '../src/mailbox/add-auto';
import { AddCodeRendezvous } from '../src/mailbox/add-code';
import codeVectors from '../../protocol/vectors/trusted-add-code-v1.json';
import core from '../../protocol/vectors/trusted-add-auto-v1-r7.json';
import autoVectors from '../../protocol/vectors/trusted-add-auto-v1-r7-adapter.json';
import { AddCodeReadMailbox } from '../src/mailbox/add-code-read';
import { MemoryMailboxStorage, SqlMailboxStorage, type MailboxStorage } from '../src/mailbox/storage';
import { digest, randomHex, utf8 } from '../src/mailbox/wire';

afterEach(() => vi.restoreAllMocks());
const MINUTE = 60_000, HOUR = 60 * MINUTE, CUT = 10_000, ORIGIN = 'https://relay.test', IP = '192.0.2.7';
const PREVIOUS = 'synthetic-previous-abuse-key-at-least-32', CURRENT = 'synthetic-current-abuse-key-at-least-32';
const rotation = { RELAY_ABUSE_KEY: CURRENT, RELAY_ABUSE_PREVIOUS_KEY: PREVIOUS, RELAY_ABUSE_CUTOVER_AT: String(CUT) };
// Clock readings (ms) before, five minutes into and after the one-hour key overlap.
const BEFORE = (CUT - 600) * 1000, OVERLAP = (CUT + 300) * 1000, AFTER = (CUT + 3600) * 1000;
const keysAt = (t: number, config: Record<string, string> = rotation) => deviceAddressKeys(config, () => t);
const label = (ip: string) => digest(utf8(ip));
const ids = (ip: AddressIds) => (ip as { ids: string[] }).ids;
const refused = (work: () => unknown) => Promise.resolve().then(work).then(() => false, (error: { code?: string }) => {
  if (error?.code === 'quota_exceeded') return true;
  throw error;
});
const principal = (ip: AddressIds) => ({ binding: `gw-${randomHex(4)}`, endpoint: randomHex(16), connector: true, admin: false, ip });
const ignoreOther = (error: { code?: string }) => { if (error?.code === 'quota_exceeded') throw error; };
async function sqlObject<T>(work: (open: () => SqlMailboxStorage, sql: SqlStorage) => Promise<T>): Promise<T> {
  const stub = env.GATEWAY_RELAY.getByName(`device-address-${randomHex(8)}`);
  return runInDurableObject(stub, (_instance, state) =>
    work(() => new SqlMailboxStorage(state.storage.sql, w => state.storage.transactionSync(w)), state.storage.sql));
}

it('a fresh request and its saved legacy label reach the same keyed names; other inputs and keys differ', async () => {
  const keys = keysAt(OVERLAP), L = await label(IP), fresh = await requestDeviceAddress(keys, IP);
  expect(await savedDeviceAddress(keys, L)).toEqual(fresh);
  // A fresh reader and repeated reads agree.
  expect(await savedDeviceAddress(keysAt(OVERLAP), L)).toEqual(fresh);
  expect(await requestDeviceAddress(keys, IP)).toEqual(fresh);
  const names = await keys.names(L);
  expect(fresh).toEqual({ ip: { ids: [...names].sort() }, handoff: { from: L, to: names[1] } });
  for (const name of names) expect(name).toMatch(/^k[0-9a-f]{16}\.[0-9a-f]{64}$/);
  // An absent header keeps its established missing-address bucket.
  expect(await requestDeviceAddress(keys, null)).toEqual(await savedDeviceAddress(keys, await label('unknown')));
  // Exact addresses: IPv6 neighbours in one /64 stay distinct (no guest prefix rule).
  const inputs = [IP, '192.0.2.8', '2001:db8::1', '2001:db8::2', null];
  const all = await Promise.all(inputs.map(ip => requestDeviceAddress(keys, ip)));
  expect(new Set(all.flatMap(a => ids(a.ip))).size).toBe(2 * inputs.length);
  const saved = JSON.stringify(all.map(a => a.ip));
  for (const hidden of [IP, '2001:db8::1', L, await label('unknown'), PREVIOUS, CURRENT]) expect(saved).not.toContain(hidden);
  // Another key names the same label differently.
  const other = await keysAt(OVERLAP, { RELAY_ABUSE_KEY: 'synthetic-other-abuse-key-at-least-32' }).names(L);
  expect(names).not.toContain(other[0]);
});

it('names follow the established key selection before, during and after the overlap', async () => {
  const L = await label(IP);
  const [before, overlap, after] = await Promise.all([BEFORE, OVERLAP, AFTER].map(t => keysAt(t).names(L)));
  const steady = await Promise.all([PREVIOUS, CURRENT].map(key => keysAt(AFTER, { RELAY_ABUSE_KEY: key }).names(L)));
  expect(overlap).toEqual([...before!, ...after!]);
  expect([before, after]).toEqual(steady);
  expect(await Promise.all([CUT * 1000 - 1, CUT * 1000, AFTER - 1].map(t => keysAt(t).names(L)))).toEqual([before, overlap, overlap]);
  // A selection does not outlive its phase.
  let t = CUT * 1000 - 1;
  const keys = deviceAddressKeys(rotation, () => t);
  expect(keys.current()).toBe(true);
  t++;
  expect(keys.current()).toBe(false);
});

it('invalid configuration and inputs fail closed with fixed errors', async () => {
  expect(() => deviceAddressKeys({})).toThrow('invalid_relay_abuse_key');
  expect(() => deviceAddressKeys({ RELAY_ABUSE_KEY: 'short' })).toThrow('invalid_relay_abuse_key');
  expect(() => deviceAddressKeys({ ...rotation, RELAY_ABUSE_CUTOVER_AT: 'soon' })).toThrow('invalid_relay_abuse_overlap');
  expect(() => deviceAddressKeys({ ...rotation, RELAY_ABUSE_PREVIOUS_KEY: CURRENT })).toThrow('invalid_relay_abuse_overlap');
  const keys = keysAt(OVERLAP), x = await keys.names(await label('x')), y = await keys.names(await label('y'));
  const refusedInputs: AddressIds[] = ['unknown', 'synthetic-old', (await label('x')).toUpperCase(), { ids: [await label('x')] }, { ids: [x[1]!, y[1]!] }, { ids: [x[1]!, IP] }];
  for (const saved of refusedInputs) {
    const error = await savedDeviceAddress(keys, saved).then(() => undefined, (e: Error) => e.message);
    expect(error).toBe('invalid_address_ids');
  }
});

it('a saved keyed record yields its active names in either sort order and never guesses a missing one', async () => {
  const orders = new Set<boolean>();
  // Swapping the keys swaps which of the two names sorts first.
  for (const config of [rotation, { ...rotation, RELAY_ABUSE_KEY: PREVIOUS, RELAY_ABUSE_PREVIOUS_KEY: CURRENT }]) {
    const at = (t: number) => keysAt(t, config), L = await label(IP);
    const [p, c] = await at(OVERLAP).names(L);
    orders.add(p! < c!);
    const record = async (t: number) => (await requestDeviceAddress(at(t), IP)).ip;
    const saved = { before: await record(BEFORE), overlap: await record(OVERLAP), after: await record(AFTER) };
    expect(saved).toEqual({ before: { ids: [p] }, overlap: { ids: [p, c].sort() }, after: { ids: [c] } });
    // Every read is a fresh reader with its own selection.
    const read = async (ip: AddressIds, t: number) => savedDeviceAddress(at(t), ip);
    expect(await read(saved.before, BEFORE)).toEqual({ ip: { ids: [p] } });
    expect(await read(saved.overlap, OVERLAP)).toEqual({ ip: saved.overlap });
    expect(await read(saved.overlap, AFTER)).toEqual({ ip: { ids: [c] } });
    expect(await read(saved.after, AFTER)).toEqual({ ip: { ids: [c] } });
    // Previous-only records lack the newer name: the caller must not charge them.
    expect(await read(saved.before, OVERLAP)).toBeNull();
    expect(await read(saved.before, AFTER)).toBeNull();
    const steadyBefore = (await requestDeviceAddress(keysAt(BEFORE, { RELAY_ABUSE_KEY: config.RELAY_ABUSE_PREVIOUS_KEY }), IP)).ip;
    expect([await read(steadyBefore, BEFORE), await read(steadyBefore, OVERLAP)]).toEqual([{ ip: { ids: [p] } }, null]);
  }
  expect([...orders].sort()).toEqual([false, true]);
});

type Owner = Readonly<{ act(ip: AddressIds): Promise<unknown>; prepare(keys: DeviceAddressKeys, address: DeviceAddress): Promise<void> }>;
type Counter = Readonly<{ prefix: string; kind: string; limits: [number, number][]; open(store: MailboxStorage, now: () => number): Owner }>;
// The real wrappers of both owners; the attempt before the last is already spent.
const COUNTERS: Record<string, Counter> = {
  'origin verify-ip 29/30': { prefix: 'adc:quota:', kind: 'verify-ip', limits: [[30, MINUTE]], open(store, now) {
    const box = new AddCodeRendezvous(store, now);
    return { act: ip => box.verification(ip), prepare: (keys, address) => box.prepareAddress(keys, address) };
  } },
  'member verify-ip 29/30': { prefix: 'adc-read:quota:', kind: 'verify-ip', limits: [[30, MINUTE]], open(store, now) {
    const box = new AddCodeReadMailbox(store, now);
    return { act: ip => box.request({}, 'gw-verify', ip).catch(ignoreOther), prepare: (keys, address) => box.prepareAddress(keys, address) };
  } },
  'origin member-ip 239/240': { prefix: 'adc:quota:', kind: 'member-ip', limits: [[240, MINUTE], [1200, HOUR]], open(store, now) {
    const box = new AddCodeRendezvous(store, now);
    return { act: ip => box.member({ type: 'add_code_ticket_poll', ticket_id: randomHex(16) }, principal(ip), ORIGIN).catch(ignoreOther), prepare: (keys, address) => box.prepareAddress(keys, address) };
  } },
  'member member-ip 239/240': { prefix: 'adc-read:quota:', kind: 'member-ip', limits: [[240, MINUTE], [1200, 10 * MINUTE]], open(store, now) {
    const box = new AddCodeReadMailbox(store, now), binding = new AddAutoBinding(store, now);
    return { act: async ip => binding.work(principal(ip)), prepare: (keys, address) => box.prepareAddress(keys, address) };
  } },
};
const spend = (store: MailboxStorage, counter: Counter, now: number, label: string) => {
  const limit = counter.limits[0]![0];
  for (let i = 0; i < limit - 1; i++) chargeAddCodeQuota(store, now, `${counter.prefix}${counter.kind}:${label}`, counter.prefix, counter.limits, 'member_ip');
};

/** A connection saved with keyed names only acts at a store holding its old label. */
async function keyedOnly(open: () => MailboxStorage, counter: Counter, prepare: boolean) {
  const t = OVERLAP, L = await label(IP), owner = () => counter.open(open(), () => t);
  spend(open(), counter, t, L);
  const address = (await savedDeviceAddress(keysAt(t), (await requestDeviceAddress(keysAt(t), IP)).ip))!;
  expect(address.handoff).toBeUndefined();
  if (prepare) await owner().prepare(keysAt(t), address);
  const decisions = [await refused(() => owner().act(address.ip)), await refused(() => owner().act(address.ip))];
  return { decisions, old: open().get<number[]>(`${counter.prefix}${counter.kind}:${L}`)?.length };
}

it('the single known-pair handoff cannot translate an old row for keyed names alone; store preparation does', async () => {
  vi.spyOn(console, 'log').mockImplementation(() => {});
  for (const [name, counter] of Object.entries(COUNTERS)) {
    const limit = counter.limits[0]![0];
    for (const adapter of ['memory', 'sql']) {
      const run = (prepare: boolean) => adapter === 'memory'
        ? (store => keyedOnly(() => store, counter, prepare))(new MemoryMailboxStorage())
        : sqlObject(open => keyedOnly(open, counter, prepare));
      // Before: no known pair, so the old row stays and the address starts over.
      expect(await run(false), `${name} ${adapter}`).toEqual({ decisions: [false, false], old: limit - 1 });
      expect(await run(true), `${name} ${adapter}`).toEqual({ decisions: [false, true], old: undefined });
    }
  }
});

/** An old socket (saved label) and a new one (saved keyed names) act in either
 * order on storage reopened for every step, then the moved history expires. */
async function bothConnections(open: () => MailboxStorage, counter: Counter, legacyFirst: boolean) {
  const t0 = OVERLAP, L = await label(IP), key = (id: string) => `${counter.prefix}${counter.kind}:${id}`;
  spend(open(), counter, t0, L);
  const records: AddressIds[] = [L, (await requestDeviceAddress(keysAt(t0), IP)).ip];
  const act = async (record: AddressIds, t: number) => {
    const address = (await savedDeviceAddress(keysAt(t), record))!;
    await counter.open(open(), () => t).prepare(keysAt(t), address);
    return refused(() => counter.open(open(), () => t).act(address.ip));
  };
  if (!legacyFirst) records.reverse();
  const decisions = [await act(records[0]!, t0), await act(records[1]!, t0)];
  // Repeating the handoff and the preparation changes nothing.
  const [p, c] = await keysAt(t0).names(L), snapshot = () => [L, p!, c!].map(id => open().get<number[]>(key(id)));
  const rows = snapshot();
  await counter.open(open(), () => t0).prepare(keysAt(t0), (await savedDeviceAddress(keysAt(t0), L))!);
  await counter.open(open(), () => t0).prepare(keysAt(t0), (await savedDeviceAddress(keysAt(t0), records[1]!))!);
  expect(snapshot()).toEqual(rows);
  // The decisive window is one minute for every counter here.
  const expiry = [await act(records[0]!, t0 + MINUTE - 1), await act(records[1]!, t0 + MINUTE)];
  return { decisions, rows, expiry };
}

it('at one remaining attempt exactly one more is admitted in either order, at both owners, until expiry', async () => {
  vi.spyOn(console, 'log').mockImplementation(() => {});
  const t0 = OVERLAP;
  for (const [name, counter] of Object.entries(COUNTERS)) {
    const limit = counter.limits[0]![0];
    const expected = { decisions: [false, true], rows: [undefined, [t0], Array(limit).fill(t0)], expiry: [true, false] };
    for (const legacyFirst of [true, false]) {
      expect(await bothConnections((store => () => store)(new MemoryMailboxStorage()), counter, legacyFirst), `${name} memory`).toEqual(expected);
      expect(await sqlObject(open => bothConnections(open, counter, legacyFirst)), `${name} sql`).toEqual(expected);
    }
  }
});

it('moves only independent legacy history: equal timestamps add up, names charged together never do', async () => {
  vi.spyOn(console, 'log').mockImplementation(() => {});
  const t = OVERLAP, L = await label(IP), [p, c] = await keysAt(t).names(L), box = (store: MailboxStorage, now = t) => new AddCodeRendezvous(store, () => now);
  const store = new MemoryMailboxStorage(), key = (id: string) => `adc:quota:verify-ip:${id}`;
  const keyed = (await requestDeviceAddress(keysAt(t), IP)).ip;
  for (let i = 0; i < 2; i++) await box(store).verification(L);
  for (let i = 0; i < 3; i++) await box(store).verification(keyed);
  await box(store).prepareAddress(keysAt(t), (await savedDeviceAddress(keysAt(t), keyed))!);
  // The legacy pair joins the newest name; the shared aliases keep their own three.
  expect([L, p!, c!].map(id => store.get(key(id)))).toEqual([undefined, [t, t, t], [t, t, t, t, t]]);
  // After the overlap only the newest name is charged; the retired one is never recreated.
  const after = t + HOUR, resolved = (await savedDeviceAddress(keysAt(after), keyed))!;
  store.delete(key(p!));
  await box(store, after).prepareAddress(keysAt(after), resolved);
  await box(store, after).verification(resolved.ip);
  expect([L, p!, c!].map(id => store.get(key(id)))).toEqual([undefined, undefined, [after]]);
});

class FailingStore extends MemoryMailboxStorage {
  fail?: string;
  put(key: string, value: unknown, expires?: number): void { if (key === this.fail) throw Error('synthetic_write_failure'); super.put(key, value, expires); }
}

it('a failed transaction keeps every label whole; a retry and concurrent preparations finish without double counting', async () => {
  vi.spyOn(console, 'log').mockImplementation(() => {});
  const t = AFTER, keys = keysAt(t), labels = await Promise.all(['192.0.2.1', '192.0.2.2', '192.0.2.3'].map(label));
  const target = async (id: string) => (await keys.names(id))[0]!;
  const seed = (store: MemoryMailboxStorage) => labels.forEach((id, i) => {
    store.put(`adc:quota:member-ip:${id}`, Array(i + 1).fill(t), t + HOUR);
    store.put(`adc:cleanup-quota:ip:${id}`, [t], t + HOUR);
  });
  const expected = async () => (await Promise.all(labels.map(async (id, i) => [
    { key: `adc:cleanup-quota:ip:${await target(id)}`, value: [t] }, { key: `adc:quota:member-ip:${await target(id)}`, value: Array(i + 1).fill(t) },
  ]))).flat().sort((a, b) => a.key < b.key ? -1 : 1);
  const all = (store: MailboxStorage) => [...store.scan<number[]>('adc:cleanup-quota:', 100), ...store.scan<number[]>('adc:quota:', 100)];
  const keyed = (await requestDeviceAddress(keys, '198.51.100.9')).ip, address = (await savedDeviceAddress(keys, keyed))!;
  // A write failure in one label rolls back that label only; the error reaches the caller.
  const failing = new FailingStore(), box = new AddCodeRendezvous(failing, () => t);
  seed(failing);
  failing.fail = `adc:cleanup-quota:ip:${await target(labels[1]!)}`;
  await expect(box.prepareAddress(keys, address)).rejects.toThrow('synthetic_write_failure');
  // Each label is either fully moved or fully in place; the failed one is untouched.
  const failed = labels[1]!, legacyRows = (id: string) => [`adc:quota:member-ip:${id}`, `adc:cleanup-quota:ip:${id}`].map(k => failing.get(k));
  expect([legacyRows(failed), failing.get(`adc:quota:member-ip:${await target(failed)}`)]).toEqual([[[t, t], [t]], undefined]);
  for (const id of labels) expect(legacyRows(id).filter(v => v === undefined).length % 2).toBe(0);
  failing.fail = undefined;
  await new AddCodeRendezvous(failing, () => t).prepareAddress(keys, address);
  expect(all(failing)).toEqual(await expected());
  // Interleaved preparations (two keyed, one with a known label) move each label once.
  const store = new MemoryMailboxStorage(), open = () => new AddCodeRendezvous(store, () => t);
  seed(store);
  await Promise.all([open().prepareAddress(keys, address), open().prepareAddress(keysAt(t), address),
    open().prepareAddress(keys, (await savedDeviceAddress(keys, labels[2]!))!)]);
  expect(all(store)).toEqual(await expected());
});

it('refuses without moving anything when the key phase moves, a legacy key is not a label, or work keeps arriving', async () => {
  vi.spyOn(console, 'log').mockImplementation(() => {});
  const L = await label(IP), store = new MemoryMailboxStorage(), legacy = `adc-read:quota:member-ip:${L}`;
  store.put(legacy, [BEFORE], BEFORE + 10 * MINUTE);
  const before = store.scan('', 100);
  let t = CUT * 1000 - 1;
  const keys = deviceAddressKeys(rotation, () => t), address = (await savedDeviceAddress(keys, (await requestDeviceAddress(keys, '198.51.100.9')).ip))!;
  const pending = new AddCodeReadMailbox(store, () => t).prepareAddress(keys, address);
  t++; // the cutover passes while names are derived
  await expect(pending).rejects.toMatchObject({ code: 'temporarily_unavailable', status: 503 });
  expect(store.scan('', 100)).toEqual(before);
  // A key in the legacy range that is not a label; a legacy row that is not an attempt list.
  for (const odd of [[['adc-read:quota:verify-ip:0bad', [BEFORE]]], [[legacy, [BEFORE]], [`adc-read:quota:verify-ip:${L}`, { times: [BEFORE] }]]] as const) {
    const store = new MemoryMailboxStorage();
    for (const [key, value] of odd) store.put(key, value);
    const rows = store.scan('', 100);
    await expect(new AddCodeReadMailbox(store, () => BEFORE).prepareAddress(keysAt(BEFORE), address)).rejects.toThrow('incompatible_address_quota');
    expect(store.scan('', 100)).toEqual(rows);
  }
  // Rows that keep arriving cannot hold a caller past capacity / 64 + bucket count pages.
  const busy = new MemoryMailboxStorage(), bucket = [['q:', 'a', MINUTE]] as const;
  const fill = () => busy.put(`q:a:${randomHex(32)}`, [AFTER]);
  for (let i = 0; i < 64; i++) fill();
  let handOffs = 0;
  await expect(prepareDeviceAddress(busy, bucket, 64, keysAt(AFTER), address, retired => {
    handOffs++; handOffAddressQuota(busy, AFTER, bucket, retired); fill();
  })).rejects.toMatchObject({ code: 'temporarily_unavailable' });
  expect(handOffs).toBe(2 * 64);
});

it('refuses a stale selection on a store without legacy rows, at both owners and adapters; a current one prepares', async () => {
  vi.spyOn(console, 'log').mockImplementation(() => {});
  const owners = { origin: AddCodeRendezvous, member: AddCodeReadMailbox };
  for (const [name, Owner] of Object.entries(owners)) {
    const run = async (store: MailboxStorage) => {
      let t = CUT * 1000 - 1;
      // Resolved before the cutover: one name, which a fresh selection would refuse.
      const keys = deviceAddressKeys(rotation, () => t), address = (await savedDeviceAddress(keys, (await requestDeviceAddress(keys, IP)).ip))!;
      const owner = new Owner(store, () => t), rows = store.scan('', 100);
      t++; // the overlap starts before preparation
      const stale = await owner.prepareAddress(keys, address).then(() => 'prepared', (e: { code?: string; status?: number }) => `${e.code} ${e.status}`);
      const unchanged = JSON.stringify(store.scan('', 100)) === JSON.stringify(rows);
      const fresh = keysAt(t), current = (await savedDeviceAddress(fresh, (await requestDeviceAddress(fresh, IP)).ip))!;
      return { stale, unchanged, current: await owner.prepareAddress(fresh, current).then(() => 'prepared') };
    };
    const expected = { stale: 'temporarily_unavailable 503', unchanged: true, current: 'prepared' };
    expect(await run(new MemoryMailboxStorage()), `${name} memory`).toEqual(expected);
    expect(await sqlObject(open => run(open())), `${name} sql`).toEqual(expected);
  }
});

type Trace = { query: string; bindings: unknown[]; cursor: SqlStorageCursor<Record<string, SqlStorageValue>> };
const traced = (sql: SqlStorage, log: Trace[]) => ({
  exec(query: string, ...bindings: SqlStorageValue[]) { const cursor = sql.exec(query, ...bindings); log.push({ query, bindings, cursor }); return cursor; },
}) as unknown as SqlStorage;
const BIG = Array.from({ length: 1200 }, (_, i) => AFTER - i);
type Bucket = readonly [bucket: string, window: number];

/** Fills every prefix to its real capacity: `labels` legacy addresses in every
 * bucket (two equal attempts each, the row expiry a charge writes), then
 * filler counters (some with 1200 attempts) and two unrelated records. */
async function atCapacity(sql: SqlStorage, prefixes: Record<string, number>, buckets: readonly Bucket[], labels: number) {
  const store = new SqlMailboxStorage(sql, work => work()), legacy = await Promise.all(Array.from({ length: labels }, (_, i) => label(`198.51.${i >> 8}.${i & 255}`)));
  for (const [prefix, capacity] of Object.entries(prefixes)) {
    const mine = buckets.filter(([b]) => b.startsWith(prefix));
    for (const [bucket, window] of mine) for (const id of legacy) store.put(`${bucket}:${id}`, [AFTER - 1, AFTER - 1], AFTER - 1 + window);
    for (let i = labels * mine.length; i < capacity; i++) store.put(`${prefix}member-binding:gw-${i}`, i % 64 ? [AFTER] : BIG, AFTER + HOUR);
  }
  store.put(`adc:route:${randomHex(16)}`, { synthetic: true }, AFTER + HOUR);
  store.put(`adc7-bind:job:${legacy[0]}`, { synthetic: true });
  return legacy;
}

it('at full capacity discovery reads keys only, moves each legacy row once, and a later call costs one seek per bucket', async () => {
  vi.spyOn(console, 'log').mockImplementation(() => {});
  // 1500 addresses fill 7500 of the origin's 8192 counter rows (five kinds) and
  // 1500 cleanup rows; 1000 addresses fill 2000 of the member store's 2048.
  const owners: { prefixes: Record<string, number>; labels: number; open(s: MailboxStorage): AddCodeRendezvous | AddCodeReadMailbox; buckets: readonly Bucket[] }[] = [
    { prefixes: { 'adc:quota:': 8192, 'adc:cleanup-quota:': 8192 }, labels: 1500, open: (s: MailboxStorage) => new AddCodeRendezvous(s, () => AFTER),
      buckets: [['adc:quota:member-ip', HOUR], ['adc:quota:verify-ip', MINUTE], ['adc:quota:create-ip', HOUR], ['adc:quota:ticket-ip', HOUR], ['adc:quota:fetch-ip', HOUR], ['adc:cleanup-quota:ip', HOUR]] as const },
    { prefixes: { 'adc-read:quota:': 2048 }, labels: 1000, open: (s: MailboxStorage) => new AddCodeReadMailbox(s, () => AFTER),
      buckets: [['adc-read:quota:member-ip', 10 * MINUTE], ['adc-read:quota:verify-ip', MINUTE]] as const },
  ];
  for (const owner of owners) {
    const inBucket = (key: string) => owner.buckets.some(([b]) => key.startsWith(`${b}:`));
    const result = await sqlObject(async (_open, sql) => {
      const legacy = await atCapacity(sql, owner.prefixes, owner.buckets, owner.labels);
      const rows = () => sql.exec<{ key: string; value: string; expires: number | null }>('SELECT key,value,expires FROM e2e_mailbox ORDER BY key').toArray();
      const keys = keysAt(AFTER), names = new Map(await Promise.all(legacy.map(async id => [id, (await keys.names(id))[0]!] as const)));
      const address = (await savedDeviceAddress(keys, (await requestDeviceAddress(keys, IP)).ip))!;
      const log: Trace[] = [], box = owner.open(new SqlMailboxStorage(traced(sql, log), work => work()));
      // Only the preparations are compared and traced, not the owner's first open.
      const before = rows();
      log.length = 0;
      await box.prepareAddress(keys, address);
      const first = log.splice(0);
      await box.prepareAddress(keys, address);
      const later = log.splice(0);
      // Every legacy row now has its newest name with the same value and expiry; every other row is byte-identical.
      const rename = (key: string) => { const id = key.slice(key.lastIndexOf(':') + 1); return inBucket(key) && names.has(id) ? key.slice(0, -id.length) + names.get(id) : key; };
      const moved = before.map(r => ({ ...r, key: rename(r.key) })).sort((a, b) => a.key < b.key ? -1 : 1);
      const counts = Object.fromEntries(Object.keys(owner.prefixes).map(p => [p, sql.exec<{ n: number }>('SELECT COUNT(*) AS n FROM e2e_mailbox WHERE key>=? AND key<?', p, p + String.fromCharCode(0xffff)).one().n]));
      const reads = first.filter(e => e.query.startsWith('SELECT value')).map(e => String(e.bindings[0]));
      const discovery = first.filter(e => e.query.startsWith('SELECT key FROM'));
      return {
        same: JSON.stringify(rows()) === JSON.stringify(moved), counts,
        // Point reads touch only the legacy rows and their targets, never a filler history or record.
        reads: reads.length, readsOutside: reads.filter(key => !inBucket(key)).length,
        other: [...first, ...later].filter(e => !/^(SELECT value|SELECT key FROM|INSERT INTO|DELETE FROM)/.test(e.query)).map(e => e.query),
        pages: discovery.length, pageRows: Math.max(...discovery.map(e => e.cursor.rowsRead)),
        later: later.map(e => [e.query, e.cursor.rowsRead]),
      };
    });
    const pages = Math.ceil(owner.labels / 64);
    expect(result).toMatchObject({ same: true, counts: owner.prefixes, readsOutside: 0, other: [] });
    // Each label's handoff reads its old and new row once per bucket.
    expect(result.reads).toBe(owner.labels * owner.buckets.length * 2);
    // One key query per page plus one final empty seek per bucket; within the stated bound.
    expect(result.pages).toBe(pages + owner.buckets.length);
    expect(result.pages).toBeLessThanOrEqual(Math.ceil(Object.values(owner.prefixes).reduce((a, b) => a + b) / 64) + owner.buckets.length);
    expect(result.pageRows).toBeLessThanOrEqual(64);
    // Afterwards: one index probe per bucket, reading at most the first key past its range.
    expect(result.later.map(([query]) => query)).toEqual(owner.buckets.map(() => 'SELECT key FROM e2e_mailbox WHERE key>=? AND key<? ORDER BY key LIMIT ?'));
    for (const [, read] of result.later) expect(read).toBeLessThanOrEqual(1);
  }
});

// Routes saved before the switch keep their creator's legacy form; publishing
// with the creator's keyed names must recognize that creator (#3239).
const RECORD = codeVectors.record, CODE_ORIGIN = RECORD.header.origin, OTHER_IP = '192.0.2.8';
/** The operation boundary as the gateway runs it: the origin readied, then the prepared `ip`. */
const prepared = async (box: AddCodeRendezvous, ip: string | null, keys = keysAt(OVERLAP)) => preparedDeviceAddress(box, keys, await requestDeviceAddress(keys, ip));
const creations = (store: MailboxStorage) => Object.fromEntries(store.scan<number[]>('adc:quota:create-ip:', 16).map(r => [r.key.slice('adc:quota:create-ip:'.length), r.value.length]));
const rawMissing = (store: MailboxStorage) => store.scan('adc', 8192).filter(r => r.key.endsWith(':unknown')).map(r => r.key);
const sorted = (names: readonly string[]) => ({ ids: [...names].sort() });

it('publishing a manual route with a legacy creator charges that creator no second creation and saves its keyed names', async () => {
  vi.spyOn(console, 'log').mockImplementation(() => {});
  const publish = async (creator: string, publisher: string | null) => {
    const store = new MemoryMailboxStorage(), box = new AddCodeRendezvous(store, () => codeVectors.now), ticket = randomHex(16);
    // Registered before the switch: the creator's legacy form is charged and saved.
    await box.member({ type: 'add_code_ticket_register', ticket_id: ticket, header: RECORD.header }, { ...principal(creator), binding: 'gw-route' }, CODE_ORIGIN);
    const ip = await prepared(box, publisher);
    await box.member({ type: 'add_code_put', record: RECORD }, { ...principal(ip), binding: 'gw-route', connector: false, admin: true }, CODE_ORIGIN);
    return { saved: store.get<{ creationIp: AddressIds }>(`adc:route:${ticket}`)!.creationIp, creations: creations(store), raw: rawMissing(store) };
  };
  const keys = keysAt(OVERLAP), L = await label(IP), [p, c] = await keys.names(L), [op, oc] = await keys.names(await label(OTHER_IP));
  const [mp, mc] = await keys.names(await label('unknown'));
  // The same address: its one creation moved to the newest name; nothing more is charged.
  expect(await publish(L, IP)).toEqual({ saved: sorted([p!, c!]), creations: { [c!]: 1 }, raw: [] });
  // A socket without a saved address charged and saved the raw missing address.
  expect(await publish('unknown', null)).toEqual({ saved: sorted([mp!, mc!]), creations: { [mc!]: 1 }, raw: [] });
  // A different publisher pays creation on every active name; the saved creator stays the creator.
  expect(await publish(L, OTHER_IP)).toEqual({ saved: sorted([p!, c!]), creations: { [L]: 1, [op!]: 1, [oc!]: 1 }, raw: [] });
});

it('publishing an r6/r7 group with a legacy creator charges that creator no second creation and saves keyed names on both routes', async () => {
  vi.spyOn(console, 'log').mockImplementation(() => {});
  const frame = (type: string) => structuredClone(autoVectors.frames.find(f => f.value.type === type)!.value);
  const origin = autoVectors.route.r7.header.origin, route = autoVectors.route;
  const publish = async (creator: string, publisher: string | null) => {
    const store = new MemoryMailboxStorage(), open = () => new AddAutoRendezvous(store, () => route.issued);
    const p = { binding: route.binding, endpoint: core.predecessor.body.connector.id, connector: true, admin: false };
    open().control(p.binding, { generation: 1, connection: 'synthetic', mode: 'creation', terminal: true });
    await open().member(frame('add_auto_group_register'), { ...p, ip: creator }, origin);
    const ip = await prepared(open(), publisher);
    await open().member(frame('add_auto_group_put'), { ...p, endpoint: route.requester.id, connector: false, admin: true, ip }, origin);
    const saved = [`adc:route:${route.r6.ticket_id}`, `adc7:route:${route.r7.ticket_id}`].map(key => store.get<{ creationIp: AddressIds }>(key)!.creationIp);
    return { saved, creations: creations(store), raw: rawMissing(store) };
  };
  const keys = keysAt(OVERLAP), L = await label(IP), [p, c] = await keys.names(L), [op, oc] = await keys.names(await label(OTHER_IP));
  const [mp, mc] = await keys.names(await label('unknown'));
  // Registration charged one creation per route under the creator's legacy form.
  expect(await publish(L, IP)).toEqual({ saved: [sorted([p!, c!]), sorted([p!, c!])], creations: { [c!]: 2 }, raw: [] });
  expect(await publish('unknown', null)).toEqual({ saved: [sorted([mp!, mc!]), sorted([mp!, mc!])], creations: { [mc!]: 2 }, raw: [] });
  expect(await publish(L, OTHER_IP)).toEqual({ saved: [sorted([p!, c!]), sorted([p!, c!])], creations: { [L]: 2, [op!]: 2, [oc!]: 2 }, raw: [] });
});

it('a key phase that moves between preparation and charge is refused content-free and charges nothing', async () => {
  vi.spyOn(console, 'log').mockImplementation(() => {});
  let t = CUT * 1000 - 1;
  const keys = deviceAddressKeys(rotation, () => t), store = new MemoryMailboxStorage(), box = new AddCodeRendezvous(store, () => codeVectors.now);
  const ip = await prepared(box, IP, keys), ticket = randomHex(16);
  await box.member({ type: 'add_code_ticket_register', ticket_id: ticket, header: RECORD.header }, { ...principal(ip), binding: 'gw-route' }, CODE_ORIGIN);
  const before = store.scan('adc', 8192);
  // The overlap starts after preparation, before the publication and the verification charge.
  t++;
  const outcome = (work: () => Promise<unknown>) => work().then(() => 'admitted', (e: { code?: string; status?: number; message?: string }) => ({ code: e.code, status: e.status, message: e.message }));
  const refusal = { code: 'temporarily_unavailable', status: 503, message: 'temporarily_unavailable' };
  expect(await outcome(() => box.member({ type: 'add_code_put', record: RECORD }, { ...principal(ip), binding: 'gw-route', connector: false, admin: true }, CODE_ORIGIN))).toEqual(refusal);
  expect(await outcome(() => box.verification(ip))).toEqual(refusal);
  expect(store.scan('adc', 8192)).toEqual(before);
  // A fresh preparation in the new phase is admitted.
  expect(await outcome(async () => box.verification(await prepared(box, IP, deviceAddressKeys(rotation, () => t))))).toBe('admitted');
});

it('hands the raw missing-address rows of both stores to the keyed missing-address name, only for that address', async () => {
  vi.spyOn(console, 'log').mockImplementation(() => {});
  const t = OVERLAP, keys = keysAt(t), [, missing] = await keys.names(await label('unknown'));
  const owners = [
    { open: (s: MailboxStorage) => new AddCodeRendezvous(s, () => t), buckets: [['adc:quota:member-ip', HOUR], ['adc:quota:create-ip', HOUR], ['adc:cleanup-quota:ip', HOUR]] as const },
    { open: (s: MailboxStorage) => new AddCodeReadMailbox(s, () => t), buckets: [['adc-read:quota:member-ip', 10 * MINUTE]] as const },
  ];
  for (const owner of owners) for (const keyedOnly of [false, true]) {
    const store = new MemoryMailboxStorage(), box = owner.open(store), history = [t - 1, t];
    for (const [bucket, window] of owner.buckets) store.put(`${bucket}:unknown`, history, t + window);
    const rows = () => owner.buckets.map(([bucket]) => [store.get(`${bucket}:unknown`), store.get(`${bucket}:${missing}`)]);
    // Another address never charges them, so it leaves them in place.
    await box.prepareAddress(keys, await requestDeviceAddress(keys, IP));
    expect(rows(), `${keyedOnly}`).toEqual(owner.buckets.map(() => [history, undefined]));
    // The missing address, with its label (a fresh request) or with keyed names only (an RPC or saved socket).
    const fresh = await requestDeviceAddress(keys, null);
    await box.prepareAddress(keys, keyedOnly ? (await savedDeviceAddress(keys, fresh.ip))! : fresh);
    expect(rows(), `${keyedOnly}`).toEqual(owner.buckets.map(() => [undefined, history]));
  }
});
