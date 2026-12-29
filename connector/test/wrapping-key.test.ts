// SPDX-License-Identifier: MIT
import { expect, test } from "bun:test";
import { Database } from "bun:sqlite";
import { E2EStore } from "../src/e2e/store";

test("wrapping key is independently owned when the caller passes a Buffer", () => {
  const db = new Database(":memory:"), original = Buffer.alloc(32, 9);
  const store = new E2EStore(db, original);
  try {
    original.fill(0);
    store.put("gw-key", "test", "current", { count: 1 });
    const reopened = new E2EStore(db, new Uint8Array(32).fill(9));
    try { expect(reopened.get("gw-key", "test")).toEqual({ count: 1 }); }
    finally { reopened.destroy(); }
  } finally { store.destroy(); db.close(); }
});

test("legacy zero-key records recover atomically to the private disk key and log counts only", () => {
  const db = new Database(":memory:"), legacy = new E2EStore(db, new Uint8Array(32));
  const current = new E2EStore(db, new Uint8Array(32).fill(9)), logs: string[] = [];
  try {
    legacy.put("gw-key", "one", "current", { secret: "private-recovery-canary" });
    current.put("gw-key", "two", "current", { count: 2 });
    current.recoverLegacyBufferKey((code, count) => logs.push(`${code}:${count ?? 0}`));
    expect(current.get("gw-key", "one")).toEqual({ secret: "private-recovery-canary" });
    expect(current.get("gw-key", "two")).toEqual({ count: 2 });
    expect(() => legacy.get("gw-key", "one")).toThrow();
    expect(logs).toContain("wrapping_key_legacy_recovered:1");
    expect(logs.join()).not.toContain("private-recovery-canary");
  } finally { legacy.destroy(); current.destroy(); db.close(); }
});
test("unknown-key or corrupted rows roll recovery back and log fixed failure codes", () => {
  const db = new Database(":memory:"), legacy = new E2EStore(db, new Uint8Array(32));
  const unknown = new E2EStore(db, new Uint8Array(32).fill(8));
  const current = new E2EStore(db, new Uint8Array(32).fill(9)), logs: string[] = [];
  try {
    legacy.put("gw-key", "one", "current", { count: 1 });
    unknown.put("gw-key", "two", "current", { count: 2 });
    expect(() => current.recoverLegacyBufferKey(code => logs.push(code))).toThrow("wrapping_key_recovery_failed");
    expect(legacy.get("gw-key", "one")).toEqual({ count: 1 });
    expect(unknown.get("gw-key", "two")).toEqual({ count: 2 });
    expect(logs).toContain("wrapping_key_recovery_failed");
    expect(logs).toContain("wrapping_key_error_type_crypto");
  } finally { legacy.destroy(); unknown.destroy(); current.destroy(); db.close(); }
});
