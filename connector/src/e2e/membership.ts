// SPDX-License-Identifier: MIT
import { C, canonical, cat, hex, publicKey, random, sha, sign, unhex, verify } from "./crypto";
import { bytes, exact, domain, verifyList, type Device, type DeviceList, type Identity } from "./wire";
import { E2EStore } from "./store";
import { PairingSessions, saveIdentity } from "./pairing";
import { WorkflowReceipts } from "./workflows";
interface Plan {
  plan_id: string;
  clientActionId: string;
  next_epoch: number;
  previous: string;
  remove: string[];
  added: Device | null;
  proposals: any[];
  candidate_hash: string | null;
  requester: string;
  pair_id: string | null;
  predecessor: DeviceList;
  state: "staging" | "committed" | "cancelled";
  result: DeviceList | null;
  offerOnly?: boolean;
}
export class MembershipManager {
  readonly receipts: WorkflowReceipts;
  constructor(readonly store: E2EStore, readonly binding: string, readonly self: Identity, readonly pairing: PairingSessions) { this.receipts = new WorkflowReceipts(store, binding); }
  leave(sender: string, request: { endpoint: string }): { endpoint: string } {
    exact(request, ["endpoint"]);
    if (request.endpoint !== sender || !this.store.list(this.binding).body.devices.some(d => d.id === sender)) throw Error("forbidden");
    return this.store.transaction(() => {
      const receipt = this.store.get<{ endpoint: string }>(this.binding, "membership_leave", sender) ?? { endpoint: sender };
      this.store.put(this.binding, "membership_leave", sender, receipt);
      return receipt;
    });
  }
  leaves(sender: string): { endpoints: string[] } {
    if (!this.store.list(this.binding).body.devices.some(d => d.id === sender && d.admin)) throw Error("forbidden");
    return { endpoints: this.pendingLeaves() };
  }
  private pendingLeaves(): string[] {
    return this.store.transaction(() => {
      const members = new Set(this.store.list(this.binding).body.devices.map(d => d.id));
      const endpoints: string[] = [];
      for (const row of this.store.entries(this.binding, "membership_leave")) {
        if (members.has(row.id)) endpoints.push(row.id);
        else this.store.remove(this.binding, "membership_leave", row.id);
      }
      return endpoints.sort();
    });
  }
  plan(id: string): Plan {
    const p = this.store.get<Plan>(this.binding, "membership_plan", id);
    if (p) return p;
    // trusted_add_v1 reserves the offer action ID as a cancellation-only handle.
    // It never reserves an epoch or permits staging/committing membership.
    const offer = this.store.get<{ pair_id: string; clientActionId: string; requester: string; predecessor: DeviceList }>(this.binding, "pair_cancel_handle", id);
    if (!offer) throw Error("revision_conflict");
    const state = this.pairing.status(offer.pair_id).state;
    return { plan_id: id, clientActionId: offer.clientActionId, next_epoch: offer.predecessor.body.epoch + 1, previous: hex(sha(C(offer.predecessor))), remove: [], added: null, proposals: [], candidate_hash: null, requester: offer.requester, pair_id: offer.pair_id, predecessor: offer.predecessor, state: state === "cancelled" ? "cancelled" : "staging", result: null, offerOnly: true };
  }
  prepare(sender: string, request: any): Plan {
    this.pairing.code.sweep();
    this.pairing.auto.sweep();
    return this.store.transaction(() => {
      exact(request, ["clientActionId", "expectedEpoch", "remove", "pair_id"]);
      bytes(request.clientActionId, 16);
      const existing = this.store.get<any>(this.binding, "prepare", request.clientActionId);
      if (existing) {
        if (this.plan(existing.plan_id).requester !== sender) throw Error("forbidden");
        this.receipts.prepare(request, existing.plan_id);
        return this.plan(existing.plan_id);
      }
      const list = this.store.list(this.binding), requester = list.body.devices.find(d => d.id === sender);
      if (!requester?.admin)
        throw Error("forbidden");
      if (request.expectedEpoch !== list.body.epoch || !Array.isArray(request.remove) || request.remove.length > 32 || new Set(request.remove).size !== request.remove.length || request.remove.some((id: any) => !list.body.devices.some(d => d.id === id)))
        throw Error("revision_conflict");
      const codePair = request.pair_id !== null && this.pairing.code.has(request.pair_id);
      const autoPair = request.pair_id !== null && this.pairing.auto.isR7(request.pair_id);
      if (codePair && (request.remove.length || this.pairing.code.linked(request.pair_id))) throw Error("revision_conflict");
      const added = request.pair_id === null ? null : autoPair ? this.pairing.auto.authorized(request.pair_id, sender) : codePair ? this.pairing.code.authorized(request.pair_id, sender) : this.pairing.completedPair(request.pair_id);
      if (list.body.devices.length - request.remove.length + (added ? 1 : 0) < 1)
        throw Error("revision_conflict");
      if (list.body.devices.length - request.remove.length + (added ? 1 : 0) > 32) throw Error("device_quota_exceeded");
      const previous = hex(sha(C(list)));
      if (this.store.get(this.binding, "membership_active", previous))
        throw Error("revision_conflict");
      let plan_id = hex(random(16));
      while (this.store.get(this.binding, "membership_plan", plan_id) || this.store.get(this.binding, "pair_cancel_handle", plan_id)) plan_id = hex(random(16));
      this.receipts.prepare(request, plan_id);
      const plan: Plan = { plan_id, clientActionId: request.clientActionId, next_epoch: list.body.epoch + 1, previous, remove: request.remove, added, proposals: [], candidate_hash: null, requester: sender, pair_id: request.pair_id, predecessor: list, state: "staging", result: null };
      this.store.put(this.binding, "membership_active", previous, { plan_id });
      this.store.put(this.binding, "membership_plan", plan_id, plan);
      if (codePair) this.pairing.code.link(plan);
      if (autoPair) this.pairing.auto.link(plan);
      return plan;
    });
  }
  stageConnector(planId: string): any {
    this.pairing.auto.sweep();
    this.pairing.code.sweep();
    return this.store.transaction(() => {
      const p = this.plan(planId), saved = this.store.get<any>(this.binding, "staged_key", planId);
      if (p.pair_id && this.pairing.auto.isR7(p.pair_id)) this.pairing.auto.beforeStage(p.pair_id);
      if (p.pair_id && this.pairing.code.has(p.pair_id)) this.pairing.code.authorized(p.pair_id);
      if (p.pair_id && this.pairing.auto.has(p.pair_id) && !this.pairing.auto.isR7(p.pair_id)) this.pairing.auto.beforeLegacyStage(p.pair_id);
      if (saved)
        return saved.proposal;
      if (p.offerOnly || p.state !== "staging")
        throw Error("revision_conflict");
      const key = random(32), body = { plan_id: planId, binding: this.binding, next_epoch: p.next_epoch, previous: p.previous, endpoint_id: this.self.device.id, key_id: hex(random(16)), enc_key: hex(publicKey("X25519", key)) };
      const proposal = { body, signature: hex(sign(this.self.signing, cat(domain("key-proposal"), C(body)))) };
      this.store.put(this.binding, "staged_key", planId, { seed: hex(key), proposal,
        ...(p.pair_id && this.pairing.auto.has(p.pair_id) ? { generation: this.pairing.auto.requireCreation() } : {}) });
      key.fill(0);
      this.propose(this.self.device.id, planId, proposal);
      return proposal;
    });
  }
  propose(sender: string, planId: string, proposal: any): void {
    this.pairing.auto.sweep();
    this.pairing.code.sweep();
    this.store.transaction(() => {
      const p = this.plan(planId);
      if (p.pair_id && this.pairing.auto.isR7(p.pair_id)) this.pairing.auto.authorized(p.pair_id);
      if (p.pair_id && this.pairing.code.has(p.pair_id)) this.pairing.code.authorized(p.pair_id);
      if (p.offerOnly || p.state !== "staging")
        throw Error("revision_conflict");
      exact(proposal, ["body", "signature"]);
      const q = proposal.body;
      exact(q, ["plan_id", "binding", "next_epoch", "previous", "endpoint_id", "key_id", "enc_key"]);
      bytes(q.key_id, 16);
      bytes(q.enc_key, 32);
      bytes(proposal.signature, 64);
      const d = [p.predecessor.body.connector, ...p.predecessor.body.devices.filter(d => !p.remove.includes(d.id))].find(d => d.id === sender);
      if (!d || q.endpoint_id !== sender || q.plan_id !== planId || q.binding !== this.binding || q.next_epoch !== p.next_epoch || q.previous !== p.previous || q.key_id === d.key_id || q.enc_key === d.enc_key)
        throw Error("revision_conflict");
      if (!verify(unhex(d.sign_key), cat(domain("key-proposal"), C(q)), unhex(proposal.signature)))
        throw Error("invalid_signature");
      const old = p.proposals.find(v => v.body.endpoint_id === sender);
      if (old) {
        if (canonical(old) !== canonical(proposal))
          throw Error("revision_conflict");
        return;
      }
      p.proposals.push(proposal);
      this.store.put(this.binding, "membership_plan", planId, p);
      if (p.pair_id && this.pairing.auto.isR7(p.pair_id)) this.pairing.auto.proposal(p);
      else this.pairing.auto.legacyProposal(p);
    });
  }
  commit(planId: string, list: DeviceList, sender?: string): DeviceList {
    this.pairing.auto.sweep();
    this.pairing.code.sweep();
    return this.pairing.auto.commitBoundary(this.plan(planId).pair_id, () => this.store.transaction(() => {
      const p = this.plan(planId), digest = hex(sha(C(list)));
      if (p.state === "committed") {
        if (p.candidate_hash !== digest)
          throw Error("revision_conflict");
        return p.result!;
      }
      if (p.offerOnly || p.state !== "staging")
        throw Error("revision_conflict");
      const codePair = p.pair_id !== null && this.pairing.code.has(p.pair_id);
      const autoPair = p.pair_id !== null && this.pairing.auto.isR7(p.pair_id);
      if (autoPair) this.pairing.auto.authorized(p.pair_id!, sender);
      if (codePair) this.pairing.code.authorized(p.pair_id!, sender);
      if (hex(sha(C(this.store.list(this.binding)))) !== p.previous) throw Error("stale_epoch");
      verifyList(list, p.predecessor.body.owner_key, p.predecessor);
      const survivors = [p.predecessor.body.connector, ...p.predecessor.body.devices.filter(d => !p.remove.includes(d.id))];
      if (p.proposals.length !== survivors.length)
        throw Error("revision_conflict");
      const rotated = survivors.map(d => {
        const q = p.proposals.find(q => q.body.endpoint_id === d.id)?.body;
        if (!q)
          throw Error("revision_conflict");
        return { ...d, key_id: q.key_id, enc_key: q.enc_key };
      });
      const devices = [...rotated.slice(1), ...(p.added ? [p.added] : [])].sort((a, b) => a.id < b.id ? -1 : 1);
      const expected = { ...p.predecessor.body, epoch: p.next_epoch, previous: p.previous, connector: rotated[0], devices };
      if (canonical(list.body) !== canonical(expected))
        throw Error("revision_conflict");
      if (p.pair_id && !codePair && !autoPair && canonical(this.pairing.completedPair(p.pair_id)) !== canonical(p.added)) throw Error("revision_conflict");
      const staged = this.store.get<any>(this.binding, "staged_key", planId);
      if (!staged || staged.proposal.body.enc_key !== list.body.connector.enc_key)
        throw Error("rotation_required");
      if (codePair) this.pairing.code.authorized(p.pair_id!, sender);
      if (autoPair) this.pairing.auto.authorized(p.pair_id!, sender);
      this.store.install(list, p.predecessor.body.owner_key);
      if (p.added) this.store.put(this.binding, "device_profile", p.added.id, {
        added_at: Date.now(), added_by: p.requester,
      });
      this.pendingLeaves();
      for (const endpoint of p.remove) this.store.remove(this.binding, "membership_leave_capable", endpoint);
      if (autoPair) this.pairing.auto.committed(p, list);
      else if (p.pair_id) this.store.put(this.binding, "pair_result", p.pair_id, codePair ? this.pairing.code.committed(p, list) : this.pairing.finishAdd(p.pair_id, list));
      saveIdentity(this.store, this.binding, { device: list.body.connector, signing: this.self.signing, encryption: unhex(staged.seed) });
      this.store.remove(this.binding, "staged_key", planId);
      if (this.store.get<{ plan_id: string }>(this.binding, "membership_active", p.previous)?.plan_id === planId) this.store.remove(this.binding, "membership_active", p.previous);
      this.store.put(this.binding, "membership_plan", planId, { ...p, state: "committed", candidate_hash: digest, result: list });
      // Record this offer's winner before stale-head retirement sees the new list.
      this.pairing.retireOffers();
      return list;
    }));
  }
  cancelInvitation(sender: string, request: { pair_id: string; clientActionId: string }) {
    return this.store.transaction(() => {
      const receipt = this.pairing.cancelOffer(sender, request);
      // A prepared rotation cannot be left holding the membership lock after
      // its joining endpoint was permanently cancelled.
      for (const { id, value } of this.store.entries<Plan>(this.binding, "membership_plan")) {
        if (value.pair_id === request.pair_id && value.state === "staging") this.cancel(value.requester, id);
      }
      return receipt;
    });
  }
  cancelPrepared(sender: string, request: { plan_id: string; clientActionId: string }): Plan {
    return this.store.transaction(() => {
      // A prepare response can be lost before the caller learns its random
      // plan ID. Resolve only an existing receipt; cancellation never prepares
      // work or grants membership authority to the departing endpoint.
      const receipt = this.store.get<{ plan_id: string }>(this.binding, "prepare", request.clientActionId);
      const id = request.plan_id === request.clientActionId && receipt ? receipt.plan_id : request.plan_id;
      const p = this.plan(id);
      if (p.clientActionId !== request.clientActionId) throw Error("revision_conflict");
      this.cancel(sender, id);
      return this.plan(id);
    });
  }
  cancel(sender: string, planId: string): void {
    this.pairing.auto.sweep();
    this.pairing.code.sweep();
    this.store.transaction(() => {
      const p = this.plan(planId);
      if (!this.store.list(this.binding).body.devices.some(d => d.id === sender && d.admin)) throw Error("forbidden");
      if (p.offerOnly) {
        this.cancelInvitation(sender, { pair_id: p.pair_id!, clientActionId: p.clientActionId });
        return;
      }
      if (sender !== p.requester || p.state === "committed")
        throw Error("revision_conflict");
      if (p.pair_id && this.pairing.auto.isR7(p.pair_id)) this.pairing.auto.requireSignedCancellation();
      if (p.pair_id && this.pairing.code.has(p.pair_id)) {
        const r = this.store.get<any>(this.binding, "code_pair", p.pair_id)!.request;
        this.pairing.code.cancel(sender, { pair_id: p.pair_id, clientActionId: r.clientActionId, reason: "user_cancelled" });
        return;
      }
      if (p.pair_id) this.pairing.cancel(p.pair_id);
      this.store.remove(this.binding, "staged_key", planId);
      if (this.store.get<{ plan_id: string }>(this.binding, "membership_active", p.previous)?.plan_id === planId) this.store.remove(this.binding, "membership_active", p.previous);
      this.receipts.cancel(planId);
      this.store.put(this.binding, "membership_plan", planId, { ...p, state: "cancelled" });
    });
  }
}
