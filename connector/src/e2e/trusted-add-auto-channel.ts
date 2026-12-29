// SPDX-License-Identifier: MIT
import { savedWait, rebaseWait, type SavedWait } from '../shared/clock';
import { ExtensionQuotaRefusal, ExtensionReadRefusal, ExtensionRpcFence } from './extension-rpc-fence';
import { canonical, hex, random } from './crypto';
import * as r7 from './trusted-add-auto-wire';
import * as adapter from './trusted-add-auto-adapter-wire';
import { checkTicketFence } from './trusted-add-auto-loser';
import type { Body } from './trusted-add-auto-wire';
import type { TrustedAddAutoSessions } from './trusted-add-auto';
import type { MailboxTrustedAddCodeChannel } from './trusted-add-code-channel';

/** Socket-owned demultiplexer. receive is called only by the ordinary mailbox
 * reader. Any uncertain correlation retires that reader and all its consumers. */
export class MailboxTrustedAddAutoChannel {
  #auto?: TrustedAddAutoSessions;
  #authority: number | undefined;
  #ready = false;
  #terminalSupported = false;
  #packetSupported = false;
  #packetWork = new Map<string,string>();
  #packetReuseObserved = new Map<string,string>();
  #packetTicketScan = new Map<string,string>();
  #closed = false;
  #mode: 'creation' | 'recovery' | 'unavailable' = 'unavailable';
  #enabled?: boolean;
  #tail = Promise.resolve();
  #reply: { type: string; id: string | undefined; correlations: Body; read: boolean; resolve(v: Body): void; reject(e: Error): void } | undefined;
  #subscription?: string;
  #wake: (() => void) | undefined;
  #version = 1;
  #drained = 0;
  #ticketRetry: ReturnType<typeof setTimeout> | undefined;
  #reads: Body[] = [];
  #legacyPage: { group: string; pair: string; job: Body }[] = [];
  #legacyAfter = '';
  #legacyFirst = true;
  #readChannel: 'status' | 'survivor_evidence' = 'status';
  #readVersion = 0;
  #readRetryAt = 0;
  #legacyRetryAt = 0;
  #readDone = new Set<string>();
  #readSeen = new Set<string>();
  constructor(readonly send: (frame: any) => Promise<void>, readonly log: (code: string, count?: number) => void,
    readonly abort: (error: Error) => void = () => {}, readonly timeoutMs = 15000, readonly rpcFence = new ExtensionRpcFence()) {}
  bind(auto: TrustedAddAutoSessions) {
    if (!this.#auto) this.#authority = auto.generations.current()?.generation;
    this.#auto = auto;
  }
  private current() {
    if (!this.ready) throw Error('upgrade_required');
    if (this.#auto && this.#authority !== this.#auto.generations.current()?.generation) throw Error('upgrade_required');
  }
  get creationReady() { return this.ready && this.#mode === 'creation' && this.#terminalSupported && this.#packetSupported; }
  get mode() { return this.ready ? this.#mode : 'unavailable'; }
  get ready() { return this.#ready && !this.#closed; }
  // Local Pair verification and ordinary response sends need no extension RPC
  // or mailbox reader. Only expose the historical read boundary: snapshot,
  // publication, terminal and membership work retain their existing ordering.
  get readingHistory() { return this.ready && this.#reply?.type === 'add_auto_read_requests'; }
  private serial<T>(fn: () => Promise<T>): Promise<T> {
    const result = this.#tail.then(() => this.rpcFence.run(fn));
    this.#tail = result.then(() => {}, () => {}); return result;
  }
  private fence(error: Error) {
    if (!this.#closed) {
      this.log('add_auto_error_type_native'); this.log('add_auto_error_delivery_unknown'); this.log('add_auto.read.degraded');
      this.close(error); this.abort(error);
    }
  }
  private async exchange(frame: Body, type: string, correlations: Body, rpc: boolean) {
    if (this.#closed) throw Error('mailbox_closed');
    const request_id = rpc ? hex(random(16)) : undefined;
    let timer: ReturnType<typeof setTimeout> | undefined;
    try {
      const reply = new Promise<Body>((resolve, reject) => {
        // Only a background read poll, direct or wrapped for a revision-6 group,
        // may be refused without admitting anything. Writes are never reads.
        const read = frame.type === 'add_auto_read_poll' || frame.type === 'add_auto_legacy_recover' && frame.frame?.type === 'add_code_read_poll';
        this.#reply = { type, id: request_id, correlations, read, resolve, reject };
        timer = setTimeout(() => { this.log('add_auto.read.timedOut'); this.fence(Error('outcome_unknown')); }, this.timeoutMs);
      });
      const [, result] = await Promise.all([this.send(rpc ? { type: 'add_auto_rpc', request_id, frame } : frame), reply]);
      return result;
    } catch (error) {
      if (!(error instanceof Error) || !adapter.errorCodes.includes(error.message as any)) this.fence(error instanceof Error ? error : Error('delivery_unknown'));
      throw error;
    } finally { clearTimeout(timer); this.#reply = undefined; }
  }
  initialize(enabled: boolean, wake: () => void): Promise<boolean> {
    return this.serial(async () => {
      this.log('add_auto_mode_enabled', enabled ? 1 : 0);
      if (this.#enabled !== undefined) {
        if (this.#enabled !== enabled) { this.fence(Error('upgrade_required')); throw Error('upgrade_required'); }
        return this.ready;
      }
      this.#enabled = enabled;
      this.log('add_auto.negotiate.started');
      try {
        const ready = await this.exchange(enabled ? r7.RELAY_SUBSCRIBE : adapter.RECOVERY_SUBSCRIBE, 'add_auto_ready', {}, false);
        if (ready.type === 'add_auto_ready' && !enabled) throw Error('receipt_mismatch');
        this.#mode = ready.type === 'add_auto_ready' ? 'creation' : 'recovery';
        const request_id = hex(random(16));
        await this.exchange({ type: 'add_auto_work_subscribe', request_id }, 'add_auto_work_ready', { request_id }, false);
        this.#subscription = request_id; this.#wake = wake;
        try {
          await this.exchange({ type:'add_auto_terminal_probe', revision:7, disposition:'no_admissions' },'add_auto_terminal_ready',{revision:7,disposition:'no_admissions'},true);
          this.#terminalSupported = true;
          await this.exchange({ type: 'add_auto_packet_probe', revision: 7 }, 'add_auto_packet_ready', { revision: 7 }, true);
          this.#packetSupported = true;
        } catch (error) {
          if (!(error instanceof Error) || !['unknown_operation','unsupported_operation','not_found','invalid_shape'].includes(error.message) || this.#closed) throw error;
          this.log('add_auto_error_type_native'); this.log('add_auto_error_upgrade_required'); this.log('add_auto.negotiate.degraded');
        }
        this.#ready = true; this.#version++;
        this.log(this.creationReady ? 'add_auto_readiness_creation' : 'add_auto_readiness_recovery');
        if (!this.creationReady) this.log('add_auto_error_upgrade_required');
        this.log(this.creationReady ? 'add_auto.negotiate.ok' : 'add_auto.negotiate.degraded'); wake(); return true;
      } catch (error) {
        if (error instanceof Error && ['not_found', 'unknown_operation', 'unsupported_operation'].includes(error.message)) {
          this.log('add_auto_error_upgrade_required'); this.log('add_auto.negotiate.blocked'); this.fence(error); return false;
        }
        this.log(error instanceof Error && error.message === 'outcome_unknown' ? 'add_auto.negotiate.timedOut'
          : error instanceof Error && ['mailbox_closed', 'mailbox_unavailable'].includes(error.message) ? 'add_auto.negotiate.degraded' : 'add_auto.negotiate.failed'); throw error;
      }
    });
  }
  request(frame: Body, expected: string, correlations: Body, admit?: () => void): Promise<Body> {
    return this.serial(async () => {
      this.log('add_auto.read.started');
      try {
        this.current();
        adapter.checkFrame({ type: 'add_auto_rpc', request_id: '00'.repeat(16), frame });
        this.#auto?.admitRpc(frame, this.creationReady);
        if (!this.creationReady && !this.#auto && !['add_auto_read_poll'].includes(frame.type)) throw Error('not_found');
        admit?.();
        const result = await this.exchange(frame, expected, correlations, true);
        this.current(); this.log('add_auto.read.ok'); return result;
      } catch (error) {
        const code = error instanceof ExtensionReadRefusal ? 'temporarily_unavailable' : error instanceof Error && ['upgrade_required', 'not_found', 'unavailable', 'invalid_shape', 'idempotency_conflict', 'receipt_mismatch', 'quota_exceeded', 'pair_expired'].includes(error.message) ? error.message : 'delivery_unknown';
        this.log('add_auto_error_type_native'); this.log(`add_auto_error_${code}`); this.log('add_auto.read.blocked'); throw error;
      }
    });
  }
  receive(frame: Body): boolean {
    const extension = typeof frame?.type === 'string' && frame.type.startsWith('add_auto_');
    const negotiatingError = frame?.type === 'error' && (this.ready || this.#reply && !this.#reply.id);
    if (!extension && !negotiatingError) return false;
    try {
      if (this.#closed) throw Error('receipt_mismatch');
      adapter.checkFrame(frame);
      if (frame.type === 'error' && this.ready) {
        this.fence(Error(frame.code)); return true;
      }
      if (frame.type === 'add_auto_work_available') {
        if (frame.request_id !== this.#subscription) throw Error('receipt_mismatch');
        this.#version++; this.#wake?.(); return true;
      }
      const reply = this.#reply;
      if (!reply) throw Error('receipt_mismatch');
      let response = frame;
      if (reply.id) {
        if (frame.type !== 'add_auto_rpc_result' || frame.request_id !== reply.id) throw Error('receipt_mismatch');
        response = frame.response;
      }
      if (response.type === 'error') {
        const error = reply.id && response.code === 'quota_exceeded' ? new ExtensionQuotaRefusal()
          : reply.id && response.code === 'temporarily_unavailable' && reply.read ? new ExtensionReadRefusal() : Error(response.code);
        reply.reject(error); if (response.code === 'not_found' && this.creationReady) this.fence(error); return true;
      }
      if (response.type !== reply.type && !(reply.type === 'add_auto_ready' && response.type === 'add_auto_recovery_ready')) throw Error('receipt_mismatch');
      r7.correlate(response, reply.correlations);
      reply.resolve(response); return true;
    } catch (error) {
      const failure = error instanceof Error && error.message === 'scope_mismatch' ? Error('receipt_mismatch') : error instanceof Error ? error : Error('invalid_shape');
      this.#reply?.reject(failure); this.fence(failure); throw failure;
    }
  }
  close(error = Error('mailbox_closed')) { this.#closed = true; clearTimeout(this.#ticketRetry); this.#ready = false; this.#terminalSupported = false; this.#packetSupported = false; this.#mode = 'unavailable'; this.#auto?.suspend(); this.#wake = undefined; this.#reads = []; this.#legacyPage = []; this.#reply?.reject(error); }

  async metadata(auto: TrustedAddAutoSessions, initialOnly = false) {
    this.bind(auto);
    for (const { value: s } of auto.store.entries<any>(auto.binding, 'auto_group')) {
      const group_id = s.route.group_id;
      if (!auto.store.get(auto.binding, 'auto_registration', group_id) && this.creationReady && !['committed', 'cancelled', 'expired', 'stale', 'failed'].includes(s.state)) {
        if (auto.now() >= s.route.expires && !auto.store.get(auto.binding, 'auto_registration_intent', group_id)) continue;
        // Intent precedes the network; an unknown ACK replays exact registration.
        auto.store.put(auto.binding, 'auto_registration_intent', group_id, { route_hash: s.route_hash, generation: auto.requireCreation() });
        await this.request({ type: 'add_auto_group_register', route: s.route }, 'add_auto_group_registered', { group_id, route_hash: s.route_hash });
        auto.store.transaction(() => { auto.requireCreation(); auto.store.put(auto.binding, 'auto_registration', group_id, { route_hash: s.route_hash, generation: auto.generations.source(group_id, 'route', s.route) }); });
      }
      for (const [kind, snapshot] of [['context', s.context], ['plan', s.planRoute]] as const) {
        if (!snapshot) continue;
        const digest = auto.store.fingerprint(snapshot), key = `${group_id}_${kind}`;
        const acknowledged = auto.store.get<any>(auto.binding, 'auto_snapshot_ack', key);
        if (acknowledged?.hash === digest) continue;
        // An existing PlanRoute can only gain accepted public proposal slots.
        // Their ACK still precedes evidence-slot use and commit, but need not
        // hold the ordinary proposal echo. Initial admission always gates keys.
        if (initialOnly && kind === 'plan' && acknowledged) {
          this.log('add_auto_plan_slot_overlap'); continue;
        }
        auto.store.transaction(() => {
          const generation = auto.generations.source(group_id, kind === 'context' ? 'context' : 'planRoute', snapshot);
          if (this.creationReady) auto.store.put(auto.binding, 'auto_snapshot_intent', key, { hash: digest, generation });
        });
        if (!this.creationReady && kind === 'plan' && !auto.store.get(auto.binding, 'auto_snapshot_intent', key)) continue;
        try { await this.request(kind === 'context' ? { type: 'add_auto_context_register', context: snapshot } : { type: 'add_auto_plan_register', route: snapshot },
          kind === 'context' ? 'add_auto_context_registered' : 'add_auto_plan_registered', kind === 'context'
            ? { group_id, context_hash: digest } : { group_id, plan_id: snapshot.plan_id, route_hash: digest }); }
        catch (error) {
          if (this.creationReady || !(error instanceof Error) || !['not_found', 'unavailable'].includes(error.message)) throw error;
          continue;
        }
        auto.snapshotAck(kind, snapshot, digest);
      }
    }
    await this.legacyMetadata(auto);
  }
  async registerGroup(auto: TrustedAddAutoSessions, group: string) { await this.metadata(auto); return auto.load(group).bundle; }
  async notices(auto: TrustedAddAutoSessions, readResultsOnly = false) {
    this.bind(auto);
    let rows = auto.store.entries<any>(auto.binding, 'auto_notices');
    if (readResultsOnly) {
      // Both terminal recipients share the single RPC lane. Deliver the older
      // saved observation before its peer's newer one can consume its remaining
      // cache interval. This changes only order, never expiry or authority.
      rows = rows.filter(row => row.value.read_cache_id).map(row => {
        const read = auto.store.get<any>(auto.binding, 'auto_reads', row.value.read_cache_id);
        return { ...row, remaining: read ? Math.min(read.expires - auto.now(), rebaseWait(read.deadline, auto.clock, 60000, 0).remaining) : 0 };
      }).sort((a, b) => a.remaining - b.remaining);
      if (rows.filter(row => !row.value.sent).length > 1) this.log('add_auto_terminal_notice_deadline_order');
    }
    for (const row of rows) {
      if (readResultsOnly && !row.value.read_cache_id) continue;
      if (auto.now() >= row.value.expires) { auto.store.remove(auto.binding, 'auto_notices', row.id); continue; }
      if (row.value.sent) continue;
      const { group_id, envelope } = row.value;
      try {
        await this.request({ type: 'add_auto_notice', group_id, envelope }, 'add_auto_notice_stored', { group_id, id: envelope.header.id });
      } catch (error) {
        if (!row.value.read_cache_id || !(error instanceof Error) || error.message !== 'unavailable') throw error;
        // A retired/expired optional read push cannot block other recipients.
        this.log('add_auto_error_type_native'); this.log('add_auto_error_unavailable'); this.log('add_auto.notice.degraded');
        if (auto.store.get<any>(auto.binding, 'auto_notices', row.id)?.envelope.header.id === envelope.header.id)
          auto.store.remove(auto.binding, 'auto_notices', row.id);
        continue;
      }
      auto.store.transaction(() => {
        if (auto.store.get<any>(auto.binding, 'auto_notices', row.id)?.envelope.header.id === envelope.header.id)
          auto.store.put(auto.binding, 'auto_notices', row.id, { ...row.value, sent: true });
      });
    }
  }
  async legacyRequest(auto: TrustedAddAutoSessions, group_id: string, frame: Body): Promise<Body> {
    this.bind(auto);
    const request = { type: 'add_auto_legacy_recover', group_id, frame };
    const reply = await this.request(request, 'add_auto_legacy_recovered', { group_id });
    try { adapter.checkLegacyReply(request, reply); }
    catch (error) { this.fence(Error('receipt_mismatch')); throw error; }
    if (reply.response.type === 'error') throw Error(reply.response.code);
    return reply.response;
  }
  private async legacyMetadata(auto: TrustedAddAutoSessions) {
    for (const row of auto.store.entries<any>(auto.binding, 'auto_legacy_snapshot')) {
      for (const kind of ['status', 'plan'] as const) {
        const route = row.value[kind]; if (!route) continue;
        const key = `${row.id}_${kind}`, digest = auto.store.fingerprint(route);
        if (auto.store.get<any>(auto.binding, 'auto_legacy_ack', key)?.hash === digest) continue;
        const generation = auto.generations.source(row.id, `legacy_${kind}`, route);
        if (this.creationReady) auto.store.put(auto.binding, 'auto_legacy_intent', key, { hash: digest, generation });
        else if (kind === 'plan' && !auto.store.get(auto.binding, 'auto_legacy_intent', key)) continue;
        try { await this.legacyRequest(auto, row.id, { type: `add_code_${kind}_register`, route }); }
        catch (error) {
          if (this.creationReady || !(error instanceof Error) || !['not_found', 'unavailable'].includes(error.message)) throw error;
          continue;
        }
        auto.store.put(auto.binding, 'auto_legacy_ack', key, { hash: digest, generation });
      }
    }
  }
  private async legacyNotices(auto: TrustedAddAutoSessions, terminalOnly = false) {
    for (const kind of ['code_notifications', 'code_plan_notifications', 'code_progress_notifications']) {
      for (const row of auto.store.entries<any>(auto.binding, kind)) {
        if (!auto.has(row.value.pair_id)) continue;
        const group = auto.groupForPair(row.value.pair_id);
        if (group.context?.selected_revision !== 6 || !this.creationReady && !['committed', 'cancelled', 'expired', 'stale', 'failed'].includes(group.state)) continue;
        if (terminalOnly && !['committed', 'cancelled', 'expired', 'stale', 'failed'].includes(group.state)) continue;
        if (row.value.autoSent || row.value.expires <= auto.now()) continue;
        await this.legacyRequest(auto, group.route.group_id, { type: 'add_code_notice', pair_id: row.value.pair_id, envelope: row.value.envelope });
        auto.store.transaction(() => {
          const current = auto.store.get<any>(auto.binding, kind, row.id);
          if (current && auto.store.fingerprint(current.envelope) === auto.store.fingerprint(row.value.envelope))
            auto.store.put(auto.binding, kind, row.id, { ...current, autoSent: true });
        });
      }
    }
  }
  private async legacyReads(auto: TrustedAddAutoSessions, limit = 2) {
    let handled = 0;
    if (!limit) return handled;
    if (!this.#legacyPage.length) {
      if (performance.now() < this.#legacyRetryAt) return handled;
      const groups = auto.store.entries<any>(auto.binding, 'auto_group').filter(row => row.value.context?.selected_revision === 6);
      const ordered = [...groups.filter(row => row.id > this.#legacyAfter), ...groups.filter(row => row.id <= this.#legacyAfter)];
      for (const { id: group, value } of ordered) {
        let reply;
        try { reply = await this.legacyRequest(auto, group, { type: 'add_code_read_poll', limit: 8 }); }
        catch (error) {
          // A refused poll admitted nothing. This group keeps its turn for a
          // runtime tick after the hold, on the same socket.
          if (!(error instanceof ExtensionReadRefusal)) throw error;
          this.#legacyRetryAt = performance.now() + 1000;
          this.log('add_auto_legacy_read_deferred'); return handled;
        }
        this.#legacyAfter = group;
        this.#legacyPage = reply.requests.map((job: Body) => ({ group, pair: value.context.pair_id, job }));
        if (this.#legacyPage.length) break;
      }
      this.#legacyRetryAt = 0;
    }
    while (this.#legacyPage.length && handled < limit) {
      const { group, pair, job } = this.#legacyPage[0]!;
      handled++;
      try {
        const body = job.request.request?.body ?? job.request;
        if (body.pair_id !== pair) throw Error('receipt_mismatch');
        const response = auto.legacyRead(group, job);
        await this.legacyRequest(auto, group, { type: 'add_code_read_result', request_id: body.request_id, response });
      } catch (error) {
        if (error instanceof ExtensionQuotaRefusal) throw error;
        if (!(error instanceof Error) || !['unavailable', 'forbidden', 'not_found', 'pair_expired', 'quota_exceeded', 'rate_limited', 'idempotency_conflict', 'invalid_signature', 'invalid_shape', 'limit_exceeded'].includes(error.message)) throw error;
        this.log('add_auto_error_type_native'); this.log('add_auto_error_unavailable'); this.log('add_auto.read.degraded');
      }
      this.#legacyPage.shift();
    }
    if (handled) this.#version++;
    return handled;
  }
  private async observation(auto: TrustedAddAutoSessions, job: Body) {
    try { return await auto.readResult(job); }
    catch (error) {
      // Keep the current page/job in place and let the hosted scheduler apply
      // its existing quota backoff. Treating this as an admitted pending read
      // would drain work that has no durable connector observation yet.
      if (error instanceof Error && error.message === 'quota_exceeded') throw new ExtensionQuotaRefusal();
      // A rejected saved-key observation has no mutation authority. Its reporting
      // boundary already emitted a content-free failure; continue the page.
      if (error instanceof Error && ['unavailable', 'forbidden', 'idempotency_conflict', 'request_in_flight', 'invalid_shape', 'invalid_signature', 'limit_exceeded'].includes(error.message)) return null;
      throw error;
    }
  }
  private async deliverRead(auto: TrustedAddAutoSessions, job: Body, response: Body): Promise<boolean> {
    try {
      await this.request({ type: 'add_auto_read_result', group_id: job.request.body.group_id, request_id: response.request_id, response },
        'add_auto_read_result_stored', { group_id: job.request.body.group_id, request_id: response.request_id }, () => auto.admitRead(job, response));
      return true;
    } catch (error) {
      if (error instanceof ExtensionQuotaRefusal) throw error;
      if (!(error instanceof Error) || !['unavailable', 'forbidden', 'not_found', 'pair_expired', 'quota_exceeded', 'rate_limited'].includes(error.message)) throw error;
      this.log('add_auto_error_type_native'); this.log(error.message === 'quota_exceeded' || error.message === 'rate_limited' ? 'add_auto_error_quota_exceeded' : 'add_auto_error_unavailable');
      this.log('add_auto.read.degraded');
      const b = job.request.body, key = `${b.device_id}_${b.request_id}_${job.admission}`, cached = auto.store.get<any>(auto.binding, 'auto_reads', key);
      if (cached) auto.store.put(auto.binding, 'auto_reads', key, { ...cached, retry: savedWait(auto.clock, 5000) });
      return false;
    }
  }
  /** Drain negative intent before reservation. Public metadata remains usable
   * after original ciphertext expiry, but never after the original grace. */
  async packetWork(auto: TrustedAddAutoSessions) {
    this.bind(auto);
    if (!this.#packetSupported) return;
    for (const { id: group, value } of auto.store.entries<any>(auto.binding, 'auto_group')) {
      if (auto.now() >= value.route.expires + 600000) {
        this.#packetWork.delete(group); this.#packetReuseObserved.delete(group); this.#packetTicketScan.delete(group);
      }
      if (!value.packet_authority || !value.publication && !['cancelled','expired'].includes(value.state) || auto.now() >= value.route.expires + 600000 ||
          !auto.store.get(auto.binding, 'auto_registration', group) || ['committed','stale','failed'].includes(value.state)) continue;
      // Local positive transitions create no new relay admission/withdrawal.
      // Keep the captured wake version across RPC awaits so a racing negative
      // remains dirty. Cancellation/expiry still needs its own keyless replay.
      const phase = ['cancelled','expired'].includes(value.state) ? value.state : 'live';
      const mark = `${this.#version}:${phase}`;
      if (this.#packetWork.get(group) === mark) {
        if (this.#packetReuseObserved.get(group) !== mark) {
          this.#packetReuseObserved.set(group, mark); this.log('add_auto_packet_scan_reused');
        }
        continue;
      }
      const jobs: Body[] = []; let after = 0, more: boolean;
      do {
        const page = await this.request({type:'add_auto_packet_poll',group_id:group,after,limit:8},'add_auto_packet_jobs',{group_id:group,after});
        this.current();
        if (page.next < after || page.more && page.next <= after) throw Error('receipt_mismatch');
        let previous = after;
        for (const job of page.jobs) {
          if (job.admission !== previous + 1 || job.admission > page.next || jobs.some(saved=>saved.packet_hash===job.packet_hash)) throw Error('receipt_mismatch');
          previous = job.admission;
          if (job.packet && (auto.store.fingerprint(job.packet)!==job.packet_hash || canonical(job.packet.header)!==canonical(job.header))) throw Error('receipt_mismatch');
          jobs.push(job);
        }
        if (page.next !== previous) throw Error('receipt_mismatch');
        after = page.next; more = page.more;
      } while (more);
      for (const job of jobs) {
        if (job.revision !== 7 || !job.withdrawal || !job.packet || ['committed','cancelled','expired','stale','failed'].includes(auto.load(group).state)) continue;
        try { auto.withdrawPacket(group,{packet:job.packet,signature:job.withdrawal},jobs); }
        catch (error) {
          // The session boundary diagnoses unauthenticated negatives. They may
          // not prevent independent admitted positive work from advancing.
          if (!(error instanceof Error) || !['invalid_signature','invalid_proof','forbidden','scope_mismatch'].includes(error.message)) throw error;
        }
      }
      const live = auto.load(group);
      if (this.creationReady && live.publication && !live.context &&
          !['committed','cancelled','expired','stale','failed'].includes(live.state) &&
          auto.now() < live.route.expires && jobs.every(job => job.packet !== null)) {
        // The negative scan already returned the exact positive inbox in
        // admission order. Authenticate only after all withdrawals; selection
        // still requires Fence and the independent complete post-fence scan.
        for (const job of jobs) {
          if (auto.store.get(auto.binding, 'auto_ticket_candidate', group)) break;
          const current = auto.load(group);
          if (current.refusals.includes(job.packet_hash) || current.withdrawn?.includes(job.packet_hash)) continue;
          try { auto.candidate(group, job); this.log('add_auto_ticket_scan_reused'); break; }
          catch (error) {
            if (error instanceof Error && ['limit_exceeded','quota_exceeded'].includes(error.message) && !(error instanceof ExtensionQuotaRefusal)) {
              this.log('add_auto.ticket.blocked'); this.retryTickets(auto, group); break;
            }
            if (!auto.load(group).refusals.includes(job.packet_hash) && !auto.load(group).withdrawn?.includes(job.packet_hash)) throw error;
            this.log('add_auto.ticket.blocked');
          }
        }
        this.#packetTicketScan.set(group, mark);
      }
      if (['cancelled','expired'].includes(auto.load(group).state)) for (const job of jobs) {
        const current = auto.load(group);
        if (job.revision !== 7) continue;
        if (current.refusals.includes(job.packet_hash) || current.context && current.accepted_packet !== job.packet_hash) continue;
        const result = auto.closePacket(group,job.header,job.packet_hash);
        const sent = auto.store.get<any>(auto.binding,'auto_packet_sent',`${group}_${job.packet_hash}`);
        if (sent?.hash === auto.store.fingerprint(result)) continue;
        await this.request({type:'add_auto_packet_terminal_store',group_id:group,route_hash:current.route_hash,result},'add_auto_packet_terminal_stored',{group_id:group,packet_hash:job.packet_hash});
        this.current();auto.store.put(auto.binding,'auto_packet_sent',`${group}_${job.packet_hash}`,{hash:auto.store.fingerprint(result)});
      }
      this.#packetWork.set(group,mark);
    }
  }
  async groupTerminals(auto: TrustedAddAutoSessions) {
    this.bind(auto);
    if (!this.#terminalSupported) return;
    let handled = 0;
    for (const {id:group,value} of auto.store.entries<any>(auto.binding,'auto_group')) {
      if (!value.terminal_candidate || value.terminal_sent || auto.now() >= value.route.expires + 600000) continue;
      if (handled++ >= 2) break;
      if (!value.terminal_fence) {
        const fence = await this.request({type:'add_auto_terminal_fence',group_id:group,route_hash:value.route_hash},'add_auto_terminal_fenced',{group_id:group,route_hash:value.route_hash});
        this.current();
        auto.terminalFence(group,fence);
      }
      const saved = auto.load(group);
      if (!saved.terminal_released) continue;
      await this.request({type:'add_auto_group_terminal',group_id:group,route_hash:saved.route_hash,notice:saved.terminal_candidate},'add_auto_group_terminal_stored',
        {group_id:group,route_hash:saved.route_hash,notice_hash:auto.store.fingerprint(saved.terminal_candidate)});
      this.current();
      auto.terminalStored(group,saved.terminal_candidate!);
      this.log('add_auto.notice.ok');
    }
  }
  async terminalReads(auto: TrustedAddAutoSessions, discoverStatus = false) {
    await this.packetWork(auto);
    await this.groupTerminals(auto);
    await this.legacyNotices(auto, true);
    const cursor = auto.store.get<{ after: string }>(auto.binding, 'auto_read_cursor', 'current')?.after ?? '';
    const rows = auto.store.entries<any>(auto.binding, 'auto_reads');
    const ordered = [...rows.filter(row => row.id > cursor), ...rows.filter(row => row.id <= cursor)];
    let handled = 0;
    const deliveries: { id: string; job: Body; response: Body }[] = [];
    for (const row of ordered) {
      if (auto.readExpired(row.value) || row.value.retry && rebaseWait(row.value.retry, auto.clock, 5000).remaining > 0) continue;
      if (row.value.sent || !['committed', 'cancelled', 'expired', 'stale', 'failed'].includes(auto.load(row.value.job.request.body.group_id).state)) continue;
      if (handled >= 2) break;
      handled++;
      auto.store.put(auto.binding, 'auto_read_cursor', 'current', { after: row.id });
      const response = await this.observation(auto, row.value.job);
      if (!response) continue;
      deliveries.push({ id: row.id, job: row.value.job, response });
    }
    if (discoverStatus && handled < 2) {
      // A status admission can race the last foreground fetch. It need not
      // already be in C's historical cache when CAS wins. Discover one bounded
      // nonconsuming page before activation retires the predecessor socket;
      // pending groups and unhandled jobs remain in R's fair durable queue.
      this.log('add_auto_terminal_status_drain');
      const page = await this.request({ type: 'add_auto_read_poll', channel: 'status', limit: 8 }, 'add_auto_read_requests', { channel: 'status' });
      const known = new Set(rows.map(row => row.id));
      for (const job of page.requests) {
        const b = job.request.body, id = `${b.device_id}_${b.request_id}_${job.admission}`;
        if (known.has(id)) continue;
        known.add(id);
        const group = auto.store.get<any>(auto.binding, 'auto_group', b.group_id);
        if (!group || !['committed', 'cancelled', 'expired', 'stale', 'failed'].includes(group.state)) continue;
        if (handled >= 2) break;
        handled++;
        const response = await this.observation(auto, job);
        if (response) deliveries.push({ id, job, response });
      }
    }
    // These signed results already have exact saved read recipients. Push them
    // before the caller activates the successor epoch and retires old sockets;
    // unrelated plan/authorization notices keep their independent outbox lane.
    let noticeQuota: ExtensionQuotaRefusal | undefined;
    if (auto.store.entries<any>(auto.binding, 'auto_notices').some(row => row.value.read_cache_id && !row.value.sent)) {
      try { await this.notices(auto, true); }
      catch (error) {
        if (!(error instanceof ExtensionQuotaRefusal)) throw error;
        // Optional push capacity cannot withdraw an already verified read.
        // request() reports the refusal; retain the notice and let the hosted
        // scheduler apply its unchanged backoff after independent delivery.
        this.log('add_auto.notice.degraded'); noticeQuota = error;
      }
    }
    // The saved signed evidence is independently verifiable by its exact
    // recipient. Its push must not queue behind the HTTP read-store ACKs.
    // Keep those durable jobs until their independent delivery is acknowledged.
    for (const { id, job, response } of deliveries) {
      if (!await this.deliverRead(auto, job, response)) continue;
      auto.store.put(auto.binding, 'auto_reads', id, { ...auto.store.get<any>(auto.binding, 'auto_reads', id), sent: true });
    }
    if (noticeQuota) throw noticeQuota;
  }
  private retryTickets(auto: TrustedAddAutoSessions, group: string) {
    if (this.#ticketRetry) return;
    const budgets = ['ticket_global', `ticket_group_${group}`].map(id => auto.store.get<{ count: number; total: number; wait: SavedWait }>(auto.binding, 'code_budget', id));
    // A lifetime ceiling cannot refill. Window refusals retain their original
    // monotonic witness and need one wake even if no new packet arrives.
    if ((budgets[1]?.total ?? 0) >= 30) return;
    const delay = Math.max(0, ...budgets.map((b, i) => b && b.count >= (i ? 6 : 60) ? rebaseWait(b.wait, auto.clock, 60000).remaining : 0));
    if (!delay) return;
    this.log('add_auto_ticket_backoff_ms', delay);
    this.#ticketRetry = setTimeout(() => {
      this.#ticketRetry = undefined;
      if (!this.#closed) { this.#version++; this.#wake?.(); }
    }, delay);
    this.#ticketRetry.unref();
  }
  private async ticketOutbox(auto: TrustedAddAutoSessions) {
    for (const row of auto.store.entries<any>(auto.binding, 'auto_ticket_outbox')) {
      if (row.value.expires <= auto.now() || row.value.sent) continue;
      const frame = row.value.frame, group = frame.group_id;
      if (frame.type === 'add_auto_legacy_recover') await this.legacyRequest(auto, group, frame.frame);
      else await this.request(frame, frame.type === 'add_auto_ticket_refusal' ? 'add_auto_ticket_refusal_stored' : 'add_auto_ticket_result_stored',
        { group_id: group, packet_hash: frame.packet_hash, request_id: frame.packet.header.request_id });
      try { auto.store.transaction(() => {
        const saved = auto.store.get<any>(auto.binding, 'auto_ticket_outbox', row.id);
        if (!saved || canonical(saved.frame) !== canonical(frame)) throw Error('receipt_mismatch');
        auto.store.put(auto.binding, 'auto_ticket_outbox', row.id, { ...saved, sent: true });
        if (frame.type !== 'add_auto_ticket_refusal') auto.store.put(auto.binding, 'auto_ticket_delivered', group, { packet_hash: frame.packet_hash ?? frame.frame.packet_hash });
      }); } catch (error) {
        this.log('add_auto_error_type_native'); this.log('add_auto_error_local_store_failed'); this.log('add_auto.ticket.failed'); throw error;
      }
      this.log(frame.type === 'add_auto_ticket_refusal' ? 'add_auto_ticket_refusal_stored' : 'add_auto_ticket_result_stored');
    }
  }
  private async frozenSelection(auto: TrustedAddAutoSessions, group: string) {
    const s = auto.load(group);
    const fence = await this.request({ type: 'add_auto_ticket_fence', group_id: group, route_hash: s.route_hash }, 'add_auto_ticket_fenced', { group_id: group, route_hash: s.route_hash });
    const saved = auto.store.get<Body>(auto.binding, 'auto_ticket_fence', group);
    if (saved && canonical(saved) !== canonical(fence)) { this.fence(Error('receipt_mismatch')); throw Error('receipt_mismatch'); }
    auto.store.transaction(() => { auto.requireCreation(); auto.store.put(auto.binding, 'auto_ticket_fence', group, fence); });
    const entries: Body[] = []; let after = 0, more: boolean;
    do {
      const poll = { type: 'add_auto_ticket_poll', group_id: group, after, limit: 8 };
      const page = await this.request(poll, 'add_auto_ticket_packets', { group_id: group, after });
      adapter.checkTicketPage(poll, page); auto.observeAdmissions(group,page.packets.map((e:Body) => e.packet)); entries.push(...page.packets);
      if (page.next > fence.through || page.more && page.next >= fence.through) { this.fence(Error('receipt_mismatch')); throw Error('receipt_mismatch'); }
      after = page.next; more = page.more;
    } while (more);
    try { checkTicketFence(s.route, fence, entries); }
    catch (error) { this.fence(Error('receipt_mismatch')); throw Error('receipt_mismatch'); }
    auto.selectFrozen(group, fence, entries);
  }
  async foregroundTickets(auto: TrustedAddAutoSessions) {
    this.bind(auto);
    if (!this.creationReady) return;
    auto.sweep();
    for (const { id: group, value } of auto.store.entries<any>(auto.binding, 'auto_group')) {
      if (!value.publication || value.context || ['committed','cancelled','expired','stale','failed'].includes(value.state) ||
          !auto.store.get(auto.binding, 'auto_ticket_candidate', group) || auto.store.get(auto.binding, 'auto_ticket_selection', group)) continue;
      // A complete scan has already authenticated this live candidate. Finish
      // its unchanged fence/admission chain before unrelated status replies;
      // otherwise those ordinary publications can delay B by several RTTs.
      this.log('add_auto_ticket_foreground_selection');
      try {
        await this.frozenSelection(auto, group);
        await this.metadata(auto); await this.ticketOutbox(auto);
      } catch (error) {
        if (!(error instanceof Error) || !['limit_exceeded', 'quota_exceeded'].includes(error.message) || error instanceof ExtensionQuotaRefusal) throw error;
        this.log('add_auto.ticket.blocked'); this.retryTickets(auto, group);
      }
    }
  }
  async synchronize(auto: TrustedAddAutoSessions, legacy?: MailboxTrustedAddCodeChannel, foregroundPending: () => boolean = () => false) {
    this.bind(auto); auto.sweep(); await this.metadata(auto); await this.groupTerminals(auto);
    // Authenticated live notices follow their public admission ACK, before
    // unrelated queue maintenance. An ordinary wake must return to its reader
    // without spending the still-undrained extension work version.
    await this.legacyNotices(auto); await this.notices(auto);
    const yieldForeground = () => {
      if (!foregroundPending()) return false;
      this.log('add_auto_read_foreground_yield'); return true;
    };
    if (yieldForeground()) return;
    await this.packetWork(auto);
    for (const row of auto.store.entries<any>(auto.binding, 'auto_cleanup')) {
      await this.request(row.value, 'add_auto_group_closed', { group_id: row.value.group_id, route_hash: row.value.route_hash });
      auto.store.remove(auto.binding, 'auto_cleanup', row.id);
      if (yieldForeground()) return;
    }
    await this.ticketOutbox(auto);
    await this.legacyNotices(auto); await this.notices(auto);
    // WorkSubscribe performs the initial drain; later admissions push a wake.
    // Polling empty sibling queues on a timer only spends the shared reserve.
    if (this.#drained === this.#version) return;
    const version = this.#version;
    for (const { id: group, value } of auto.store.entries<any>(auto.binding, 'auto_group')) {
      if (yieldForeground()) return;
      if (!this.creationReady || ['committed', 'cancelled', 'expired', 'stale', 'failed'].includes(value.state)) continue;
      if (auto.store.get(auto.binding, 'auto_ticket_selection', group)) continue;
      if (!value.publication) {
        const state = await this.request({ type: 'add_auto_group_inspect', group_id: group, route_hash: value.route_hash }, 'add_auto_group_state', { group_id: group, route_hash: value.route_hash });
        if (state.state !== 'published') continue;
        auto.published(group, state);
      }
      try {
        if (!auto.store.get(auto.binding, 'auto_ticket_candidate', group)) {
          // A complete negative-work snapshot also proves there was no
          // candidate at that work version. A racing wake invalidates reuse.
          if (this.#packetTicketScan.get(group) === `${version}:live`) {
            this.log('add_auto_ticket_empty_scan_reused'); continue;
          }
          let more: boolean;
          do {
            const s = auto.load(group), poll = { type: 'add_auto_ticket_poll', group_id: group, after: s.cursor, limit: 8 };
            const page = await this.request(poll, 'add_auto_ticket_packets', { group_id: group, after: s.cursor });
            adapter.checkTicketPage(poll, page);
            auto.observeAdmissions(group,page.packets.map((e:Body) => e.packet));
            for (const item of page.packets) {
              if (auto.store.fingerprint(item.packet) !== item.packet_hash) throw Error('receipt_mismatch');
              if (auto.load(group).refusals.includes(item.packet_hash) || auto.load(group).withdrawn?.includes(item.packet_hash)) continue;
              try { auto.candidate(group, item); break; }
              catch (error) {
                if (!auto.load(group).refusals.includes(item.packet_hash) && !auto.load(group).withdrawn?.includes(item.packet_hash)) throw error;
                this.log('add_auto.ticket.blocked');
              }
            }
            if (auto.store.get(auto.binding, 'auto_ticket_candidate', group)) break;
            auto.advance(group, poll, page); more = page.more;
            if (yieldForeground()) return;
          } while (more);
        }
        if (!auto.store.get(auto.binding, 'auto_ticket_candidate', group)) continue;
        if (yieldForeground()) return;
        await this.frozenSelection(auto, group);
        await this.metadata(auto); await this.ticketOutbox(auto);
      } catch (error) {
        if (!(error instanceof Error) || !['limit_exceeded', 'quota_exceeded'].includes(error.message) || error instanceof ExtensionQuotaRefusal) throw error;
        this.log('add_auto.ticket.blocked'); this.retryTickets(auto, group); this.#drained = version; return;
      }
    }

    // Publication and ticket redemption can enqueue notices during this turn.
    // Deliver them now instead of waiting for the one-second runtime tick.
    await this.legacyNotices(auto); await this.notices(auto);
    // A wake arriving during an awaited RPC must reach the ordinary pump
    // before another historical read starts. Keep the page/version journal;
    // yielding does not release the RPC fence or acknowledge an unread job.
    if (yieldForeground()) return;
    let handled = this.#legacyFirst ? await this.legacyReads(auto) : 0;
    if (this.#readVersion !== version) {
      this.#readVersion = version; this.#readDone.clear(); this.#readSeen.clear();
    }
    // A refused poll admitted nothing. Keep this work version undrained and
    // retry on a runtime tick after the hold, on the same socket. The grouped-r6
    // slice still runs on every deferred pass, so it is not starved meanwhile.
    if (!this.#reads.length && this.#readDone.size < 2 && performance.now() < this.#readRetryAt) {
      if (!this.#legacyFirst) await this.legacyReads(auto, 2 - handled);
      return;
    }
    for (let scans = 0; !this.#reads.length && scans < 2 && this.#readDone.size < 2; scans++) {
      const channel = this.#readChannel;
      this.#readChannel = this.#readChannel === 'status' ? 'survivor_evidence' : 'status';
      if (this.#readDone.has(channel)) continue;
      const groups = auto.store.entries<any>(auto.binding, 'auto_group');
      // R cannot admit a survivor request without a public PlanRoute, which C
      // must first save and mirror. Do not spend a serial historical RPC on an
      // impossible lane even before a group has Context. Keep the initial
      // recovery scan when no local groups exist. A later wake advances the work version and
      // rechecks eligibility; saved old plans keep their recovery lane open.
      if (channel === 'survivor_evidence' && groups.length && groups.every(row => !row.value.planRoute)) {
        this.#readDone.add(channel); this.log('add_auto_survivor_queue_ineligible'); continue;
      }
      let page;
      try { page = await this.request({ type: 'add_auto_read_poll', channel, limit: 8 }, 'add_auto_read_requests', { channel }); }
      catch (error) {
        if (!(error instanceof ExtensionReadRefusal)) throw error;
        this.#readChannel = channel; this.#readRetryAt = performance.now() + 1000;
        this.log('add_auto_read_deferred');
        if (!this.#legacyFirst) await this.legacyReads(auto, 2 - handled);
        return;
      }
      this.#reads = page.requests.filter((job: Body) => {
        const key = `${job.endpoint}_${job.request.body.request_id}_${job.admission}`;
        if (this.#readSeen.has(key)) return false;
        this.#readSeen.add(key); return true;
      });
      // Pending jobs remain durably cached for terminalReads. They are not new
      // work on each runtime tick. Full pages rotate at R until we meet a page
      // already handled in this work version; concurrent wakes keep their version.
      if (page.requests.length < 8 || !this.#reads.length) this.#readDone.add(channel);
      if (yieldForeground()) return;
    }
    for (; this.#reads.length && handled < 2; handled++) {
      const job = this.#reads[0]!, response = await this.observation(auto, job);
      if (response) await this.deliverRead(auto, job, response);
      this.#reads.shift();
      if (yieldForeground()) return;
    }
    if (!this.#legacyFirst) await this.legacyReads(auto, 2 - handled);
    this.#legacyFirst = !this.#legacyFirst;
    this.#drained = !this.#reads.length && this.#readDone.size === 2 && !this.#legacyRetryAt ? version : version - 1;
  }
}
