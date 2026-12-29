// SPDX-License-Identifier: MIT
import { test, expect } from "bun:test";
import { Database } from "bun:sqlite";
import { E2EStore, sequenceDecision } from "../../src/e2e/store";
import { random, C, hex, sha, unhex } from "../../src/e2e/crypto";
import { checkMode, openEnvelope } from "../../src/e2e/wire";
import { PromptApprovals, RecoveryManager, checkRecovery, restoreAllowed, scopedSender, checkBlob, WorkBudget } from "../../src/e2e/contracts";
import { WorkflowReceipts, PreviewCache, pairCleanup } from "../../src/e2e/workflows";
const f = await Bun.file(new URL("../fixtures/protocol/e2e-v1.json", import.meta.url)).json();
function contract(v: any, store: E2EStore): any {
  const x = v.input, binding = f.list.body.binding;
  switch (v.kind) {
    case "approval": {
      const p = new PromptApprovals(store, x.review.binding);
      p.publish(x.review, x.version);
      for (const e of x.edits)
        p.publish(e.review, e.version);
      const result = p.accept(x.answer);
      if (x.again)
        p.accept({ ...x.answer, answerId: "other" });
      return result;
    }
    case "recovery": return checkRecovery(x.hint, f.list, new Set(x.seen));
    case "recovery_exchange": {
      let manager = new RecoveryManager(store, f.list);
      return x.frames.map((frame: any) => {
        const result = manager.accept(frame);
        if (x.reload)
          manager = new RecoveryManager(store, f.list);
        return result;
      });
    }
    case "restore": return restoreAllowed(x.checkpoint, x.restored);
    case "scope": return scopedSender(x.sender, x.scope, x.mapping);
    case "continuation":
      if (x.strategy !== "seed")
        throw Error("unsupported_operation");
      return "seed_only";
    case "preview": {
      const p = new PreviewCache(store, binding), seq = x.seq ?? 2;
      p.preview(seq, x.payload);
      if (x.foreground)
        p.foreground(seq, x.payload);
      return { through: p.through, appAck: p.appAck, cached: p.cached(seq) };
    }
    case "budget": {
      let tick = 0;
      const budget = new WorkBudget(store, binding, { id: "vectors", now: () => tick });
      return x.calls.map((c: any) => { tick = Math.max(tick, c.now); return c.fail ? (budget.failed(), true) : budget.take(c.hint, c.fetch, c.checks, c.decrypt); });
    }
    case "cleanup": return pairCleanup(x.state, x.secret);
    case "blob": return checkBlob(x.proof, x.session, x.request, x.pk, new Set(x.used), x.now);
    case "membership_prepare": {
      const p = new WorkflowReceipts(store, binding);
      return x.calls.map((c: any) => {
        if (c.cancel) {
          p.cancel(c.plan_id);
          return "cancelled";
        }
        return p.prepare(c.request, c.plan_id);
      });
    }
    case "membership": {
      const p = new WorkflowReceipts(store, binding);
      p.pinPlan(x.plan);
      if (x.cancel)
        p.cancelPlan(x.plan.plan_id);
      return x.commits.map((c: any) => p.commit(c.plan_id, c.hash));
    }
    case "media_identity": {
      const p = new WorkflowReceipts(store, binding);
      return x.intents.map((i: any) => p.mediaIntent(i));
    }
    default: throw Error("unknown_vector_kind");
  }
}
for (const v of f.review)
  test(`protocol contract: ${v.name}`, () => {
    const db = new Database(":memory:"), store = new E2EStore(db, random(32));
    try {
      store.install(f.list, f.list.body.owner_key);
      if (v.error)
        expect(() => contract(v, store)).toThrow(v.error);
      else
        expect(contract(v, store)).toEqual(v.expected);
    }
    finally {
      store.destroy();
      db.close();
    }
  });
test("every replay vector, persistent lifetime IDs and mode pin", () => {
  const db = new Database(":memory:"), key = random(32);
  let store = new E2EStore(db, key), through = 0;
  try {
    for (const s of f.replay.steps) {
      const check = () => sequenceDecision(f.replay.epoch, through, store.get<any>("gw-replay", "id", s.id), s.epoch, s.seq, s.id, s.hash);
      if (s.error)
        expect(check).toThrow(s.error);
      else {
        expect(check()).toBe(s.result);
        store.put("gw-replay", "id", s.id, { epoch: s.epoch, seq: s.seq, hash: s.hash });
        through = s.seq;
      }
      store = new E2EStore(db, key);
    }
    expect(() => checkMode(f.downgrade.pinned, f.downgrade.offered)).toThrow(f.downgrade.error);
  }
  finally {
    store.destroy();
    db.close();
  }
});
test("recovery exchange survives reload and never fills missing old stream prefix", () => {
  const db = new Database(":memory:"), key = random(32);
  let store = new E2EStore(db, key);
  try {
    store.install(f.list, f.list.body.owner_key);
    let manager = new RecoveryManager(store, f.list);
    expect(manager.hint(f.recoveryFlow.hint)).toBe("owner_rotation_requested");
    expect(manager.hint(f.recoveryFlow.hint)).toBe("duplicate");
    for (const frame of f.recoveryFlow.frames) {
      expect(manager.accept(frame)).toBe(frame.body.kind === "commit" ? "committed" : "staged");
      store = new E2EStore(db, key);
      manager = new RecoveryManager(store, f.list);
      expect(manager.accept(frame)).toBe("duplicate");
    }
    expect(store.list(f.list.body.binding)).toEqual(f.revocation);
    let through = 0;
    for (const step of f.recoveryFlow.repair) {
      for (const recipient of f.newEpoch.seeds)
        expect(openEnvelope(step.envelope, recipient.id, unhex(recipient.seed), f.revocation)).toEqual(step.payload);
      const h = step.envelope.header;
      expect(sequenceDecision(2, through, null, h.epoch, h.seq, h.id, hex(sha(C(step.envelope))))).toBe("new");
      through = h.seq;
    }
    expect(through).toBe(3);
  }
  finally {
    store.destroy();
    db.close();
  }
});
