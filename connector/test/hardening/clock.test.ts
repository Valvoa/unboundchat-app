// SPDX-License-Identifier: MIT
import { expect, setDefaultTimeout, test } from "bun:test";
import { LocalMailbox, transportProof } from "../../src/e2e/mailbox";
import { PairingSessions } from "../../src/e2e/pairing";
import { savedWait } from "../../src/shared/clock";
import { E2EAppTransport } from "../../src/e2e/transport";
import { WorkBudget } from "../../src/e2e/contracts";
import { bootstrapEnvelope, openBootstrap, pairing } from "../../src/e2e/wire";
import { hex, random, unhex } from "../../src/e2e/crypto";
import { fixture } from "./fixtures";

// This bound is not the property under test because all deadline boundaries use injected clocks; durable reopen and setup have no latency contract.
setDefaultTimeout(120_000);

for (const skew of [-86400000, -300000, 300000, 86400000]) {
  test(`F_clock_skew_${skew}: separate mailbox clock cannot extend auth or bypass replay`, async () => {
    const f = await fixture();
    try {
      const now = 1700000000000, mailbox = new LocalMailbox(f.mailboxDb, "https://127.0.0.1", () => now);
      const challenge = mailbox.challenge(f.binding, f.self.device.id);
      expect(() => transportProof(challenge, f.self, mailbox.origin, f.binding, now + skew)).toThrow("challenge_clock_skew");
      expect(transportProof(challenge, f.self, mailbox.origin, f.binding, challenge.expires - 1).type).toBe("auth");
      expect(() => transportProof(challenge, f.self, mailbox.origin, f.binding, challenge.expires)).toThrow("challenge_expired");
      const envelope = f.envelope("protocol", { maxVersion: 3, accept: [] });
      f.store.receive(envelope, f.self); await f.reopen();
      // Replay uses durable sequence/identity, independent of a frame's wall time.
      expect(f.store.receive(envelope, f.self).duplicate).toBe(true);
      const changed = structuredClone(envelope); changed.header.time += skew;
      expect(() => f.store.receive(changed, f.self)).toThrow("idempotency_conflict");
      expect(f.store.through(f.binding, 1, f.phone.device.id)).toBe(1); f.privacy();
    } finally { await f.close(); }
  });
}

test("F_clock_skew_pair_expiry: expired QR secret stays erased after a backward jump and restart", async () => {
  const f = await fixture();
  try {
    let now = 1700000000000;
    const sessions = new PairingSessions(f.store, f.binding, f.self, () => now), qr = sessions.offer("https://127.0.0.1/e2e/v1", true);
    const hello = bootstrapEnvelope(f.binding, { kind: "pair", operation: "hello", body: { device: f.phone.device, device_nonce: hex(random(32)), owner_key: f.list.body.owner_key } }, f.phone, f.self.device);
    const reply = sessions.receive(qr.pair_id, hello)!;
    const transcript = openBootstrap(reply, f.binding, f.phone, f.self.device).body.transcript;
    for (const rollback of [800, 1000, 30000, 60000, 61000]) {
      expect(() => pairing(transcript, unhex(qr.secret), qr.issued - rollback)).toThrow("pair_expired");
    }
    expect(pairing(transcript, unhex(qr.secret), qr.expires - 1).sas).toMatch(/^[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}$/);
    expect(() => pairing(transcript, unhex(qr.secret), qr.expires)).toThrow("pair_expired");
    now = qr.expires; sessions.expire(); await f.reopen(); now = qr.issued;
    const reopened = new PairingSessions(f.store, f.binding, f.self, () => now);
    expect(reopened.status(qr.pair_id).state).toBe("expired");
    expect(() => reopened.sas(qr.pair_id)).toThrow("pair_expired");
    expect(f.store.get<any>(f.binding, "pair", qr.pair_id).secret).toBeNull(); f.privacy();
  } finally { await f.close(); }
});

test("F_clock_skew_budget: elapsed quota windows survive backward clocks and restart", async () => {
  const f = await fixture();
  try {
    let tick = 0;
    const clock = { id: "before", now: () => tick }, budget = new WorkBudget(f.store, f.binding, clock);
    expect(budget.take("initial", 4, 128, 32)).toBe(true);
    expect(budget.take("backwards", 1, 1, 1)).toBe(false);
    await f.reopen();
    clock.id = "after"; tick = 0;
    const reopened = new WorkBudget(f.store, f.binding, clock);
    expect(reopened.take("restart", 1, 1, 1)).toBe(false);
    tick = 59999; expect(reopened.take("too_soon", 1, 1, 1)).toBe(false);
    tick = 60000; expect(reopened.take("next_window", 1, 1, 1)).toBe(true); f.privacy();
  } finally { await f.close(); }
});

for (const skew of [-86400000, 86400000]) {
  test(`F_clock_skew_backoff_${skew}: retry waits use elapsed time before and after restart`, async () => {
    const f = await fixture();
    const realNow = Date.now;
    try {
      let tick = 100, wall = 1700000000000;
      const clock = { id: "before", now: () => tick };
      Date.now = () => wall;
      const budget = new WorkBudget(f.store, f.binding, clock);
      budget.failed();
      wall += skew;
      expect(budget.take("immediate", 1, 1, 1)).toBe(false);
      tick += 999; expect(budget.take("early", 1, 1, 1)).toBe(false);
      tick++; expect(budget.take("retry", 1, 1, 1)).toBe(true);
      // Save the maximum retry delay, then lose this process's clock origin.
      for (let i = 0; i < 10; i++) budget.failed();
      await f.reopen(); clock.id = "after"; tick = 0; wall += skew;
      const reopened = new WorkBudget(f.store, f.binding, clock);
      expect(reopened.take("restart", 1, 1, 1)).toBe(false);
      tick = 299999; expect(reopened.take("restart_early", 1, 1, 1)).toBe(false);
      tick = 300001; expect(reopened.take("after_maximum", 1, 1, 1)).toBe(true);
      f.privacy();
    } finally { Date.now = realNow; await f.close(); }
  });
}

test("F_clock_skew_legacy: calendar retry dates are rebased on upgrade", async () => {
  const f = await fixture();
  try {
    let tick = 0;
    f.store.put(f.binding, "budget", "current", { window: 30000000, fetch: 0, checks: 0, decrypt: 0, seen: [], failures: 1, retryAt: 1700000001000 });
    const budget = new WorkBudget(f.store, f.binding, { id: "upgrade", now: () => tick });
    expect(budget.take("early", 1, 1, 1)).toBe(false);
    tick = 1000; expect(budget.take("retry", 1, 1, 1)).toBe(true);
    expect(f.store.get<any>(f.binding, "budget").retryAt).toBeUndefined();
  } finally { await f.close(); }
});

for (const skew of [-86400000, 86400000]) {
  test(`F_clock_skew_pending_${skew}: saved ACK and worker lease waits survive restart`, async () => {
    const f = await fixture(), realNow = Date.now;
    let transport: E2EAppTransport | undefined;
    try {
      let tick = 0, wall = realNow();
      const clock = { id: "before", now: () => tick };
      const client = { async send() {}, async receive() { return { type: "batch", envelopes: [], more: false }; }, async close() {} };
      transport = new E2EAppTransport(f.store, f.binding, f.self, client, code => f.codes.push(code), { clock }); transport.attach(f.app);
      await transport.receive(f.envelope("protocol", { maxVersion: 3, accept: [] }));
      expect(f.store.entries(f.binding, "ack_pending")).toHaveLength(1);
      f.store.put(f.binding, "work_lease", "current", { token: "old_worker", wait: savedWait(clock, 30000) });
      await transport.close(); await f.reopen(); clock.id = "after";
      Date.now = () => wall; wall += skew;
      transport = new E2EAppTransport(f.store, f.binding, f.self, client, code => f.codes.push(code), { clock }); transport.attach(f.app);
      await transport.flush(); expect(f.store.entries(f.binding, "ack_pending")).toHaveLength(1);
      await expect(transport.poll(f.phone.device.id)).rejects.toThrow("work_busy");
      tick = 999; await transport.flush(); expect(f.store.entries(f.binding, "ack_pending")).toHaveLength(1);
      tick = 1000; await transport.flush(); expect(f.store.entries(f.binding, "ack_pending")).toHaveLength(0);
      tick = 29999; await expect(transport.poll(f.phone.device.id)).rejects.toThrow("work_busy");
      tick = 30000; await transport.poll(f.phone.device.id);
      expect(f.store.get(f.binding, "work_lease")).toBeNull(); f.privacy();
    } finally { Date.now = realNow; await transport?.close(); await f.close(); }
  });
}

test("F_clock_restart_retry_delay: the scheduling hint elapses after a restart instead of waiting forever", async () => {
  const f = await fixture();
  try {
    let tick = 0;
    const clock = { id: "before", now: () => tick }, budget = new WorkBudget(f.store, f.binding, clock);
    expect(budget.take("exhaust", 4, 1, 1)).toBe(true);
    expect(budget.delay()).toBe(60000);
    await f.reopen();
    clock.id = "after"; tick = 0;
    const reopened = new WorkBudget(f.store, f.binding, clock);
    // A restart never refills early: the saved remainder still applies...
    expect(reopened.delay()).toBe(60000);
    // ...but it must elapse on the new clock. Before the fix every read re-based
    // from the old clock id and returned 60000 forever, so the wake pump never
    // called take() again and the connector stopped fetching after a reboot.
    tick = 30000; expect(reopened.delay()).toBe(30000);
    tick = 60000; expect(reopened.delay()).toBe(0);
    expect(reopened.take("after_restart", 1, 1, 1)).toBe(true);
    f.privacy();
  } finally { await f.close(); }
});
