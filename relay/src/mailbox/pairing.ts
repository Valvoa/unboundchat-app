// SPDX-License-Identifier: MIT
import type { AutoLease } from "./add-auto-control";
import { autoObserved } from "./add-auto-binding";
import type { MailboxStorage } from "./storage";
import { PEER_CLOCK_SKEW_TOLERANCE_MS } from "./clock";
import { C, canonical, exact, hexField, requireThat, uint, verify, type Device, type Envelope, type SignedList } from "./wire";

export interface PairFrame { type: "pair"; pair_id: string; envelope: Envelope }
interface Route { binding: string; connector: Device; admin: Device; device: string | null; deviceIdentity?: Device; expires: number; packets: PairFrame[] }
interface GroupGate { group: string; selected: boolean; closed: boolean }

/** Ciphertext-only bootstrap, separate from membership and application streams. */
export class PairingMailbox {
  constructor(private readonly store: MailboxStorage, private readonly now = Date.now) {}
  reserve(pair: string, group: string, binding: string, connector: Device, admin: Device, expires: number): void {
    requireThat(!this.store.get(`pair:${pair}`), "idempotency_conflict", 409);
    this.store.put(`pair:${pair}`, { binding, connector, admin, device: null, expires, packets: [] } satisfies Route, expires);
    // The independent gate outlives the mutable Pair queue. It prevents lazy
    // legacy publication from recreating an expired/terminal grouped route.
    this.store.put(`adc7-bind:pair-gate:${pair}`, { group, selected: false, closed: false } satisfies GroupGate);
  }
  select(pair: string, endpoint: string, identity?: Device): void {
    const gate = this.store.get<GroupGate>(`adc7-bind:pair-gate:${pair}`); requireThat(gate && !gate.closed, "pair_used", 409);
    const route = this.store.get<Route>(`pair:${pair}`);
    if (route) { requireThat(route.device === null || route.device === endpoint, "pair_used", 409); route.device = endpoint; if (identity) route.deviceIdentity = identity; this.store.put(`pair:${pair}`, route, route.expires); }
    this.store.put(`adc7-bind:pair-gate:${pair}`, { ...gate, selected: true });
  }
  fence(pair: string): void {
    const gate = this.store.get<GroupGate>(`adc7-bind:pair-gate:${pair}`); if (gate) { this.store.put(`adc7-bind:pair-gate:${pair}`, { ...gate, closed: true }); this.store.delete(`pair:${pair}`); }
  }
  route(pair: string, binding: string): Route {
    hexField(pair, 16);
    const route = this.store.get<Route>(`pair:${pair}`);
    requireThat(!this.store.get<GroupGate>(`adc7-bind:pair-gate:${pair}`)?.closed, "pair_used", 409);
    requireThat(route && route.binding === binding, "pair_used");
    requireThat(route.expires > this.now(), "pair_expired");
    return route;
  }
  admit(pair: string, binding: string, endpoint: string): void {
    const route = this.route(pair, binding), gate = this.store.get<GroupGate>(`adc7-bind:pair-gate:${pair}`);
    requireThat(!gate || (gate.selected ? endpoint === route.deviceIdentity?.id : endpoint === route.admin.id), "forbidden", 403);
  }
  pending(pair: string, binding: string, endpoint: string): PairFrame[] {
    return this.route(pair, binding).packets.filter(p => p.envelope.header.recipients[0]!.id === endpoint);
  }
  pendingConnector(binding: string, endpoint: string): PairFrame[] {
    return this.store.scan<Route>("pair:", 8)
      .filter(r => r.value.binding === binding && r.value.expires > this.now() && r.value.connector.id === endpoint && !this.store.get<GroupGate>(`adc7-bind:pair-gate:${r.key.slice("pair:".length)}`)?.closed)
      .flatMap(r => r.value.packets.filter(p => p.envelope.header.recipients[0]!.id === endpoint));
  }
  async publish(value: unknown, binding: string, endpoint: string, list: SignedList, connector: boolean, recheck: () => void = () => {}, requireAdmin?: (admin: Device) => Promise<void>): Promise<PairFrame> {
    const pair = (value as { pair_id?: unknown })?.pair_id;
    if (typeof pair === "string" && this.store.get(`adc7-bind:pair-gate:${pair}`)) return autoObserved("chain", this.now, () => this.publishChecked(value, binding, endpoint, list, connector, recheck, requireAdmin));
    return this.publishChecked(value, binding, endpoint, list, connector, recheck, requireAdmin);
  }
  private async publishChecked(value: unknown, binding: string, endpoint: string, list: SignedList, connector: boolean, recheck: () => void = () => {}, requireAdmin?: (admin: Device) => Promise<void>): Promise<PairFrame> {
    requireThat(!this.store.get("deleted"), "unavailable", 404);
    exact(value, ["type", "pair_id", "envelope"]); requireThat(value.type === "pair"); hexField(value.pair_id, 16);
    const e = value.envelope;
    checkPairEnvelope(e, binding, endpoint, C(value).length);
    const h = e.header, recipient = h.recipients[0]!;
    const time = h.time;
    const old = this.store.get<Route>(`pair:${value.pair_id}`);
    const captured = this.store.get<AutoLease>("adc7-bind:control");
    if (connector) {
      requireThat(endpoint === list.body.connector.id, "forbidden", 403);
      await verify((old?.connector ?? list.body.connector).sign_key, "envelope", { header: h, wraps: e.wraps, ciphertext: e.ciphertext }, e.signature);
    } else if (this.store.get<GroupGate>(`adc7-bind:pair-gate:${value.pair_id}`)) {
      requireThat(old?.deviceIdentity?.id === endpoint, "forbidden", 403);
      await verify(old.deviceIdentity.sign_key, "envelope", { header: h, wraps: e.wraps, ciphertext: e.ciphertext }, e.signature);
    }
    if (requireAdmin) {
      const admin = old?.admin ?? list.body.devices.find(d => d.id === recipient.id && d.key_id === recipient.key_id && d.admin);
      requireThat(admin, "forbidden", 403);
      await requireAdmin(admin);
      requireThat(this.store.get<Route>(`pair:${value.pair_id}`)?.admin.id === old?.admin.id, "stale_epoch");
    }
    return this.store.transaction(() => {
      requireThat(!this.store.get("deleted"), "unavailable", 404);
      let route = this.store.get<Route>(`pair:${value.pair_id}`);
      const gate = this.store.get<GroupGate>(`adc7-bind:pair-gate:${value.pair_id}`);
      requireThat(!gate?.closed && (!gate || route), "pair_used", 409);
      if (gate) {
        requireThat(route && (gate.selected ? !connector && route.deviceIdentity?.id === endpoint || connector && recipient.id === route.deviceIdentity?.id && recipient.key_id === route.deviceIdentity.key_id : connector && recipient.id === route.admin.id && recipient.key_id === route.admin.key_id), "forbidden", 403);
      }
      if (!route) {
        const admin = list.body.devices.find(d => d.id === recipient.id && d.key_id === recipient.key_id && d.admin);
        requireThat(connector && admin, "forbidden", 403);
        const now = this.now();
        requireThat(time <= now + PEER_CLOCK_SKEW_TOLERANCE_MS && time + 600000 > now, "pair_expired");
        const routes = this.store.scan<Route>("pair:", 9);
        for (const row of routes) if (row.value.expires <= this.now()) this.store.delete(row.key);
        requireThat(routes.filter(r => r.value.expires > this.now()).length < 8, "quota_exceeded", 429);
        // Peer skew must not buy more than ten minutes of relay route life.
        route = { binding, connector: list.body.connector, admin, device: null, expires: Math.min(time, now) + 600000, packets: [] };
      }
      requireThat(route.binding === binding && route.expires > this.now(), "pair_expired");
      if (connector) {
        requireThat(recipient.id === route.admin.id && recipient.key_id === route.admin.key_id || recipient.id === route.device, "forbidden", 403);
      } else {
        requireThat(recipient.id === route.connector.id && recipient.key_id === route.connector.key_id && (route.device === null || route.device === endpoint), "forbidden", 403);
        route.device = endpoint;
      }
      const frame = value as unknown as PairFrame, saved = route.packets.find(p => p.envelope.header.id === h.id);
      if (saved) { requireThat(canonical(saved) === canonical(frame), "idempotency_conflict"); return saved; }
      if (gate) {
        recheck();
        const control = this.store.get<AutoLease & { pending: string[] }>("adc7-bind:control");
        requireThat(control && captured && control.generation === captured.generation && control.connection === captured.connection && control.mode === "creation" && control.pending.length === 0, "not_found", 404);
      }
      requireThat(route.packets.length < 16 && route.packets.reduce((n, p) => n + C(p).length, 0) + C(frame).length <= 1048576, "limit_exceeded");
      route.packets.push(frame);
      this.store.put(`pair:${value.pair_id}`, route, route.expires);
      return frame;
    });
  }
}

/** Shared shape gate; authorization remains specific to each transport lane. */
export function checkPairEnvelope(envelope: unknown, binding: string, endpoint: string, size: number): asserts envelope is Envelope {
  const e = envelope;
  exact(e, ["header", "wraps", "ciphertext", "signature"]);
  exact(e.header, ["v", "mode", "binding", "epoch", "sender", "seq", "id", "time", "notify_class", "bucket", "nonce", "recipients"]);
  const h = e.header;
  requireThat(h.v === 1 && h.mode === "e2e_v1" && h.binding === binding && h.sender === endpoint && h.epoch === 1 && h.seq === 1 && h.notify_class === "silent", "forbidden", 403);
  hexField(h.sender, 16); hexField(h.id, 16); hexField(h.nonce, 12); uint(h.time); uint(h.bucket, 1024);
  requireThat(h.bucket <= 65536 && (h.bucket & (h.bucket - 1)) === 0 && size <= 150000, "limit_exceeded");
  requireThat(Array.isArray(h.recipients) && h.recipients.length === 1 && Array.isArray(e.wraps) && e.wraps.length === 1);
  const recipient = h.recipients[0], wrap = e.wraps[0];
  exact(recipient, ["id", "key_id"]); hexField(recipient.id, 16); hexField(recipient.key_id, 16);
  exact(wrap, ["id", "enc", "ct"]); requireThat(wrap.id === recipient.id, "recipient_mismatch"); hexField(wrap.enc, 32); hexField(wrap.ct, 48);
  hexField(e.ciphertext, h.bucket + 16); hexField(e.signature, 64);
}
