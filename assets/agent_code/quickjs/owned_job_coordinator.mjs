// Trusted guest-job ownership. This module is never evaluated inside QuickJS.
export class OwnedGuestJobCoordinator {
  constructor({owner, nonce, onParkInvalidated = () => {}}) {
    if (!Number.isSafeInteger(owner) || owner <= 0 || typeof nonce !== 'string' ||
        !/^[a-f0-9]{32,64}$/.test(nonce)) throw new Error('invalid_guest_owner');
    this.owner = owner; this.nonce = nonce;
    this.onParkInvalidated = onParkInvalidated;
    this.admissionOpen = true; this.revision = 0;
    this.calls = new Map(); this.seen = new Set();
    this.request = null; this.receipt = null; this.lastSequence = 0;
  }

  #changed(reason) {
    if (this.revision >= 0x7fffffff) throw new Error('owner_revision_exhausted');
    this.revision++;
    const previous = this.receipt ?? this.request;
    this.receipt = null; this.request = null;
    if (previous) this.onParkInvalidated(previous, reason);
  }

  admit(id) {
    if (!this.admissionOpen || !Number.isSafeInteger(id) || id < 1 || id > 50 ||
        this.seen.has(id) || this.seen.size >= 50) throw new Error('rpc_admission_refused');
    // Register WORKING before any message can be sent to the host dispatcher.
    this.seen.add(id); this.calls.set(id, {state: 'working', sequence: 0});
    this.#changed('rpc_admitted');
  }

  permission(id, sequence, waiting) {
    const call = this.calls.get(id);
    if (!this.admissionOpen || !call || call.state === 'reply_ready' ||
        typeof waiting !== 'boolean' || !Number.isSafeInteger(sequence) ||
        sequence !== call.sequence + 1) throw new Error('foreign_or_stale_rpc_owner');
    const next = waiting ? 'human_wait' : 'working';
    if (call.state === next) throw new Error('duplicate_permission_transition');
    call.sequence = sequence; call.state = next;
    this.#changed(waiting ? 'human_wait_entered' : 'human_wait_left');
  }

  replyReady(id) {
    const call = this.calls.get(id);
    if (!this.admissionOpen || !call || call.state === 'reply_ready') throw new Error('reply_owner_refused');
    call.state = 'reply_ready'; this.#changed('reply_ready');
  }

  delivered(id) {
    if (this.calls.get(id)?.state !== 'reply_ready') throw new Error('reply_delivery_refused');
    this.calls.delete(id); this.#changed('rpc_settled');
  }

  get allHumanWaiting() {
    return this.admissionOpen && this.calls.size > 0 &&
      [...this.calls.values()].every(call => call.state === 'human_wait');
  }

  requestPark(sequence) {
    if (!this.allHumanWaiting || this.request || this.receipt ||
        !Number.isSafeInteger(sequence) || sequence <= this.lastSequence ||
        sequence > 0x7fffffff) return false;
    this.lastSequence = sequence;
    this.request = {sequence, revision: this.revision};
    return true;
  }

  commitPark(kind, proof) {
    const request = this.request;
    if (!request || !this.allHumanWaiting || request.revision !== this.revision) return null;
    if (kind === 'asyncify_stack') {
      if (proof.asyncifyUnwound !== true || proof.activeExport !== true) throw new Error('stack_park_unproved');
    } else if (kind === 'idle_guest_jobs') {
      if (proof.activeExport !== false || proof.promisePending !== true ||
          proof.pendingJobs !== 0 || proof.deliveryQueueLength !== 0 ||
          proof.jobAdmissionClosed !== true) throw new Error('idle_guest_jobs_unproved');
    } else throw new Error('unknown_guest_park_kind');
    this.receipt = Object.freeze({owner: this.owner, nonce: this.nonce,
      sequence: request.sequence, revision: this.revision, kind,
      ownerIds: Object.freeze([...this.calls.keys()])});
    this.request = null;
    return this.receipt;
  }

  refusePark() { const request = this.request; this.request = null; return request; }

  resume(sequence) {
    const selected = this.receipt ?? this.request;
    if (!selected || selected.sequence !== sequence) return false;
    this.receipt = null; this.request = null;
    return true;
  }

  get isParked() {
    return this.receipt !== null && this.receipt.revision === this.revision && this.allHumanWaiting;
  }

  close() {
    if (!this.admissionOpen) return;
    this.admissionOpen = false;
    this.#changed('admission_closed'); this.request = null;
  }

  snapshot() {
    return Object.freeze({owner: this.owner, nonce: this.nonce,
      revision: this.revision, admissionOpen: this.admissionOpen,
      isParked: this.isParked, receipt: this.receipt,
      calls: Object.freeze([...this.calls].map(([id, call]) => Object.freeze({id, ...call})))});
  }
}
