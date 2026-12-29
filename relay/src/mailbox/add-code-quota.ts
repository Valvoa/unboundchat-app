// SPDX-License-Identifier: MIT
import type { MailboxStorage } from './storage';
import { MailboxError } from './wire';

/** Only fixed call-site codes enter logs, never the key (which contains IDs). */
export type AddCodeQuotaScope = 'member_binding' | 'member_ip' | 'poll_binding' | 'cleanup_binding' | 'cleanup_ip'
  | 'verification_ip' | 'verification_binding' | 'creation' | 'creation_ip' | 'fetch_ip' | 'fetch_account' | 'fetch_locator'
  | 'ticket_ip' | 'ticket' | 'evidence_endpoint' | 'evidence_plan' | 'status_pair' | 'notice'
  | 'admission_fence' | 'route_capacity' | 'live_capacity' | 'live_binding' | 'live_account' | 'ticket_attempts'
  | 'ticket_queue' | 'read_queue' | 'notice_capacity' | 'status_capacity' | 'plan_capacity' | 'origin_capacity'
  | 'mailbox_socket_capacity' | 'read_socket_capacity';

export class AddCodeQuotaError extends MailboxError {
  constructor(readonly quotaScope: AddCodeQuotaScope) { super('quota_exceeded', 429); }
}

export function requireAddCodeQuota(allowed: boolean, scope: AddCodeQuotaScope, observation = false): void {
  if (allowed) return;
  console.log(JSON.stringify({ code: 'add_code.quota.blocked', scope, channel: observation ? 'observation' : 'mutation_recovery', errorType: 'MailboxError', errorCode: 'quota_exceeded' }));
  throw new AddCodeQuotaError(scope);
}

/** One address as the trusted relay derived it; never read from a client. A
 * string is the single historical identifier. `ids` are the active
 * identifiers of one address while they overlap; every one is charged. */
export type AddressIds = string | Readonly<{ ids: readonly string[] }>;
/** A per-address bucket kind (`member-ip`, `create-ip`, ...) and its address. */
export type AddressQuota = Readonly<{ kind: string; ip: AddressIds }>;
/** A retired identifier and the active identifier that takes over its
 * history. The trusted caller supplies it; nothing stores it. */
export type AddressHandoff = Readonly<{ from: string; to: string }>;
const MAX_ADDRESS_IDS = 4;

function addressIds(ip: AddressIds): string[] {
  if (typeof ip === 'string') return [ip];
  const ids: unknown = ip.ids;
  if (Object.keys(ip).some(k => k !== 'ids') || !Array.isArray(ids) || !ids.every(id => typeof id === 'string' && id.length > 0)) throw new Error('invalid_address_ids');
  const unique = [...new Set(ids as string[])].sort();
  if (!unique.length || unique.length > MAX_ADDRESS_IDS) throw new Error('invalid_address_ids');
  return unique;
}

/** Saved records keep only the active identifiers. */
export const addressRecord = (ip: AddressIds): AddressIds => typeof ip === 'string' ? ip : { ids: addressIds(ip) };

/** A saved identity as the caller must use it after a handoff. Charges,
 * routes and sockets still holding the retired name are otherwise a
 * different address with a fresh counter. */
export function currentAddress(saved: AddressIds, retired: AddressHandoff): AddressIds {
  const ids = addressIds(saved);
  return ids.includes(retired.from) ? { ids: addressIds({ ids: ids.map(id => id === retired.from ? retired.to : id) }) } : saved;
}

/** One shared identifier means the same address while identifiers overlap. */
export function sameAddress(saved: AddressIds | undefined, ip: AddressIds, retired?: AddressHandoff): boolean {
  if (saved !== undefined && retired) saved = currentAddress(saved, retired);
  if (saved === undefined || typeof saved === 'string' && typeof ip === 'string') return saved === ip;
  const b = addressIds(ip);
  return addressIds(saved).some(id => b.includes(id));
}

/** Moves the live attempts of a retired identifier into the active one for
 * the given buckets of ONE store, then removes the retired rows, in one
 * transaction or not at all. The caller guarantees the retired name was only
 * charged on its own, so both histories are disjoint: every attempt keeps its
 * timestamp and multiplicity, and an already used destination keeps its own.
 * A row that is not an attempt list refuses the whole handoff unchanged.
 * Reads only the named rows and needs no spare row at capacity. */
export function handOffAddressQuota(store: MailboxStorage, now: number,
  buckets: readonly (readonly [prefix: string, kind: string, window: number])[], retired: AddressHandoff): void {
  const { from, to } = retired;
  if (typeof from !== 'string' || typeof to !== 'string' || !from || !to || from === to) throw new Error('invalid_address_ids');
  const attempts = (value: unknown): value is number[] => Array.isArray(value) && value.every(t => typeof t === 'number' && Number.isFinite(t));
  store.transaction(() => {
    for (const [prefix, kind, window] of buckets) {
      const source = `${prefix}${kind}:${from}`, target = `${prefix}${kind}:${to}`;
      const old = store.get<unknown>(source), stored = store.get<unknown>(target), current = stored === undefined ? [] : stored;
      if (old === undefined) continue;
      if (!attempts(old) || !attempts(current)) throw new Error('incompatible_address_quota');
      const moved = old.filter(t => t > now - window);
      if (moved.length) {
        const times = [...current.filter(t => t > now - window), ...moved];
        store.put(target, times, Math.max(...times) + window);
      }
      store.delete(source);
    }
  });
}

export function chargeAddCodeQuota(store: MailboxStorage, now: number, name: string | AddressQuota, prefix: string,
  limits: [number, number][], scope: AddCodeQuotaScope, reserve = false, maxKeys = 8192): void {
  const window = Math.max(...limits.map(([, ms]) => ms));
  // Keep the same shared ceilings. Observation traffic cannot spend the last
  // third reserved for route mutation, delivery and recovery results.
  const fits = (times: number[]) => limits.every(([max, ms]) => times.filter(t => t > now - ms).length < max - (reserve ? Math.ceil(max / 3) : 0));
  const observation = reserve || scope === 'poll_binding' || scope.startsWith('fetch_') || scope === 'status_pair';
  if (typeof name !== 'string' && typeof name.ip === 'string') name = `${prefix}${name.kind}:${name.ip}`;
  if (typeof name === 'string') {
    const old = store.get<number[]>(name), times = (old ?? []).filter(t => t > now - window);
    requireAddCodeQuota(fits(times) && (!!old || store.scan(prefix, maxKeys).length < maxKeys), scope, observation);
    times.push(now); store.put(name, times, Math.max(...times) + window);
    return;
  }
  // Active identifiers of one address: decide every bucket on this clock
  // reading first, then charge each distinct bucket once, atomically.
  const kind = name.kind;
  const buckets = addressIds(name.ip).map(id => {
    const key = `${prefix}${kind}:${id}`, old = store.get<number[]>(key);
    return { key, old, times: (old ?? []).filter(t => t > now - window) };
  });
  const fresh = buckets.filter(b => !b.old).length;
  requireAddCodeQuota(buckets.every(b => fits(b.times)) && (!fresh || store.scan(prefix, maxKeys).length + fresh <= maxKeys), scope, observation);
  store.transaction(() => { for (const b of buckets) { b.times.push(now); store.put(b.key, b.times, Math.max(...b.times) + window); } });
}
