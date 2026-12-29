// SPDX-License-Identifier: MIT
import { C, canonical, hex, sha } from "./crypto";
import { exact, bytes, integer } from "./wire";
import { E2EStore } from "./store";
/** Stable identities for prepared membership, uploads and terminal decisions. */
export class WorkflowReceipts {
  constructor(readonly store: E2EStore, readonly binding: string) { }
  prepare(request: any, planId: string): {
    plan_id: string;
    state: string;
  } {
    return this.store.transaction(() => {
      exact(request, ["clientActionId", "expectedEpoch", "remove", "pair_id"]);
      bytes(request.clientActionId, 16);
      bytes(planId, 16);
      integer(request.expectedEpoch, 1);
      const fingerprint = canonical(request), old = this.store.get<any>(this.binding, "prepare", request.clientActionId);
      if (old) {
        if (old.fingerprint !== fingerprint)
          throw Error("idempotency_conflict");
        return { plan_id: old.plan_id, state: old.state };
      }
      if (this.store.entries<any>(this.binding, "prepare").some(r => r.value.plan_id === planId))
        throw Error("idempotency_conflict");
      this.store.put(this.binding, "prepare", request.clientActionId, { fingerprint, plan_id: planId, state: "staging" });
      return { plan_id: planId, state: "staging" };
    });
  }
  cancel(planId: string): void {
    const receipt = this.store.entries<any>(this.binding, "prepare").find(r => r.value.plan_id === planId);
    if (!receipt)
      throw Error("revision_conflict");
    this.store.put(this.binding, "prepare", receipt.id, { ...receipt.value, state: "cancelled" });
  }
  pinPlan(plan: any): void {
    exact(plan, ["plan_id", "clientActionId", "previous", "next_epoch", "candidate_hash"]);
    const old = this.store.get<any>(this.binding, "plan", plan.plan_id);
    if (old && canonical(old.plan) !== canonical(plan))
      throw Error("revision_conflict");
    if (!old)
      this.store.put(this.binding, "plan", plan.plan_id, { plan, cancelled: false, committed: null });
  }
  commit(planId: string, listHash: string): string {
    const p = this.store.get<any>(this.binding, "plan", planId);
    if (!p || p.cancelled || listHash !== p.plan.candidate_hash)
      throw Error("revision_conflict");
    if (p.committed)
      return "duplicate";
    this.store.put(this.binding, "plan", planId, { ...p, committed: listHash });
    return "committed";
  }
  cancelPlan(planId: string): void {
    const p = this.store.get<any>(this.binding, "plan", planId);
    if (!p || p.committed)
      throw Error("revision_conflict");
    this.store.put(this.binding, "plan", planId, { ...p, cancelled: true });
  }
  mediaIntent(intent: any): string {
    bytes(intent.mediaActionId, 16);
    const fingerprint = hex(sha(C(intent))), old = this.store.get<string>(this.binding, "media_intent", intent.mediaActionId);
    if (old && old !== fingerprint)
      throw Error("idempotency_conflict");
    this.store.put(this.binding, "media_intent", intent.mediaActionId, fingerprint);
    return old ? "duplicate" : "allocated";
  }
}
/** Notification previews cannot commit a stream or acknowledge an application event. */
export class PreviewCache {
  constructor(readonly store: E2EStore, readonly binding: string) { }
  preview(seq: number, payload: unknown): void {
    integer(seq, 1);
    const entries = this.store.entries(this.binding, "preview");
    if (entries.length >= 32 || C(payload).length > 262144)
      throw Error("limit_exceeded");
    this.store.put(this.binding, "preview", String(seq), { payload, expires: Date.now() + 86400000 });
  }
  foreground(seq: number, payload: unknown): string {
    return this.store.transaction(() => {
      if (seq !== this.through + 1)
        throw Error("sequence_gap");
      this.store.remove(this.binding, "preview", String(seq));
      this.store.put(this.binding, "preview_through", "current", seq);
      return canonical(payload);
    });
  }
  get through(): number { return this.store.get<number>(this.binding, "preview_through") ?? 0; }
  get appAck(): number { return 0; }
  cached(seq: number): boolean { return this.store.get(this.binding, "preview", String(seq)) !== null; }
}
export function pairCleanup(state: string, secret: string | null): {
  state: string;
  secret: string | null;
} { return { state, secret: ["paired", "expired", "cancelled"].includes(state) ? null : secret }; }
