// SPDX-License-Identifier: MIT
import { expect, test } from "bun:test";
import { Database } from "bun:sqlite";
import { join } from "node:path";
import { fixture } from "./fixtures";

// Inject at the outer SQLite transaction's commit boundary, after all real
// writes ran. Throwing inside that transaction forces a real SQLite rollback.
for (const code of ["SQLITE_IOERR", "SQLITE_FULL"] as const) {
  test(`F_write_${code}: failed receive/action commit emits no ACK or effect and retries without a hole`, async () => {
    const f = await fixture();
    try {
      const transaction = f.store.transaction.bind(f.store);
      const inject = () => {
        f.store.transaction = fn => transaction(() => {
          const value = fn();
          throw Object.assign(Error("injected_storage_commit"), { code, value: value === undefined ? null : "discarded" });
        });
      };
      const before = f.store.outgoing(f.binding, f.self.device.id), envelope = f.envelope("protocol", { maxVersion: 3, accept: [] });
      inject();
      await expect(f.transport.receive(envelope)).rejects.toMatchObject({ code });
      f.store.transaction = transaction;
      expect(f.store.entries(f.binding, "inbox")).toHaveLength(0);
      expect(f.store.entries(f.binding, "ack_pending")).toHaveLength(0);
      expect(f.store.through(f.binding, 1, f.phone.device.id)).toBe(0);
      expect(f.frames).toHaveLength(0);
      const identity = { binding: f.binding, root: f.channel, namespace: "answerId" as const, id: crypto.randomUUID() };
      let effects = 0;
      inject();
      expect(() => f.ledger.accept(identity, { tool: "count" }, () => ({ queued: true }))).toThrow("injected_storage_commit");
      f.store.transaction = transaction;
      expect(f.ledger.state(identity)).toBeNull();
      expect(f.store.outgoing(f.binding, f.self.device.id)).toEqual(before);
      await f.reopen();
      await f.transport.receive(envelope); await f.transport.receive(envelope);
      expect(f.store.entries(f.binding, "inbox")).toHaveLength(1);
      f.ledger.accept(identity, { tool: "count" }, () => ({ queued: true }));
      await f.ledger.dispatch(identity, async () => { effects++; return { completed: true }; });
      await f.reopen();
      await expect(f.ledger.dispatch(identity, async () => { effects++; })).rejects.toThrow("outcome_unknown");
      expect(effects).toBe(1);
      expect(f.store.outgoing(f.binding, f.self.device.id).map(e => e.header.seq)).toEqual([1, 2]);
      expect(f.core.db.query("PRAGMA integrity_check").get()).toEqual({ integrity_check: "ok" });
      f.privacy();
    } finally { await f.close(); }
  });
}

test("F_checkpoint_busy: refused checkpoint keeps durable WAL and replay protection after reopen", async () => {
  const f = await fixture(), reader = new Database(join(f.dir, "delivery.sqlite"));
  try {
    reader.exec("BEGIN"); reader.query("SELECT COUNT(*) FROM e2e_ids").get();
    const envelope = f.envelope("protocol", { maxVersion: 3, accept: [] });
    await f.transport.receive(envelope);
    f.core.db.exec("PRAGMA busy_timeout=20");
    const checkpoint = f.core.db.query<{ busy: number }, []>("PRAGMA wal_checkpoint(TRUNCATE)").get()!;
    expect(checkpoint.busy).toBe(1);
    reader.exec("ROLLBACK"); await f.reopen();
    expect(f.store.receive(envelope, f.self).duplicate).toBe(true);
    expect(f.store.entries(f.binding, "inbox")).toHaveLength(1);
    expect(f.core.db.query("PRAGMA integrity_check").get()).toEqual({ integrity_check: "ok" });
    f.privacy();
  } finally { if (reader.inTransaction) reader.exec("ROLLBACK"); reader.close(); await f.close(); }
});
