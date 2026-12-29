// SPDX-License-Identifier: MIT
import { expect, test } from "bun:test";
import { Database } from "bun:sqlite";
import { mkdirSync, mkdtempSync, rmSync } from "node:fs";
import { resolve, join } from "node:path";
import { E2EStore } from "../../src/e2e/store";
import { createIdentity } from "../../src/e2e/pairing";
import { random, hex, sign, cat, C } from "../../src/e2e/crypto";
import { domain } from "../../src/e2e/wire";
import { LocalMailbox, transportProof } from "../../src/e2e/mailbox";

for (const elapsed of [-86400000, -300000, -1, 0, 59999, 60000]) {
  test(`mailbox auth enforces issued <= now < expires after clock shift ${elapsed}`, () => {
    const db = new Database(":memory:"), identity = createIdentity(), binding = "gw-auth-clock";
    let now = 1700000000000;
    const mailbox = new LocalMailbox(db, "https://127.0.0.1", () => now);
    try {
      mailbox.provision({ binding, connector: identity.device, expires: now + 600000 });
      const challenge = mailbox.challenge(binding, identity.device.id);
      // Sign while the clock is valid, then move only the mailbox's wall clock.
      const proof = transportProof(challenge, identity, mailbox.origin, binding, now);
      now += elapsed;
      if (elapsed < 0 || elapsed >= 60000)
        expect(() => mailbox.authenticate(proof, challenge)).toThrow("unauthenticated");
      else {
        const session = mailbox.authenticate(proof, challenge);
        expect(session.endpoint).toBe(identity.device.id);
        expect(() => mailbox.authenticate(proof, challenge)).toThrow("unauthenticated");
        mailbox.disconnect(session);
      }
    } finally { db.close(); }
  });
}

test("challenge lifetime stays strict while the client permits bounded clock skew", async () => {
  const db = new Database(":memory:"), identity = createIdentity(), binding = "gw-cross-stack-clock";
  let now = 1700000000000;
  const mailbox = new LocalMailbox(db, "https://127.0.0.1", () => now++);
  try {
    mailbox.provision({ binding, connector: identity.device, expires: now + 600000 });
    const challenge = mailbox.challenge(binding, identity.device.id);
    expect(challenge.expires - challenge.issued).toBe(60000);
    expect(transportProof(challenge, identity, mailbox.origin, binding, challenge.expires - 1).type).toBe("auth");
    expect(() => transportProof(challenge, identity, mailbox.origin, binding, challenge.expires)).toThrow("challenge_expired");
    expect(transportProof(challenge, identity, mailbox.origin, binding, challenge.issued - 1).type).toBe("auth");
    expect(() => transportProof(challenge, identity, mailbox.origin, binding, challenge.issued - 60001)).toThrow("challenge_clock_skew");
    expect(() => transportProof({ ...challenge, expires: challenge.expires + 1 }, identity, mailbox.origin, binding, challenge.issued)).toThrow("challenge_lifetime_invalid");
    const connected = await mailbox.connect(binding, identity);
    await connected.close();
  } finally { db.close(); }
});

test("SQLITE_FULL rolls back allocation and preserves exact retries after reopen", () => {
  const parent = resolve(import.meta.dir, "../../build/cross-stack");
  mkdirSync(parent, { recursive: true });
  const root = mkdtempSync(join(parent, "disk-")), key = random(32);
  let db = new Database(join(root, "endpoint.sqlite"));
  let store = new E2EStore(db, key);
  try {
    const connector = createIdentity(), phone = createIdentity(true), owner = createIdentity();
    const body = { v: 1 as const, binding: "gw-cross-stack-disk", epoch: 1, previous: "00".repeat(32), owner_key: owner.device.sign_key, connector: connector.device, devices: [phone.device] };
    store.install({ body, signer: "owner", signature: hex(sign(owner.signing, cat(domain("device-list"), C({ body, signer: "owner" })))) }, owner.device.sign_key);
    const first = store.enqueue(body.binding, connector, { kind: "app_v3", operation: "first" });
    const pages = (db.query("PRAGMA page_count").get() as { page_count: number }).page_count;
    db.exec(`PRAGMA max_page_count=${pages}`);
    expect(() => store.enqueue(body.binding, connector, { kind: "app_v3", padding: "x".repeat(180000) })).toThrow(/full/i);
    expect(store.through(body.binding, 1, connector.device.id)).toBe(1);
    expect(store.outgoing(body.binding, connector.device.id, 0)).toEqual([first]);
    expect(db.query("SELECT COUNT(*) AS n FROM e2e_ids").get()).toEqual({ n: 1 });
    store.destroy(); db.close();
    db = new Database(join(root, "endpoint.sqlite")); store = new E2EStore(db, key);
    db.exec("PRAGMA max_page_count=1073741823");
    expect(store.outgoing(body.binding, connector.device.id, 0)).toEqual([first]);
    expect(store.enqueue(body.binding, connector, { kind: "app_v3", operation: "recovered" }).header.seq).toBe(2);
  } finally { store.destroy(); db.close(); key.fill(0); rmSync(root, { recursive: true, force: true }); }
});
