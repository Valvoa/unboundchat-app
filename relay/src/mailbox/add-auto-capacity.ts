// SPDX-License-Identifier: MIT
import type { MailboxStorage } from "./storage";
import type { GroupRoute } from "./add-auto-wire";

export const AUTO_GROUP = "adc7-bind:group:";
interface Reservation { expires: number; r6: { pair_id: string }; r7: { pair_id: string } }
/** Lifetime snapshots may be large. Admission retains only public accounting
 * projections and never materializes the 4096 full snapshots simultaneously. */
function* pages<T>(store: MailboxStorage, prefix: string, limit: number): Generator<{ key: string; value: T }> {
  let after = "", remaining = limit;
  while (remaining > 0) {
    const rows = store.scan<T>(prefix, Math.min(8, remaining), after);
    if (!rows.length) return;
    for (const row of rows) yield row;
    remaining -= rows.length; after = rows.at(-1)!.key;
  }
}
export function hasGroups(store: MailboxStorage): boolean { return store.scan(AUTO_GROUP, 1).length > 0; }
export function groups(store: MailboxStorage): { key: string; value: { route: Reservation } }[] {
  const result: { key: string; value: { route: Reservation } }[] = [];
  for (const row of pages<{ route: GroupRoute }>(store, AUTO_GROUP, 4096)) {
    const r = row.value.route;
    result.push({ key: row.key, value: { route: { expires: r.expires, r6: { pair_id: r.r6.pair_id }, r7: { pair_id: r.r7.pair_id } } } });
  }
  return result;
}
/** Associated legacy status is a view of its group's bootstrap reservation. */
export function bootstrapCount(store: MailboxStorage, now: number): number {
  const reserved = groups(store), paired = new Set(reserved.flatMap(r => [r.value.route.r6.pair_id, r.value.route.r7.pair_id]));
  let count = reserved.filter(r => now < r.value.route.expires + 600000).length;
  for (const row of pages<{ pair_id: string }>(store, "adc-read:status:", 64)) if (!paired.has(row.value.pair_id)) count++;
  return count;
}
export function groupedPair(store: MailboxStorage, pair: string): GroupRoute | undefined {
  const id = store.get<string>(`adc7-bind:pair:${pair}`);
  return id ? store.get<{ route: GroupRoute }>(AUTO_GROUP + id)?.route : undefined;
}
export function hasLegacyPlanPair(store: MailboxStorage, pair: string): boolean {
  for (const row of pages<{ pair_id: string }>(store, "adc-read:plan:", 4096)) if (row.value.pair_id === pair) return true;
  return false;
}
/** Group and legacy status promotion consume their original reservation. */
export function authorizationCount(store: MailboxStorage): number {
  const reserved = groups(store), paired = new Set(reserved.flatMap(r => [r.value.route.r6.pair_id, r.value.route.r7.pair_id]));
  const plans = new Set<string>(); let count = reserved.length;
  for (const row of pages<{ pair_id: string }>(store, "adc-read:plan:", 4096)) {
    plans.add(row.value.pair_id); if (!paired.has(row.value.pair_id)) count++;
  }
  for (const row of pages<{ pair_id: string }>(store, "adc-read:status:", 64)) if (!paired.has(row.value.pair_id) && !plans.has(row.value.pair_id)) count++;
  return count;
}
export function readJobs(store: MailboxStorage): { key: string; value: { endpoint: string; expires: number; response?: unknown; retired?: boolean } }[] {
  return [...store.scan<{ endpoint: string; expires: number; response?: unknown; retired?: boolean }>("adc-read:job:", 64), ...store.scan<{ endpoint: string; expires: number; response?: unknown; retired?: boolean }>("adc7-bind:job:", 64)];
}
