// SPDX-License-Identifier: MIT
import { expect, test } from "bun:test";
import { Database } from "bun:sqlite";
import { C, aesSeal, cat, random } from "../../src/e2e/crypto";
import { E2EStore, purgeE2EBinding } from "../../src/e2e/store";
import { HostedE2ERuntime } from "../../src/e2e/hosted-runtime";
import { createIdentity } from "../../src/e2e/pairing";
import { bootstrapEnvelope } from "../../src/e2e/wire";

test("hosted inbox first receipt owns the ordinal; duplicates at capacity and reopen preserve it", () => {
  const db = new Database(":memory:"), key = random(32);
  let store = new E2EStore(db, key);
  const binding = "gw-fifo", kind = "hosted_pair_inbox";
  const ordinal = (id: string) => db.query<{ ordinal: number }, [string]>("SELECT ordinal FROM e2e_hosted_pair_inbox WHERE id=?").get(id)!.ordinal;
  try {
    store.put(binding, kind, "ff", { frame: "proof" });
    const first = ordinal("ff");
    store.put(binding, kind, "11", { frame: "ready" });
    store.put(binding, kind, "ff", { frame: "proof" });
    expect(ordinal("ff")).toBe(first);
    expect(store.entries(binding, kind).map(r => r.id)).toEqual(["ff", "11"]);
    expect(() => store.put(binding, kind, "ff", { frame: "changed" })).toThrow("idempotency_conflict");
    expect(store.get(binding, kind, "ff")).toEqual({ frame: "proof" });
    store.put(binding, "unrelated", "ff", true); store.put(binding, "unrelated", "11", true);
    expect(store.entries(binding, "unrelated").map(r => r.id)).toEqual(["11", "ff"]);
    for (let i = 0; i < 126; i++) store.put(binding, kind, `other-${i}`, { frame: i });
    store.put(binding, kind, "ff", { frame: "proof" });
    expect(() => store.put(binding, kind, "overflow", true)).toThrow("limit_exceeded");
    expect(store.get(binding, kind, "overflow")).toBeNull();
    store.destroy(); store = new E2EStore(db, key);
    expect(ordinal("ff")).toBe(first);
    const last = Math.max(...db.query<{ ordinal: number }, []>("SELECT ordinal FROM e2e_hosted_pair_inbox").all().map(r => r.ordinal));
    for (const row of store.entries(binding, kind)) store.remove(binding, kind, row.id);
    store.put(binding, kind, "next", true);
    expect(ordinal("next")).toBeGreaterThan(last);
    purgeE2EBinding(db, binding);
    expect(db.query("SELECT 1 FROM e2e_hosted_pair_inbox").get()).toBeNull();
  } finally { store.destroy(); db.close(); key.fill(0); }
});

test("hosted inbox upgrade backfills the old ID order transactionally without changing ciphertext", () => {
  const db = new Database(":memory:"), key = random(32), kind = "hosted_pair_inbox";
  db.exec(`CREATE TABLE e2e_migrations(version INTEGER PRIMARY KEY);
    INSERT INTO e2e_migrations VALUES(1),(2),(3);
    CREATE TABLE e2e_state(binding TEXT NOT NULL,kind TEXT NOT NULL,id TEXT NOT NULL,revision INTEGER NOT NULL,sealed BLOB NOT NULL,PRIMARY KEY(binding,kind,id));
    PRAGMA user_version=34;`);
  const legacy = (binding: string, id: string) => {
    const nonce = random(12), aad = C({ binding, kind, id, revision: 1 });
    db.query("INSERT INTO e2e_state VALUES(?,?,?,?,?)").run(binding, kind, id, 1, cat(nonce, aesSeal(key, nonce, aad, C({ legacy: id }))));
  };
  legacy("gw-one", "ff"); legacy("gw-two", "bb"); legacy("gw-one", "11");
  const before = db.query("SELECT * FROM e2e_state ORDER BY binding,id").all();
  let store = new E2EStore(db, key);
  try {
    expect(db.query("SELECT version FROM e2e_migrations WHERE version=4").get()).toEqual({ version: 4 });
    expect(db.query("PRAGMA user_version").get()).toEqual({ user_version: 34 });
    expect(db.query("SELECT * FROM e2e_state ORDER BY binding,id").all()).toEqual(before);
    expect(store.entries("gw-one", kind).map(r => r.id)).toEqual(["11", "ff"]);
    store.put("gw-one", kind, "00", { fresh: true });
    expect(store.entries("gw-one", kind).map(r => r.id)).toEqual(["11", "ff", "00"]);
    expect(store.entries("gw-two", kind).map(r => r.id)).toEqual(["bb"]);
    const ordinals = db.query("SELECT * FROM e2e_hosted_pair_inbox ORDER BY ordinal").all();
    store.destroy(); store = new E2EStore(db, key);
    expect(db.query("SELECT * FROM e2e_hosted_pair_inbox ORDER BY ordinal").all()).toEqual(ordinals);
  } finally { store.destroy(); db.close(); key.fill(0); }
});

test("hosted inbox receipt and ordinal roll back together", () => {
  const db = new Database(":memory:"), store = new E2EStore(db, random(32));
  try {
    expect(() => store.transaction(() => {
      store.put("gw-rollback", "hosted_pair_inbox", "first", true);
      throw Error("simulated_crash");
    })).toThrow("simulated_crash");
    expect(store.entries("gw-rollback", "hosted_pair_inbox")).toHaveLength(0);
    expect(db.query("SELECT 1 FROM e2e_hosted_pair_inbox").get()).toBeNull();
    store.put("gw-rollback", "hosted_pair_inbox", "second", true);
    expect(store.entries("gw-rollback", "hosted_pair_inbox").map(r => r.id)).toEqual(["second"]);
  } finally { store.destroy(); db.close(); }
});

test("hosted inbox admission diagnoses capacity, conflicts and storage errors without changing the queued frame", () => {
  const db = new Database(":memory:"), store = new E2EStore(db, random(32)), binding = "gw-admission", logs: string[] = [];
  const runtime = Object.assign(Object.create(HostedE2ERuntime.prototype), {
    binding, store, core: { log: (code: string) => logs.push(code) }, schedule() {},
  });
  const frame = { type: "pair", pair_id: "11".repeat(16), envelope: bootstrapEnvelope(binding, { fixture: true }, createIdentity(), createIdentity().device) };
  try {
    runtime.queuePair(frame);
    expect(logs).toContain("trusted_add_bootstrap_queued");
    expect(() => runtime.queuePair({ ...frame, pair_id: "22".repeat(16) })).toThrow("idempotency_conflict");
    expect(logs).toContain("trusted_add_bootstrap_inbox_conflict");
    expect(store.get(binding, "hosted_pair_inbox", frame.envelope.header.id)).toEqual(frame);
    for (let i = 0; i < 127; i++) store.put(binding, "hosted_pair_inbox", `extra-${i}`, true);
    runtime.queuePair(frame);
    expect(() => runtime.queuePair({ ...frame, envelope: { ...frame.envelope, header: { ...frame.envelope.header, id: "33".repeat(16) } } })).toThrow("limit_exceeded");
    expect(logs).toContain("trusted_add_bootstrap_quota_exceeded");
    expect(logs).toContain("boot_error_limit_exceeded");
    store.remove(binding, "hosted_pair_inbox", frame.envelope.header.id);
    const full = new E2EStore(db, random(32), 1);
    runtime.store = full;
    try {
      expect(() => runtime.queuePair(frame)).toThrow("storage_overflow");
      expect(logs).toContain("trusted_add_bootstrap_inbox_failed");
      expect(store.get(binding, "hosted_pair_inbox", frame.envelope.header.id)).toBeNull();
    } finally { full.destroy(); }
  } finally { store.destroy(); db.close(); }
});
