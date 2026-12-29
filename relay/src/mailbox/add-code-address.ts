// SPDX-License-Identifier: MIT
import { abuseBucketSelectionIsCurrent, deriveAbuseBucketNames, selectAbuseBucketKeys, type AbuseKeyEnvironment } from "../crypto";
import { addressRecord, type AddressHandoff, type AddressIds } from "./add-code-quota";
import type { MailboxStorage } from "./storage";
import { digest, MailboxError, requireThat, utf8 } from "./wire";

/* Keyed device-code address names (#3239).
 *
 * A legacy label is the plain digest the device-code paths keep for one exact
 * address: sha256(cf-connecting-ip ?? "unknown"). Its keyed name under one
 * active abuse key is `k<key id>.<keyed digest of the label>`:
 * - The label is the only input, so a fresh request and a saved legacy string
 *   reach the same names without the address. No IPv6 prefix is shared.
 * - The key id is the same keyed function over a fixed non-label input; it is
 *   not the key. It tells which active key made a saved name, so the newest
 *   name of a sorted overlap record stays identifiable.
 * - A keyed name never starts with a hex digit: in every bucket the legacy rows
 *   form their own key range, which discovery reads without values. */
const FAMILY = "device_code", KEY_ID = "key-id", PAGE = 64;
const LABEL = /^[0-9a-f]{64}$/, NAME = /^k([0-9a-f]{16})\.[0-9a-f]{64}$/;
/** Before the switch, sockets without a saved address charged and saved this
 * raw string, not a label. It is the missing-address bucket, digest("unknown"). */
const MISSING = "unknown";

/** Names under one abuse-key selection; made per operation like any selection. */
export interface DeviceAddressKeys {
  /** Ids of the active keys, oldest first. */
  ids(): Promise<readonly string[]>;
  /** Keyed names of one legacy label under the active keys, oldest first. */
  names(label: string): Promise<readonly string[]>;
  /** False once the configuration or its phase changed after selection. */
  current(): boolean;
}

/** Invalid configuration throws here, exactly as `selectAbuseBucketKeys`. */
export function deviceAddressKeys(env: AbuseKeyEnvironment, now: () => number = Date.now): DeviceAddressKeys {
  const seconds = () => Math.floor(now() / 1000), selection = selectAbuseBucketKeys(env, seconds());
  let ids: Promise<readonly string[]> | undefined;
  const keys: DeviceAddressKeys = {
    ids: () => ids ??= deriveAbuseBucketNames(selection, FAMILY, KEY_ID).then(macs => {
      const kids = macs.map(mac => mac.slice(0, 16));
      if (new Set(kids).size !== kids.length) throw new Error("invalid_relay_abuse_selection");
      return kids;
    }),
    async names(label) {
      if (!LABEL.test(label)) throw new Error("invalid_address_ids");
      const [kids, macs] = await Promise.all([keys.ids(), deriveAbuseBucketNames(selection, FAMILY, label)]);
      return macs.map((mac, i) => `k${kids[i]}.${mac}`);
    },
    current: () => abuseBucketSelectionIsCurrent(selection, env, seconds()),
  };
  return keys;
}

/** One address under the active keys. `ip` holds every active name and is
 * the only form to charge or save. `handoff` is present when the legacy label
 * is known: it moves that label's history to the newest name. */
export type DeviceAddress = Readonly<{ ip: AddressIds; handoff?: AddressHandoff }>;

async function labelled(keys: DeviceAddressKeys, label: string): Promise<DeviceAddress> {
  const names = await keys.names(label);
  return { ip: addressRecord({ ids: names }), handoff: { from: label, to: names.at(-1)! } };
}

/** A fresh request, through the established legacy label of its exact address. */
export async function requestDeviceAddress(keys: DeviceAddressKeys, ip: string | null): Promise<DeviceAddress> {
  return labelled(keys, await digest(utf8(ip ?? "unknown")));
}

/** A saved identity: an old legacy label, or keyed names saved earlier. Keyed
 * names of retired keys are dropped. `null` means a keyed record lacks the
 * name of an active key (it was saved before that key became active): it
 * cannot be translated, and charging it would lose history, so the caller
 * must not debit it. Any other string is not a label and is refused. */
export async function savedDeviceAddress(keys: DeviceAddressKeys, saved: AddressIds): Promise<DeviceAddress | null> {
  if (typeof saved === "string") return labelled(keys, saved);
  const byKey = new Map<string, string>();
  for (const id of (addressRecord(saved) as { ids: readonly string[] }).ids) {
    const kid = NAME.exec(id)?.[1];
    if (!kid || byKey.has(kid)) throw new Error("invalid_address_ids");
    byKey.set(kid, id);
  }
  const active = (await keys.ids()).map(kid => byKey.get(kid));
  return active.every((id): id is string => id !== undefined) ? { ip: addressRecord({ ids: active }) } : null;
}

/** A saved identity that cannot be charged (`savedDeviceAddress` gave null):
 * its connection must reconnect. Content-free; nothing was charged. */
export class DeviceAddressReconnect extends MailboxError {
  constructor() { super("temporarily_unavailable", 503); }
}

const selections = new WeakMap<object, DeviceAddressKeys>();

/** The operation boundary: readies the owner's store for `address`, then
 * returns its `ip`, the only form to charge or save. That `ip` keeps its
 * selection, so a later charge, save or accept refuses it once stale. */
export async function preparedDeviceAddress(owner: { prepareAddress(keys: DeviceAddressKeys, address: DeviceAddress): Promise<void> },
  keys: DeviceAddressKeys, address: DeviceAddress | null): Promise<AddressIds> {
  if (!address) throw new DeviceAddressReconnect();
  await owner.prepareAddress(keys, address);
  selections.set(address.ip as object, keys);
  requireCurrentAddress(address.ip);
  return address.ip;
}

/** The final check before charging, saving or accepting with a prepared `ip`:
 * the key phase may have moved during any await since it was prepared. */
export function requireCurrentAddress(ip: AddressIds): void {
  if (typeof ip === "object") requireThat(selections.get(ip)?.current() ?? true, "temporarily_unavailable", 503);
}

/** A route's saved creator in the names of the selection that prepared `ip`:
 * a legacy label or the raw missing address (routes saved before the switch)
 * becomes its keyed names, so the same creator is recognized; any other saved
 * form is returned as is. */
export async function routeDeviceAddress(saved: AddressIds | undefined, ip: AddressIds): Promise<AddressIds | undefined> {
  const keys = typeof ip === "object" ? selections.get(ip) : undefined;
  const label = saved === MISSING ? await digest(utf8(MISSING)) : saved;
  return keys && typeof label === "string" && LABEL.test(label) ? addressRecord({ ids: await keys.names(label) }) : saved;
}

/** A per-address bucket of one store: key prefix, kind and longest window. */
export type AddressBucket = readonly [prefix: string, kind: string, window: number];

/** Readies one store before it charges `address` under keyed names. The store
 * owner supplies its buckets, its row capacity and its own handoff.
 * - A known label: the owner's single handoff, a few point reads.
 * - Keyed names only: the label is unknown here, so every legacy row of these
 *   buckets is handed to its own label's newest name. Pages of at most 64
 *   labels come from one key range per bucket without reading values; each
 *   label moves in its own transaction, so a failure or restart resumes with
 *   the rows still left. Once none is left a call costs one index seek per
 *   bucket. Each legacy row is processed once, at most capacity / 64 + bucket
 *   count pages in total; more means rows keep arriving, and the call refuses.
 * - The missing address, either way: rows of the raw missing address move to
 *   its newest name first, one point read per bucket. Only it charges them.
 * Refusals are `temporarily_unavailable` and charge nothing. */
export async function prepareDeviceAddress(store: MailboxStorage, buckets: readonly AddressBucket[], rows: number,
  keys: DeviceAddressKeys, address: DeviceAddress, handOff: (retired: AddressHandoff) => void): Promise<void> {
  // A stale selection is refused even where nothing is left to move.
  requireThat(keys.current(), "temporarily_unavailable", 503);
  const missing = (await keys.names(await digest(utf8(MISSING)))).at(-1)!;
  requireThat(keys.current(), "temporarily_unavailable", 503);
  if (typeof address.ip === "object" && address.ip.ids.includes(missing)
    && buckets.some(([prefix, kind]) => store.get(`${prefix}${kind}:${MISSING}`) !== undefined)) handOff({ from: MISSING, to: missing });
  if (address.handoff) return handOff(address.handoff);
  for (let pages = Math.ceil(rows / PAGE) + buckets.length; ; pages--) {
    const labels = legacyLabels(store, buckets);
    if (!labels.length) return;
    requireThat(pages > 0, "temporarily_unavailable", 503);
    const names = await Promise.all(labels.map(label => keys.names(label)));
    // The key phase may have moved while names were derived.
    requireThat(keys.current(), "temporarily_unavailable", 503);
    labels.forEach((from, i) => handOff({ from, to: names[i]!.at(-1)! }));
  }
}

function legacyLabels(store: MailboxStorage, buckets: readonly AddressBucket[]): string[] {
  for (const [prefix, kind] of buckets) {
    const base = `${prefix}${kind}:`, labels = store.keys(`${base}0`, `${base}g`, PAGE).map(key => key.slice(base.length));
    if (!labels.every(label => LABEL.test(label))) throw new Error("incompatible_address_quota");
    if (labels.length) return labels;
  }
  return [];
}
