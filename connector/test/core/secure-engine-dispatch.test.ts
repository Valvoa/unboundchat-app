// SPDX-License-Identifier: MIT
import { expect, test } from "bun:test";
import { engineLedger, secureEngineTransport } from "../../src/core/secure-engine-dispatch";
import { join } from "node:path";
import { DeliveryStore } from "../../src/core/store";
import { fixture } from "../hardening/fixtures";

test("engine dispatch uses the same witnessed ledger as the encrypted transport", async () => {
  const f = await fixture();
  try {
    expect(secureEngineTransport(f.transport)).toBe(true);
    expect(engineLedger(f.transport, f.binding, f.core)).toBe(f.ledger);
  } finally { await f.close(); }
});

test("missing engine witness is blocked with a content-free diagnostic", async () => {
  const f = await fixture();
  try {
    const ledger = f.transport.services.ledger;
    delete f.transport.services.ledger;
    expect(() => engineLedger(f.transport, f.binding, f.core)).toThrow("witness_required");
    expect(f.core.logs(100).join()).toContain("openclaw_secure_dispatch_blocked");
    expect(f.core.logs(100).join()).toContain("openclaw_error_type_gateway");
    f.transport.services.ledger = ledger!;
  } finally { await f.close(); }
});

test("an engine cannot borrow another binding's witness ledger", async () => {
  const f = await fixture();
  try {
    expect(() => engineLedger(f.transport, "gw-other", f.core)).toThrow("witness_required");
    expect(f.core.logs(100).join()).toContain("openclaw_secure_dispatch_blocked");
  } finally { await f.close(); }
});


test("engine acceptance cannot split its ledger from the core SQLite transaction", async () => {
  const f = await fixture(), other = new DeliveryStore(join(f.dir, "different-core"));
  try {
    expect(() => engineLedger(f.transport, f.binding, other)).toThrow("secure_store_mismatch");
    expect(other.logs(100).join()).toContain("openclaw_secure_dispatch_blocked");
    expect(other.logs(100).join()).toContain("openclaw_error_type_gateway");
  } finally { other.close(); await f.close(); }
});
