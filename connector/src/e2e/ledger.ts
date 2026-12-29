// SPDX-License-Identifier: MIT
import { C, canonical, cat, hex, sha, unhex, verify } from "./crypto";
import { bytes, domain, exact, integer } from "./wire";
import { E2EStore } from "./store";
export interface ActionIdentity {
  binding: string;
  root: string;
  namespace: "clientMessageId" | "clientActionId" | "answerId" | "mediaActionId" | "stockRequestId";
  id: string;
}
export type ActionState = "accepted" | "dispatching" | "acknowledged" | "outcome_unknown";
export interface LedgerRecord {
  seq: number;
  identity: ActionIdentity;
  fingerprint: string;
  state: ActionState;
}
export interface Checkpoint {
  body: {
    v: 1;
    binding: string;
    ledgerThrough: number;
    ledgerHash: string;
    list_hash: string;
    epoch: number;
  };
  signature: string;
}
/** This lives off-host. Its signing key MUST NOT be on the connector. */
export interface LedgerWitness {
  mirror(record: LedgerRecord, previousHash: string, hash: string): Promise<Checkpoint>;
  latest(binding: string): Promise<Checkpoint>;
}
interface Head {
  through: number;
  hash: string;
  mirrored: number;
}
interface Action {
  identity: ActionIdentity;
  fingerprint: string;
  state: ActionState;
  result: unknown;
}
export class ActionLedger {
  private verified: { generation: string; through: number; hash: string } | undefined;
  private mirroring: Promise<void> | undefined;
  constructor(readonly store: E2EStore, readonly binding: string, readonly witness: LedgerWitness, readonly witnessPublicKey: string) { bytes(witnessPublicKey, 32); }
  private key(identity: ActionIdentity): string {
    exact(identity, ["binding", "root", "namespace", "id"]);
    if (identity.binding !== this.binding || !identity.root || !identity.id || !["clientMessageId", "clientActionId", "answerId", "mediaActionId", "stockRequestId"].includes(identity.namespace))
      throw Error("invalid_shape");
    return hex(sha(C(identity)));
  }
  private head(): Head { return this.store.get<Head>(this.binding, "ledger_head") ?? { through: 0, hash: "00".repeat(32), mirrored: 0 }; }
  private append(identity: ActionIdentity, fingerprint: string, state: ActionState): void {
    const head = this.head(), record: LedgerRecord = { seq: head.through + 1, identity, fingerprint, state }, hash = hex(sha(cat(unhex(head.hash), C(record))));
    this.store.put(this.binding, "ledger_record", String(record.seq), { record, previous: head.hash, hash });
    this.store.put(this.binding, "ledger_head", "current", { ...head, through: record.seq, hash });
  }
  /** Caller encloses this with its content/queue/receipt write in the same transaction. */
  accept(identity: ActionIdentity, operation: unknown, accept: () => unknown): unknown {
    return this.store.transaction(() => {
      if (this.store.get(this.binding, "restore_blocked"))
        throw Error("recovery_blocked");
      const key = this.key(identity), fingerprint = hex(sha(C(operation))), old = this.store.get<Action>(this.binding, "ledger_action", key);
      if (old) {
        if (old.fingerprint !== fingerprint)
          throw Error("idempotency_conflict");
        return old.result;
      }
      const result = accept();
      this.store.put(this.binding, "ledger_action", key, { identity, fingerprint, state: "accepted", result });
      this.append(identity, fingerprint, "accepted");
      return result;
    });
  }
  transition(identity: ActionIdentity, state: Exclude<ActionState, "accepted">): void {
    this.store.transaction(() => {
      const key = this.key(identity), old = this.store.get<Action>(this.binding, "ledger_action", key);
      if (!old)
        throw Error("action_not_found");
      if (old.state === state)
        return;
      if (!(old.state === "accepted" && state === "dispatching") && !(old.state === "dispatching" && ["acknowledged", "outcome_unknown"].includes(state)))
        throw Error("outcome_unknown");
      this.store.put(this.binding, "ledger_action", key, { ...old, state });
      this.append(identity, old.fingerprint, state);
    });
  }
  private verifyCheckpoint(checkpoint: Checkpoint, historical = false): void {
    exact(checkpoint, ["body", "signature"]);
    exact(checkpoint.body, ["v", "binding", "ledgerThrough", "ledgerHash", "list_hash", "epoch"]);
    const b = checkpoint.body;
    bytes(checkpoint.signature, 64);
    bytes(b.ledgerHash, 32);
    bytes(b.list_hash, 32);
    integer(b.ledgerThrough);
    integer(b.epoch, 1);
    const current = this.store.list(this.binding);
    const list = historical && b.epoch < current.body.epoch ? this.store.get<import("./wire").DeviceList>(this.binding, "list_epoch", String(b.epoch)) : current;
    if (!list) throw Error("recovery_blocked");
    if (b.v !== 1 || b.binding !== this.binding || b.epoch !== list.body.epoch || b.list_hash !== hex(sha(C(list))) || !verify(unhex(this.witnessPublicKey), cat(domain("ledger-checkpoint"), C(b)), unhex(checkpoint.signature)))
      throw Error("recovery_blocked");
  }
  /** A fresh signed witness head detects a whole-host rollback before release/send. */
  async verifyLive(): Promise<void> {
    const checkpoint = await this.witness.latest(this.binding);
    try {
      this.verifyCheckpoint(checkpoint, true);
      const head = this.head();
      if (checkpoint.body.ledgerThrough > head.through) throw Error("recovery_blocked");
      const prefix = checkpoint.body.ledgerThrough === 0 ? "00".repeat(32) : this.store.get<{ hash: string }>(this.binding, "ledger_record", String(checkpoint.body.ledgerThrough))?.hash;
      if (checkpoint.body.ledgerHash !== prefix) throw Error("recovery_blocked");
      const generation = this.store.ledgerGeneration();
      const verified = this.verified?.generation === generation ? this.verified : undefined;
      if (verified && (head.through < verified.through || (head.through === verified.through && head.hash !== verified.hash))) throw Error("recovery_blocked");
      let hash = verified?.hash ?? "00".repeat(32);
      for (let seq = (verified?.through ?? 0) + 1; seq <= head.through; seq++) {
        const row = this.store.get<{ record: LedgerRecord; previous: string; hash: string }>(this.binding, "ledger_record", String(seq));
        if (!row || row.previous !== hash || row.record.seq !== seq) throw Error("recovery_blocked");
        hash = hex(sha(cat(unhex(hash), C(row.record))));
        if (hash !== row.hash) throw Error("recovery_blocked");
      }
      if (head.hash !== hash) throw Error("recovery_blocked");
      this.verified = { generation, through: head.through, hash };
    } catch (error) { this.store.put(this.binding, "restore_blocked", "current", true); throw error; }
  }
  mirror(): Promise<void> {
    if (this.mirroring) return this.mirroring;
    const task = this.mirrorPending().finally(() => { if (this.mirroring === task) this.mirroring = undefined; });
    this.mirroring = task;
    return task;
  }
  private async mirrorPending(): Promise<void> {
    for (;;) {
      const head = this.head();
      if (head.mirrored === head.through)
        return;
      const row = this.store.get<{
        record: LedgerRecord;
        previous: string;
        hash: string;
      }>(this.binding, "ledger_record", String(head.mirrored + 1));
      if (!row)
        throw Error("recovery_blocked");
      const checkpoint = await this.witness.mirror(row.record, row.previous, row.hash);
      this.verifyCheckpoint(checkpoint);
      if (checkpoint.body.ledgerThrough !== row.record.seq || checkpoint.body.ledgerHash !== row.hash)
        throw Error("recovery_blocked");
      this.store.transaction(() => {
        const current = this.head();
        if (current.mirrored !== head.mirrored)
          throw Error("revision_conflict");
        this.store.put(this.binding, "ledger_head", "current", { ...current, mirrored: row.record.seq });
        this.store.put(this.binding, "ledger_checkpoint", "current", checkpoint);
      });
    }
  }
  async dispatch(identity: ActionIdentity, send: () => Promise<unknown>): Promise<unknown> {
    if (this.store.get(this.binding, "restore_blocked"))
      throw Error("recovery_blocked");
    await this.mirror();
    this.store.transaction(() => {
      const action = this.store.get<Action>(this.binding, "ledger_action", this.key(identity));
      if (action?.state !== "accepted")
        throw Error("outcome_unknown");
      this.transition(identity, "dispatching");
    });
    await this.mirror();
    try {
      const result = await send();
      this.transition(identity, "acknowledged");
      await this.mirror();
      return result;
    }
    catch (error) {
      const action = this.store.get<Action>(this.binding, "ledger_action", this.key(identity));
      if (action?.state === "dispatching") {
        this.transition(identity, "outcome_unknown");
        await this.mirror();
      }
      throw error;
    }
  }
  state(identity: ActionIdentity): ActionState | null {
    return this.store.get<Action>(this.binding, "ledger_action", this.key(identity))?.state ?? null;
  }
  /** Socket write is not an ACK. The core calls acknowledged only on stock's receipt. */
  async beginDispatch(identity: ActionIdentity): Promise<boolean> {
    if (this.store.get(this.binding, "restore_blocked")) throw Error("recovery_blocked");
    await this.mirror();
    await this.verifyLive();
    const state = this.state(identity);
    if (state !== "accepted") {
      if (state === "dispatching") this.transition(identity, "outcome_unknown");
      await this.mirror();
      return false;
    }
    this.transition(identity, "dispatching");
    await this.mirror();
    return true;
  }
  /** Explicit restore entrypoint. No ordinary reconnect calls this or clears the fence. */
  async verifyRestore(): Promise<void> {
    this.store.put(this.binding, "restore_blocked", "current", true);
    const checkpoint = await this.witness.latest(this.binding);
    this.verifyCheckpoint(checkpoint);
    let hash = "00".repeat(32);
    const head = this.head();
    for (let seq = 1; seq <= head.through; seq++) {
      const row = this.store.get<{
        record: LedgerRecord;
        hash: string;
        previous: string;
      }>(this.binding, "ledger_record", String(seq));
      if (!row || row.record.seq !== seq || row.previous !== hash)
        throw Error("recovery_blocked");
      hash = hex(sha(cat(unhex(hash), C(row.record))));
      if (hash !== row.hash)
        throw Error("recovery_blocked");
    }
    if (checkpoint.body.ledgerThrough !== head.through || checkpoint.body.ledgerHash !== hash || head.hash !== hash)
      throw Error("recovery_blocked");
    // Verified completeness permits owner rotation. It does not resume dispatch on the restored keys.
    this.store.put(this.binding, "restore_verified", "current", { checkpoint, rotationRequired: true });
  }
}
