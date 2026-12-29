// SPDX-License-Identifier: MIT
import { C, hex, random, sha, utf8 } from '../e2e/crypto';
import { createDesktopSetup, DesktopCipher, verifyDesktopAck, type DesktopAck, type DesktopContext, type DesktopFrame, type DesktopSetup } from '../../../protocol/reference/ts/desktop-stream';
import { DesktopInputGate } from './rfb-input';
import { DesktopOutputGate } from './rfb-output';
import { DesktopByteQueue } from './queue';
import type { StockControl, StockFactory, StockLease, StockRfb } from './stock';

export interface TakeoverReview {
  binding: string; phone: string; stream_id: string; session_epoch: number;
  membership_epoch: number; list_hash: string; expires: number;
  operation: 'take_over'; tier: 3; biometric: true;
}
export interface DesktopViewerOptions {
  /** Authenticated phone admission and verified current membership, never untrusted fields.
   * session_epoch comes from trusted admission for each fresh request.
   */
  context(): DesktopContext;
  signing: Uint8Array;
  stock: StockFactory;
  /** Trusted policy adapter: validate exact review plus fresh biometric proof. */
  approve(review: TakeoverReview, proof: unknown): Promise<boolean>;
  /** Separate volatile lane. False means retry this exact frame after drain. */
  offer(frame: DesktopFrame): boolean;
  /** Erase this stream's tunnel queue too; a replacement gets a fresh live writer. */
  retire(streamId: string): void;
  throttle(paused: boolean): void;
}
/** One connection-owned stock viewer, addressed only by its phone-bound stream handle. */
export class DesktopViewer {
  #control: StockControl | undefined;
  #rfb: StockRfb | undefined;
  #viewerId = '';
  #setup: DesktopSetup | undefined;
  // Recovery keeps the last acknowledged handle, never its cipher or input rights.
  #confirmedHandle: string | undefined;
  #cipher: DesktopCipher | undefined;
  #epoch: number;
  // Failed requests spend a generation without changing the active cipher's epoch.
  #requestedEpoch = 0;
  #fence = 0;
  #busy = false;
  #ready = false;
  #retired = false;
  #lease: number | undefined;
  #mode: 'watch' | 'control' = 'watch';
  #input: DesktopInputGate;
  #output = new DesktopOutputGate();
  #up: DesktopByteQueue;
  #down: DesktopByteQueue;
  #pending: DesktopFrame | undefined;
  #writing = false; #reading = false; #flushing = false;
  #pins: string;
  #expiry: ReturnType<typeof setTimeout> | undefined;
  constructor(private readonly options: DesktopViewerOptions) {
    const c = options.context(); this.#epoch = c.session_epoch; this.#pins = this.pins(c);
    this.#input = new DesktopInputGate(() => this.#ready && this.#mode === 'control' ? this.#lease : undefined);
    this.#up = new DesktopByteQueue(options.throttle, 262144); this.#down = new DesktopByteQueue(options.throttle, 131072);
  }
  private pins(c: DesktopContext): string { return hex(sha(C({ binding: c.binding, membership_epoch: c.membership_epoch, list_hash: c.list_hash, connector: c.connector, phone: c.phone }))); }
  private trustedContext(): DesktopContext {
    const c = this.options.context();
    if (this.pins(c) !== this.#pins) { this.linkLost(); throw Error('desktop_membership_changed'); }
    return c;
  }
  context(): DesktopContext { return { ...this.trustedContext(), session_epoch: this.#epoch }; }
  private requestEpoch(): number {
    const epoch = this.trustedContext().session_epoch;
    if (!Number.isSafeInteger(epoch) || epoch < 1) throw Error('invalid_shape');
    if (epoch <= this.#requestedEpoch) throw Error('stale_epoch');
    this.#requestedEpoch = epoch;
    return epoch;
  }
  private active(handle: string, phone: string, recovery = false): void {
    const c = this.context();
    if (!this.#setup || phone !== c.phone.id || (handle !== this.#setup.body.stream_id && (!recovery || handle !== this.#confirmedHandle))) throw Error('wrong_phone');
    if (!recovery && c.now >= this.#setup.body.expires) { this.linkLost(); throw Error('stream_expired'); }
  }
  private async exclusive<T>(work: () => Promise<T>): Promise<T> {
    if (this.#busy) throw Error('desktop_busy');
    this.#busy = true;
    try { return await work(); } finally { this.#busy = false; }
  }
  private checkFence(fence: number): void { this.context(); if (fence !== this.#fence) throw Error('desktop_link_lost'); }
  async open(): Promise<DesktopSetup> {
    const epoch = this.requestEpoch();
    return this.exclusive(async () => {
      if (this.#setup) throw Error('desktop_already_open');
      this.#epoch = epoch;
      const fence = this.#fence;
      const control = await this.options.stock();
      try { this.checkFence(fence); this.#control = control; return await this.observe(); }
      catch (error) { control.close(); throw error; }
    });
  }
  private async observe(mode: 'watch' | 'control' = 'watch', lease?: number): Promise<DesktopSetup> {
    const fence = this.#fence;
    const observation = await this.#control!.call('display.observe', { ...(this.#viewerId ? { viewer_id: this.#viewerId } : {}) });
    this.checkFence(fence);
    const rfb = await this.#control!.consume(observation);
    try {
      this.checkFence(fence);
      if (!observation.viewer_id || observation.viewer_id.length > 200) throw Error('stock_invalid_observation');
      if (this.#viewerId && observation.viewer_id !== this.#viewerId) throw Error('stock_viewer_changed');
      this.#viewerId = observation.viewer_id; this.#rfb = rfb;
      this.#mode = mode; this.#lease = lease;
      return await this.newSetup();
    } catch (error) { rfb.drop(); throw error; }
  }
  private async newSetup(): Promise<DesktopSetup> {
    this.#ready = false; this.#cipher?.destroy(); this.#cipher = undefined;
    const c = this.context(), fence = this.#fence;
    const { setup, streamKey } = await createDesktopSetup({ v: 1, extension: 'desktop_stream_v1', binding: c.binding, connector: c.connector.id, phone: c.phone.id, key_id: c.phone.key_id, membership_epoch: c.membership_epoch, list_hash: c.list_hash, session_epoch: this.#epoch, stream_id: hex(random(16)), issued: c.now, expires: c.now + 600000, mode: this.#mode, clipboard: false }, c, this.options.signing);
    try {
      const cipher = await DesktopCipher.create(setup.body, streamKey, 'connector');
      try { this.checkFence(fence); } catch (error) { cipher.destroy(); throw error; }
      this.#cipher = cipher; this.#setup = setup; this.#retired = false;
      if (this.#expiry) clearTimeout(this.#expiry);
      this.#expiry = setTimeout(() => { if (this.#setup?.body.stream_id === setup.body.stream_id) this.linkLost(); }, Math.max(0, setup.body.expires - this.context().now));
      this.#expiry.unref();
      return structuredClone(setup);
    } finally { streamKey.fill(0); }
  }
  async acknowledge(handle: string, phone: string, ack: DesktopAck): Promise<void> {
    return this.exclusive(async () => {
      this.active(handle, phone); const fence = this.#fence, setup = this.#setup!;
      if (this.#ready) throw Error('replay_rejected');
      if (!this.#cipher) throw Error('desktop_link_lost');
      await verifyDesktopAck(setup, ack, this.context().phone);
      this.checkFence(fence); this.active(handle, phone); this.#ready = true;
      this.#confirmedHandle = handle;
    });
  }
  async takeOver(handle: string, phone: string, proof: unknown): Promise<DesktopSetup> {
    this.active(handle, phone);
    const epoch = this.requestEpoch();
    return this.exclusive(async () => {
      this.active(handle, phone);
      if (!this.#ready || !this.#rfb) throw Error('desktop_busy');
      const b = this.#setup!.body, fence = this.#fence;
      const review: TakeoverReview = { binding: b.binding, phone, stream_id: handle, session_epoch: epoch, membership_epoch: b.membership_epoch, list_hash: b.list_hash, expires: b.expires, operation: 'take_over', tier: 3, biometric: true };
      if (!await this.options.approve(review, proof)) throw Error('approval_denied');
      this.checkFence(fence); this.active(handle, phone);
      const result = await this.#control!.call('display.lease.acquire', { viewer_id: this.#viewerId });
      this.checkFence(fence); this.active(handle, phone);
      this.confirmLease(result.lease);
      const lease = this.#lease;
      this.linkLost(); this.#epoch = epoch; this.resetRfb();
      // A new RFB handshake avoids losing a partial frame while replacing Watch keys.
      // Dropping its old socket also wakes any idle upstream read.
      return this.observe('control', lease);
    });
  }
  private confirmLease(lease: StockLease): void {
    const expected = hex(sha(utf8(this.#viewerId))).slice(0, 12);
    if (!lease || lease.holder !== 'human' || lease.viewer_hash !== expected || !Number.isSafeInteger(lease.epoch) || lease.epoch < 1) throw Error('stock_lease_unconfirmed');
    this.#lease = lease.epoch;
  }
  async handBack(handle: string, phone: string): Promise<void> {
    return this.exclusive(async () => {
      this.active(handle, phone, true);
      if (!this.#control) throw Error('stock_link_lost');
      this.linkLost();
      const result = await this.#control!.call('display.lease.release', { viewer_id: this.#viewerId });
      if (!result.lease || result.lease.holder !== 'agent') throw Error('stock_release_unconfirmed');
    });
  }
  async reconnect(handle: string, phone: string): Promise<DesktopSetup> {
    this.active(handle, phone, true);
    const epoch = this.requestEpoch();
    return this.exclusive(async () => {
      this.active(handle, phone, true); this.linkLost(); this.#epoch = epoch;
      if (!this.#control) throw Error('stock_link_lost');
      this.resetRfb();
      return this.observe();
    });
  }
  /** Current authenticated help admits Watch even when a restarted phone lost
   * its handle. Keep the stock viewer and confirmed recovery authority; neither
   * this admission nor the replacement Ack grants input or releases a lease.
   */
  async freshWatch(phone: string): Promise<DesktopSetup> {
    if (phone !== this.trustedContext().phone.id) throw Error('wrong_phone');
    const epoch = this.requestEpoch();
    return this.exclusive(async () => {
      this.linkLost(); this.#epoch = epoch;
      if (!this.#control) throw Error('stock_link_lost');
      this.resetRfb();
      return this.observe();
    });
  }
  get live(): boolean { return !!this.#setup && !this.#retired; }
  private resetRfb(): void {
    this.#input = new DesktopInputGate(() => this.#ready && this.#mode === 'control' ? this.#lease : undefined);
    this.#output = new DesktopOutputGate();
    this.#up = new DesktopByteQueue(this.options.throttle, 262144); this.#down = new DesktopByteQueue(this.options.throttle, 131072);
  }
  async receive(handle: string, phone: string, frame: DesktopFrame): Promise<void> {
    this.active(handle, phone);
    if (!this.#ready || !this.#cipher || !this.#rfb || this.#busy) throw Error('desktop_not_ready');
    const fence = this.#fence, cipher = this.#cipher;
    let plain: Uint8Array;
    try { plain = await cipher.open(frame, this.context()); }
    catch (error) { if (fence === this.#fence) this.linkLost(); throw error; }
    try {
      this.checkFence(fence); this.active(handle, phone);
      if (frame.header.type === 'close') { this.linkLost(); return; } // Close never means Hand back.
      const allowed = this.#input.feed(plain);
      try {
        if (!this.#up.offer(allowed)) { this.linkLost(); throw Error('desktop_reconnect_required'); }
      } finally { allowed.fill(0); }
    } catch (error) { if (fence === this.#fence) this.linkLost(); throw error; }
    finally { plain.fill(0); }
    await this.flushInput();
  }
  private async flushInput(): Promise<void> {
    if (this.#writing) return;
    this.#writing = true;
    const rfb = this.#rfb, queue = this.#up, fence = this.#fence;
    try {
      let head: Uint8Array | undefined;
      while ((head = queue.peek())) { this.checkFence(fence); await rfb!.send(head); this.checkFence(fence); queue.consume(head); }
    } catch (error) { if (fence === this.#fence) this.linkLost(); throw Error('desktop_reconnect_required'); }
    finally { this.#writing = false; }
  }
  /** Demand-driven: the tunnel calls again after drain. No unbounded background reader. */
  async read(): Promise<void> {
    if (this.#reading || this.#busy || !this.#ready || !this.#rfb || this.#down.bytes || this.#pending) throw Error('desktop_backpressure');
    this.context(); this.#reading = true;
    const fence = this.#fence;
    try {
      const bytes = await this.#rfb.read(); this.checkFence(fence);
      if (!bytes) { this.linkLost(); return; }
      try {
        const allowed = this.#output.feed(bytes);
        try {
          for (let offset = 0; offset < allowed.length; offset += 65536) {
            if (!this.#down.offer(allowed.subarray(offset, offset + 65536))) { this.linkLost(); throw Error('desktop_reconnect_required'); }
          }
        } finally { allowed.fill(0); }
      } finally { bytes.fill(0); }
      await this.flushOutput();
    } catch (error) {
      if (fence === this.#fence) this.linkLost();
      throw Error('desktop_reconnect_required');
    } finally { this.#reading = false; }
  }
  async flushOutput(): Promise<void> {
    if (this.#flushing) throw Error('desktop_busy');
    this.#flushing = true;
    const fence = this.#fence;
    try {
      this.context();
      if (!this.#ready || !this.#cipher) throw Error('desktop_not_ready');
      const head = this.#down.peek(); if (!head) return;
      this.#pending ??= await this.#cipher.seal(head, this.context());
      this.checkFence(fence);
      this.active(this.#setup!.body.stream_id, this.context().phone.id);
      if (!this.options.offer(this.#pending)) { this.options.throttle(true); return; }
      this.#pending = undefined; this.#down.consume(head);
    } finally { this.#flushing = false; }
  }
  /** Also used for backgrounding, expiry and membership fencing. Never releases the stock lease. */
  linkLost(): void {
    if (this.#expiry) clearTimeout(this.#expiry);
    this.#expiry = undefined;
    this.#fence++; this.#ready = false; this.#lease = undefined; this.#mode = 'watch';
    this.#cipher?.destroy(); this.#cipher = undefined; this.#pending = undefined;
    this.#rfb?.drop(); this.#rfb = undefined; this.#input.destroy(); this.#output.destroy(); this.#up.destroy(); this.#down.destroy();
    if (this.#setup && !this.#retired) { this.#retired = true; this.options.retire(this.#setup.body.stream_id); }
  }
  close(): void { this.linkLost(); this.#control?.close(); this.#control = undefined; }
}

/** Help content belongs inside the caller's encrypted request store; push gets this constant only. */
export const desktopHelpHint = () => ({ notify_class: 'attention' as const });
