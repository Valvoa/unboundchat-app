// SPDX-License-Identifier: MIT
import { monotonicClock, rebaseWait, savedWait, type MonotonicClock, type SavedWait } from "../shared/clock";
import { C, canonical, hex, unhex, cat, sha, sign, verify, random, publicKey } from "./crypto";
import { exact, domain, bytes, integer, verifyList, type DeviceList, type Identity } from "./wire";
import { E2EStore } from "./store";
const same = (a: unknown, b: unknown) => canonical(a) === canonical(b);
export interface ReviewedPrompt {
  binding: string;
  channelId: string;
  conversationId: string;
  promptMessageId: string;
  promptId: string;
  action: object;
  options: {
    id: string;
    label: string;
    style?: string;
  }[];
  owner: string;
  body: string;
}
interface Prompt {
  review: ReviewedPrompt;
  version: string;
  submitted: boolean;
}
export class PromptApprovals {
  constructor(readonly store: E2EStore, readonly binding: string) { }
  publish(review: ReviewedPrompt, version = hex(random(32))): string {
    return this.store.transaction(() => {
      bytes(version, 32);
      if (review.binding !== this.binding || !review.owner || !review.action || !Array.isArray(review.options) || review.options.length > 32)
        throw Error("invalid_shape");
      C(review);
      const id = review.promptId, old = this.store.get<Prompt>(this.binding, "prompt", id);
      if (old && same(old.review, review) && old.version === version)
        return version;
      if (this.store.get(this.binding, "prompt_version", version))
        throw Error("idempotency_conflict");
      this.store.put(this.binding, "prompt_version", version, { promptId: id });
      this.store.put(this.binding, "prompt", id, { review, version, submitted: false });
      return version;
    });
  }
  accept(answer: any, owner?: string): "accepted" {
    return this.store.transaction(() => {
      exact(answer, ["binding", "channelId", "conversationId", "promptMessageId", "promptId", "optionId", "answerId", "promptVersion"]);
      const p = this.store.get<Prompt>(this.binding, "prompt", answer.promptId);
      if (!p || p.submitted || p.version !== answer.promptVersion || (owner !== undefined && p.review.owner !== owner))
        throw Error("prompt_outdated");
      for (const key of ["binding", "channelId", "conversationId", "promptMessageId", "promptId"] as const)
        if (answer[key] !== p.review[key])
          throw Error("prompt_outdated");
      if (!p.review.options.some(o => o.id === answer.optionId))
        throw Error("prompt_outdated");
      this.store.put(this.binding, "prompt", answer.promptId, { ...p, submitted: true });
      return "accepted";
    });
  }
}
export function recoveryHint(body: any, seed: Uint8Array) { return { body, signature: hex(sign(seed, cat(domain("recovery"), C(body)))) }; }
export function checkRecovery(hint: any, list: DeviceList, seen: Set<string>): string {
  exact(hint, ["body", "signature"]);
  const b = hint.body;
  exact(b, ["v", "binding", "epoch", "list_hash", "sender", "id", "code"]);
  bytes(b.id, 16);
  bytes(b.list_hash, 32);
  bytes(hint.signature, 64);
  if (C(hint).length > 1024)
    throw Error("limit_exceeded");
  if (b.v !== 1 || b.binding !== list.body.binding || b.epoch !== list.body.epoch || b.list_hash !== hex(sha(C(list))) || b.sender !== list.body.connector.id || b.code !== "stream_reset_required")
    throw Error("invalid_shape");
  if (!verify(unhex(list.body.connector.sign_key), cat(domain("recovery"), C(b)), unhex(hint.signature)))
    throw Error("invalid_signature");
  if (seen.has(b.id))
    return "duplicate";
  seen.add(b.id);
  return "owner_rotation_requested";
}
export function recoveryExchange(body: any, seed: Uint8Array) { return { body, signature: hex(sign(seed, cat(domain("recovery-exchange"), C(body)))) }; }
interface RecoveryState {
  plan: any;
  proposals: any[];
  committed: DeviceList | null;
  cancelled: boolean;
  receipts: [
    string,
    string
  ][];
  frames: any[];
}
export class RecoveryManager {
  readonly predecessor: string;
  constructor(readonly store: E2EStore, readonly list: DeviceList, readonly self?: Identity) { this.predecessor = hex(sha(C(list))); }
  get state(): RecoveryState { return this.store.get<RecoveryState>(this.list.body.binding, "recovery_plan", this.predecessor) ?? { plan: null, proposals: [], committed: null, cancelled: false, receipts: [], frames: [] }; }
  stageKey(): any {
    return this.store.transaction(() => {
      const p = this.state.plan;
      if (!this.self || !p)
        throw Error("revision_conflict");
      const saved = this.store.get<any>(this.list.body.binding, "staged_key", p.plan_id);
      if (saved)
        return saved.frame;
      const seed = random(32), body = { plan_id: p.plan_id, binding: this.list.body.binding, next_epoch: p.next_epoch, previous: p.previous, endpoint_id: this.self.device.id, key_id: hex(random(16)), enc_key: hex(publicKey("X25519", seed)) };
      const proposal = { body, signature: hex(sign(this.self.signing, cat(domain("key-proposal"), C(body)))) };
      const frame = recoveryExchange({ v: 1, binding: this.list.body.binding, epoch: this.list.body.epoch, list_hash: this.predecessor, sender: this.self.device.id, id: hex(random(16)), plan_id: p.plan_id, kind: "proposal", payload: proposal }, this.self.signing);
      this.store.put(this.list.body.binding, "staged_key", p.plan_id, { seed: hex(seed), proposal, frame });
      seed.fill(0);
      this.accept(frame);
      return frame;
    });
  }
  hint(hint: any): string {
    return this.store.transaction(() => {
      const seen = new Set(this.store.get<string[]>(this.list.body.binding, "recovery_hints", String(this.list.body.epoch)) ?? []);
      const result = checkRecovery(hint, this.list, seen);
      this.store.put(this.list.body.binding, "recovery_hints", String(this.list.body.epoch), [...seen]);
      return result;
    });
  }
  accept(frame: any): string {
    return this.store.transaction(() => {
      if (C(frame).length > 65536)
        throw Error("limit_exceeded");
      exact(frame, ["body", "signature"]);
      const b = frame.body, lb = this.list.body;
      let state = this.state;
      exact(b, ["v", "binding", "epoch", "list_hash", "sender", "id", "plan_id", "kind", "payload"]);
      bytes(b.id, 16);
      bytes(b.plan_id, 16);
      bytes(b.list_hash, 32);
      bytes(frame.signature, 64);
      if (b.v !== 1 || b.binding !== lb.binding || b.epoch !== lb.epoch || b.list_hash !== this.predecessor)
        throw Error("invalid_shape");
      const endpoint = [lb.connector, ...lb.devices].find(d => d.id === b.sender), pk = b.sender === "owner" ? lb.owner_key : endpoint?.sign_key;
      if (!pk)
        throw Error("untrusted_signer");
      if (!verify(unhex(pk), cat(domain("recovery-exchange"), C(b)), unhex(frame.signature)))
        throw Error("invalid_signature");
      const digest = hex(sha(C(frame))), old = state.receipts.find(r => r[0] === b.id);
      const acceptedId = this.store.get<string>(lb.binding, "recovery_id", b.id);
      if (acceptedId) {
        if (acceptedId !== digest) throw Error("idempotency_conflict");
        return "duplicate";
      }
      const terminal = this.store.get<RecoveryState>(lb.binding, "recovery_terminal", `${this.predecessor}_${b.plan_id}`);
      if (terminal) {
        const receipt = terminal.receipts.find(r => r[0] === b.id);
        if (receipt?.[1] === digest) return "duplicate";
        throw Error(receipt ? "idempotency_conflict" : "revision_conflict");
      }
      if (old) {
        if (old[1] !== digest)
          throw Error("idempotency_conflict");
        return "duplicate";
      }
      if (state.cancelled && b.kind === "plan" && b.plan_id !== state.plan.plan_id) state = { plan: null, proposals: [], committed: null, cancelled: false, receipts: [], frames: [] };
      if (state.committed || state.cancelled)
        throw Error("revision_conflict");
      if (b.kind === "plan") {
        exact(b.payload, ["clientActionId", "next_epoch", "previous", "remove", "added"]);
        const p = b.payload;
        bytes(p.clientActionId, 16);
        bytes(p.previous, 32);
        if (b.sender !== lb.connector.id)
          throw Error("untrusted_signer");
        if (state.plan || p.next_epoch !== lb.epoch + 1 || p.previous !== this.predecessor || p.added !== null || !Array.isArray(p.remove) || p.remove.length > 32 || new Set(p.remove).size !== p.remove.length || p.remove.some((id: any) => !lb.devices.some(d => d.id === id)) || p.remove.length === lb.devices.length)
          throw Error("revision_conflict");
        const active = this.store.get<{
          plan_id: string;
        }>(lb.binding, "membership_active", this.predecessor);
        if (active && active.plan_id !== b.plan_id)
          throw Error("revision_conflict");
        this.store.put(lb.binding, "membership_active", this.predecessor, { plan_id: b.plan_id });
        state.plan = { ...p, plan_id: b.plan_id };
      }
      else {
        const p = state.plan;
        if (!p || p.plan_id !== b.plan_id)
          throw Error("revision_conflict");
        const survivors = [lb.connector, ...lb.devices.filter(d => !p.remove.includes(d.id))];
        if (b.kind === "proposal") {
          exact(b.payload, ["body", "signature"]);
          const q = b.payload.body;
          exact(q, ["plan_id", "binding", "next_epoch", "previous", "endpoint_id", "key_id", "enc_key"]);
          bytes(q.endpoint_id, 16);
          bytes(q.key_id, 16);
          bytes(q.enc_key, 32);
          bytes(b.payload.signature, 64);
          const d = survivors.find(d => d.id === b.sender);
          if (!d || q.endpoint_id !== b.sender || q.plan_id !== p.plan_id || q.binding !== lb.binding || q.next_epoch !== p.next_epoch || q.previous !== p.previous || q.key_id === d.key_id || q.enc_key === d.enc_key || state.proposals.some(v => v.body.endpoint_id === b.sender))
            throw Error("revision_conflict");
          if (!verify(unhex(d.sign_key), cat(domain("key-proposal"), C(q)), unhex(b.payload.signature)))
            throw Error("invalid_signature");
          state.proposals.push(b.payload);
        }
        else if (b.kind === "commit") {
          if (b.sender !== "owner")
            throw Error("untrusted_signer");
          verifyList(b.payload, lb.owner_key, this.list);
          const next = [b.payload.body.connector, ...b.payload.body.devices];
          if (next.length !== survivors.length || next[0].id !== lb.connector.id || state.proposals.length !== survivors.length || survivors.some(d => {
            const n = next.find((n: any) => n.id === d.id), q = state.proposals.find(v => v.body.endpoint_id === d.id)?.body;
            return !n || !q || n.key_id !== q.key_id || n.enc_key !== q.enc_key || n.admin !== d.admin;
          }))
            throw Error("revision_conflict");
          if (this.self) {
            const staged = this.store.get<any>(lb.binding, "staged_key", p.plan_id), nextSelf = next.find((d: any) => d.id === this.self!.device.id);
            if (!staged || !nextSelf || nextSelf.enc_key !== hex(publicKey("X25519", unhex(staged.seed))))
              throw Error("rotation_required");
            this.store.put(lb.binding, "identity", "current", { device: nextSelf, signing: hex(this.self.signing), encryption: staged.seed });
            this.store.remove(lb.binding, "staged_key", p.plan_id);
          }
          this.store.install(b.payload, lb.owner_key);
          state.committed = b.payload;
          this.store.remove(lb.binding, "membership_active", this.predecessor);
        }
        else if (b.kind === "cancel") {
          exact(b.payload, []);
          if (b.sender !== "owner")
            throw Error("untrusted_signer");
          state.cancelled = true;
          this.store.remove(lb.binding, "staged_key", p.plan_id);
          this.store.remove(lb.binding, "membership_active", this.predecessor);
        }
        else
          throw Error("invalid_shape");
      }
      if (state.frames.length >= 35)
        throw Error("limit_exceeded");
      state.receipts.push([b.id, digest]);
      state.frames.push(frame);
      this.store.put(lb.binding, "recovery_id", b.id, digest);
      this.store.put(lb.binding, "recovery_plan", this.predecessor, state);
      if (state.cancelled || state.committed) this.store.put(lb.binding, "recovery_terminal", `${this.predecessor}_${b.plan_id}`, state);
      return b.kind === "commit" ? "committed" : b.kind === "cancel" ? "cancelled" : "staged";
    });
  }
}
export function restoreAllowed(checkpoint: any, restored: any): string {
  exact(checkpoint, ["binding", "ledgerThrough", "ledgerHash", "authenticated", "rollbackWitness"]);
  exact(restored, ["binding", "ledgerThrough", "ledgerHash", "records"]);
  if (checkpoint.authenticated !== true || checkpoint.rollbackWitness !== true || checkpoint.binding !== restored.binding || checkpoint.ledgerThrough !== restored.ledgerThrough || checkpoint.ledgerHash !== restored.ledgerHash || !Array.isArray(restored.records) || restored.records.length !== checkpoint.ledgerThrough)
    throw Error("recovery_blocked");
  let digest: Uint8Array = new Uint8Array(32);
  for (let i = 0; i < restored.records.length; i++) {
    const record = restored.records[i];
    exact(record, ["seq", "identity", "fingerprint", "state"]);
    if (record.seq !== i + 1)
      throw Error("recovery_blocked");
    digest = sha(cat(digest, C(record)));
  }
  if (hex(digest) !== checkpoint.ledgerHash)
    throw Error("recovery_blocked");
  return "rotation_required";
}
export function scopedSender(sender: string, scope: any, mapping: any): string {
  exact(scope, ["deviceId", "deviceGeneration", "capabilityRevision"]);
  if (sender !== mapping.endpoint || !same(scope, mapping.scope))
    throw Error("forbidden");
  return "scoped";
}
export function blobProof(body: any, seed: Uint8Array) { return { body, signature: hex(sign(seed, cat(domain("blob-auth"), C(body)))) }; }
export function checkBlob(proof: any, session: any, request: any, pk: string, used: Set<string>, now: number): string {
  exact(proof, ["body", "signature"]);
  const b = proof.body;
  exact(b, ["v", "session", "origin", "binding", "endpoint", "epoch", "method", "file_id", "index", "digest", "nonce", "expires"]);
  bytes(b.session, 32);
  bytes(b.file_id, 16);
  bytes(b.digest, 32);
  bytes(b.nonce, 32);
  bytes(proof.signature, 64);
  if (b.v !== 1 || (b.method === "GET" && b.digest !== "00".repeat(32)) || !["PUT", "GET"].includes(b.method) || !Number.isSafeInteger(b.index) || b.index < 0 || b.index > 1599 || !Number.isSafeInteger(b.expires) || now >= b.expires || b.expires > now + 60000 || !session.active || session.expires < b.expires || b.session !== session.id || b.origin !== session.origin || b.binding !== session.binding || b.endpoint !== session.endpoint || b.epoch !== session.epoch || !same(request, { method: b.method, file_id: b.file_id, index: b.index, digest: b.digest }) || used.has(b.nonce))
    throw Error("unauthenticated");
  if (!session.grants.some((g: any) => g.method === b.method && g.file_id === b.file_id && Number.isSafeInteger(g.chunks) && g.chunks >= 1 && g.chunks <= 1600 && b.index < g.chunks))
    throw Error("forbidden");
  if (!verify(unhex(pk), cat(domain("blob-auth"), C(b)), unhex(proof.signature)))
    throw Error("unauthenticated");
  used.add(b.nonce);
  return "authorized";
}
export const WORK_BUDGET_LIMITS = {
  default: { fetch: 4, checks: 128, decrypt: 32 },
  connected_connector: { fetch: 120, checks: 1024, decrypt: 512 },
} as const;
export type WorkBudgetProfile = keyof typeof WORK_BUDGET_LIMITS;
interface BudgetState {
  profile?: WorkBudgetProfile;
  fetch: number; checks: number; decrypt: number; seen: string[]; failures: number;
  retry?: SavedWait; windowWait?: SavedWait;
  retryAt?: number;
}
/** Quotas and retries share durable elapsed-time waits, never calendar dates. */
export class WorkBudget {
  constructor(readonly store: E2EStore, readonly binding: string, readonly clock: MonotonicClock = monotonicClock, readonly profile: WorkBudgetProfile = "default") { }
  private load(): BudgetState {
    const state = this.store.get<BudgetState>(this.binding, "budget") ?? { fetch: 0, checks: 0, decrypt: 0, seen: [], failures: 0 };
    // Older rows stored calendar deadlines. Their original wait is bounded by
    // the failure count; don't subtract an untrusted calendar time on upgrade.
    const legacyRetry = state.retryAt ? Math.min(300000, 1000 * 2 ** Math.min(Math.max(0, state.failures - 1), 9)) : 0;
    state.retry = rebaseWait(state.retry, this.clock, 300000, legacyRetry);
    state.windowWait = rebaseWait(state.windowWait, this.clock, 60000, 60000);
    delete state.retryAt;
    return state;
  }
  take(hint: string, fetch: number, checks: number, decrypt: number): boolean {
    return this.store.transaction(() => {
      for (const n of [fetch, checks, decrypt]) integer(n);
      const state = this.load();
      if (state.windowWait!.remaining === 0) {
        state.windowWait = savedWait(this.clock, 60000);
        state.fetch = 0; state.checks = 0; state.decrypt = 0; state.seen = [];
      }
      // Profiles share counters, deduplication, window and backoff. Persist the
      // selection for diagnostics only; it never grants a later caller authority.
      state.profile = this.profile;
      const limits = WORK_BUDGET_LIMITS[this.profile];
      const allowed = state.retry!.remaining === 0 && !state.seen.includes(hint) && state.fetch + fetch <= limits.fetch && state.checks + checks <= limits.checks && state.decrypt + decrypt <= limits.decrypt;
      if (allowed) {
        state.seen.push(hint); state.fetch += fetch; state.checks += checks; state.decrypt += decrypt;
      }
      this.store.put(this.binding, "budget", "current", state);
      return allowed;
    });
  }
  /** Scheduling hint without spending work. It persists the rebased waits like
   * take(): a wait sampled on a previous boot's monotonic clock would otherwise
   * be rebased from scratch on every read and never elapse. */
  delay(): number {
    return this.store.transaction(() => {
      const state = this.load();
      this.store.put(this.binding, "budget", "current", state);
      let delay = state.retry!.remaining;
      const limits = WORK_BUDGET_LIMITS[this.profile];
      if (state.windowWait!.remaining > 0 && (state.fetch >= limits.fetch || state.checks >= limits.checks || state.decrypt >= limits.decrypt))
        delay = Math.max(delay, state.windowWait!.remaining);
      return delay;
    });
  }
  failed(): void {
    this.store.transaction(() => {
      const state = this.load();
      state.retry = savedWait(this.clock, Math.min(300000, 1000 * 2 ** Math.min(state.failures++, 9)));
      this.store.put(this.binding, "budget", "current", state);
    });
  }
  succeeded(): void {
    this.store.transaction(() => {
      const state = this.load();
      state.failures = 0; state.retry = savedWait(this.clock, 0);
      this.store.put(this.binding, "budget", "current", state);
    });
  }
}
/** Action tombstones are independent of device, epoch, message retention and request envelopes. */
export class ActionReceipts {
  constructor(readonly store: E2EStore, readonly binding: string) { }
  accept(root: string, namespace: string, id: string, operation: unknown, accept: () => unknown): unknown {
    return this.store.transaction(() => {
      if (!["clientMessageId", "clientActionId", "answerId", "mediaActionId", "stockRequestId"].includes(namespace))
        throw Error("invalid_shape");
      const identity = { binding: this.binding, root, namespace, id }, key = hex(sha(C(identity))), fingerprint = hex(sha(C(operation)));
      const old = this.store.get<any>(this.binding, "action", key);
      if (old) {
        if (old.fingerprint !== fingerprint)
          throw Error("idempotency_conflict");
        return old.result;
      }
      if (this.store.get(this.binding, "restore_blocked"))
        throw Error("recovery_blocked");
      const result = accept();
      this.store.put(this.binding, "action", key, { identity, fingerprint, result, state: "accepted" });
      return result;
    });
  }
}
