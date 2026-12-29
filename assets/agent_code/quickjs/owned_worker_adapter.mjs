// Trusted worker adapter. No code here is installed in the guest global object.
import {OwnedGuestJobCoordinator} from './owned_job_coordinator.mjs';

export class OwnedWasmWorkerAdapter {
  constructor({factory, wasmBinary, owner, nonce, emit, guestModules = null}) {
    if (typeof factory !== 'function' || typeof emit !== 'function') throw new Error('worker_configuration_refused');
    this.factory = factory; this.wasmBinary = wasmBinary;
    this.owner = owner; this.nonce = nonce; this.emit = emit;
    this.guestModules = guestModules; this.profile = null; this.timerPointer = 0;
    this.module = null; this.controls = null; this.activeExport = false;
    this.cancelled = false; this.closed = false; this.running = null;
    this.delivery = []; this.waiter = null;
    this.pendingPromise = false; this.pendingJobs = null;
    this.jobAdmissionClosed = false; this.commandCount = 0;
    this.coordinator = new OwnedGuestJobCoordinator({owner, nonce,
      onParkInvalidated: (previous, reason) => {
        this.jobAdmissionClosed = false;
        if (!this.cancelled) this.controls?.resume(previous.sequence);
        this.#publish(previous.kind ? 'unparked' : 'park_refused', {
          sequence: previous.sequence, reason,
        });
        this.#wake();
      }});
  }

  #publish(kind, fields = {}) { this.emit(Object.freeze({owner: this.owner, nonce: this.nonce, kind, ...fields})); }
  #wake() { const wake = this.waiter; this.waiter = null; wake?.(); }
  #wait(milliseconds = null) {
    if (this.waiter) throw new Error('duplicate_job_waiter');
    // One actual owned timer; every wake/terminal cancels and joins this wait.
    return new Promise(resolve => {
      let timer = null;
      this.waiter = () => {if (timer !== null) clearTimeout(timer); resolve();};
      if (milliseconds !== null) timer = setTimeout(() => this.#wake(), milliseconds);
    });
  }
  #timerCount() {
    if (!this.timerPointer) return 0; // Original source-only adapter has no timers.
    if (!this.module || this.timerPointer + 4 > this.module.HEAPU8.length) throw new Error('timer_snapshot_unavailable');
    const count = new DataView(this.module.HEAPU8.buffer).getUint32(this.timerPointer, true);
    if (count > 128) throw new Error('timer_snapshot_refused');
    return count;
  }
  async #invoke(name, types = [], values = []) {
    if (this.activeExport || this.jobAdmissionClosed) throw new Error('compiled_reentry_refused');
    this.activeExport = true;
    try { return await this.module.ccall(name, 'number', types, values, {async: true}); }
    finally { this.activeExport = false; }
  }
  async #string(text, action) {
    if (this.activeExport || this.jobAdmissionClosed) throw new Error('compiled_allocation_reentry');
    if (typeof text !== 'string') throw new Error('guest_text_refused');
    const data = new TextEncoder().encode(text);
    const pointer = this.module._malloc(data.length + 1);
    if (!pointer) throw new Error('guest_buffer_unavailable');
    this.module.HEAPU8.set(data, pointer); this.module.HEAPU8[pointer + data.length] = 0;
    try { return await action(pointer, data.length); }
    finally { this.module._free(pointer); }
  }

  async initialize() {
    if (this.module) throw new Error('worker_already_initialized');
    this.module = await this.factory({wasmBinary: this.wasmBinary,
      ownedControl: {
        owner: this.owner, nonce: this.nonce,
        isEligible: () => this.coordinator.allHumanWaiting && !this.cancelled && this.#timerCount() === 0,
        onControls: controls => {this.controls = controls; if (this.cancelled) controls.cancel();},
        notify: message => {
          if (message.category === 'parked') {
            const receipt = this.coordinator.commitPark('asyncify_stack', {
              asyncifyUnwound: message.asyncifyUnwound, activeExport: this.activeExport,
            });
            if (receipt) this.#publish('parked', {receipt});
            else {
              const prior = this.coordinator.refusePark();
              this.controls?.resume(message.sequence);
              this.#publish('park_refused', {sequence: prior?.sequence ?? message.sequence});
            }
          } else this.#publish('fault', {reason: message.reason ?? message.category});
        },
        onRpc: message => {
          if (message.owner !== this.owner || message.nonce !== this.nonce || this.cancelled) return false;
          this.coordinator.admit(message.id);
          this.#publish('rpc', {id: message.id, tool: message.tool,
            arguments: JSON.parse(message.argumentsJson)});
          return true;
        },
      },
      onAbort: () => this.#publish('fault', {reason: 'native_abort'}),
      print: () => this.#publish('fault', {reason: 'unexpected_native_stdout'}),
      printErr: () => this.#publish('fault', {reason: 'unexpected_native_stderr'}),
    });
    if (await this.#invoke('ubq_create', ['number', 'number', 'number'],
        [this.owner, 128 * 1024 * 1024, 262144]) !== 0) throw new Error('guest_creation_refused');
    try {
      if (this.guestModules !== null) {
        const names = ['guest_streams.js', 'guest_abi.js', 'guest_pdf_host.js', 'guest_module_bootstrap.js',
          'pdf.mjs', 'pdf.worker.mjs', 'xlsx.full.min.js', 'stdlib.js'];
        if (!Array.isArray(this.guestModules) || this.guestModules.length !== 8) throw new Error('guest_registry_refused');
        let total = 0;
        for (let slot = 0; slot < names.length; slot++) {
          const entry = this.guestModules[slot];
          if (!entry || entry.name !== names[slot] || typeof entry.source !== 'string') throw new Error('guest_registry_refused');
          total += new TextEncoder().encode(entry.source).length;
          if (total > 5 * 1024 * 1024) throw new Error('guest_registry_bound');
          // C verifies ACTUAL bytes against COMPILED exact length and SHA256.
          const installed = await this.#string(entry.source, (p, n) => this.#invoke('ubq_install_module',
            ['number', 'number', 'number'], [slot, p, n]));
          if (installed !== 0) throw new Error('guest_module_integrity_refused');
        }
        this.timerPointer = await this.#invoke('ubq_timer_counter');
        if (!Number.isInteger(this.timerPointer) || this.timerPointer <= 0) throw new Error('timer_snapshot_unavailable');
        let status = await this.#invoke('ubq_bootstrap');
        if (status !== 0) throw new Error('guest_bootstrap_refused');
        while ((status = await this.#invoke('ubq_settle')) === 0 && !this.cancelled) {
          if (await this.#invoke('ubq_has_job') <= 0) throw new Error('guest_bootstrap_job_unavailable');
          if (await this.#invoke('ubq_pump') < 0) throw new Error('guest_bootstrap_refused');
        }
        if (status !== 1 || this.cancelled) throw new Error('guest_bootstrap_refused');
        const pointer = await this.#invoke('ubq_profile');
        if (!Number.isInteger(pointer) || pointer <= 0 || pointer + 65 > this.module.HEAPU8.length) throw new Error('guest_profile_refused');
        this.profile = new TextDecoder('utf-8', {fatal: true}).decode(this.module.HEAPU8.subarray(pointer, pointer + 64));
        if (!/^[a-f0-9]{64}$/.test(this.profile)) throw new Error('guest_profile_refused');
      }
      this.#publish('ready', this.profile ? {guestAbi: 1, guestProfile: this.profile} : {});
    } catch (error) {
      this.cancelled = true; this.controls?.cancel(); this.coordinator.close();
      if (await this.#invoke('ubq_destroy') !== 0) throw new Error('bootstrap_guest_destroy_unproved');
      this.closed = true;
      throw error;
    }
  }

  receive(message) {
    if (!message || message.owner !== this.owner || message.nonce !== this.nonce ||
        ++this.commandCount > 512 || this.closed) throw new Error('foreign_worker_command');
    switch (message.kind) {
      case 'permission':
        this.coordinator.permission(message.id, message.sequence, message.waiting);
        this.#maybeIdlePark(); this.#wake(); return;
      case 'reply':
        if (this.delivery.length >= 50) throw new Error('reply_queue_bound');
        this.coordinator.replyReady(message.id);
        this.delivery.push({id: message.id, value: message.value, rejected: message.rejected === true});
        this.#wake(); return;
      case 'pause': {
        if (!this.coordinator.requestPark(message.sequence)) {
          this.#publish('park_refused', {sequence: message.sequence}); return;
        }
        if (!this.controls?.requestPause(message.sequence)) {
          this.coordinator.refusePark();
          this.#publish('park_refused', {sequence: message.sequence}); return;
        }
        this.#maybeIdlePark(); return;
      }
      case 'resume':
        if (this.coordinator.resume(message.sequence)) {
          this.jobAdmissionClosed = false; // revoke refund before actual rewind
          this.controls?.resume(message.sequence); this.#wake();
        }
        this.#publish('resumed', {sequence: message.sequence}); return;
      case 'cancel':
        this.cancelled = true; this.jobAdmissionClosed = false;
        this.coordinator.close(); this.controls?.cancel(); this.#wake(); return;
      default: throw new Error('unknown_worker_command');
    }
  }

  #maybeIdlePark() {
    if (!this.coordinator.request || this.activeExport || !this.pendingPromise ||
        this.pendingJobs !== 0 || this.delivery.length || this.cancelled || this.#timerCount() !== 0) return;
    // The last actual VM snapshot proved a pending original Promise and no jobs.
    // Close the sole guest job admission gate BEFORE emitting its typed receipt.
    this.jobAdmissionClosed = true;
    const receipt = this.coordinator.commitPark('idle_guest_jobs', {
      activeExport: false, promisePending: true, pendingJobs: 0,
      deliveryQueueLength: 0, jobAdmissionClosed: true,
    });
    if (receipt) this.#publish('parked', {receipt});
    else this.jobAdmissionClosed = false;
  }

  run(source) {
    if (this.running || !this.module || this.closed) throw new Error('guest_run_owner_refused');
    this.running = this.#run(source);
    return this.running;
  }

  runRequest(request) {
    if (!this.profile || this.running || !this.module || this.closed) throw new Error('guest_request_owner_refused');
    const json = JSON.stringify(request);
    if (new TextEncoder().encode(json).length > 32 * 1024 * 1024) throw new Error('request_wire_bound');
    this.running = this.#run(json, true);
    return this.running;
  }

  async #run(source, requestPath = false) {
    let reply = null, status = -1, destroyed = false, wasCancelled = false;
    try {
      status = await this.#string(source, (p, n) => this.#invoke(requestPath ? 'ubq_run_request' : 'ubq_eval', ['number', 'number'], [p, n]));
      while (status === 0 && !this.cancelled) {
        if (this.jobAdmissionClosed) { await this.#wait(); continue; }
        while (this.delivery.length && !this.cancelled) {
          const original = this.delivery.shift();
          const value = JSON.stringify(original.value);
          if (new TextEncoder().encode(value).length > 20 * 1024 * 1024) throw new Error('reply_wire_bound');
          const accepted = await this.#string(value, (p, n) => this.#invoke('ubq_deliver_rpc',
            ['number', 'number', 'number', 'number'], [original.id, p, n, original.rejected ? 1 : 0]));
          if (accepted !== 0) throw new Error('original_reply_refused');
          this.coordinator.delivered(original.id);
          this.#publish('delivered', {id: original.id});
        }
        status = await this.#invoke('ubq_settle');
        // Select the original cell result immediately. Future guest admission
        // closes in finally, which destroys queued UNDISPATCHED timer/job work.
        // Dart's original handle separately joins already-admitted host effects.
        if (status !== 0) break;
        this.pendingPromise = true;
        this.pendingJobs = await this.#invoke('ubq_has_job');
        if (this.pendingJobs < 0) throw new Error('guest_job_snapshot_refused');
        const timers = this.#timerCount();
        this.#maybeIdlePark();
        if (this.jobAdmissionClosed || (!this.pendingJobs && !this.delivery.length && !timers)) {
          this.#publish('idle', {revision: this.coordinator.revision});
          await this.#wait();
        } else if (timers && !this.pendingJobs) {
          const delay = await this.#invoke('ubq_timer_delay');
          if (delay < 0) throw new Error('timer_due_snapshot_refused');
          if (delay > 0) await this.#wait(delay);
          if (!this.cancelled && await this.#invoke('ubq_tick_timers') !== 0) throw new Error('original_timer_failed');
        } else if (this.pendingJobs) {
          const ran = await this.#invoke('ubq_pump');
          if (ran < 0) {status = -1; break;}
          // Trusted control servicing is charged as work, never pause proof.
          await new Promise(resolve => setTimeout(resolve, 0));
        }
      }
      if (!this.cancelled) {
        const pointer = await this.#invoke('ubq_reply');
        const length = await this.#invoke('ubq_reply_length');
        if (!Number.isInteger(pointer) || pointer < 0 || !Number.isInteger(length) ||
            length < 0 || length > 32 * 1024 * 1024 || pointer + length > this.module.HEAPU8.length) throw new Error('guest_reply_bound');
        if (pointer && length) reply = JSON.parse(new TextDecoder().decode(this.module.HEAPU8.subarray(pointer, pointer + length)));
      } else status = -1;
    } finally {
      wasCancelled = this.cancelled;
      this.jobAdmissionClosed = false;
      this.cancelled = true; this.coordinator.close(); this.controls?.cancel();
      // This receipt proves cooperative VM destruction ONLY. A transport owner
      // separately joins admitted host futures and actual native retirement.
      destroyed = await this.#invoke('ubq_destroy') === 0;
      this.closed = true;
      this.delivery.length = 0;
      if (!destroyed) throw new Error('cooperative_guest_destroy_unproved');
      this.#publish('guest_destroyed', {cooperativeOnly: true});
    }
    this.#publish('terminal', {status, reply, cancelled: wasCancelled,
      cooperativeDestroyed: destroyed});
    return {status, reply};
  }
}
