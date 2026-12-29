// SPDX-License-Identifier: MIT
import { C, canonical, cat, equal, hex, hmac, hpkeOpen, hpkeSeal, publicKey, random, sha, sign, unhex, verify } from './crypto';
import { bootstrapEnvelope, openBootstrap, padded, unpad, verifyList, domain, type Device, type DeviceList, type Envelope, type Identity, type QR } from './wire';
import { trustedInvitation, verifyTrustedChain } from './trusted-add';
import { E2EStore } from './store';
import { AutoGenerations } from './trusted-add-auto-generation';
import { rebaseWait, savedWait, type MonotonicClock, type SavedWait } from '../shared/clock';
import { deadlineClock, type CodePlan, type TrustedAddCodeSessions, type TicketPacket } from './trusted-add-code';
import * as r6 from './trusted-add-code-wire';
import * as r7 from './trusted-add-auto-wire';
import * as adapter from './trusted-add-auto-adapter-wire';
import * as groupTerminal from './trusted-add-auto-terminal';
import * as loser from './trusted-add-auto-loser';
import * as packetTerminal from './trusted-add-auto-packet-terminal';
import type { Body, SignedAuto } from './trusted-add-auto-wire';

// The crypto backend is synchronous. Keep SQLite callbacks synchronous too:
// an async callback would commit before verification/erasure had completed.
const hash = r6.codeHash;
const signed = (kind: r7.Kind, body: Body, seed: Uint8Array): SignedAuto => ({ body, signature: hex(sign(seed, r7.signaturePayload(kind, body))) });
function verifySigned(kind: r7.Kind, value: SignedAuto, key: string, proof?: string) {
  r7.signedShape(kind, value);
  if (!verify(unhex(key), r7.signaturePayload(kind, value.body, proof), unhex(value.signature))) throw Error('invalid_signature');
}
const id = () => hex(random(16));
const terminal = new Set(['committed', 'cancelled', 'expired', 'stale', 'failed']);
type Phase = 'chain' | 'publish' | 'ticket' | 'proof' | 'authorize' | 'plan' | 'commit' | 'read' | 'notice' | 'cancel' | 'cleanup' | 'negotiate';
export interface AutoGroup {
  disposition?: 'undecided' | 'packet_outcomes' | 'no_admissions'; admissions?: string[]; terminal_seed?: string | null;
  terminal_candidate?: Body | null; terminal_fence?: Body | null; terminal_released?: boolean; terminal_sent?: boolean;
  packet_authority?: Body; packet_terminals?: Body[]; withdrawn?: string[];
  creation: Body; predecessor: DeviceList; route: Body; route_hash: string; bundle: Body | null;
  deadline: SavedWait; state: string; publication: Body | null; context: Body | null; planRoute: Body | null;
  ticket_seed: string | null; connector_nonce: string | null; accepted_packet: string | null;
  result: TicketPacket | null; hello: Body | null; transcript: Body | null; proof: Body | null;
  label: SignedAuto | null; acceptance: SignedAuto | null; approval: SignedAuto | null;
  start: SignedAuto | null; plan: SignedAuto | null; list: DeviceList | null;
  receipt: SignedAuto | null; metadata: SignedAuto | null; event: SignedAuto | null; terminal: SignedAuto | null;
  packets: { id: string; hash: string; response: Envelope | null }[]; packet_bytes: number; packet_count: number;
  cursor: number; refusals: string[];
  chain: { id: string; request: Body; response: Body }[];
}
/** Authoritative grouped enrollment journal, sharing membership's serialization
 * domain. Relay snapshots are public read authority, never commit authority. */
export class TrustedAddAutoSessions {
  readonly generations: AutoGenerations;
  #enabled = false;
  #relayReady = false;
  #idleSweepObserved = false;
  constructor(readonly store: E2EStore, readonly binding: string, readonly self: Identity, readonly code: TrustedAddCodeSessions,
    readonly log: (code: string, count?: number) => void, readonly now = () => Date.now(), readonly clock: MonotonicClock = deadlineClock) {
    this.generations = new AutoGenerations(store, binding);
    code.groupHooks = {
      guard: pair => { const s = this.groupForPair(pair); this.requireCreation(); this.live(s); if (!s.publication) throw Error('unavailable'); if (s.context && s.context.selected_revision !== 6) throw Error('pair_used'); },
      guardCancel: pair => {
        if (this.groupForPair(pair).context?.selected_revision === 7) throw Error('pair_used');
      },
      guardRead: endpoint => {
        if (this.store.entries<any>(this.binding, 'auto_reads').some(row => row.value.job.endpoint === endpoint && !row.value.response && !this.readExpired(row.value)))
          throw Error('request_in_flight');
      },
      verifyTicket: (pair, packet) => { this.validateTicket(this.groupForPair(pair).route.group_id, 6, packet); },
      reserve: (pair, device, packet) => { const s = this.groupForPair(pair); this.select(s, 6, device, packet); this.save(s); },
      notice: (group, kind, key, envelope) => this.admitNotice(group, kind, key, envelope),
      updated: legacy => {
        const index = this.store.get<any>(this.binding, 'auto_pair', legacy.pair_id);
        if (!index) return;
        const s = this.load(index.group_id);
        if (terminal.has(s.state)) return;
        if (!terminal.has(legacy.state)) this.recordLegacy(legacy);
        if (legacy.state === 'committed') { s.state = 'committed'; this.erase(s); this.save(s); this.cleanup(s); }
        else if (terminal.has(legacy.state)) this.terminate(s, legacy.state as 'cancelled' | 'expired' | 'stale' | 'failed', legacy.terminal!.body.reason === 'sas_mismatch' ? 'invalid_proof' : legacy.terminal!.body.reason);
        else if (legacy.transcript && s.context) { s.context.transcript_hash = hash(legacy.transcript); this.save(s); }
      },
    };
    this.sweep();
  }
  configure(enabled: boolean, relayReady: boolean, workReady = relayReady) {
    this.boundary('negotiate', () => this.store.transaction(() => {
      if (!enabled || workReady && !relayReady) {
        this.generations.suspend();
        this.generations.transition('recovery');
        // Resolve membership's committed winner before erasing any loser. Both
        // sibling retirement and the fence share membership's transaction domain.
        for (const { value: s } of this.store.entries<AutoGroup>(this.binding, 'auto_group')) {
          if (terminal.has(s.state)) continue;
          this.terminate(s, 'stale', 'stale_epoch');
        }
        this.log('add_auto_error_upgrade_required'); this.log('add_auto.negotiate.degraded');
      } else if (enabled && relayReady && (!this.#enabled || !this.#relayReady)) this.generations.enable();
      else if (!relayReady) { this.generations.suspend(); this.log('add_auto.negotiate.blocked'); }
      this.#enabled = enabled; this.#relayReady = relayReady;
    }));
    this.log('add_auto_mode_enabled', enabled ? 1 : 0);
    this.log(relayReady ? 'add_auto_readiness_creation' : workReady ? 'add_auto_readiness_recovery' : 'add_auto_readiness_unavailable');
    this.sweep();
  }
  suspend() { this.#relayReady = false; this.generations.suspend(); }
  requireCreation(head?: DeviceList) {
    if (!this.#enabled || !this.#relayReady || !this.peersEligible(head)) throw Error('upgrade_required');
    return this.generations.require();
  }
  accept(sender: string, capabilities: string[]) {
    if (!capabilities.includes(r7.MODE.capability) && !this.store.get(this.binding, 'auto_acceptance', sender)) return;
    this.store.transaction(() => {
      const list = this.store.list(this.binding), d = list.body.devices.find(d => d.id === sender);
      if (!d) throw Error('forbidden');
      this.store.put(this.binding, 'auto_acceptance', sender, { sign_key: d.sign_key, head: hash(list), accepted: capabilities.includes(r7.MODE.capability) });
    });
    this.sweep();
  }
  peersEligible(list = this.store.list(this.binding)): boolean {
    const head = hash(list);
    return list.body.devices.every(d => {
      const a = this.store.get<any>(this.binding, 'auto_acceptance', d.id);
      return a?.accepted === true && a.sign_key === d.sign_key && a.head === head;
    });
  }
  eligible(): boolean { return this.#enabled && this.#relayReady && this.code.deadlineSupported && this.peersEligible(); }
  active(): boolean {
    this.sweep();
    return this.store.entries<AutoGroup>(this.binding, 'auto_group').some(row => !terminal.has(row.value.state));
  }
  private boundary<T>(phase: Phase, fn: () => T): T {
    this.log(`add_auto.${phase}.started`); const start = performance.now();
    try { const result = fn(); this.log(`add_auto.${phase}.ok`, Math.floor(performance.now() - start)); return result; }
    catch (error) {
      const code = error instanceof Error && ['pair_used', 'pair_expired', 'stale_epoch', 'upgrade_required', 'invalid_shape', 'invalid_signature', 'invalid_proof', 'scope_mismatch', 'idempotency_conflict', 'packet_outcome_exists', 'forbidden', 'unavailable', 'quota_exceeded', 'limit_exceeded', 'storage_overflow', 'invalid_encoding', 'unsupported_version', 'receipt_mismatch', 'request_in_flight'].includes(error.message) ? error.message : 'local_store_failed';
      this.log('add_auto_error_type_native'); this.log(`add_auto_error_${code}`);
      this.log(`add_auto.${phase}.${code === 'packet_outcome_exists' ? 'blocked' : code === 'pair_expired' ? 'timedOut' : 'failed'}`);
      throw error;
    }
  }
  load(group: string): AutoGroup {
    r7.bytes(group, 16);
    const s = this.store.get<AutoGroup>(this.binding, 'auto_group', group);
    if (!s) throw Error('unavailable'); return s;
  }
  save(s: AutoGroup) {
    if (!terminal.has(s.state)) {
      this.requireCreation();
      for (const field of ['creation', 'route', 'context', 'planRoute', 'result', 'hello', 'transcript', 'proof', 'label', 'acceptance', 'approval', 'start', 'plan'] as const) {
        if (s[field] !== null) this.generations.establish(s.route.group_id, field, s[field]);
      }
    }
    this.store.put(this.binding, 'auto_group', s.route.group_id, s);
  }
  has(pair: string): boolean { return !!this.store.get(this.binding, 'auto_pair', pair); }
  isR7(pair: string): boolean { return this.has(pair) && this.groupForPair(pair).route.r7.pair_id === pair; }
  groupForPair(pair: string): AutoGroup {
    const index = this.store.get<{ group_id: string }>(this.binding, 'auto_pair', pair);
    if (!index) throw Error('pair_used'); return this.load(index.group_id);
  }
  private live(s: AutoGroup) {
    if (terminal.has(s.state)) throw Error(s.state === 'expired' ? 'pair_expired' : 'pair_used');
    const elapsed = Math.floor(this.clock.now()) - s.deadline.sampledAt;
    if (this.clock.id !== s.deadline.clock || elapsed < 0 || elapsed >= s.deadline.remaining || this.now() >= s.route.expires) throw Error('pair_expired');
    if (hash(this.store.list(this.binding)) !== s.route.predecessor_hash) throw Error('stale_epoch');
  }
  sweep() {
    this.store.transaction(() => {
      for (const { id: group, value: s } of this.store.entries<AutoGroup>(this.binding, 'auto_group')) {
        if (this.now() < s.route.expires && rebaseWait(s.deadline, this.clock, 120000).remaining > 0) continue;
        for (const kind of ['auto_ticket_outbox', 'auto_ticket_validation']) for (const row of this.store.entries<any>(this.binding, kind))
          if (row.id.startsWith(`${group}_`)) this.store.remove(this.binding, kind, row.id);
        for (const kind of ['auto_ticket_selection', 'auto_ticket_candidate', 'auto_ticket_fence']) this.store.remove(this.binding, kind, group);
        for (const row of this.store.entries<any>(this.binding, 'auto_authority'))
          if (row.value.group === group && (row.value.kind.startsWith('refusal_') || ['result', 'legacy_result'].includes(row.value.kind))) this.store.remove(this.binding, 'auto_authority', row.id);
      }
    });
    const active = this.store.entries<AutoGroup>(this.binding, 'auto_group').filter(row => !terminal.has(row.value.state));
    if (!active.length) return;
    try {
      let cleanup = false;
      for (const { value: s } of active) {
        try { this.live(s); }
        catch (error) {
          if (!(error instanceof Error) || !['pair_expired', 'stale_epoch'].includes(error.message)) throw error;
          cleanup = true;
        }
      }
      if (!cleanup && (!this.#relayReady || this.peersEligible())) {
        // Repeated live checks do no cleanup. Keep one idle observation rather
        // than synchronous start/success log writes on every foreground flush.
        if (!this.#idleSweepObserved) { this.log('add_auto_cleanup_idle'); this.#idleSweepObserved = true; }
        return;
      }
    } catch (error) {
      return this.boundary('cleanup', () => { throw error; });
    }
    this.#idleSweepObserved = false;
    this.boundary('cleanup', () => this.store.transaction(() => {
      for (const { value: s } of this.store.entries<AutoGroup>(this.binding, 'auto_group')) {
        if (terminal.has(s.state)) continue;
        try { this.live(s); }
        catch (error) {
          if (!(error instanceof Error) || !['pair_expired', 'stale_epoch'].includes(error.message)) throw error;
          this.terminate(s, error.message === 'pair_expired' ? 'expired' : 'stale', error.message);
        }
        if (!terminal.has(s.state) && this.#relayReady && !this.peersEligible()) {
          this.log('add_auto_error_upgrade_required'); this.terminate(s, 'stale', 'stale_epoch');
        }
      }
    }));
  }
  published(group: string, state: Body): SignedAuto {
    return this.boundary('publish', () => this.store.transaction(() => {
      const s = this.load(group); this.live(s); adapter.checkFrame(state);
      r7.correlate(state, { type: 'add_auto_group_state', group_id: group, route_hash: s.route_hash, state: 'published' });
      if (s.publication && canonical(s.publication) !== canonical(state)) throw Error('idempotency_conflict');
      const b = s.bundle!;
      s.publication = state; if (!s.context) s.state = 'offered'; this.save(s);
      this.dropNotice(s, 'offer_bundle');
      const ready = signed('group-ready', { ...r7.MODE, group_id: group, binding: this.binding, request_hash: s.route.request_hash,
        r6_offer_hash: hash(b.r6_offer), r7_offer_hash: hash(b.offer), issued: s.route.issued, expires: s.route.expires, published: true }, this.self.signing);
      this.notice(s, 'group_ready', ready, [s.route.requester]); return ready;
    }));
  }
  private select(s: AutoGroup, revision: 6 | 7, device: Device, fingerprint: string) {
    this.requireCreation(); this.live(s); if (s.withdrawn?.includes(fingerprint)) throw Error('invalid_proof'); if (s.disposition === "no_admissions") throw Error("idempotency_conflict"); if (!s.publication) throw Error('unavailable');
    if (s.context) {
      if (s.context.selected_revision !== revision || s.accepted_packet !== fingerprint || canonical(s.context.joiner) !== canonical(device)) throw Error('pair_used');
      return;
    }
    const frozen = this.store.get<any>(this.binding, 'auto_ticket_selection', s.route.group_id);
    if (!frozen || frozen.candidate.packet_hash !== fingerprint || frozen.candidate.revision !== revision) throw Error('unavailable');
    this.store.assertNotRetired(this.binding, device.id);
    const all = [s.predecessor.body.connector, ...s.predecessor.body.devices];
    if (device.admin !== false || all.some(d => ['id', 'key_id', 'sign_key', 'enc_key'].some(k => (d as any)[k] === (device as any)[k]))) throw Error('forbidden');
    const slot = revision === 6 ? s.route.r6 : s.route.r7;
    s.accepted_packet = fingerprint; s.state = 'reserved';
    s.context = { ...r7.MODE, group_id: s.route.group_id, binding: this.binding, selected_revision: revision, pair_id: slot.pair_id,
      offer_hash: hash(revision === 6 ? s.bundle!.r6_offer : s.bundle!.offer), packet_hash: fingerprint, joiner: device, transcript_hash: null };
    adapter.correlateSnapshots(s.route, s.context, null);
    // The losing sibling cannot advance. Its offered-progress cache is obsolete,
    // while its public read snapshot and terminal authority remain independent.
    if (revision === 7) for (const row of this.store.entries<any>(this.binding, 'code_progress_notifications'))
      if (row.value.pair_id === s.route.r6.pair_id) this.store.remove(this.binding, 'code_progress_notifications', row.id);
  }
  private distinct(s: AutoGroup, device: Device) {
    this.store.assertNotRetired(this.binding, device.id);
    if (device.admin !== false || [s.predecessor.body.connector, ...s.predecessor.body.devices].some(d =>
      ['id', 'key_id', 'sign_key', 'enc_key'].some(k => (d as any)[k] === (device as any)[k]))) throw Error('forbidden');
  }
  observeAdmissions(group: string, packets: Body[]) {
    if (!packets.length) return;
    this.boundary('ticket', () => this.store.transaction(() => {
      const s = this.load(group); this.requireCreation(); this.live(s);
      if (s.disposition === 'no_admissions') throw Error('idempotency_conflict');
      // A legacy journal stays ineligible; it can recover its own packet path.
      s.disposition = 'packet_outcomes'; s.terminal_seed = null;
      s.admissions ??= [];
      for (const packet of packets) { const fingerprint = hash(packet); if (!s.admissions.includes(fingerprint)) s.admissions.push(fingerprint); }
      if (s.admissions.length > 30) throw Error('limit_exceeded');
      s.terminal_candidate = null; this.save(s);
      this.log('add_auto.ticket.progress', s.admissions.length);
    }));
  }
  /** Public negative evidence is prepared only after the durable terminal
   * winner. Delegation survives skG erasure; it never restores enrollment. */
  closePacket(group: string, header: Body, fingerprint: string): Body {
    return this.boundary('ticket', () => this.store.transaction(() => {
      const s = this.load(group);
      if (!['cancelled', 'expired'].includes(s.state) || !s.packet_authority || this.now() >= s.route.expires + 600000) throw Error('unavailable');
      if (this.now() < s.route.issued || s.state === 'expired' && this.now() < s.route.expires) throw Error('pair_expired');
      if (s.refusals.includes(fingerprint) || s.context && s.accepted_packet !== fingerprint) throw Error('packet_outcome_exists');
      r7.bytes(fingerprint, 32); r7.checkBody('hpke-header', header);
      r7.correlate(header, { ...r7.MODE, group_id: group, origin: s.route.r7.header.origin, ticket_id: s.route.r7.ticket_id });
      const old = s.packet_terminals?.find(value => value.body.packet_hash === fingerprint);
      if (old) { if (canonical(old.body.header) !== canonical(header)) throw Error('idempotency_conflict'); return old; }
      if ((s.packet_terminals?.length ?? 0) >= 30) throw Error('quota_exceeded');
      const {delegate_sign,...scope} = s.packet_authority.body;
      const seed = packetTerminal.packetSigningSeed(scope, this.self.signing);
      try {
        const result = packetTerminal.packetTerminal(s.packet_authority, header, fingerprint, s.state as 'cancelled'|'expired', seed);
        s.packet_terminals = [...s.packet_terminals ?? [], result]; this.save(s); return result;
      } finally { seed.fill(0); }
    }));
  }
  /** The signature is checked against the original encrypted request, never a
   * relay/caller key. Reservation and negative work share this SQLite latch. */
  withdrawPacket(group: string, request: Body, entries: Body[]) {
    return this.boundary('cancel', () => {
      // Charge verification outside rollback: forged withdrawal cannot refund work.
      this.code.verifyAutoRead();
      let s = this.load(group); const fingerprint = hash(request.packet);
      r7.correlate(request.packet.header, { ...r7.MODE, group_id: group, origin: s.route.r7.header.origin, ticket_id: s.route.r7.ticket_id });
      const saved = this.store.get<any>(this.binding, 'auto_ticket_validation', `${group}_${fingerprint}`);
      const device = s.context?.packet_hash === fingerprint ? s.context.joiner : saved?.request.body.device;
      // Verification and its cache/debits commit independently of negative intent.
      // An invalid withdrawal cannot refund HPKE work or packet validation.
      const original = device ?? this.validateTicket(group, 7, request.packet).body.device;
      packetTerminal.verifyWithdrawal(request, original.sign_key);
      s = this.load(group);
      if (s.withdrawn?.includes(fingerprint) || terminal.has(s.state)) return;
      this.live(s);
      if (!entries.some(entry => entry.revision === 7 && entry.packet_hash === fingerprint && canonical(entry.packet) === canonical(request.packet))) throw Error('unavailable');
      let candidate: Body | undefined;
      const selected = s.accepted_packet ?? this.store.get<any>(this.binding, 'auto_ticket_candidate', group)?.packet_hash;
      if (!selected) {
        for (const entry of entries) {
          const current = this.load(group);
          if (current.refusals.includes(entry.packet_hash) || current.withdrawn?.includes(entry.packet_hash)) continue;
          const validated = this.store.get<any>(this.binding, 'auto_ticket_validation', `${group}_${entry.packet_hash}`);
          if (!entry.packet && !validated) {
            // A complete metadata page is not a complete validated prefix.
            // Accept only this B's removal; no later B acquires group authority.
            this.log('add_auto_error_type_native'); this.log('add_auto_error_unavailable'); this.log('add_auto.ticket.blocked');
            break;
          }
          try {
            if (entry.packet) this.validateTicket(group, entry.revision, entry.packet);
            else if (validated.revision !== entry.revision) throw Error('scope_mismatch');
            candidate = {packet_hash:entry.packet_hash,revision:entry.revision};
            break;
          }
          catch (error) {
            const current = this.load(group);
            if (!current.refusals.includes(entry.packet_hash) && !current.withdrawn?.includes(entry.packet_hash)) throw error;
            this.log('add_auto.ticket.blocked');
          }
        }
      }
      // Re-read authority under SQLite's write lock: another process may have
      // reserved or committed while verification ran. Preparation grants none.
      return this.store.transaction(() => {
        s = this.load(group);
        if (s.withdrawn?.includes(fingerprint) || terminal.has(s.state)) return;
        this.live(s);
        const winner = s.accepted_packet ?? this.store.get<any>(this.binding, 'auto_ticket_candidate', group)?.packet_hash;
        if (!winner && candidate) {
          if (s.refusals.includes(candidate.packet_hash) || s.withdrawn?.includes(candidate.packet_hash)) throw Error('unavailable');
          this.store.put(this.binding, 'auto_ticket_candidate', group, candidate);
        }
        if ((s.withdrawn?.length ?? 0) >= 30) throw Error('quota_exceeded');
        s.withdrawn = [...s.withdrawn ?? [], fingerprint]; this.save(s);
        // A reservation is retained. For its exact author this is ordinary
        // reserved-B cancellation; another packet has no group authority.
        if ((winner ?? candidate?.packet_hash) === fingerprint) this.terminate(s, 'cancelled', 'user_cancelled');
      });
    });
  }
  terminalFence(group: string, fence: Body) {
    this.boundary('ticket', () => this.store.transaction(() => {
      const s = this.load(group); adapter.checkFrame(fence);
      r7.correlate(fence,{type:'add_auto_terminal_fenced',group_id:group,route_hash:s.route_hash});
      if (this.now() >= s.route.expires + 600000) throw Error('unavailable');
      if (s.disposition !== 'no_admissions' || !s.terminal_candidate || s.context || s.accepted_packet || s.admissions?.length) throw Error('packet_outcome_exists');
      if (s.terminal_fence && canonical(s.terminal_fence) !== canonical(fence)) throw Error('idempotency_conflict');
      s.terminal_fence = fence;
      s.terminal_released = fence.through === 0 && fence.inbox_hash === hash([]);
      this.save(s);
      if (!s.terminal_released) { this.log('add_auto_error_type_native'); this.log('add_auto_error_packet_outcome_exists'); }
      this.log(s.terminal_released ? 'add_auto.ticket.progress' : 'add_auto.ticket.blocked');
    }));
  }
  terminalStored(group: string, notice: Body) {
    this.boundary('notice', () => this.store.transaction(() => {
      const s = this.load(group);
      if (s.disposition !== 'no_admissions' || !s.terminal_released || canonical(s.terminal_candidate) !== canonical(notice)) throw Error('idempotency_conflict');
      s.terminal_sent = true; this.save(s);
    }));
  }
  validateTicket(group: string, revision: number, packet: TicketPacket): Body {
    this.observeAdmissions(group, [packet]);
    return this.boundary('ticket', () => {
      const s = this.load(group); this.requireCreation(); this.live(s);
      if (!s.publication) throw Error('unavailable');
      const fingerprint = hash(packet), key = `${group}_${fingerprint}`;
      if (s.refusals.includes(fingerprint) || s.withdrawn?.includes(fingerprint)) throw Error('invalid_proof');
      const cached = this.store.get<any>(this.binding, 'auto_ticket_validation', key);
      if (cached) { if (cached.revision !== revision) throw Error('scope_mismatch'); this.distinct(s, cached.request.body.device); return cached.request; }
      if (s.refusals.length >= 30) throw Error('limit_exceeded');
      this.code.verifyGroupedTicket(group);
      try {
        if (revision !== 6 && revision !== 7) throw Error('unsupported_version');
        const ticket = revision === 7 ? s.bundle!.ticket : s.bundle!.r6_ticket;
        const seedHex = revision === 7 ? s.ticket_seed : this.store.get<any>(this.binding, 'code_pair', s.route.r6.pair_id)!.ticket_seed;
        const slot = revision === 7 ? s.route.r7 : s.route.r6;
        adapter.checkFrame({ type: 'add_auto_ticket_packets', group_id: group, after: 0, next: 1, more: false,
          packets: [{ admission: 1, revision, packet_hash: fingerprint, packet }] });
        if (packet.header.ticket_id !== slot.ticket_id || packet.header.origin !== ticket.origin) throw Error('scope_mismatch');
        const ctx = (revision === 7 ? r7 : r6).ticketHpkeContext('request', hash(ticket), packet.header);
        const seed = unhex(seedHex); let bytes: Uint8Array;
        try { bytes = hpkeOpen(seed, unhex(packet.enc), ctx.info, ctx.aad, unhex(packet.ciphertext)); }
        catch (error) { throw Error('invalid_proof'); }
        finally { seed.fill(0); }
        let plain: Body;
        try { plain = unpad(bytes); } finally { bytes.fill(0); }
        if (Object.keys(plain).sort().join() !== 'body,proof,signature') throw Error('invalid_shape');
        const request = { body: plain.body, signature: plain.signature }, b = request.body;
        if (revision === 7) r7.signedShape('ticket-request', request);
        else r6.checkCodeBody('ticket-redeem-signature', b);
        if (revision === 7) verifySigned('ticket-request', request, b.device.sign_key, plain.proof);
        else r6.verifyCodeMessage('ticket-redeem-signature', request, b.device.sign_key, plain.proof);
        r7.correlate(b, { ...(revision === 7 ? { ...r7.MODE, group_id: group } : { extension: 'trusted_add_code_v1', revision: 6 }),
          origin: ticket.origin, ticket_id: ticket.ticket_id, ticket_hash: hash(ticket), request_id: packet.header.request_id, issued: ticket.issued, expires: ticket.expires });
        const proof = revision === 7 ? hex(hmac(unhex(ticket.ticket_key), cat(r7.A7('ticket-redeem'), C(b)))) : r6.ticketRequestProof(ticket.ticket_key, b);
        if (!equal(unhex(proof), unhex(plain.proof))) throw Error('invalid_proof');
        this.distinct(s, b.device);
        this.store.put(this.binding, 'auto_ticket_validation', key, { revision, request }); return request;
      } catch (error) {
        const invalid = error instanceof Error && ['invalid_shape', 'invalid_encoding', 'invalid_signature', 'invalid_proof', 'scope_mismatch', 'forbidden', 'crypto_failed', 'decryption_failed', 'untrusted_signer'].includes(error.message);
        if (invalid) {
          this.refuse(group, fingerprint);
          if (revision === 6) {
            const key = s.route.r6.ticket_id, rejected = this.store.get<string[]>(this.binding, 'code_ticket_rejected', key) ?? [];
            if (!rejected.includes(fingerprint)) this.store.put(this.binding, 'code_ticket_rejected', key, [...rejected, fingerprint]);
          }
        }
        throw error;
      }
    });
  }
  candidate(group: string, entry: Body) {
    return this.boundary('ticket', () => {
    const request = this.validateTicket(group, entry.revision, entry.packet);
    this.store.transaction(() => {
      const s = this.load(group); this.requireCreation(); this.live(s);
      if (hash(entry.packet) !== entry.packet_hash) throw Error('receipt_mismatch');
      if (s.context) throw Error('pair_used');
      const old = this.store.get<any>(this.binding, 'auto_ticket_candidate', group);
      const next = { packet_hash: entry.packet_hash, revision: entry.revision };
      if (old && canonical(old) !== canonical(next)) throw Error('pair_used');
      if (!old) this.store.put(this.binding, 'auto_ticket_candidate', group, next);
    });
    return request;
    });
  }
  selectFrozen(group: string, fence: Body, entries: Body[]) {
    this.sweep();
    return this.boundary('ticket', () => {
      const initial = this.load(group); this.requireCreation(); this.live(initial);
      loser.checkTicketFence(initial.route, fence, entries);
      const candidate = this.store.get<any>(this.binding, 'auto_ticket_candidate', group);
      if (!candidate) throw Error('unavailable');
      const valid: { entry: Body; request: Body }[] = [];
      for (const entry of entries) {
        try { valid.push({ entry, request: this.validateTicket(group, entry.revision, entry.packet) }); }
        catch (error) {
          if (!this.load(group).refusals.includes(entry.packet_hash) && !this.load(group).withdrawn?.includes(entry.packet_hash)) throw error;
          this.log('add_auto.ticket.blocked');
        }
      }
      if (!valid.length || candidate.packet_hash !== valid[0]!.entry.packet_hash || candidate.revision !== valid[0]!.entry.revision) throw Error('receipt_mismatch');
      return this.store.transaction(() => {
        const s = this.load(group); this.requireCreation(); this.live(s);
        loser.checkTicketFence(s.route, fence, entries);
        const old = this.store.get<any>(this.binding, 'auto_ticket_selection', group);
        if (old) {
          if (canonical(old) !== canonical({ candidate, fence, entries })) throw Error('idempotency_conflict');
          return;
        }
        if (s.context) throw Error('unavailable');
        this.store.put(this.binding, 'auto_ticket_selection', group, { candidate, fence, entries });
        for (const candidate of valid) this.distinct(s, candidate.request.body.device);
        const seed = unhex(s.ticket_seed!);
        try {
          for (const losing of valid.slice(1)) {
            if (losing.entry.revision !== 7) { this.refuse(group, losing.entry.packet_hash); continue; }
            const frame = loser.sealTicketRefusal(group, losing.entry, s.bundle!.ticket, losing.request, seed);
            this.generations.establish(group, `refusal_${losing.entry.packet_hash}`, frame);
            this.store.put(this.binding, 'auto_ticket_outbox', `${group}_${losing.entry.packet_hash}`, { frame, sent: false, expires: s.route.expires, deadline: s.deadline });
          }
        } finally { seed.fill(0); }
        // SQLite holds selection, Context, all seals and invalid dispositions in
        // one commit. A failed r6 or r7 winner cannot leave any outbox authority.
        const winner = valid[0]!.entry, packet = this.redeem(group, winner.revision, winner.packet);
        const frame = winner.revision === 7 ? { type: 'add_auto_ticket_result', group_id: group, packet_hash: winner.packet_hash, packet }
          : { type: 'add_auto_legacy_recover', group_id: group, frame: { type: 'add_code_ticket_result', packet_hash: winner.packet_hash, packet } };
        this.store.put(this.binding, 'auto_ticket_outbox', `${group}_${winner.packet_hash}`, { frame, sent: false, expires: s.route.expires, deadline: s.deadline });
        const selected = this.load(group); selected.cursor = fence.through;
        selected.ticket_seed = null; this.save(selected);
        this.log('add_auto_ticket_selection_durable', valid.length);
      });
    });
  }
  redeem(group: string, revision: number, packet: TicketPacket): TicketPacket {
    this.sweep();
    return this.boundary('ticket', () => {
      // Legacy refusal/budget journals deliberately outlive a failed reservation.
      // The reservation hook itself runs in r6's transaction with both fences.
      const initial = this.load(group); this.requireCreation(); this.live(initial);
      if (!initial.publication) throw Error('unavailable');
      const fingerprint = hash(packet);
      if (initial.context && (initial.context.selected_revision !== revision || initial.accepted_packet !== fingerprint)) throw Error('pair_used');
      if (!this.store.get(this.binding, 'auto_ticket_selection', group)) throw Error('unavailable');
      if (revision === 6) {
        if (packet.header.ticket_id !== initial.route.r6.ticket_id) throw Error('scope_mismatch');
        try { return this.code.redeem(packet); }
        catch (error) {
          if (this.store.get<string[]>(this.binding, 'code_ticket_rejected', initial.route.r6.ticket_id)?.includes(fingerprint)) {
            this.refuse(group, fingerprint); throw Error('invalid_proof');
          }
          throw error;
        }
      }
      if (initial.refusals.includes(fingerprint)) throw Error('invalid_proof');
      if (initial.context) return initial.result!;
      this.validateTicket(group, revision, packet);
      try { return this.store.transaction(() => {
        const s = this.load(group); this.live(s);
        if (revision !== 7) throw Error('unsupported_version');
        r7.checkPacket(packet, 'request');
        if (s.context) {
          if (s.context.selected_revision !== 7 || s.accepted_packet !== fingerprint) throw Error('pair_used');
          return s.result!;
        }
        const ticket = s.bundle!.ticket, h = packet.header;
        r7.correlate(h, { ...r7.MODE, group_id: group, origin: ticket.origin, ticket_id: ticket.ticket_id });
        const ctx = r7.ticketHpkeContext('request', hash(ticket), h);
        let plain: Uint8Array;
        const seed = unhex(s.ticket_seed!);
        try { plain = hpkeOpen(seed, unhex(packet.enc), ctx.info, ctx.aad, unhex(packet.ciphertext)); }
        catch (error) { throw Error('invalid_proof'); }
        finally { seed.fill(0); }
        let request: Body;
        try { request = unpad(plain); } finally { plain.fill(0); }
        const keys = Object.keys(request).sort().join();
        if (keys !== 'body,proof,signature') throw Error('invalid_shape');
        const b = request.body;
        verifySigned('ticket-request', { body: b, signature: request.signature }, b.device.sign_key, request.proof);
        r7.correlate(b, { ...r7.MODE, group_id: group, origin: ticket.origin, ticket_id: ticket.ticket_id, ticket_hash: hash(ticket),
          request_id: h.request_id, issued: ticket.issued, expires: ticket.expires });
        const proof = hmac(unhex(ticket.ticket_key), cat(r7.A7('ticket-redeem'), C(b)));
        if (!equal(proof, unhex(request.proof))) throw Error('invalid_proof');
        this.select(s, 7, b.device, fingerprint);
        const body = { ...r7.MODE, group_id: group, request_id: h.request_id, ticket_hash: hash(ticket), device: b.device, offer: s.bundle!.offer, offer_request: s.creation.request };
        r7.checkBody('ticket-result', body);
        const result = { body, mac: hex(hmac(unhex(ticket.ticket_key), cat(r7.A7('ticket-result-mac'), C(body)))) };
        const rctx = r7.ticketHpkeContext('result', hash(ticket), h), encoded = padded(result, 32768);
        try {
          const seal = hpkeSeal(unhex(b.device.enc_key), rctx.info, rctx.aad, encoded);
          s.result = { header: h, enc: hex(seal.enc), ciphertext: hex(seal.ct) };
        } finally { encoded.fill(0); }
        s.ticket_seed = null; this.save(s); return s.result!;
      }); } catch (error) {
        if (error instanceof Error && ['invalid_shape', 'invalid_encoding', 'invalid_signature', 'invalid_proof', 'scope_mismatch', 'forbidden', 'crypto_failed', 'decryption_failed', 'untrusted_signer'].includes(error.message)) this.refuse(group, fingerprint);
        throw error;
      }
    });
  }
  recordLegacy(legacy: any) {
    const s = this.groupForPair(legacy.pair_id); this.requireCreation();
    if (s.context?.selected_revision !== 6 || !legacy.reserved) return;
    const status = { pair_id: legacy.pair_id, offer_hash: legacy.offer_hash, issued: s.route.issued, expires: s.route.expires,
      requester: s.route.requester, joiner: legacy.reserved, transcript_hash: legacy.transcript ? hash(legacy.transcript) : null };
    for (const field of ['hello', 'transcript', 'proof', 'readiness', 'comparison', 'approval', 'plan_binding'] as const)
      if (legacy[field]) this.generations.establish(s.route.group_id, `legacy_${field}`, legacy[field]);
    const previous = this.store.get<any>(this.binding, 'auto_legacy_snapshot', s.route.group_id);
    let plan = previous?.plan ?? null;
    if (legacy.plan_id && legacy.plan_binding) {
      const p = this.store.get<CodePlan>(this.binding, 'membership_plan', legacy.plan_id)!;
      plan = { plan_id: p.plan_id, pair_id: legacy.pair_id, offer_hash: legacy.offer_hash, plan_binding_hash: hash(legacy.plan_binding),
        predecessor_epoch: p.predecessor.body.epoch, predecessor_hash: p.previous,
        survivors: p.predecessor.body.devices.map(device => ({ device, proposal_key: p.proposals.find(q => q.body.endpoint_id === device.id)?.body.enc_key ?? null })) };
    }
    this.generations.establish(s.route.group_id, 'legacy_status', status);
    if (plan) this.generations.establish(s.route.group_id, 'legacy_plan', plan);
    if (legacy.ticket_response) this.generations.establish(s.route.group_id, 'legacy_result', legacy.ticket_response);
    this.store.put(this.binding, 'auto_legacy_snapshot', s.route.group_id, { status, plan });
    // The owner watches its saved group, while an old joiner speaks only the
    // sibling pair. Wake that exact group only after authenticated r6 proof;
    // the owner must fetch/verify the sibling and complete both SAS consents.
    if (legacy.proof) this.notice(s, 'status_changed', { ...r7.MODE, group_id: s.route.group_id, binding: this.binding }, [s.route.requester]);
  }
  legacyProposal(p: CodePlan) {
    if (p.pair_id && this.has(p.pair_id)) this.generations.establish(this.groupForPair(p.pair_id).route.group_id, 'membership_plan', p);
    if (p.pair_id && this.has(p.pair_id) && !this.isR7(p.pair_id))
      this.recordLegacy(this.store.get(this.binding, 'code_pair', p.pair_id));
  }
  beforeLegacyStage(pair: string) {
    const s = this.groupForPair(pair); this.requireCreation(); this.live(s);
    const plan = this.store.get<any>(this.binding, 'auto_legacy_snapshot', s.route.group_id)?.plan;
    if (!plan || this.store.get<any>(this.binding, 'auto_legacy_ack', `${s.route.group_id}_plan`)?.hash !== hash(plan)) throw Error('unavailable');
  }
  admitRpc(frame: Body, creation: boolean) {
    adapter.checkFrame({ type: 'add_auto_rpc', request_id: '00'.repeat(16), frame });
    const readOnly = ['add_auto_packet_probe', 'add_auto_packet_poll', 'add_auto_terminal_probe', 'add_auto_group_inspect', 'add_auto_group_close', 'add_auto_ticket_poll', 'add_auto_read_poll', 'add_auto_read_result'];
    if (readOnly.includes(frame.type)) return;
    const group = frame.group_id ?? frame.context?.group_id ?? frame.route?.group_id;
    const s = this.load(group);
    if (frame.type === 'add_auto_packet_terminal_store') {
      if (frame.route_hash !== s.route_hash || !s.packet_terminals?.some(value => canonical(value) === canonical(frame.result)) || this.now() >= s.route.expires + 600000) throw Error('unavailable');
      return;
    }
    if (frame.type === 'add_auto_terminal_fence' || frame.type === 'add_auto_group_terminal') {
      if (s.disposition !== 'no_admissions' || !s.terminal_candidate || s.context || s.accepted_packet || s.admissions?.length || this.now() >= s.route.expires + 600000 || frame.route_hash !== s.route_hash) throw Error('unavailable');
      if (frame.type === 'add_auto_group_terminal' && (!s.terminal_released || hash(frame.notice) !== hash(s.terminal_candidate))) throw Error('idempotency_conflict');
      return;
    }
    if (frame.type === 'add_auto_group_register') {
      if (!creation && this.store.get<any>(this.binding, 'auto_registration', group)?.route_hash !== hash(frame.route)) throw Error('not_found');
      if (hash(frame.route) !== s.route_hash) throw Error('idempotency_conflict');
    } else if (frame.type === 'add_auto_ticket_fence') {
      if (frame.route_hash !== s.route_hash || !creation && !this.store.get(this.binding, 'auto_ticket_selection', group)) throw Error('not_found');
    } else if (frame.type === 'add_auto_ticket_refusal') {
      const row = this.store.get<any>(this.binding, 'auto_ticket_outbox', `${group}_${frame.packet_hash}`);
      if (!row || hash(row.frame) !== hash(frame) || this.now() >= s.route.expires) throw Error('unavailable');
      this.generations.source(group, `refusal_${frame.packet_hash}`, frame);
    } else if (frame.type === 'add_auto_context_register') this.generations.source(group, 'context', frame.context);
    else if (frame.type === 'add_auto_plan_register') {
      this.generations.source(group, 'planRoute', frame.route);
      if (!creation && !this.store.get(this.binding, 'auto_snapshot_intent', `${group}_plan`)) throw Error('not_found');
    } else if (frame.type === 'add_auto_ticket_result') {
      this.generations.source(group, 'result', frame.packet);
      if (frame.packet_hash !== s.accepted_packet || this.now() >= s.route.expires) throw Error('unavailable');
    } else if (frame.type === 'add_auto_notice') {
      const row = this.store.entries<any>(this.binding, 'auto_notices').find(row => row.value.group_id === group && hash(row.value.envelope) === hash(frame.envelope));
      const savedCommitPlan = s.state === 'committed' && ['plan_start', 'plan_binding'].includes(row?.value.phase);
      if (!row || !creation && !savedCommitPlan && !['evidence', 'status_changed'].includes(row.value.phase)) throw Error('not_found');
      if (row.value.read_cache_id) {
        const read = this.store.get<any>(this.binding, 'auto_reads', row.value.read_cache_id);
        if (!read) throw Error('unavailable');
        this.admitRead(read.job, read.response);
      }
    } else if (frame.type === 'add_auto_legacy_recover') {
      if (s.context?.selected_revision !== 6) throw Error('unavailable');
      const inner = frame.frame;
      if (inner.type === 'add_code_status_register' || inner.type === 'add_code_plan_register') {
        const kind = inner.type === 'add_code_status_register' ? 'status' : 'plan';
        this.generations.source(group, `legacy_${kind}`, inner.route);
        if (!creation && kind === 'plan' && !this.store.get(this.binding, 'auto_legacy_intent', `${group}_plan`)) throw Error('not_found');
      } else if (inner.type === 'add_code_ticket_result') {
        this.generations.source(group, 'legacy_result', inner.packet);
        if (inner.packet_hash !== s.accepted_packet || this.now() >= s.route.expires) throw Error('unavailable');
      } else if (inner.type === 'add_code_read_result') {
        const row = this.store.entries<any>(this.binding, 'auto_legacy_read').find(row => row.value.group === group && hash(row.value.response) === hash(inner.response))?.value;
        if (!row || this.readExpired(row) || row.member_head && row.member_head !== hash(this.store.list(this.binding))) throw Error('unavailable');
      } else if (inner.type === 'add_code_notice') {
        const row = ['code_notifications', 'code_plan_notifications', 'code_progress_notifications'].flatMap(kind => this.store.entries<any>(this.binding, kind))
          .find(row => row.value.pair_id === s.context!.pair_id && hash(row.value.envelope) === hash(inner.envelope));
        if (!row || !creation && !terminal.has(s.state)) throw Error('not_found');
      }
      if (creation && ['add_code_status_register', 'add_code_plan_register'].includes(inner.type) && !terminal.has(s.state)) this.live(s);
      return;
    }
    if (creation && !['add_auto_context_register', 'add_auto_plan_register', 'add_auto_ticket_result', 'add_auto_ticket_refusal', 'add_auto_ticket_fence', 'add_auto_notice'].includes(frame.type)) this.requireCreation();
  }
  legacyRead(group: string, job: Body): Body {
    return this.boundary('read', () => this.store.transaction(() => {
      const s = this.load(group), b = job.request.request?.body ?? job.request;
      if (s.context?.selected_revision !== 6 || b.pair_id !== s.context.pair_id) throw Error('unavailable');
      const key = `${group}_${job.endpoint}_${b.request_id}`, old = this.store.get<any>(this.binding, 'auto_legacy_read', key);
      if (old) {
        if (hash(old.job) !== hash(job)) throw Error('idempotency_conflict');
        if (this.readExpired(old) || old.member_head && old.member_head !== hash(this.store.list(this.binding))) throw Error('unavailable');
        return old.response;
      }
      for (const row of this.store.entries<any>(this.binding, 'auto_legacy_read'))
        if (this.readExpired(row.value)) this.store.remove(this.binding, 'auto_legacy_read', row.id);
      if (this.store.entries(this.binding, 'auto_reads').length + this.store.entries(this.binding, 'auto_legacy_read').length >= 64) throw Error('quota_exceeded');
      const response = this.code.readResult(job.kind, job.endpoint, job.request);
      this.store.put(this.binding, 'auto_legacy_read', key, { group, job, response, deadline: savedWait(this.clock, 60000), expires: this.now() + 60000,
        member_head: ['a_status', 'member_status'].includes(job.kind) ? hash(this.store.list(this.binding)) : null });
      return response;
    }));
  }
  private erase(s: AutoGroup) {
    s.terminal_seed = null; s.bundle = null; s.ticket_seed = null; s.connector_nonce = null; s.result = null; s.packets = []; s.chain = []; s.packet_bytes = 0; s.packet_count = 0;
    // Transport caches have the route lifetime, unlike public source authority.
    for (const row of this.store.entries<any>(this.binding, 'auto_authority'))
      if (row.value.group === s.route.group_id && row.value.kind === 'chain') this.store.remove(this.binding, 'auto_authority', row.id);
    for (const kind of ['auto_notices', 'auto_pair_results']) for (const row of this.store.entries<any>(this.binding, kind)) {
      // These signed public plan objects carry no bearer material. Preserve
      // their exact seals across commit so notice ACKs need not precede CAS;
      // original route/grace expiry still bounds delivery and recovery.
      if (kind === 'auto_notices' && s.state === 'committed' && ['plan_start', 'plan_binding'].includes(row.value.phase)) continue;
      if (row.value.group_id === s.route.group_id) this.store.remove(this.binding, kind, row.id);
    }
  }
  private cleanup(s: AutoGroup) {
    this.store.put(this.binding, 'auto_cleanup', s.route.group_id, { type: 'add_auto_group_close', group_id: s.route.group_id, route_hash: s.route_hash, completed: true });
  }
  private seal(target: Device, operation: string, body: Body) {
    const payload = { kind: r7.MODE.extension, revision: 7, operation, body };
    adapter.checkBootstrap(payload);
    return bootstrapEnvelope(this.binding, payload, this.self, target);
  }
  private dropNotice(s: AutoGroup, phase: string) {
    for (const row of this.store.entries<any>(this.binding, 'auto_notices')) if (row.value.group_id === s.route.group_id && row.value.phase === phase)
      this.store.remove(this.binding, 'auto_notices', row.id);
  }
  private admitNotice(group: string, kind: string, key: string, envelope: Envelope) {
    this.boundary('notice', () => {
      const pairs = new Set(this.store.entries<any>(this.binding, 'code_pair').filter(row => row.value.group_id === group).map(row => row.id));
      let count = 1, bytes = C(envelope).length;
      for (const table of ['auto_notices', 'code_notifications', 'code_plan_notifications', 'code_progress_notifications'])
        for (const row of this.store.entries<any>(this.binding, table)) {
          if (table === kind && row.id === key) continue;
          if (table === 'auto_notices' ? row.value.group_id !== group : !pairs.has(row.value.pair_id)) continue;
          count++; bytes += C(row.value.envelope).length;
        }
      if (count > 64 || bytes > 1048576) throw Error('quota_exceeded');
    });
  }
  private notice(s: AutoGroup, operation: string, body: Body, targets: Device[]) {
    for (const d of targets) {
      const key = `${s.route.group_id}_${operation}_${d.id}`, old = this.store.get<any>(this.binding, 'auto_notices', key);
      if (old?.body_hash === hash(body)) continue;
      const envelope = this.seal(d, operation, body);
      this.admitNotice(s.route.group_id, 'auto_notices', key, envelope);
      this.store.put(this.binding, 'auto_notices', key, { group_id: s.route.group_id, phase: operation, body_hash: hash(body), expires: s.route.expires + 600000,
        envelope, generation: terminal.has(s.state) ? this.generations.current()?.generation : this.generations.require() });
    }
  }
  receive(pair: string, envelope: Envelope): Envelope | null {
    this.sweep();
    return this.boundary('proof', () => {
      const s = this.groupForPair(pair); this.requireCreation(); this.live(s);
      if (s.context?.selected_revision !== 7 || s.context.pair_id !== pair) throw Error('pair_used');
      // Authentication failures from outsiders never burn the reserved group.
      const payload = openBootstrap(envelope, this.binding, this.self, s.context.joiner);
      if (payload.operation === 'chain_request') return this.chain(s, envelope, payload);
      if (payload.operation === 'cancel') {
        adapter.checkBootstrap(payload); this.cancel(s.context.joiner.id, payload.body); return null;
      }
      let failure: unknown;
      const result = this.store.transaction(() => {
        const s = this.groupForPair(pair); this.requireCreation(); this.live(s);
        const old = s.packets.find(p => p.id === envelope.header.id), fingerprint = hash(envelope);
        if (old) { if (old.hash !== fingerprint) throw Error('idempotency_conflict'); return old.response; }
        let response: Envelope | null = null;
        try {
          adapter.checkBootstrap(payload);
          if (payload.operation === 'hello') {
            const b = payload.body;
            r7.correlate(b, { ...r7.MODE, group_id: s.route.group_id, pair_id: pair, offer_hash: s.context!.offer_hash, device: s.context!.joiner });
            if (s.hello) throw Error('pair_used');
            new adapter.ChainCursorPolicy(s.route.predecessor_epoch, s.chain).requireHello();
            const { secret, ...qr } = s.bundle!.offer.body.invitation.body.qr;
            const transcript = { ...qr, owner_key: s.predecessor.body.owner_key, device: s.context!.joiner, device_nonce: b.device_nonce,
              connector_nonce: s.connector_nonce, revision: 7, confirmation: r7.MODE.confirmation, capability: r7.MODE.capability,
              group_id: s.route.group_id, offer_hash: s.context!.offer_hash };
            r7.checkBody('pair-transcript', transcript);
            s.hello = b; s.transcript = transcript; s.context!.transcript_hash = hash(transcript); s.state = 'challenged';
            const challenge = { transcript, connector_proof: hex(hmac(unhex(secret), cat(r7.A7('pair-connector'), unhex(hash(transcript))))),
              connector_signature: signed('pair-transcript', transcript, this.self.signing).signature };
            response = this.seal(s.context!.joiner, 'challenge', challenge);
          } else if (payload.operation === 'accept') {
            if (!s.transcript || s.acceptance) throw Error('pair_used');
            const { proof, label, acceptance } = payload.body;
            r7.correlate(proof.transcript, s.transcript);
            const invitation = s.bundle!.offer.body.invitation;
            const chain = Array.from({ length: s.predecessor.body.epoch }, (_, i) => this.store.get<DeviceList>(this.binding, 'list_epoch', String(i + 1))!);
            verifyTrustedChain(invitation, chain);
            const { commitment, ...base } = s.bundle!.offer.body;
            if (commitment !== hex(sha(cat(r7.A7('commitment'), C({ offer: base, connector_nonce: s.transcript.connector_nonce }))))) throw Error('invalid_proof');
            for (const role of ['device', 'connector']) {
              const expected = hmac(unhex(invitation.body.qr.secret), cat(r7.A7(`pair-${role}`), unhex(hash(s.transcript))));
              if (!equal(expected, unhex(proof[`${role}_proof`]))) throw Error('invalid_proof');
            }
            verifySigned('pair-transcript', { body: s.transcript, signature: proof.device_signature }, s.context!.joiner.sign_key);
            verifySigned('pair-transcript', { body: s.transcript, signature: proof.connector_signature }, s.predecessor.body.connector.sign_key);
            verifySigned('device-label', label, s.context!.joiner.sign_key);
            r7.correlate(label.body, { ...r7.MODE, group_id: s.route.group_id, binding: this.binding, pair_id: pair,
              transcript_hash: hash(s.transcript), device: s.context!.joiner });
            const ctx = { ...r7.MODE, group_id: s.route.group_id, binding: this.binding, pair_id: pair,
              offer_hash: s.context!.offer_hash, transcript_hash: hash(s.transcript), device: s.context!.joiner,
              predecessor_epoch: s.route.predecessor_epoch, predecessor_hash: s.route.predecessor_hash, expires: s.route.expires, label_hash: hash(label) };
            verifySigned('auto-accept', acceptance, s.context!.joiner.sign_key); r7.correlate(acceptance.body, ctx);
            s.proof = proof; s.label = label; s.acceptance = acceptance; s.state = 'auto_accepted';
            this.save(s);
            this.dropNotice(s, 'group_ready');
            this.notice(s, 'authorization', this.authorizationBody(s)!, [s.route.requester]);
          } else throw Error('unsupported_operation');
          if (s.packet_count + 1 + (response ? 1 : 0) > 16 || s.packet_bytes + C(envelope).length + (response ? C(response).length : 0) > 1048576) throw Error('limit_exceeded');
          s.packet_count += 1 + (response ? 1 : 0); s.packet_bytes += C(envelope).length + (response ? C(response).length : 0);
          s.packets.push({ id: envelope.header.id, hash: fingerprint, response }); this.save(s); return response;
        } catch (error) {
          if (!(error instanceof Error) || !['invalid_shape', 'invalid_encoding', 'invalid_signature', 'invalid_proof', 'scope_mismatch', 'idempotency_conflict', 'pair_used', 'unsupported_operation', 'unsupported_version', 'untrusted_signer', 'list_rollback'].includes(error.message)) throw error;
          this.terminate(s, 'failed', 'invalid_proof'); failure = error; return null;
        }
      });
      if (failure) throw failure; return result;
    });
  }
  private chain(initial: AutoGroup, envelope: Envelope, payload: Body): Envelope {
    return this.boundary('chain', () => {
      // Shared verification/work ingress is charged even for exact replays.
      this.code.verifyAutoRead();
      return this.store.transaction(() => {
        const s = this.load(initial.route.group_id); this.requireCreation(); this.live(s);
        adapter.checkBootstrap(payload);
        const req = payload.body, pair = s.context!.pair_id, fingerprint = hash(envelope);
        if (req.request_id !== envelope.header.id) throw Error('scope_mismatch');
        const old = s.packets.find(p => p.id === envelope.header.id);
        if (old) {
          if (old.hash !== fingerprint || !old.response) throw Error('idempotency_conflict');
          return old.response;
        }
        adapter.checkChainAdmission(s.route, s.context, s.bundle!.offer, req, s.context!.joiner,
          this.store.list(this.binding), this.now(), !!s.hello);
        const cursor = new adapter.ChainCursorPolicy(s.route.predecessor_epoch, s.chain);
        if (req.after_epoch !== cursor.servedThrough) throw Error('idempotency_conflict');
        if (s.chain.length >= 6) throw Error('limit_exceeded');
        const pairBytes = (e: Envelope) => C({ type: 'pair', pair_id: pair, envelope: e }).length;
        if (pairBytes(envelope) > 10000) throw Error('limit_exceeded');
        let page: Body;
        try {
          const archive = Array.from({ length: s.route.predecessor_epoch }, (_, i) =>
            this.store.get<DeviceList>(this.binding, 'list_epoch', String(i + 1))!);
          if (archive.some(list => !list)) throw Error('unavailable');
          // Compute the complete deterministic remaining partition before serving
          // any prefix. Missing genesis or oversized history never becomes hello.
          const pages: Body[] = [];
          let after = cursor.servedThrough;
          while (after < s.route.predecessor_epoch) {
            const next = adapter.chainPage(s.bundle!.offer, { ...req, after_epoch: after }, archive);
            pages.push(next); after += next.lists.length;
            if (pages.length + s.chain.length > 6) throw Error('limit_exceeded');
          }
          adapter.checkChainBudget(pages, s.packet_count, s.packet_bytes);
          page = pages[0]!;
        } catch (error) {
          const code = error instanceof Error && error.message === 'limit_exceeded' ? 'limit_exceeded' : 'unavailable';
          this.log('add_auto_error_type_native'); this.log(`add_auto_error_${code}`); this.log('add_auto.chain.blocked');
          const { device: _device, ...scope } = req;
          page = { ...scope, lists: [], more: false, error: code };
        }
        // Even refusals consume an exchange. Never consume the handshake reserve.
        if (s.packet_count + 2 + 4 > 16 || s.packet_bytes + pairBytes(envelope) + adapter.chainPairSize('chain_result', page) + 600000 > 1048576)
          throw Error('limit_exceeded');
        cursor.record(envelope.header.id, req, page);
        const response = this.seal(s.context!.joiner, 'chain_result', page);
        s.chain = cursor.snapshot(); s.packet_count += 2; s.packet_bytes += pairBytes(envelope) + pairBytes(response);
        s.packets.push({ id: envelope.header.id, hash: fingerprint, response });
        this.save(s); return response;
      });
    });
  }
  private authorizationBody(s: AutoGroup): Body | null {
    if (!s.acceptance || !s.bundle) return null;
    return { ...r7.MODE, group_id: s.route.group_id, binding: this.binding, offer_request: s.creation.request,
      offer: s.bundle.offer, proof: s.proof, label: s.label, acceptance: s.acceptance };
  }
  authorization(sender: string, body: Body): Body | null {
    return this.boundary('authorize', () => {
      adapter.checkAppBody('trusted_add_auto_authorization_get', body);
      const s = this.load(body.group_id); this.owner(s, sender); return this.authorizationBody(s);
    });
  }
  private owner(s: AutoGroup, sender: string) {
    const current = this.store.list(this.binding).body.devices.find(d => d.id === sender && d.admin);
    if (!current || sender !== s.route.requester.id || current.sign_key !== s.route.requester.sign_key) throw Error('forbidden');
  }
  approve(sender: string, approval: SignedAuto): { approval_hash: string } {
    this.sweep();
    return this.boundary('authorize', () => this.store.transaction(() => {
      const s = this.load(approval.body.group_id); this.requireCreation(); this.live(s); this.owner(s, sender);
      if (!this.#relayReady || !this.peersEligible()) throw Error('upgrade_required');
      if (!s.acceptance || !s.proof || !s.label) throw Error('invalid_proof');
      verifySigned('auto-accept', s.acceptance, s.context!.joiner.sign_key);
      verifySigned('auto-approve', approval, s.predecessor.body.owner_key);
      r7.correlate(approval.body, { ...s.acceptance.body, acceptance_hash: hash(s.acceptance) });
      if (s.approval && canonical(s.approval) !== canonical(approval)) throw Error('idempotency_conflict');
      s.approval = approval; s.state = 'authorizing'; this.save(s);
      return { approval_hash: hash(approval) };
    }));
  }
  authorized(pair: string, sender?: string): Device {
    const s = this.groupForPair(pair); this.requireCreation(); this.live(s); this.owner(s, sender ?? s.route.requester.id);
    if (!this.#relayReady || !this.peersEligible()) throw Error('upgrade_required');
    if (s.context?.selected_revision !== 7 || !s.acceptance || !s.approval || !s.proof) throw Error('invalid_proof');
    verifySigned('auto-accept', s.acceptance, s.context.joiner.sign_key);
    verifySigned('auto-approve', s.approval, s.predecessor.body.owner_key);
    r7.correlate(s.approval.body, { ...s.acceptance.body, acceptance_hash: hash(s.acceptance) });
    return s.context.joiner;
  }
  link(p: CodePlan): SignedAuto {
    const s = this.groupForPair(p.pair_id!); this.authorized(p.pair_id!, p.requester);
    if (p.remove.length || p.previous !== s.route.predecessor_hash || canonical(p.added) !== canonical(s.context!.joiner)) throw Error('scope_mismatch');
    if (s.start) { if (s.start.body.plan_id !== p.plan_id) throw Error('idempotency_conflict'); return s.start; }
    s.start = signed('plan-start', { ...s.acceptance!.body, acceptance_hash: hash(s.acceptance), approval_hash: hash(s.approval), plan_id: p.plan_id, next_epoch: p.next_epoch }, this.self.signing);
    s.planRoute = { ...r7.MODE, group_id: s.route.group_id, binding: this.binding, plan_id: p.plan_id, plan_start_hash: hash(s.start), pair_id: p.pair_id,
      offer_hash: s.context!.offer_hash, transcript_hash: s.context!.transcript_hash, predecessor_epoch: s.route.predecessor_epoch, predecessor_hash: s.route.predecessor_hash,
      survivors: s.route.survivors.map((device: Device) => ({ device, proposal_key: null })) };
    adapter.correlateSnapshots(s.route, s.context, s.planRoute); this.save(s);
    this.notice(s, 'plan_start', s.start, s.predecessor.body.devices); return s.start;
  }
  snapshotAck(kind: 'context' | 'plan', snapshot: Body, digest: string) {
    this.store.transaction(() => {
      const s = this.load(snapshot.group_id), current = kind === 'context' ? s.context : s.planRoute;
      if (!current || hash(snapshot) !== digest || hash(current) !== digest) throw Error('receipt_mismatch');
      const generation = this.generations.source(snapshot.group_id, kind === 'context' ? 'context' : 'planRoute', snapshot);
      this.store.put(this.binding, 'auto_snapshot_ack', `${snapshot.group_id}_${kind}`, { hash: digest, generation });
    });
  }
  beforeStage(pair: string) {
    const s = this.groupForPair(pair); this.authorized(pair);
    if (!s.planRoute || this.store.get<any>(this.binding, 'auto_snapshot_ack', `${s.route.group_id}_plan`)?.hash !== hash(s.planRoute)) throw Error('unavailable');
  }
  proposal(p: CodePlan) {
    const s = this.groupForPair(p.pair_id!); this.requireCreation(); this.generations.establish(s.route.group_id, 'membership_plan', p); if (!s.planRoute) throw Error('unavailable');
    const next = { ...s.planRoute, survivors: s.planRoute.survivors.map((entry: Body) => ({ ...entry, proposal_key: p.proposals.find(q => q.body.endpoint_id === entry.device.id)?.body.enc_key ?? null })) };
    adapter.checkSnapshotReplay('plan', s.planRoute, next); s.planRoute = next; this.save(s);
  }
  bind(planId: string, list: DeviceList): SignedAuto {
    return this.boundary('plan', () => this.store.transaction(() => {
      const p = this.store.get<CodePlan>(this.binding, 'membership_plan', planId);
      if (!p?.pair_id) throw Error('unavailable');
      const s = this.groupForPair(p.pair_id); this.authorized(p.pair_id);
      if (!s.start || s.start.body.plan_id !== planId) throw Error('scope_mismatch');
      this.beforeStage(p.pair_id);
      verifyList(list, p.predecessor.body.owner_key, p.predecessor);
      const survivors = [p.predecessor.body.connector, ...p.predecessor.body.devices];
      if (p.state !== 'staging' || p.proposals.length !== survivors.length || p.remove.length) throw Error('survivor_pending');
      const rotated = survivors.map(d => {
        const proposal = p.proposals.find(q => q.body.endpoint_id === d.id), q = proposal?.body;
        if (!q || q.plan_id !== planId || q.binding !== this.binding || q.next_epoch !== p.next_epoch || q.previous !== p.previous ||
          q.key_id === d.key_id || q.enc_key === d.enc_key || !verify(unhex(d.sign_key), cat(domain('key-proposal'), C(q)), unhex(proposal.signature))) throw Error('invalid_proof');
        return { ...d, key_id: q.key_id, enc_key: q.enc_key };
      });
      const expected = { ...p.predecessor.body, epoch: p.next_epoch, previous: p.previous, connector: rotated[0],
        devices: [...rotated.slice(1), p.added].sort((a, b) => a!.id.localeCompare(b!.id)) };
      if (canonical(list.body) !== canonical(expected)) throw Error('scope_mismatch');
      const binding = signed('plan-binding', { ...s.start.body, plan_start_hash: hash(s.start), list_hash: hash(list) }, this.self.signing);
      if (s.plan && canonical(s.plan) !== canonical(binding)) throw Error('idempotency_conflict');
      s.plan = binding; this.save(s); this.notice(s, 'plan_binding', binding, [...s.predecessor.body.devices, s.context!.joiner]); return binding;
    }));
  }
  commitBoundary<T>(pair: string | null, work: () => T): T { return pair && this.isR7(pair) ? this.boundary('commit', work) : work(); }
  committed(p: CodePlan, list: DeviceList) {
    // Membership checked every proposal and owner signature, then CAS advanced
    // the head within this transaction. The authority being
    // consumed is the predecessor's negotiated membership, not fresh acceptances
    // from the just-added device (which gate subsequent event publication).
    const s = this.groupForPair(p.pair_id!); this.requireCreation(s.predecessor);
    if (!s.start || !s.plan || s.start.body.plan_id !== p.plan_id || s.plan.body.list_hash !== hash(list) || this.now() < s.route.issued || this.now() >= s.route.expires) throw Error('scope_mismatch');
    const receipt = signed('commit-receipt', { ...s.acceptance!.body, acceptance_hash: hash(s.acceptance), approval_hash: hash(s.approval), plan_id: p.plan_id,
      plan_binding_hash: hash(s.plan), epoch: list.body.epoch, list_hash: hash(list), state: 'committed' }, this.self.signing);
    const d = { ...r7.MODE, group_id: s.route.group_id, binding: this.binding, pair_id: p.pair_id, transcript_hash: s.context!.transcript_hash, device: p.added };
    const metadata = signed('device-metadata', { ...d, name: s.label!.body.name, platform: s.label!.body.platform, added_by: s.route.requester.id,
      added_at: this.now(), label_hash: hash(s.label), epoch: list.body.epoch, list_hash: hash(list) }, this.self.signing);
    const event = signed('device_added', { ...d, epoch: list.body.epoch, list_hash: hash(list), added_at: metadata.body.added_at,
      receipt_hash: hash(receipt), metadata_hash: hash(metadata) }, this.self.signing);
    s.receipt = receipt; s.metadata = metadata; s.event = event; s.list = list; s.state = 'committed';
    const body = { request: s.creation.request, event, label: s.label, metadata, receipt }; adapter.checkAppBody('trusted_add_auto_device_added', body);
    this.store.put(this.binding, 'auto_event', `${s.route.group_id}_${list.body.epoch}`, { body, request_id: id(),
      generation: this.generations.require(), recipients: list.body.devices.map(device => ({ id: device.id, sign_key: device.sign_key, state: 'pending' })), envelope: null });
    this.store.put(this.binding, 'device_profile', p.added!.id, { name: metadata.body.name, platform: metadata.body.platform, added_by: metadata.body.added_by, added_at: metadata.body.added_at });
    this.erase(s); this.save(s);
    const staged = this.store.get<any>(this.binding, 'staged_key', p.plan_id);
    if (!staged) throw Error('rotation_required');
    const encryption = unhex(staged.seed);
    try {
      this.store.enqueue(this.binding, { device: list.body.connector, signing: this.self.signing, encryption }, {
        kind: 'app_v3', operation: 'membership_result', request_id: id(), scope: null,
        body: { plan_id: p.plan_id, clientActionId: p.clientActionId, list }, preview: null,
      });
    } finally { encryption.fill(0); }
    // The unselected r6 sibling is fenced and erased, never issued a fake r7
    // receipt. Its cancellation cannot overwrite this durable commit winner.
    this.code.terminateGrouped(s.route.r6.pair_id, 'cancelled', 'user_cancelled');
    this.store.releaseReserve(this.binding, `auto_${s.route.group_id}`); this.cleanup(s);
  }
  requireSignedCancellation(): never { return this.boundary('cancel', () => { throw Error('invalid_shape'); }); }
  cancel(sender: string, request: SignedAuto) {
    this.sweep();
    return this.boundary('cancel', () => this.store.transaction(() => {
      const s = this.load(request.body.group_id), b = request.body;
      const d = sender === s.route.requester.id ? s.route.requester : s.context?.joiner;
      if (!d || d.id !== sender || b.requester !== sender) throw Error('forbidden');
      verifySigned('cancel', request, d.sign_key);
      r7.correlate(b, { ...r7.MODE, group_id: s.route.group_id, binding: this.binding });
      if (sender !== s.route.requester.id && b.pair_id !== s.context?.pair_id || b.pair_id !== null && b.pair_id !== s.context?.pair_id || b.transcript_hash !== null && b.transcript_hash !== s.context?.transcript_hash) throw Error('scope_mismatch');
      this.terminate(s, 'cancelled', 'user_cancelled'); return { group_id: s.route.group_id };
    }));
  }
  refuse(group: string, fingerprint: string) {
    this.store.transaction(() => {
      const s = this.load(group); r7.bytes(fingerprint, 32);
      if (!s.refusals.includes(fingerprint)) {
        if (s.refusals.length >= 30) throw Error('quota_exceeded'); s.refusals.push(fingerprint); this.save(s);
      }
    });
  }
  advance(group: string, poll: Body, page: Body) {
    this.store.transaction(() => {
      adapter.checkTicketPage(poll, page); const s = this.load(group);
      if (s.cursor !== poll.after || page.group_id !== group || page.packets.some((entry: Body) => !s.refusals.includes(entry.packet_hash) && !s.withdrawn?.includes(entry.packet_hash) && s.accepted_packet !== entry.packet_hash)) throw Error('scope_mismatch');
      s.cursor = page.next; this.save(s);
    });
  }
  private readGrace(s: AutoGroup, job: Body) {
    if (job.admission !== 'historical' || job.request.body.recipient !== 'reserved') return;
    const elapsed = Math.floor(this.clock.now()) - s.deadline.sampledAt;
    if (this.clock.id !== s.deadline.clock || elapsed < 0 || elapsed >= s.deadline.remaining + 600000 || this.now() >= s.route.expires + 600000) throw Error('unavailable');
  }
  readExpired(row: Body): boolean {
    return row.expires <= this.now() || rebaseWait(row.deadline, this.clock, 60000, 0).remaining <= 0;
  }
  private evidenceNotice(s: AutoGroup, job: Body, key: string, result: Body, member?: Device) {
    const request = job.request.body;
    const saved = request.plan_id === null
      ? request.recipient === 'reserved' ? s.context?.joiner : s.route.requester
      : s.planRoute?.survivors.find((row: Body) => row.device.id === request.device_id)?.device;
    const successor = s.list?.body.devices.find(d => d.id === request.device_id && d.sign_key === saved?.sign_key && d.enc_key === key);
    const target = member ?? (saved?.enc_key === key ? saved : successor);
    if (!target || target.enc_key !== key) throw Error('unavailable');
    const fits = C({ kind: r7.MODE.extension, revision: 7, operation: 'evidence', body: result }).length + 4 <= 65536;
    // A notice is an optional acceleration of the independently durable read.
    // Its unchanged capacity must never prevent storing that read's result.
    try {
      const operation = fits ? 'evidence' : 'status_changed';
      this.notice(s, operation, fits ? result : { ...r7.MODE, group_id: s.route.group_id, binding: this.binding }, [target]);
      const id = `${s.route.group_id}_${operation}_${target.id}`, notice = this.store.get<any>(this.binding, 'auto_notices', id)!;
      this.store.put(this.binding, 'auto_notices', id, { ...notice,
        read_cache_id: `${request.device_id}_${request.request_id}_${job.admission}` });
      this.log('add_auto.notice.ok');
    } catch (error) {
      if (!(error instanceof Error) || !['quota_exceeded', 'limit_exceeded'].includes(error.message)) throw error;
      this.log('add_auto_error_type_native'); this.log(`add_auto_error_${error.message}`); this.log('add_auto.notice.degraded');
    }
  }
  async readResult(job: Body): Promise<Body | null> {
    this.log('add_auto.read.started');
    try {
      adapter.checkFrame({ type: 'add_auto_read_requests', channel: job?.request?.body?.plan_id ? 'survivor_evidence' : 'status', requests: [job] });
      const { request } = job, b = request.body;
      this.code.verifyAutoRead();
      if (job.endpoint !== b.device_id || !['historical', 'member'].includes(job.admission)) throw Error('unavailable');
      const s = this.load(b.group_id), current = job.admission === 'member' ? this.store.list(this.binding).body.devices.find(d => d.id === b.device_id) : undefined;
      if (job.admission === 'member' && !current) throw Error('unavailable');
      this.readGrace(s, job);
      const snapshot = hash([s.route, s.context, s.planRoute, current ?? null]);
      const key = await adapter.authorizeEvidence(s.route, s.context, s.planRoute, request, this.now(), current);
      const result = this.store.transaction(() => {
        const s = this.load(b.group_id), member = job.admission === 'member' ? this.store.list(this.binding).body.devices.find(d => d.id === b.device_id) : undefined;
        if (hash([s.route, s.context, s.planRoute, member ?? null]) !== snapshot) throw Error('unavailable');
        this.readGrace(s, job);
        const cacheId = `${b.device_id}_${b.request_id}_${job.admission}`;
        const original = this.store.get<any>(this.binding, 'auto_reads', cacheId);
        if (original && this.readExpired(original)) throw Error('unavailable');
        for (const entry of this.store.entries<any>(this.binding, 'auto_reads')) {
          if (this.readExpired(entry.value) || entry.id !== cacheId && entry.value.member_head && entry.value.member_head !== hash(this.store.list(this.binding))) { this.store.remove(this.binding, 'auto_reads', entry.id); continue; }
          if (entry.value.job.endpoint === job.endpoint && entry.value.job.request.body.request_id === b.request_id && canonical(entry.value.job) !== canonical(job)) throw Error('idempotency_conflict');
          if (entry.value.job.endpoint === job.endpoint && entry.id !== cacheId && !entry.value.response) throw Error('request_in_flight');
        }
        let cached = this.store.get<any>(this.binding, 'auto_reads', cacheId);
        if (cached) {
          if (canonical(cached.job) !== canonical(job)) throw Error('idempotency_conflict');
          if (cached.key !== key || cached.member_head !== (member ? hash(this.store.list(this.binding)) : null)) throw Error('unavailable');
          if (cached.response) return cached.response;
        } else {
          if (this.store.entries(this.binding, 'auto_reads').length + this.store.entries(this.binding, 'auto_legacy_read').length >= 64) throw Error('quota_exceeded');
          this.code.chargeAutoRead(b.group_id, b.device_id, b.plan_id);
          cached = { job, key, deadline: savedWait(this.clock, 60000), member_head: member ? hash(this.store.list(this.binding)) : null, expires: Math.min(this.now() + 60000,
            job.admission === 'historical' && b.recipient === 'reserved' ? s.route.expires + 600000 : Number.MAX_SAFE_INTEGER), response: null, sent: false };
          this.store.put(this.binding, 'auto_reads', cacheId, cached);
        }
        if (!terminal.has(s.state)) return null;
        const committed = s.state === 'committed' && s.context?.selected_revision === 7;
        const state = s.state === 'committed' ? committed ? 'committed' : 'unavailable' : 'noncommitted';
        const success = (field: keyof AutoGroup) => committed ? s[field] : null;
        const body = { ...r7.MODE, group_id: b.group_id, request: b, state, missing_survivors: 0,
          acceptance: success('acceptance'), approval: success('approval'), start: state === 'noncommitted' ? s.start : success('start'),
          plan: state === 'noncommitted' ? s.plan : success('plan'), list: success('list'), receipt: success('receipt'), terminal: state === 'noncommitted' ? s.terminal : null,
          label: success('label'), metadata: success('metadata'), event: success('event') };
        const result = signed('evidence-result', body, this.self.signing);
        const info = cat(r7.A7('evidence-response'), unhex(hash(request))), plain = padded(result, r7.evidenceBucket(result));
        let sealed;
        try { sealed = hpkeSeal(unhex(key), info, C(b), plain); } finally { plain.fill(0); }
        const response = { type: 'add_auto_evidence_result', request_id: b.request_id, enc: hex(sealed.enc), ciphertext: hex(sealed.ct) };
        adapter.checkFrame(response);
        this.evidenceNotice(s, job, key, result, member);
        this.store.put(this.binding, 'auto_reads', cacheId, { ...cached, response }); return response;
      });
      this.log('add_auto.read.ok'); return result;
    } catch (error) {
      this.log('add_auto_error_type_native'); this.log('add_auto_error_unavailable'); this.log('add_auto.read.failed'); throw error;
    } finally { this.log('add_auto.read.progress'); }
  }
  admitRead(job: Body, response: Body) {
    const b = job.request.body, cached = this.store.get<any>(this.binding, 'auto_reads', `${b.device_id}_${b.request_id}_${job.admission}`);
    this.readGrace(this.load(b.group_id), job);
    if (!cached || this.readExpired(cached) || canonical(cached.response) !== canonical(response) ||
      cached.member_head && cached.member_head !== hash(this.store.list(this.binding))) throw Error('unavailable');
  }
  admitEvent(envelope: Envelope): boolean {
    const row = this.store.entries<any>(this.binding, 'auto_event').find(row => row.value.envelope?.header.id === envelope.header.id);
    if (!row || row.value.published) return true;
    if (this.peersEligible() && envelope.header.epoch === this.store.list(this.binding).body.epoch) return true;
    this.log('add_auto_event_deferred'); this.log('add_auto_error_upgrade_required'); return false;
  }
  eventStored(envelope: Envelope) {
    this.store.transaction(() => {
      const row = this.store.entries<any>(this.binding, 'auto_event').find(row => row.value.envelope?.header.id === envelope.header.id);
      if (!row) return;
      if (hash(row.value.envelope) !== hash(envelope)) throw Error('receipt_mismatch');
      this.store.put(this.binding, 'auto_event', row.id, { ...row.value, published: true });
    });
  }
  queueEvents(identity: Identity): number {
    return this.boundary('notice', () => this.store.transaction(() => {
      const list = this.store.list(this.binding), events = this.store.entries<any>(this.binding, 'auto_event');
      let count = 0;
      const cursor = this.store.get<{ after: string }>(this.binding, 'auto_event_cursor', 'current')?.after ?? '';
      const ordered = [...events.filter(row => row.id > cursor), ...events.filter(row => row.id <= cursor)];
      for (const row of ordered.slice(0, 2)) {
        this.store.put(this.binding, 'auto_event_cursor', 'current', { after: row.id });
        const event = row.value;
        for (const recipient of event.recipients) {
          const current = list.body.devices.find(d => d.id === recipient.id && d.sign_key === recipient.sign_key);
          if (!current) recipient.state = 'retired';
          else if (event.envelope && recipient.state === 'pending') {
            const h = event.envelope.header;
            const ack = this.store.db.query<{ through: number }, [string, number, string, string]>(
              'SELECT through FROM e2e_acks WHERE binding=? AND epoch=? AND sender=? AND recipient=?'
            ).get(this.binding, h.epoch, h.sender, recipient.id);
            if (ack && ack.through >= h.seq) recipient.state = 'delivered';
          }
        }
        const pending = event.recipients.some((r: Body) => r.state === 'pending');
        if (!pending) { this.store.put(this.binding, 'auto_event', row.id, event); continue; }
        if (event.envelope?.header.epoch === list.body.epoch) {
          // Ordinary replay/fetch retains this exact envelope. Stored is never
          // converted into an endpoint delivery receipt.
          this.log('add_auto_event_replay'); this.store.put(this.binding, 'auto_event', row.id, event); continue;
        }
        if (!this.peersEligible()) {
          this.log('add_auto_event_deferred'); this.log('add_auto_error_upgrade_required'); this.store.put(this.binding, 'auto_event', row.id, event); continue;
        }
        if (count >= 2) break;
        adapter.checkAppBody('trusted_add_auto_device_added', event.body);
        event.published = false;
        event.envelope = this.store.enqueue(this.binding, identity, { kind: 'app_v3', operation: 'trusted_add_auto_device_added', request_id: event.request_id,
          scope: null, body: event.body, preview: null });
        this.store.put(this.binding, 'auto_event', row.id, event); count++; this.log('add_auto_event_pending');
      }
      return count;
    }));
  }
  private terminate(s: AutoGroup, state: 'cancelled' | 'expired' | 'stale' | 'failed', reason: string) {
    if (terminal.has(s.state)) return;
    if (s.start) {
      const p = this.store.get<CodePlan>(this.binding, 'membership_plan', s.start.body.plan_id);
      if (!p || p.state === 'committed' || hash(s.start) !== s.planRoute?.plan_start_hash) throw Error('scope_mismatch');
      const staged = this.store.get<any>(this.binding, 'staged_key', p.plan_id);
      if (staged && (staged.proposal.body.plan_id !== p.plan_id || staged.proposal.body.previous !== p.previous || staged.proposal.body.next_epoch !== p.next_epoch ||
        staged.proposal.body.enc_key !== hex(publicKey('X25519', unhex(staged.seed))) || this.store.list(this.binding).body.connector.enc_key === staged.proposal.body.enc_key)) throw Error('scope_mismatch');
      this.store.put(this.binding, 'membership_plan', p.plan_id, { ...p, state: 'cancelled' });
      if (this.store.get<any>(this.binding, 'membership_active', p.previous)?.plan_id === p.plan_id) this.store.remove(this.binding, 'membership_active', p.previous);
      this.store.remove(this.binding, 'staged_key', p.plan_id);
      const prepare = this.store.get<any>(this.binding, 'prepare', p.clientActionId);
      if (prepare?.plan_id === p.plan_id) this.store.put(this.binding, 'prepare', p.clientActionId, { ...prepare, state: 'cancelled' });
    }
    if ((state === 'cancelled' || state === 'expired') && s.disposition === 'undecided' && s.admissions?.length === 0 && !s.context && !s.accepted_packet && !s.result && !s.start && s.terminal_seed && s.bundle &&
      !this.store.get(this.binding,'auto_ticket_candidate',s.route.group_id) && !this.store.get(this.binding,'auto_ticket_selection',s.route.group_id)) {
      const now = this.now();
      // Losing a clock witness retires local authority immediately, but cannot
      // authenticate expiry before the original signed wall-clock boundary.
      if (now >= s.route.issued && (state === 'expired' ? now >= s.route.expires : now < s.route.expires)) {
        const seed = unhex(s.terminal_seed);
        try { s.terminal_candidate = groupTerminal.prepareTerminalNotice(s.bundle.ticket, seed, state, now); } finally { seed.fill(0); }
        s.disposition = 'no_admissions'; this.log('add_auto.notice.progress');
      } else {
        this.log('add_auto_error_type_native'); this.log('add_auto_error_pair_expired'); this.log('add_auto.notice.blocked');
      }
    }
    s.terminal = signed('terminal-receipt', { ...r7.MODE, group_id: s.route.group_id, binding: this.binding,
      selected_revision: s.context?.selected_revision ?? null, pair_id: s.context?.pair_id ?? null, offer_hash: s.context?.offer_hash ?? null,
      transcript_hash: s.context?.transcript_hash ?? null, predecessor_epoch: s.route.predecessor_epoch, predecessor_hash: s.route.predecessor_hash,
      plans: s.start ? [{ plan_id: s.start.body.plan_id, plan_start_hash: hash(s.start) }] : [], state, reason }, this.self.signing);
    s.state = state; this.erase(s); this.save(s);
    this.code.terminateGrouped(s.route.r6.pair_id, state, reason);
    this.store.releaseReserve(this.binding, `auto_${s.route.group_id}`); this.cleanup(s);
    if ((state === 'cancelled' || state === 'expired') && (s.disposition === 'packet_outcomes' || s.admissions?.length || s.context || s.accepted_packet)) {
      this.log('add_auto_error_type_native'); this.log('add_auto_error_packet_outcome_exists'); this.log('add_auto.ticket.blocked');
    }
  }
  offer(sender: string, creation: Body, url: string): Body {
    this.sweep();
    return this.boundary('publish', () => this.store.transaction(() => {
      if (!this.eligible()) throw Error('upgrade_required');
      r7.checkBody('group-create', creation);
      const r = creation.request.body, predecessor = this.store.list(this.binding);
      verifySigned('offer-request', creation.request, predecessor.body.owner_key);
      r6.verifyCodeMessage('offer-request', creation.r6_request, predecessor.body.owner_key);
      r7.lifetime(r, this.now(), 'self');
      r7.correlate(r, { binding: this.binding, requester: sender, predecessor_epoch: predecessor.body.epoch,
        predecessor_hash: hash(predecessor), owner_key: predecessor.body.owner_key });
      const requester = predecessor.body.devices.find(d => d.id === sender && d.admin);
      if (!requester || r.origin !== new URL(url).origin.replace(/^wss:/, 'https:')) throw Error('forbidden');
      r7.correlate(creation.r6_request.body, { extension: 'trusted_add_code_v1', revision: 6, ...r.r6_record, binding: this.binding,
        requester: sender, clientActionId: r.r6_action_id, epoch: r.predecessor_epoch, list_hash: r.predecessor_hash, owner_key: r.owner_key, admin: false });
      const old = this.store.get<{ group_id: string; hash: string }>(this.binding, 'auto_action', r.action_id);
      if (old) {
        if (old.hash !== hash(creation)) throw Error('idempotency_conflict');
        const saved = this.load(old.group_id); this.live(saved);
        if (!saved.bundle) throw Error('unavailable'); return saved.bundle;
      }
      if (this.store.get(this.binding, 'auto_group', r.group_id) || this.code.routes().length ||
        this.store.entries<AutoGroup>(this.binding, 'auto_group').some(g => !terminal.has(g.value.state))) throw Error('idempotency_conflict');
      if (predecessor.body.devices.length >= 32 || predecessor.body.epoch > 1024 || this.store.entries(this.binding, 'auto_group').length >= 4096) throw Error('quota_exceeded');
      this.store.reserve(this.binding, `auto_${r.group_id}`, 2097152);
      const sibling = this.code.offer(sender, { request: creation.r6_request.body, owner_signature: creation.r6_request.signature }, url, { group_id: r.group_id, issued: r.issued, expires: r.expires });
      return this.finishCreation(creation, predecessor, requester, sibling.pair_id, url);
    }));
  }
  private finishCreation(creation: Body, predecessor: DeviceList, requester: Device, siblingPair: string, url: string): Body {
    const r = creation.request.body, sibling = this.store.get<any>(this.binding, 'code_pair', siblingPair)!;
    const terminalSeed = random(32), pair = id(), ticketId = groupTerminal.terminalTicketId(r.group_id,r.origin,hex(publicKey('Ed25519',terminalSeed))), seed = random(32), nonce = hex(random(32));
    if (this.store.get(this.binding,'auto_ticket',ticketId)) { terminalSeed.fill(0); seed.fill(0); throw Error('idempotency_conflict'); }
    try {
      const qr: QR = { v: 1, url, binding: this.binding, mode: 'e2e_v1', pair_id: pair, secret: hex(random(32)), issued: r.issued, expires: r.expires,
        connector_id: this.self.device.id, connector_key_id: this.self.device.key_id, connector_sign: this.self.device.sign_key, connector_enc: this.self.device.enc_key };
      const rb = { origin: r.origin, locator: r.locator, record_id: r.record_id, record_salt: r.record_salt };
      const ticket = { ...r7.MODE, group_id: r.group_id, ...rb, issued: r.issued, expires: r.expires, ticket_id: ticketId, ticket_key: hex(random(32)), bootstrap_enc: hex(publicKey('X25519', seed)) };
      const base = { ...r7.MODE, group_id: r.group_id, ...rb, issued: r.issued, expires: r.expires, requester: r.requester, offer_action_id: r.action_id,
        request_hash: hash(creation.request), ticket_hash: hash(ticket), invitation: trustedInvitation(qr, predecessor, false, this.self) };
      const commitment = hex(sha(cat(r7.A7('commitment'), C({ offer: base, connector_nonce: nonce }))));
      const offer = signed('offer', { ...base, commitment }, this.self.signing);
      const { ticket_id: _t6, ticket_key: _k6, bootstrap_enc: _b6, ...header6 } = sibling.ticket;
      const { ticket_id: _t7, ticket_key: _k7, bootstrap_enc: _b7, ...header7 } = ticket;
      const route = { ...r7.MODE, group_id: r.group_id, issued: r.issued, expires: r.expires, binding: this.binding,
        request_hash: base.request_hash, requester, predecessor_epoch: r.predecessor_epoch, predecessor_hash: r.predecessor_hash,
        survivors: predecessor.body.devices, r6: { revision: 6, ticket_id: _t6, pair_id: siblingPair, header: header6 }, r7: { revision: 7, ticket_id: _t7, pair_id: pair, header: header7 } };
      adapter.checkGroupRoute(route);
      const bundle = { request: creation.request, r6_request: creation.r6_request, offer, ticket, r6_offer: sibling.offer, r6_ticket: sibling.ticket, route_hash: hash(route) };
      adapter.checkAppBody('trusted_add_auto_offer_result', bundle);
      const s: AutoGroup = { packet_authority:packetTerminal.packetAuthority(ticket,terminalSeed,this.self.signing), packet_terminals:[], withdrawn:[], disposition:'undecided', admissions:[], terminal_seed:hex(terminalSeed), terminal_candidate:null, terminal_fence:null, terminal_released:false, terminal_sent:false, creation, predecessor, route, route_hash: hash(route), bundle, deadline: savedWait(this.clock, r.expires - this.now()), state: 'publishing',
        publication: null, context: null, planRoute: null, ticket_seed: hex(seed), connector_nonce: nonce, accepted_packet: null, result: null,
        hello: null, transcript: null, proof: null, label: null, acceptance: null, approval: null, start: null, plan: null, list: null, receipt: null,
        metadata: null, event: null, terminal: null, packets: [], packet_bytes: 0, packet_count: 0, cursor: 0, refusals: [], chain: [] };
      this.save(s);
      this.store.put(this.binding, 'auto_action', r.action_id, { group_id: r.group_id, hash: hash(creation) });
      for (const pair_id of [siblingPair, pair]) this.store.put(this.binding, 'auto_pair', pair_id, { group_id: r.group_id });
      this.store.put(this.binding, 'auto_ticket', ticketId, { group_id: r.group_id });
      this.notice(s, 'offer_bundle', bundle, [requester]);
      return bundle;
    } finally { terminalSeed.fill(0); seed.fill(0); }
  }
}
