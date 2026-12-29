// SPDX-License-Identifier: MIT
import { C, cat, hex, sha, unhex, verify } from '../e2e/crypto';
import { exact, integer, type Identity } from '../e2e/wire';
import type { MailboxClient } from '../e2e/mailbox';
import type { E2EStore } from '../e2e/store';
import type { PhoneRequestEvent } from '../mcp/transport';
import { DesktopViewer, type TakeoverReview } from './viewer';
import type { StockFactory } from './stock';
import { openRpc, rpcDomain, sealRpc, type DesktopRpc, type LivePins } from './rpc';

/** A connection-owned controller. Only generation floors enter protected storage.
 * Pixels, setups, control proofs and recovery handles stay in this actor.
 */
export class DesktopLiveEndpoint {
  private stopped = false;
  private renewing = false;
  private mailbox: MailboxClient;
  private task?: Promise<void>;
  private tail = Promise.resolve();
  private readonly reads = new Set<Promise<void>>();
  private readonly viewers = new Map<string, { channel: string; through: number; sequence: number; generation: number; inputObserved?: boolean; outputObserved?: boolean; stream?: string; viewer?: DesktopViewer; frame?: unknown; readTask?: Promise<void>; reading: boolean; operations: Promise<void>; queued: number }>();
  constructor(readonly options: {
    binding: string; self: Identity; store: E2EStore; mailbox: MailboxClient;
    stock: StockFactory; help(phone: string): PhoneRequestEvent[];
    log(code: string, count?: number): void; current(): void;
  }) { this.mailbox = options.mailbox; }
  private pins(phone: string): LivePins {
    this.options.current();
    const list = this.options.store.list(this.options.binding), peer = list.body.devices.find(d => d.id === phone);
    if (!peer) throw Error('wrong_phone');
    return { binding: this.options.binding, epoch: list.body.epoch, list_hash: hex(sha(C(list))), self: list.body.connector, peer };
  }
  private help(phone: string, id: string): PhoneRequestEvent {
    const help = this.options.help(phone).find(e => e.request_id === id && e.tool === 'desktop_request_help' && e.phone_id === phone && e.expires_at_ms > Date.now() && Number(e.arguments.expires_at_ms) > Date.now());
    if (!help) throw Error('desktop_help_unavailable');
    return help;
  }
  async start(): Promise<void> {
    await this.mailbox.send({ type: 'live_open', extension: 'desktop_stream_v1' });
    if ((await this.mailbox.receive()).type !== 'live_ready') throw Error('desktop_live_unavailable');
    this.options.log('desktop_live_open_ok');
    this.runPump();
  }
  private runPump(): void {
    this.task = this.pump().catch(error => {
      this.options.log(error instanceof Error && error.message.includes('timeout') ? 'desktop_live_unknown' : 'desktop_live_failed'); this.options.log('desktop_error_type_native');
      // Losing a mailbox lane retires pixels, never stock recovery authority.
      for (const state of this.viewers.values()) state.viewer?.linkLost();
    });
  }
  private async closeMailbox(mailbox: MailboxClient): Promise<void> {
    try { await mailbox.close(); }
    catch (error) {
      this.options.log(error instanceof Error && error.message.includes('timeout') ? 'desktop_live_close_unknown' : 'desktop_live_close_failed');
      this.options.log('desktop_error_type_native');
    }
  }
  async renewMailbox(next: MailboxClient): Promise<void> {
    this.renewing = true;
    await this.task;
    // All lane I/O shares this tail, including replies from pending reads.
    const work = this.tail.then(async () => {
      if (this.stopped) throw Error('desktop_retired');
      this.options.current();
      // A failed close must not destroy recovery. The mailbox still enforces
      // one live route, so the new login cannot bypass an old active route.
      await this.closeMailbox(this.mailbox); this.mailbox = next;
      await next.send({ type: 'live_open', extension: 'desktop_stream_v1' });
      if ((await next.receive()).type !== 'live_ready') throw Error('desktop_live_unavailable');
    });
    this.tail = work.then(() => {}, error => { this.options.log(error instanceof Error && error.message.includes('timeout') ? 'desktop_live_renewal_unknown' : 'desktop_live_renewal_failed'); this.options.log('desktop_error_type_native'); });
    try { await work; }
    catch (error) {
      await this.closeMailbox(next);
      throw error;
    } finally { this.renewing = false; }
    this.runPump();
    this.options.log('desktop_live_renewal_ok');
  }
  private async exchange(frame: Record<string, unknown>, current?: () => void): Promise<any> {
    const work = this.tail.then(async () => {
      if (this.stopped) throw Error('desktop_retired');
      this.options.current();
      current?.();
      await this.mailbox.send(frame);
      const result = await this.mailbox.receive();
      if (result.type === 'error') throw Error(result.code === 'live_offline' ? 'live_offline' : 'desktop_live_refused');
      return result;
    });
    this.tail = work.then(() => {}, error => { this.options.log('desktop_live_io_failed'); this.options.log('desktop_error_type_native'); });
    return work;
  }
  private async pump(): Promise<void> {
    let delay = 10, idle = false;
    while (!this.stopped && !this.renewing) {
      const reply = await this.exchange({ type: 'live_pull' });
      if (reply.type !== 'live_packet') throw Error('desktop_live_refused');
      if (reply.packet) {
        try {
          const raw = JSON.parse(reply.packet);
          const phone = raw.header?.sender;
          const pins = this.pins(phone), rpc = openRpc(pins, this.options.self, reply.packet);
          let state = this.viewers.get(phone);
          if (!state || rpc.channel !== state.channel) {
            if (rpc.sequence !== 1 || rpc.operation !== 'help') throw Error('desktop_channel_rejected');
            exact(rpc.body, ['generation']); integer(rpc.body.generation, 1);
            const floor = this.options.store.get<number>(this.options.binding, 'desktop_connection', phone) ?? 0;
            if (rpc.body.generation <= floor) throw Error('replay_rejected');
            this.options.store.put(this.options.binding, 'desktop_connection', phone, rpc.body.generation);
            state?.viewer?.linkLost();
            state ??= { channel: rpc.channel, through: 0, sequence: 0, generation: 0, reading: false, operations: Promise.resolve(), queued: 0 };
            state.channel = rpc.channel; state.through = 0; state.sequence = 0;
            state.frame = undefined; state.reading = false; delete state.readTask;
            this.viewers.set(phone, state);

          }
          if (rpc.channel !== state.channel || rpc.sequence !== state.through + 1) throw Error('replay_rejected');
          state.through++;
          // Stock deadlines are phone-local. Bound queued plaintext and preserve
          // per-phone order without holding the shared mailbox reader.
          if (state.queued >= 8) throw Error('desktop_busy');
          state.queued++;
          const admitted = state;
          const work = state.operations.then(async () => {
            if (this.stopped || rpc.channel !== admitted.channel) throw Error('desktop_retired');
            // RFB demand may wait for pixels; it must not hold control admission.
            if (rpc.operation === 'read') {
              if (admitted.reading) throw Error('desktop_busy');
              admitted.reading = true;
              const read = this.handle(phone, rpc);
              this.reads.add(read);
              void read.then(() => {
                if (rpc.channel === admitted.channel) admitted.reading = false;
                this.reads.delete(read);
              }, error => {
                this.options.log('desktop_read_failed'); this.options.log('desktop_error_type_native'); this.reads.delete(read);
              });
            } else await this.handle(phone, rpc);
          });
          state.operations = work.catch(error => this.packetBlocked(error)).finally(() => { admitted.queued--; });
        } catch (error) {
          this.packetBlocked(error);
        }
      }
      // Empty relay pulls return immediately. Back off only when there is no
      // live setup or operation; active input and Hand back keep the fast poll.
      const active = [...this.viewers.values()].some(s => s.viewer?.live || s.queued || s.reading);
      delay = reply.packet || active ? 10 : Math.min(delay * 2, 250);
      const nextIdle = delay > 10;
      if (nextIdle !== idle) { idle = nextIdle; this.options.log(idle ? 'desktop_live_poll_idle' : 'desktop_live_poll_active'); }
      await new Promise<void>(resolve => setTimeout(resolve, delay));
    }
  }
  private packetBlocked(error: unknown): void {
    // An unverified sender must never retire another phone's stock link.
    this.options.log('desktop_packet_blocked');
    this.options.log('desktop_error_type_native');
    const reasons = new Set(['invalid_signature', 'invalid_shape', 'wrong_phone', 'desktop_scope_rejected', 'desktop_channel_rejected', 'replay_rejected', 'desktop_busy', 'desktop_retired']);
    const reason = error instanceof Error && reasons.has(error.message) ? error.message : 'desktop_packet_rejected';
    this.options.log(`desktop_reason_${reason}`);
  }
  private async reply(phone: string, rpc: DesktopRpc, body: unknown): Promise<void> {
    const state = this.viewers.get(phone)!;
    if (this.stopped || rpc.channel !== state.channel) throw Error('desktop_retired');
    const packet = sealRpc(this.pins(phone), this.options.self, { channel: state.channel, sequence: ++state.sequence, id: rpc.id, operation: 'result', body });
    const result = await this.exchange({ type: 'live_send', recipient: phone, packet }, () => {
      if (rpc.channel !== state.channel) throw Error('desktop_retired');
    });
    if (result.type !== 'live_sent') throw Error('desktop_live_refused');
  }
  private async handle(phone: string, rpc: DesktopRpc): Promise<void> {
    const s = this.viewers.get(phone)!, o = this.options;
    const operation = ['help','request','ack','read','write','release','retire'].includes(rpc.operation) ? rpc.operation : 'rejected';
    const transfer = operation === 'read' || operation === 'write';
    if (!transfer) o.log(`desktop_${operation}_started`);
    try {
      let result: unknown = true;
      const b = rpc.body;
      if (rpc.operation === 'help') {
        exact(b, ['generation']); integer(b.generation, 1);
        result = o.help(phone).filter(e => e.tool === 'desktop_request_help' && e.expires_at_ms > Date.now() && Number(e.arguments.expires_at_ms) > Date.now());
      } else if (rpc.operation === 'request') {
        exact(b, ['help', 'generation', 'control', 'previous', 'proof']);
        this.help(phone, b.help); integer(b.generation, 1);
        const floor = o.store.get<number>(o.binding, 'desktop_generation', phone) ?? 0;
        if (b.generation <= floor || typeof b.control !== 'boolean') throw Error('stale_epoch');
        o.store.put(o.binding, 'desktop_generation', phone, b.generation);
        s.generation = b.generation;
        o.log('desktop_request_generation', b.generation);
        if (!s.viewer) {
          if (b.control || b.previous !== null) throw Error('desktop_admission_blocked');
          s.viewer = new DesktopViewer({ context: () => {
            const p = this.pins(phone);
            return { binding: p.binding, membership_epoch: p.epoch, list_hash: p.list_hash, connector: p.self, phone: p.peer, session_epoch: s.generation, now: Date.now() };
          }, signing: o.self.signing, stock: o.stock,
          approve: (review, proof) => this.approve(phone, review, proof),
          offer: frame => { if (s.frame) return false; s.frame = frame; return true; }, retire: () => { s.frame = undefined; o.log('desktop_stream_retired'); }, throttle: paused => { o.log(paused ? 'desktop_live_paused' : 'desktop_live_resumed'); } });
          try { result = await s.viewer.open(); }
          catch (error) {
            // Initial Watch has acquired no human lease or recovery handle.
            // Spend the generation, but remove this unusable admission actor.
            s.viewer.close(); delete s.viewer;
            throw error;
          }
        } else {
          // Help admission above is current and phone-bound. A later request
          // retains this stock viewer so its human lease remains recoverable.
          if (!b.control && b.previous === null) result = await s.viewer.freshWatch(phone);
          else {
            if (typeof b.previous !== 'string') throw Error('wrong_stream');
            result = b.control ? await s.viewer.takeOver(b.previous, phone, b.proof) : await s.viewer.reconnect(b.previous, phone);
          }
        }
        delete s.readTask;
        s.inputObserved = false; s.outputObserved = false;
        s.stream = (result as { body: { stream_id: string } }).body.stream_id;
      } else {
        if (!s.viewer) throw Error('desktop_not_ready');
        if (rpc.operation === 'ack') { exact(b, ['stream', 'ack']); await s.viewer.acknowledge(b.stream, phone, b.ack); }
        else if (rpc.operation === 'write') { exact(b, ['stream', 'frame']); await s.viewer.receive(b.stream, phone, b.frame); }
        else if (rpc.operation === 'read') {
          exact(b, ['stream']);
          // Viewer validates the retained phone and stream on receive/ack;
          // reads are also tied to this exact setup by the caller's handle.
          if (b.stream !== s.stream) throw Error('wrong_stream');
          if (s.frame) { result = s.frame; s.frame = undefined; delete s.readTask; }
          else {
          s.readTask ??= (async () => {
            await s.viewer!.flushOutput();
            if (!s.frame) await s.viewer!.read();
          })();
          const reading = s.readTask;
          if (!this.reads.has(reading)) {
            this.reads.add(reading);
            void reading.then(() => this.reads.delete(reading), error => {
              this.reads.delete(reading); o.log('desktop_stock_read_failed'); o.log('desktop_error_type_native');
            });
          }
          let timer: ReturnType<typeof setTimeout> | undefined;
          try {
            const done = await Promise.race([reading.then(() => true), new Promise<false>(resolve => { timer = setTimeout(() => resolve(false), 10000); })]);
            if (b.stream !== s.stream) throw Error('wrong_stream');
            if (done) { delete s.readTask; result = s.frame ?? { idle: true }; s.frame = undefined; }
            else { result = { idle: true }; o.log('desktop_live_idle'); }
          } finally { if (timer) clearTimeout(timer); }
          }
        } else if (rpc.operation === 'release') { exact(b, ['stream']); await s.viewer.handBack(b.stream, phone); }
        else if (rpc.operation === 'retire') { exact(b, ['stream']); if (b.stream !== s.stream) throw Error('wrong_stream'); s.viewer.linkLost(); }
        else throw Error('unsupported_operation');
      }
      // The phone may receive this reply before the relay's send receipt.
      if (rpc.operation === 'read' && rpc.channel === s.channel) s.reading = false;
      await this.reply(phone, rpc, { ok: true, result });
      if (!transfer) o.log(`desktop_${operation}_ok`);
      else if (operation === 'write' && !s.inputObserved) { s.inputObserved = true; o.log('desktop_input_observed'); }
      else if (operation === 'read' && !s.outputObserved) { s.outputObserved = true; o.log('desktop_output_observed'); }
    } catch (error) {
      o.log(`desktop_${operation}_${error instanceof Error && error.message.includes('timeout') ? 'unknown' : 'failed'}`);
      o.log('desktop_error_type_native');
      if (rpc.operation === 'read' && rpc.channel === s.channel) s.reading = false;
      const reasons = new Set(['desktop_help_unavailable', 'stale_epoch', 'wrong_stream', 'approval_denied', 'stock_rpc_refused', 'stock_lease_unconfirmed', 'stock_release_unconfirmed', 'desktop_not_ready', 'desktop_busy', 'desktop_reconnect_required', 'invalid_signature', 'invalid_shape', 'stream_expired', 'wrong_phone', 'replay_rejected', 'stock_timeout_unknown', 'stock_link_lost', 'live_offline']);
      const code = error instanceof Error && reasons.has(error.message) ? error.message : 'desktop_operation_rejected';
      o.log(`desktop_reason_${code}`);
      try { await this.reply(phone, rpc, { ok: false, code }); }
      catch (replyError) { o.log('desktop_reply_failed'); o.log('desktop_error_type_native'); }
    }
  }
  private async approve(phone: string, review: TakeoverReview, proof: any): Promise<boolean> {
    exact(proof, ['body', 'signature']); exact(proof.body, ['review', 'approved_at', 'expires_at']);
    integer(proof.body.approved_at); integer(proof.body.expires_at);
    if (hex(C(proof.body.review)) !== hex(C(review)) || proof.body.approved_at > Date.now() || proof.body.expires_at <= Date.now() || proof.body.expires_at - proof.body.approved_at > 30000) return false;
    const allowed = verify(unhex(this.pins(phone).peer.sign_key), cat(rpcDomain('takeover'), C(proof.body)), unhex(proof.signature));
    this.options.log(allowed ? 'desktop_takeover_approval_ok' : 'desktop_takeover_approval_blocked');
    return allowed;
  }
  stopLive(): void {
    if (this.stopped) return;
    this.stopped = true;
    for (const state of this.viewers.values()) { state.viewer?.close(); state.frame = undefined; }
    void this.mailbox.close().catch(error => { this.options.log('desktop_live_close_failed'); this.options.log('desktop_error_type_native'); });
    this.options.log('desktop_live_retired');
  }
  async close(): Promise<void> { this.stopLive(); await this.task; await Promise.allSettled([...this.viewers.values()].map(s => s.operations)); await Promise.allSettled([...this.reads]); await this.tail; this.viewers.clear(); }
}
