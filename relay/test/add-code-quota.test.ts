// SPDX-License-Identifier: MIT
import { env, runInDurableObject } from 'cloudflare:test';
import { afterEach, expect, it, vi } from 'vitest';
import { chargeAddCodeQuota, currentAddress, handOffAddressQuota, requireAddCodeQuota, sameAddress, type AddCodeQuotaScope, type AddressIds } from '../src/mailbox/add-code-quota';
import { AddAutoBinding } from '../src/mailbox/add-auto-binding';
import { MemoryMailboxStorage, SqlMailboxStorage, type MailboxStorage } from '../src/mailbox/storage';
import { AddCodeReadMailbox } from '../src/mailbox/add-code-read';
import { fixture, identity } from './mailbox-fixture';
import { randomHex } from '../src/mailbox/wire';
import { AddCodeRendezvous } from '../src/mailbox/add-code';
import vectors from '../../protocol/vectors/trusted-add-code-v1.json';

afterEach(() => vi.restoreAllMocks());
it('capacity refusals preserve 429 and log only a fixed scope at their owning boundary', () => {
  const logs = vi.spyOn(console, 'log').mockImplementation(() => {});
  const scopes: AddCodeQuotaScope[] = ['admission_fence', 'route_capacity', 'live_capacity', 'live_binding', 'live_account', 'ticket_attempts', 'ticket_queue', 'read_queue', 'notice_capacity', 'status_capacity', 'plan_capacity', 'origin_capacity', 'mailbox_socket_capacity', 'read_socket_capacity'];
  for (const scope of scopes) {
    expect(() => requireAddCodeQuota(false, scope)).toThrow('quota_exceeded');
    expect(JSON.parse(String(logs.mock.calls.at(-1)![0]))).toEqual({ code: 'add_code.quota.blocked', scope, channel: 'mutation_recovery', errorType: 'MailboxError', errorCode: 'quota_exceeded' });
  }
  requireAddCodeQuota(true, 'ticket_queue');
  expect(logs).toHaveBeenCalledTimes(scopes.length);
});
it('empty work reads cannot exhaust the admission reserved for route registration', async () => {
  vi.spyOn(console, 'log').mockImplementation(() => {});
  const f = await fixture(), joiner = await identity(), now = Date.now();
  f.a.device.admin = true;
  const reads = new AddCodeReadMailbox(new MemoryMailboxStorage(), () => now);
  const session = { id: randomHex(16), connection: randomHex(16), origin: 'https://relay.test', subject: f.connector.device.id, endpoint: f.connector.device.id, binding: f.binding, provider: 'device-key' as const, epoch: 1, listHash: randomHex(32), expires: now + 600000 };
  const member = (frame: unknown) => reads.member(frame, session, f.list, () => {}, 'synthetic-ip', true);
  for (let i = 0; i < 80; i++) await member({ type: 'add_code_read_poll', limit: 8 });
  await expect(member({ type: 'add_code_read_poll', limit: 8 })).rejects.toThrow('quota_exceeded');
  const frame = { type: 'add_code_status_register', route: { pair_id: randomHex(16), offer_hash: randomHex(32), issued: now, expires: now + 600000, requester: f.a.device, joiner: joiner.device, transcript_hash: null } };
  for (let i = 0; i < 40; i++) await member(frame);
  await expect(member(frame)).rejects.toThrow('quota_exceeded');
});
it('a legacy connector retains its original ten-minute empty-read allowance', async () => {
  vi.spyOn(console, 'log').mockImplementation(() => {});
  const f = await fixture();
  let now = Date.now();
  const reads = new AddCodeReadMailbox(new MemoryMailboxStorage(), () => now);
  const session = { id: randomHex(16), connection: randomHex(16), origin: 'https://relay.test', subject: f.connector.device.id, endpoint: f.connector.device.id, binding: f.binding, provider: 'device-key' as const, epoch: 1, listHash: randomHex(32), expires: now + 600000 };
  for (let i = 0; i < 420; i++) {
    await expect(reads.member({ type: 'add_code_read_poll', limit: 8 }, session, f.list, () => {}, 'synthetic-ip')).resolves.toEqual({ type: 'add_code_read_requests', requests: [] });
    now += 1000;
  }
});
it('reserves mutation/recovery capacity inside the unchanged shared ceiling and logs a fixed scope once', () => {
  const logs = vi.spyOn(console, 'log').mockImplementation(() => {}), store = new MemoryMailboxStorage();
  const charge = (reserve: boolean) => chargeAddCodeQuota(store, 1000000, 'q:PRIVATE_ID_CANARY', 'q:', [[120, 60000], [600, 3600000]], 'member_binding', reserve);
  for (let i = 0; i < 80; i++) charge(true);
  expect(() => charge(true)).toThrow('quota_exceeded');
  for (let i = 0; i < 40; i++) charge(false);
  expect(() => charge(false)).toThrow('quota_exceeded');
  expect(logs).toHaveBeenCalledTimes(2);
  expect(logs.mock.calls.map(([line]) => JSON.parse(line))).toEqual([
    { code: 'add_code.quota.blocked', scope: 'member_binding', channel: 'observation', errorType: 'MailboxError', errorCode: 'quota_exceeded' },
    { code: 'add_code.quota.blocked', scope: 'member_binding', channel: 'mutation_recovery', errorType: 'MailboxError', errorCode: 'quota_exceeded' },
  ]);
  expect(JSON.stringify(logs.mock.calls)).not.toContain('PRIVATE_ID_CANARY');
});

it('a backward clock cannot refill the shared budget', () => {
  vi.spyOn(console, 'log').mockImplementation(() => {});
  const store = new MemoryMailboxStorage();
  for (let i = 0; i < 6; i++) chargeAddCodeQuota(store, 1000000, 'q:key', 'q:', [[6, 60000]], 'ticket');
  expect(() => chargeAddCodeQuota(store, 1, 'q:key', 'q:', [[6, 60000]], 'ticket')).toThrow('quota_exceeded');
  chargeAddCodeQuota(store, 1060000, 'q:key', 'q:', [[6, 60000]], 'ticket');
});

it('a failed work wake reports unknown and leaves the exact ticket available after reconnect', async () => {
  const logs = vi.spyOn(console, 'log').mockImplementation(() => {}), store = new MemoryMailboxStorage();
  const wake = vi.fn(async () => { throw Error('PRIVATE_ERROR_CANARY'); });
  const box = new AddCodeRendezvous(store, () => vectors.now, wake), record = vectors.record;
  const origin = record.header.origin, ticket = randomHex(16);
  const principal = { binding: 'gw-wake', endpoint: randomHex(16), connector: true, admin: true, ip: 'synthetic' };
  await box.member({ type: 'add_code_ticket_register', ticket_id: ticket, header: record.header }, principal, origin);
  await box.member({ type: 'add_code_put', record }, principal, origin);
  const packet = { header: { extension: 'trusted_add_code_v1', revision: 6, origin, ticket_id: ticket, request_id: randomHex(16) }, enc: randomHex(32), ciphertext: 'bd'.repeat(4112) };
  expect(await box.ticket(packet, origin, 'reader')).toEqual({ pending: true });
  expect(wake).toHaveBeenCalledOnce();
  expect(logs.mock.calls.map(([line]) => JSON.parse(String(line)))).toContainEqual({
    code: 'add_code.work.degraded', errorType: 'Error', errorCode: 'work_wake_unknown',
  });
  expect(JSON.stringify(logs.mock.calls)).not.toContain('PRIVATE_ERROR_CANARY');
  const reopened = new AddCodeRendezvous(store, () => vectors.now);
  expect(await reopened.member({ type: 'add_code_ticket_poll', ticket_id: ticket }, principal, origin)).toMatchObject({ packets: [{ packet }] });
});

const MINUTE = 60_000, HOUR = 60 * MINUTE, OLD = 'synthetic-old', NEW = 'synthetic-new', retired = { from: OLD, to: NEW };
const rows = (store: MemoryMailboxStorage, prefix = 'q:') => store.scan<number[]>(prefix, 100);
const quotaError = (work: () => Promise<unknown>) => work().then(() => undefined, (error: { code?: string }) => error.code);

it('a singleton identifier set keeps the single-string rows, expiries and decisions', () => {
  vi.spyOn(console, 'log').mockImplementation(() => {});
  const limits: [number, number][] = [[3, MINUTE], [5, 60 * MINUTE]];
  const run = (charge: (store: MemoryMailboxStorage, now: number) => void) => {
    const store = new MemoryMailboxStorage(), decisions: boolean[] = [];
    for (const now of [1000000, 1000000, 1000001, 1000002, 1061000, 1061001, 1061002, 1200000]) {
      try { charge(store, now); decisions.push(true); } catch { decisions.push(false); }
    }
    return { decisions, rows: rows(store), expired: [4661000, 4661001].map(t => store.expired(t, 10)) };
  };
  const legacy = run((store, now) => chargeAddCodeQuota(store, now, 'q:member-ip:synthetic', 'q:', limits, 'member_ip'));
  expect(legacy.decisions).toEqual([true, true, true, false, true, true, false, false]);
  expect(legacy.expired).toEqual([[], ['q:member-ip:synthetic']]);
  for (const ip of ['synthetic', { ids: ['synthetic'] }, { ids: ['synthetic', 'synthetic'] }] as AddressIds[]) {
    expect(run((store, now) => chargeAddCodeQuota(store, now, { kind: 'member-ip', ip }, 'q:', limits, 'member_ip'))).toEqual(legacy);
  }
});

/** Old alone at 29/30, handoff, then the new name alone through the window. */
async function handedOffWindow(open: () => MailboxStorage, start: number) {
  let clock = start;
  const box = () => new AddCodeRendezvous(open(), () => clock);
  for (let i = 0; i < 29; i++) await box().verification(OLD);
  box().handOffAddress(retired);
  const decisions: (string | undefined)[] = [];
  for (const t of [start, start, start + MINUTE - 1, start + MINUTE]) { clock = t; decisions.push(await quotaError(() => box().verification({ ids: [NEW] }))); }
  const handedOff = { decisions, old: open().get(`adc:quota:verify-ip:${OLD}`), current: open().get(`adc:quota:verify-ip:${NEW}`) };
  // The untranslated old name is a different address with a fresh counter.
  await box().verification(OLD);
  return { ...handedOff, raw: open().get(`adc:quota:verify-ip:${OLD}`) };
}

it('a handed-off history keeps its remaining allowance through the window, then the new name stands alone', async () => {
  vi.spyOn(console, 'log').mockImplementation(() => {});
  const start = 1000000, expected = { decisions: [undefined, 'quota_exceeded', 'quota_exceeded', undefined], old: undefined, current: [start + MINUTE], raw: [start + MINUTE] };
  // The previous failure: without the handoff the new name alone starts over.
  const fresh = new MemoryMailboxStorage(), box = new AddCodeRendezvous(fresh, () => start);
  for (let i = 0; i < 29; i++) await box.verification(OLD);
  for (let i = 0; i < 2; i++) await box.verification({ ids: [NEW] });
  const memory = new MemoryMailboxStorage();
  expect(await handedOffWindow(() => memory, start)).toEqual(expected);
  // The same decisions on DO SQLite, reopened for every step.
  const stub = env.GATEWAY_RELAY.getByName(`quota-handoff-${randomHex(8)}`);
  const result = await runInDurableObject(stub, (_instance, state) =>
    handedOffWindow(() => new SqlMailboxStorage(state.storage.sql, work => state.storage.transactionSync(work)), start));
  expect(result).toEqual(expected);
});

it('each owner hands off only its own store; at 239/240 exactly one later charge is admitted in either order', async () => {
  vi.spyOn(console, 'log').mockImplementation(() => {});
  const now = 1000000, origin = 'https://relay.test', NEXT = 'synthetic-next';
  // The old connection saved the legacy string before the handoff; the caller
  // translates it at use. The new connection holds two overlapping active ids.
  const saved: { ip: AddressIds } = { ip: OLD };
  const woken = () => currentAddress(saved.ip, retired), fresh = (): AddressIds => ({ ids: [NEW, NEXT] });
  const fill = (store: MailboxStorage, prefix: string, longest: number) => {
    for (let i = 0; i < 239; i++) chargeAddCodeQuota(store, now, `${prefix}member-ip:${OLD}`, prefix, [[240, MINUTE], [1200, longest]], 'member_ip');
  };
  const principal = (ip: AddressIds) => ({ binding: `gw-${randomHex(4)}`, endpoint: randomHex(16), connector: true, admin: false, ip });
  for (const order of [[woken, fresh], [fresh, woken]]) {
    const member = new MemoryMailboxStorage(), central = new MemoryMailboxStorage();
    fill(member, 'adc-read:quota:', 10 * MINUTE); fill(central, 'adc:quota:', HOUR);
    new AddCodeReadMailbox(member, () => now).handOffAddress(retired);
    const reads = new AddAutoBinding(member, () => now);
    expect(order.map(ip => { try { reads.work(principal(ip())); return 'ok'; } catch (error) { return (error as { code?: string }).code; } })).toEqual(['ok', 'quota_exceeded']);
    // A local handoff did not update the other owner.
    expect(central.get(`adc:quota:member-ip:${OLD}`)).toHaveLength(239);
    expect(central.get(`adc:quota:member-ip:${NEW}`)).toBeUndefined();
    const box = new AddCodeRendezvous(central, () => now);
    box.handOffAddress(retired);
    const poll = (ip: AddressIds) => quotaError(() => box.member({ type: 'add_code_ticket_poll', ticket_id: randomHex(16) }, principal(ip), origin));
    const decisions = [await poll(order[0]!()), await poll(order[1]!())];
    expect(decisions[0]).not.toBe('quota_exceeded'); expect(decisions[1]).toBe('quota_exceeded');
    expect([member.get(`adc-read:quota:member-ip:${NEW}`), central.get(`adc:quota:member-ip:${NEW}`)]).toEqual([Array(240).fill(now), Array(240).fill(now)]);
    // Only an admitted new connection charges its second id; a refused one writes nothing.
    const next = order[0] === fresh ? [now] : undefined;
    expect([member.get(`adc-read:quota:member-ip:${NEXT}`), central.get(`adc:quota:member-ip:${NEXT}`)]).toEqual([next, next]);
    // Sending the untouched old name to the raw singleton path opens a new counter.
    reads.work(principal(OLD));
    expect(member.get(`adc-read:quota:member-ip:${OLD}`)).toEqual([now]);
  }
});

it('the handoff moves exactly the address rows the real wrappers write, with their expiries, and nothing else', async () => {
  vi.spyOn(console, 'log').mockImplementation(() => {});
  const rename = (key: string) => key.replace(`:${OLD}`, `:${NEW}`);
  const check = async (store: MemoryMailboxStorage, prefixes: string[], expectedKeys: string[], times: number[], handOff: () => void) => {
    const unrelated = [[`adc7-bind:job:${OLD}`, { synthetic: true }], [`${prefixes[0]}member-ip:synthetic-other`, [times[0]]]] as const;
    for (const [key, value] of unrelated) store.put(key, value);
    const named = (id: string) => prefixes.flatMap(p => store.scan<number[]>(p, 100)).filter(r => r.key.endsWith(`:${id}`)).sort((a, b) => a.key < b.key ? -1 : 1);
    const before = named(OLD), expiries = times.map(t => store.expired(t, 100).map(rename).sort());
    expect(before.map(r => r.key)).toEqual(expectedKeys);
    const scan = vi.spyOn(store, 'scan');
    handOff();
    expect(scan).not.toHaveBeenCalled(); scan.mockRestore();
    expect(named(OLD)).toEqual([]);
    expect(named(NEW)).toEqual(before.map(r => ({ key: rename(r.key), value: r.value })));
    expect(times.map(t => store.expired(t, 100).sort())).toEqual(expiries);
    for (const [key, value] of unrelated) expect(store.get(key)).toEqual(value);
  };
  const now = vectors.now, origin = vectors.record.header.origin, central = new MemoryMailboxStorage(), box = new AddCodeRendezvous(central, () => now);
  const p = { binding: 'gw-kinds', endpoint: randomHex(16), connector: true, admin: false, ip: OLD };
  await box.member({ type: 'add_code_ticket_register', ticket_id: randomHex(16), header: vectors.record.header }, p, origin);
  await box.verification(OLD);
  await quotaError(() => box.fetch({}, OLD));
  await quotaError(() => box.ticket({}, origin, OLD));
  await quotaError(() => box.member({ type: 'add_code_delete', locator: 'not-a-locator', record_hash: '' }, p, origin));
  await check(central, ['adc:quota:', 'adc:cleanup-quota:'], ['adc:cleanup-quota:ip', 'adc:quota:create-ip', 'adc:quota:fetch-ip', 'adc:quota:member-ip', 'adc:quota:ticket-ip', 'adc:quota:verify-ip'].map(k => `${k}:${OLD}`),
    [now + MINUTE - 1, now + MINUTE, now + HOUR - 1, now + HOUR], () => box.handOffAddress(retired));
  const member = new MemoryMailboxStorage(), reads = new AddCodeReadMailbox(member, () => now);
  await quotaError(() => reads.request({}, 'gw-kinds', OLD));
  new AddAutoBinding(member, () => now).work(p);
  await check(member, ['adc-read:quota:'], [`adc-read:quota:member-ip:${OLD}`, `adc-read:quota:verify-ip:${OLD}`],
    [now + MINUTE - 1, now + MINUTE, now + 10 * MINUTE - 1, now + 10 * MINUTE], () => reads.handOffAddress(retired));
});

it('a handoff keeps multiplicity, remaining lifetime and the destination, repeats safely and needs no spare row', () => {
  vi.spyOn(console, 'log').mockImplementation(() => {});
  const now = 1000000, buckets = [['q:', 'a', MINUTE], ['q:', 'b', HOUR]] as const;
  const store = new MemoryMailboxStorage(), handOff = () => handOffAddressQuota(store, now, buckets, retired);
  // One expired, two equal and one future (backward clock) attempt; the used
  // destination has an equal timestamp of its own; bucket b has fully expired.
  store.put(`q:a:${OLD}`, [now - MINUTE, now - 5, now - 5, now + 7], now + 7 + MINUTE);
  store.put(`q:a:${NEW}`, [now - 5, now - 2], now - 2 + MINUTE);
  store.put(`q:b:${OLD}`, [now - HOUR], now);
  handOff();
  expect(rows(store)).toEqual([{ key: `q:a:${NEW}`, value: [now - 5, now - 2, now - 5, now - 5, now + 7] }]);
  expect([store.expired(now + 6 + MINUTE, 10), store.expired(now + 7 + MINUTE, 10)]).toEqual([[], [`q:a:${NEW}`]]);
  handOff();
  expect(rows(store)).toEqual([{ key: `q:a:${NEW}`, value: [now - 5, now - 2, now - 5, now - 5, now + 7] }]);
  // At prefix capacity a rename still fits, and the moved name keeps charging.
  const full = new MemoryMailboxStorage(), limits: [number, number][] = [[30, MINUTE]];
  chargeAddCodeQuota(full, now, `q:a:${OLD}`, 'q:', limits, 'member_ip', false, 2);
  chargeAddCodeQuota(full, now, 'q:other', 'q:', limits, 'member_ip', false, 2);
  handOffAddressQuota(full, now, buckets, retired);
  chargeAddCodeQuota(full, now, { kind: 'a', ip: { ids: [NEW] } }, 'q:', limits, 'member_ip', false, 2);
  expect(rows(full)).toEqual([{ key: `q:a:${NEW}`, value: [now, now] }, { key: 'q:other', value: [now] }]);
  for (const mapping of [{ from: OLD, to: OLD }, { from: '', to: NEW }, { from: OLD, to: '' }]) {
    expect(() => handOffAddressQuota(full, now, buckets, mapping)).toThrow('invalid_address_ids');
  }
});

it('a handoff of incompatible rows or with a failed write changes nothing, also inside a caller transaction', () => {
  class FailingStore extends MemoryMailboxStorage {
    fail?: string;
    put(key: string, value: unknown, expires?: number): void { if (key === this.fail) throw Error('synthetic_write_failure'); super.put(key, value, expires); }
    delete(key: string): void { if (key === this.fail) throw Error('synthetic_write_failure'); super.delete(key); }
  }
  const now = 1000000, buckets = [['q:', 'a', MINUTE], ['q:', 'b', MINUTE]] as const;
  for (const [key, value] of [[`q:a:${NEW}`, null], [`q:a:${NEW}`, ['x']], [`q:b:${OLD}`, { times: [now] }], [`q:b:${NEW}`, [Number.NaN]]] as const) {
    const store = new FailingStore();
    store.put(`q:a:${OLD}`, [now], now + MINUTE); store.put(`q:b:${OLD}`, [now], now + MINUTE); store.put(key, value);
    const before = rows(store);
    expect(() => handOffAddressQuota(store, now, buckets, retired)).toThrow('incompatible_address_quota');
    expect(rows(store)).toEqual(before);
  }
  for (const fail of [`q:b:${NEW}`, `q:b:${OLD}`]) {
    const store = new FailingStore();
    store.put(`q:a:${OLD}`, [now], now + MINUTE); store.put(`q:b:${OLD}`, [now - 1, now], now + MINUTE);
    const before = rows(store);
    store.fail = fail;
    expect(() => handOffAddressQuota(store, now, buckets, retired)).toThrow('synthetic_write_failure');
    expect(rows(store)).toEqual(before);
    store.transaction(() => { store.put('q:outer', 1); try { handOffAddressQuota(store, now, buckets, retired); } catch { /* the caller continues */ } });
    expect(rows(store)).toEqual([...before, { key: 'q:outer', value: 1 }]);
  }
});

it('a full bucket refuses the whole address charge without partial updates', () => {
  vi.spyOn(console, 'log').mockImplementation(() => {});
  const store = new MemoryMailboxStorage(), now = 1000000, limits: [number, number][] = [[6, MINUTE]];
  for (let i = 0; i < 6; i++) chargeAddCodeQuota(store, now, 'q:ticket-ip:b', 'q:', limits, 'ticket_ip');
  chargeAddCodeQuota(store, now, 'q:ticket-ip:a', 'q:', limits, 'ticket_ip');
  const before = rows(store);
  for (const ip of [{ ids: ['a', 'c', 'b'] }, { ids: ['c', 'b'] }]) {
    expect(() => chargeAddCodeQuota(store, now, { kind: 'ticket-ip', ip }, 'q:', limits, 'ticket_ip')).toThrow('quota_exceeded');
  }
  expect(rows(store)).toEqual(before);
});

it('duplicate and reordered aliases charge each distinct bucket once under its own name', () => {
  const now = 1000000, limits: [number, number][] = [[30, MINUTE]];
  const charge = (ip: AddressIds) => { const store = new MemoryMailboxStorage(); chargeAddCodeQuota(store, now, { kind: 'member-ip', ip }, 'q:', limits, 'member_ip'); return rows(store); };
  const expected = [{ key: 'q:member-ip:x', value: [now] }, { key: 'q:member-ip:y', value: [now] }];
  expect(charge({ ids: ['y', 'x', 'y'] })).toEqual(expected);
  // An active name with live attempts is charged with the others, not summed.
  const active = new MemoryMailboxStorage();
  chargeAddCodeQuota(active, now - 1, 'q:member-ip:x', 'q:', limits, 'member_ip');
  chargeAddCodeQuota(active, now, { kind: 'member-ip', ip: { ids: ['y', 'x', 'y', 'x'] } }, 'q:', limits, 'member_ip');
  expect(rows(active)).toEqual([{ key: 'q:member-ip:x', value: [now - 1, now] }, { key: 'q:member-ip:y', value: [now] }]);
  // Transferred single-written history is never extended or recreated.
  const moved = new MemoryMailboxStorage();
  chargeAddCodeQuota(moved, now - 1, 'q:member-ip:x', 'q:', limits, 'member_ip');
  handOffAddressQuota(moved, now, [['q:', 'member-ip', MINUTE]], { from: 'x', to: 'y' });
  for (let i = 0; i < 2; i++) chargeAddCodeQuota(moved, now, { kind: 'member-ip', ip: { ids: ['y'] } }, 'q:', limits, 'member_ip');
  expect(rows(moved)).toEqual([{ key: 'q:member-ip:y', value: [now - 1, now, now] }]);
  // A string is one opaque identifier, never characters or a joined name.
  expect(charge('xy')).toEqual([{ key: 'q:member-ip:xy', value: [now] }]);
  for (const ip of [{ ids: [] }, { ids: ['a', 'b', 'c', 'd', 'e'] }, { ids: [''] }, { ids: 'xy' }, { ids: ['y'], history: ['x'] }] as unknown as AddressIds[]) {
    expect(() => charge(ip)).toThrow('invalid_address_ids');
  }
});

it('every new name must fit in the remaining prefix capacity; existing names still work at capacity', () => {
  vi.spyOn(console, 'log').mockImplementation(() => {});
  const store = new MemoryMailboxStorage(), now = 1000000, limits: [number, number][] = [[30, MINUTE]];
  const charge = (ip: AddressIds) => chargeAddCodeQuota(store, now, { kind: 'member-ip', ip }, 'q:', limits, 'member_ip', false, 3);
  chargeAddCodeQuota(store, now, 'q:other', 'q:', limits, 'member_ip', false, 3);
  charge('x');
  expect(() => charge({ ids: ['x', 'y', 'z'] })).toThrow('quota_exceeded');
  expect(rows(store).map(r => r.key)).toEqual(['q:member-ip:x', 'q:other']);
  charge({ ids: ['x', 'y'] });
  charge({ ids: ['y', 'x'] }); charge('x'); charge({ ids: ['y'] });
  expect(() => charge('w')).toThrow('quota_exceeded');
  expect(() => charge({ ids: ['x', 'w'] })).toThrow('quota_exceeded');
  expect(rows(store).map(r => [r.key, r.value.length])).toEqual([['q:member-ip:x', 4], ['q:member-ip:y', 3], ['q:other', 1]]);
});

it('a rejected write leaves no partial charge, also inside a caller transaction', () => {
  class FailingStore extends MemoryMailboxStorage {
    fail?: string;
    put(key: string, value: unknown, expires?: number): void { if (key === this.fail) throw Error('synthetic_write_failure'); super.put(key, value, expires); }
  }
  const store = new FailingStore(), now = 1000000, limits: [number, number][] = [[30, MINUTE]];
  const charge = () => chargeAddCodeQuota(store, now, { kind: 'member-ip', ip: { ids: ['a', 'b'] } }, 'q:', limits, 'member_ip');
  chargeAddCodeQuota(store, now - 1, 'q:member-ip:a', 'q:', limits, 'member_ip');
  const before = rows(store);
  store.fail = 'q:member-ip:b';
  expect(charge).toThrow('synthetic_write_failure');
  expect(rows(store)).toEqual(before);
  expect(() => store.transaction(() => { store.put('q:outer', true); charge(); })).toThrow('synthetic_write_failure');
  expect(rows(store)).toEqual(before);
  store.transaction(() => { store.put('q:outer', 1); try { charge(); } catch { /* the caller continues */ } });
  expect(rows(store)).toEqual([...before, { key: 'q:outer', value: 1 }]);
});

it('observation traffic keeps the reserved headroom on every overlapping bucket', () => {
  const logs = vi.spyOn(console, 'log').mockImplementation(() => {});
  const store = new MemoryMailboxStorage(), now = 1000000, limits: [number, number][] = [[120, MINUTE]];
  const charge = (reserve: boolean) => chargeAddCodeQuota(store, now, { kind: 'member-ip', ip: { ids: [NEW, 'synthetic-next'] } }, 'q:', limits, 'member_ip', reserve);
  for (let i = 0; i < 79; i++) chargeAddCodeQuota(store, now, `q:member-ip:${NEW}`, 'q:', limits, 'member_ip', true);
  charge(true);
  expect(() => charge(true)).toThrow('quota_exceeded');
  for (let i = 0; i < 40; i++) charge(false);
  expect(() => charge(false)).toThrow('quota_exceeded');
  expect(rows(store).map(r => [r.key, r.value.length])).toEqual([[`q:member-ip:${NEW}`, 120], ['q:member-ip:synthetic-next', 41]]);
  expect(logs.mock.calls.map(([line]) => JSON.parse(String(line)).channel)).toEqual(['observation', 'mutation_recovery']);
  expect(JSON.stringify(logs.mock.calls)).not.toContain('synthetic');
});

it('cleanup retries keep the handed-off cleanup allowance', async () => {
  vi.spyOn(console, 'log').mockImplementation(() => {});
  const store = new MemoryMailboxStorage(), now = 1000000, box = new AddCodeRendezvous(store, () => now);
  store.put(`adc:cleanup-quota:ip:${OLD}`, Array(239).fill(now), now + 3600000);
  box.handOffAddress(retired);
  const p = { binding: 'gw-cleanup', endpoint: randomHex(16), connector: true, admin: false, ip: { ids: [NEW] } };
  const cleanup = () => box.member({ type: 'add_code_delete', locator: 'not-a-locator', record_hash: '' }, p, 'https://relay.test');
  expect(await quotaError(cleanup)).not.toBe('quota_exceeded');
  expect(await quotaError(cleanup)).toBe('quota_exceeded');
  expect(store.get(`adc:cleanup-quota:ip:${NEW}`)).toEqual(Array(240).fill(now));
  expect(store.get(`adc:cleanup-quota:ip:${OLD}`)).toBeUndefined();
});

it('a shared identifier is the same creating address; a different address still pays creation', async () => {
  vi.spyOn(console, 'log').mockImplementation(() => {});
  const pair = { ids: [NEW, 'synthetic-next'] };
  expect([sameAddress('a', 'a'), sameAddress('a', 'b'), sameAddress(undefined, 'a'), sameAddress(undefined, pair)]).toEqual([true, false, false, false]);
  expect([sameAddress(NEW, pair), sameAddress({ ids: ['synthetic-next'] }, pair), sameAddress({ ids: [NEW] }, OLD), sameAddress({ ids: [NEW] }, { ids: ['synthetic-other'] })]).toEqual([true, true, false, false]);
  // A legacy record is the active address only once the caller translates it.
  expect([sameAddress(OLD, pair), sameAddress(OLD, pair, retired), sameAddress('synthetic-other', pair, retired)]).toEqual([false, true, false]);
  expect([currentAddress(OLD, retired), currentAddress({ ids: ['synthetic-next', OLD] }, retired), currentAddress('synthetic-other', retired)]).toEqual([{ ids: [NEW] }, pair, 'synthetic-other']);
  const record = vectors.record, origin = record.header.origin;
  const route = async (creator: AddressIds, publisher: AddressIds) => {
    const store = new MemoryMailboxStorage(), box = new AddCodeRendezvous(store, () => vectors.now), ticket = randomHex(16);
    await box.member({ type: 'add_code_ticket_register', ticket_id: ticket, header: record.header }, { binding: 'gw-route', endpoint: randomHex(16), connector: true, admin: false, ip: creator }, origin);
    const saved = store.get<{ creationIp: AddressIds }>(`adc:route:${ticket}`)!.creationIp;
    await box.member({ type: 'add_code_put', record }, { binding: 'gw-route', endpoint: randomHex(16), connector: false, admin: true, ip: publisher }, origin);
    return { saved, quotas: store.scan<number[]>('adc:quota:create-ip:', 10).map(r => [r.key.slice('adc:quota:create-ip:'.length), r.value.length]) };
  };
  // Legacy rows keep their string; new records keep only normalized active ids.
  expect(await route(OLD, OLD)).toEqual({ saved: OLD, quotas: [[OLD, 1]] });
  expect(await route({ ids: ['synthetic-next', NEW, NEW] }, { ids: ['synthetic-next'] })).toEqual({ saved: pair, quotas: [[NEW, 1], ['synthetic-next', 1]] });
  expect(await route({ ids: [NEW] }, 'synthetic-other')).toEqual({ saved: { ids: [NEW] }, quotas: [[NEW, 1], ['synthetic-other', 1]] });
});
