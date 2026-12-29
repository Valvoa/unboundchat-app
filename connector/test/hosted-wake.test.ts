// SPDX-License-Identifier: MIT
import { expect, test } from "bun:test";
import { HostedE2ERuntime } from "../src/e2e/hosted-runtime";

test("wake during queued hosted pump requests a second pass", async () => {
  let passes = 0;
  const runtime = Object.assign(Object.create(HostedE2ERuntime.prototype), {
    chain: Promise.resolve(), stopped: false, queued: false,
    core: { log() {} },
    async pump() { if (++passes === 1) runtime.schedule(); },
  });
  runtime.schedule();
  await runtime.chain; await runtime.chain;
  expect(passes).toBe(2);
});

import { HostedMailboxPump } from "../src/e2e/hosted-mailbox-pump";
import { Database } from "bun:sqlite";
import { E2EStore } from "../src/e2e/store";
import { E2EAppTransport } from "../src/e2e/transport";
import { fixture as endpointFixture } from "./hardening/fixtures";
import { WorkBudget } from "../src/e2e/contracts";
import { random } from "../src/e2e/crypto";
import { createIdentity } from "../src/e2e/pairing";

function scheduler() {
  let now = 0, schedules = 0;
  const logs: { code: string; count?: number }[] = [], fetches: string[] = [];
  const pump = new HostedMailboxPump(() => schedules++, (code, count) => logs.push({ code, ...(count === undefined ? {} : { count }) }), () => now);
  return { pump, logs, fetches, get schedules() { return schedules; },
    at(value: number) { now = value; },
    poll: async (sender: string) => { fetches.push(sender); return false; },
    run: () => pump.run(["a", "b"], async sender => { fetches.push(sender); return false; }, () => 0),
  };
}

test.each([true, false])("fallback negotiated=%s is 60s/15s and skips only recent negotiated senders", async negotiated => {
  const f = scheduler();
  try {
    f.pump.reset(negotiated, ["a", "b"]); await f.run();
    expect(f.fetches).toEqual(["a", "b"]);
    f.at(14999); await f.run(); expect(f.fetches).toHaveLength(2);
    f.at(15000); await f.run(); expect(f.fetches).toHaveLength(negotiated ? 2 : 4);
    f.at(59000); f.pump.wake("a"); await f.run();
    f.fetches.length = 0; f.at(60000); await f.run();
    expect(f.fetches).toEqual(negotiated ? ["b"] : []);
    f.at(74000); await f.run();
    if (!negotiated) expect(f.fetches).toEqual(["a", "b"]);
    expect(f.logs.some(row => row.code === (negotiated ? "mailbox_wake_negotiated" : "mailbox_wake_unsupported"))).toBe(true);
  } finally { f.pump.close(); }
});

test("leading wake debounce coalesces a burst and ignores unknown sender authority", async () => {
  const f = scheduler();
  try {
    f.pump.reset(true, ["a", "b"]); await f.run(); f.fetches.length = 0;
    for (let i = 0; i < 160; i++) f.pump.wake("a");
    f.pump.wake("unknown");
    await Bun.sleep(75);
    expect(f.schedules).toBe(1);
    await f.run(); expect(f.fetches).toEqual(["a"]);
    expect(f.logs.filter(row => row.code === "mailbox_fetch_wake")).toHaveLength(1);
  } finally { f.pump.close(); }
});

test("batch.more continues promptly and fairly despite coalesced in-flight wakes", async () => {
  const f = scheduler();
  try {
    f.pump.reset(true, ["a", "b"]);
    let calls = 0;
    await f.pump.run(["a", "b"], async sender => {
      f.fetches.push(sender);
      if (++calls === 1) { f.pump.wake(sender); return true; }
      return calls === 3;
    }, () => 0);
    expect(f.fetches).toEqual(["a", "b", "a", "a"]);
    expect(f.logs.map(row => row.code)).toContain("mailbox_fetch_more");
  } finally { f.pump.close(); }
});

test("wakes during an in-flight fetch cause exactly one follow-up fetch", async () => {
  const f = scheduler();
  try {
    f.pump.reset(true, ["a"]);
    let calls = 0;
    await f.pump.run(["a"], async sender => {
      f.fetches.push(sender);
      // The relay may have read this batch before the next envelope committed.
      if (++calls === 1) { f.pump.wake(sender); f.pump.wake(sender); f.pump.wake(sender); }
      return false;
    }, () => 0);
    expect(f.fetches).toEqual(["a", "a"]);
  } finally { f.pump.close(); }
});

test("real persisted budget defers dirty work without spinning and resumes at the window", async () => {
  const db = new Database(":memory:"), store = new E2EStore(db, random(32));
  let elapsed = 0;
  const clock = { id: "wake-test", now: () => elapsed };
  const budget = new WorkBudget(store, "gw-budget-wake", clock);
  const transport = new E2EAppTransport(store, "gw-budget-wake", createIdentity(), { async send() {}, async receive() {}, async close() {} }, () => {}, { clock });
  const f = scheduler();
  try {
    f.pump.reset(true, ["a"]);
    for (let i = 0; i < 4; i++) expect(budget.take(String(i), 1, 0, 0)).toBe(true);
    const poll = async (sender: string) => { expect(budget.take("fetch-" + elapsed, 1, 0, 0)).toBe(true); f.fetches.push(sender); return false; };
    await f.pump.run(["a"], poll, () => transport.workRetryDelay());
    for (let i = 1; i < 60; i++) {
      f.at(elapsed = i * 1000); await f.pump.run(["a"], poll, () => transport.workRetryDelay());
    }
    expect(f.fetches).toEqual([]);
    expect(f.logs.filter(row => row.code === "mailbox_wake_budget_deferred")).toHaveLength(1);
    f.at(elapsed = 60000); await f.pump.run(["a"], poll, () => transport.workRetryDelay());
    expect(f.fetches).toEqual(["a"]);
    expect(store.get<any>("gw-budget-wake", "budget").fetch).toBe(1);
  } finally { f.pump.close(); await transport.close(); store.destroy(); db.close(); }
});

test("a raced budget admission preserves pending sender and logs one deferral", async () => {
  const f = scheduler();
  try {
    f.pump.reset(true, ["a"]);
    await f.pump.run(["a"], async () => { throw Error("work_budget_exhausted"); }, () => 0);
    expect(f.logs.filter(row => row.code === "mailbox_wake_budget_deferred")).toHaveLength(1);
    f.at(999); await f.run(); expect(f.fetches).toEqual([]);
    f.at(1000); await f.run(); expect(f.fetches).toEqual(["a"]);
  } finally { f.pump.close(); }
});

test("reconnect catch-up fetches every sender again; close cancels wake and budget timers", async () => {
  const f = scheduler();
  f.pump.reset(true, ["a", "b"]); await f.run();
  f.pump.reset(true, ["a", "b"]); await f.run();
  expect(f.fetches).toEqual(["a", "b", "a", "b"]);
  f.pump.wake("a");
  await f.pump.run(["a"], f.poll, () => 30);
  f.pump.close(); await Bun.sleep(75);
  expect(f.schedules).toBe(0);
  await f.run(); expect(f.fetches).toHaveLength(4);
});

test("failed fetch retains sender, logs its fixed code and rethrows", async () => {
  const f = scheduler();
  try {
    f.pump.reset(true, ["a"]);
    await expect(f.pump.run(["a"], async () => { throw Error("private fixture error"); }, () => 0)).rejects.toThrow("private fixture error");
    expect(f.logs.map(row => row.code)).toContain("mailbox_wake_fetch_failed");
    expect(JSON.stringify(f.logs)).not.toContain("private");
    await f.run(); expect(f.fetches).toEqual(["a"]);
  } finally { f.pump.close(); }
});

test("untrusted senders cannot grow the dirty set outside current membership", async () => {
  const f = scheduler();
  try {
    f.pump.reset(true, ["a", "b"]); await f.run();
    for (let i = 0; i < 1000; i++) f.pump.wake(i.toString(16).padStart(32, "0"));
    expect(Reflect.get(f.pump, "dirty").size).toBe(0);
    await Bun.sleep(75); expect(f.schedules).toBe(0);
  } finally { f.pump.close(); }
});


test("negotiated hosted pump admits 120 sequential exchanges and defers the 121st", async () => {
  const endpoint = await endpointFixture();
  let elapsed = 0;
  endpoint.transport.services.clock = { id: "connected-test", now: () => elapsed };
  const f = scheduler(), sender = endpoint.phone.device.id;
  const phone = await endpoint.mailbox.connect(endpoint.binding, endpoint.phone);
  const run = () => f.pump.run([sender], (sender, profile) => endpoint.transport.poll(sender, profile), profile => endpoint.transport.workRetryDelay(profile));
  const fetches = () => endpoint.frames.filter(frame => frame.type === "fetch").length;
  const publish = async () => {
    await phone.send({ type: "publish", envelope: endpoint.envelope("protocol", { maxVersion: 3, accept: [] }) });
    await phone.receive(); f.pump.wake(sender);
  };
  try {
    f.pump.reset(true, [sender]);
    for (let i = 0; i < 120; i++) {
      f.at(elapsed = i * 400); await publish(); await run();
      expect(fetches()).toBe(i + 1);
      expect(endpoint.store.through(endpoint.binding, 1, sender)).toBe(i + 1);
      if (i === 19) expect(f.logs.some(row => row.code === "mailbox_wake_budget_deferred")).toBe(false);
    }
    f.at(elapsed = 48000); await publish(); await run();
    expect(fetches()).toBe(120);
    expect(f.logs.filter(row => row.code === "mailbox_wake_budget_deferred")).toHaveLength(1);
    f.at(elapsed = 60000); await run(); expect(fetches()).toBe(121);
    expect(endpoint.store.through(endpoint.binding, 1, sender)).toBe(121);
    expect(f.logs.map(row => row.code)).toContain("mailbox_work_budget_connected_connector");
  } finally { f.pump.close(); await phone.close(); await endpoint.close(); }
// Real crypto per exchange; proportional to the cap, slow under gate load.
}, 180_000);


test("a burst of wakes for an in-flight sender costs exactly one follow-up fetch", async () => {
  const f = scheduler();
  try {
    f.pump.reset(true, ["a", "b"]);
    await f.pump.run(["a", "b"], async sender => {
      f.fetches.push(sender);
      if (sender === "a" && f.fetches.length === 1) {
        for (let i = 0; i < 100; i++) f.pump.wake(sender);
      }
      return false;
    }, () => 0);
    await f.run();
    // The in-flight batch may predate the woken envelope: one follow-up, never 100.
    expect(f.fetches).toEqual(["a", "b", "a"]);
    await Bun.sleep(75); expect(f.schedules).toBeLessThanOrEqual(1);
  } finally { f.pump.close(); }
});


test("unnegotiated hosted fallback retains four fetches per fixed minute", async () => {
  const db = new Database(":memory:"), store = new E2EStore(db, random(32));
  let elapsed = 0, fetches = 0;
  const clock = { id: "fallback-test", now: () => elapsed }, binding = "gw-fallback-budget";
  const f = scheduler();
  const transport = new E2EAppTransport(store, binding, createIdentity(), { async send() {}, async receive() {}, async close() {} }, () => {}, { clock });
  const run = () => f.pump.run(["a"], async (_sender, profile) => {
    expect(profile).toBe("default");
    expect(new WorkBudget(store, binding, clock, profile).take(String(fetches), 1, 0, 0)).toBe(true);
    fetches++; return false;
  }, profile => transport.workRetryDelay(profile));
  try {
    f.pump.reset(false, ["a"]);
    for (const at of [0, 15000, 30000, 45000]) { f.at(elapsed = at); await run(); }
    expect(fetches).toBe(4);
    f.at(elapsed = 59000); f.pump.reset(false, ["a"]); await run();
    expect(fetches).toBe(4);
    expect(f.logs.filter(row => row.code === "mailbox_wake_budget_deferred")).toHaveLength(1);
    f.at(elapsed = 60000); await run(); expect(fetches).toBe(5);
    expect(f.logs.map(row => row.code)).toContain("mailbox_work_budget_default");
  } finally { f.pump.close(); await transport.close(); store.destroy(); db.close(); }
});


test.each(["default", "connected_connector"] as const)("%s profile preserves its exhausted window across restart and rollback", async profile => {
  const f = await endpointFixture();
  let tick = 10000;
  const clock = { id: "before-restart", now: () => tick };
  const limits = profile === "default" ? [4, 128, 32] : [120, 1024, 512];
  try {
    const budget = new WorkBudget(f.store, f.binding, clock, profile);
    expect(budget.take("full", limits[0]!, limits[1]!, limits[2]!)).toBe(true);
    tick = 20000; expect(budget.take("blocked", 1, 0, 0)).toBe(false);
    await f.reopen();
    // A new origin cannot prove time elapsed while the process was absent.
    clock.id = "after-restart"; tick = 10000;
    const reopened = new WorkBudget(f.store, f.binding, clock, profile);
    expect(reopened.take("restart", 1, 0, 0)).toBe(false);
    tick = 0; expect(reopened.take("rollback", 1, 0, 0)).toBe(false);
    tick = 49999; expect(reopened.take("early", 1, 0, 0)).toBe(false);
    tick = 50000; expect(reopened.take("elapsed", 1, 0, 0)).toBe(true);
    expect(f.store.get<any>(f.binding, "budget").profile).toBe(profile);
  } finally { await f.close(); }
});

test("profile switches share spent work, hint deduplication and exponential backoff", async () => {
  const f = await endpointFixture();
  let tick = 0;
  const clock = { id: "profile-switch", now: () => tick };
  const make = (profile: "default" | "connected_connector") => new WorkBudget(f.store, f.binding, clock, profile);
  try {
    expect(make("default").take("first", 4, 128, 32)).toBe(true);
    expect(make("connected_connector").take("first", 0, 0, 0)).toBe(false);
    expect(make("connected_connector").take("remaining", 116, 896, 480)).toBe(true);
    expect(make("connected_connector").take("over", 1, 0, 0)).toBe(false);
    expect(make("default").take("downgraded", 1, 0, 0)).toBe(false);
    expect(make("connected_connector").take("upgraded_again", 1, 0, 0)).toBe(false);
    tick = 60000;
    expect(make("default").take("next", 1, 0, 0)).toBe(true);
    for (const delay of [1000, 2000, 4000, 8000, 16000, 32000, 64000, 128000, 256000, 300000, 300000]) {
      make("connected_connector").failed();
      tick += delay - 1;
      expect(make("default").take("too_soon", 0, 0, 0)).toBe(false);
      tick++;
      expect(make("connected_connector").take("retry-" + tick, 0, 0, 0)).toBe(true);
    }
    make("default").succeeded(); make("connected_connector").failed();
    tick += 1000;
    expect(make("connected_connector").take("reset_backoff", 1, 0, 0)).toBe(true);
  } finally { await f.close(); }
});

for (const [checks, decrypt] of [[1024, 0], [0, 512]]) {
  test(`connected profile enforces crypto attempt bound checks=${checks} decrypt=${decrypt}`, async () => {
    const db = new Database(":memory:"), store = new E2EStore(db, random(32));
    try {
      const budget = new WorkBudget(store, "gw-crypto-budget", { id: "crypto-budget", now: () => 0 }, "connected_connector");
      expect(budget.take("full", 0, checks!, decrypt!)).toBe(true);
      expect(budget.take("excess", 0, checks ? 1 : 0, decrypt ? 1 : 0)).toBe(false);
    } finally { store.destroy(); db.close(); }
  });
}

test("one connected fetch consumes a complete 100-envelope batch", async () => {
  const f = await endpointFixture();
  try {
    const phone = await f.mailbox.connect(f.binding, f.phone);
    for (let i = 0; i < 100; i++) {
      await phone.send({ type: "publish", envelope: f.envelope("protocol", { maxVersion: 3, accept: [] }) });
      await phone.receive();
    }
    expect(await f.transport.poll(f.phone.device.id, "connected_connector")).toBe(false);
    expect(f.store.through(f.binding, 1, f.phone.device.id)).toBe(100);
    const state = f.store.get<any>(f.binding, "budget");
    expect([state.fetch, state.checks, state.decrypt]).toEqual([1, 100, 100]);
    await phone.close();
  } finally { await f.close(); }
// Real crypto per exchange; proportional to the cap, slow under gate load.
}, 180_000);

test("a continuous batch outlasts the work lease without a heartbeat tick", async () => {
  let elapsed = 0;
  const f = await endpointFixture({ clock: { id: "lease-renewal", now: () => elapsed } });
  let phone: Awaited<ReturnType<typeof f.mailbox.connect>> | undefined;
  try {
    phone = await f.mailbox.connect(f.binding, f.phone);
    for (let i = 0; i < 8; i++) {
      await phone.send({ type: "publish", envelope: f.envelope("protocol", { maxVersion: 3, accept: [] }) });
      await phone.receive();
    }
    // Advance the clock without yielding to the heartbeat. The last envelope
    // starts 35 s after admission, beyond the original 30 s lease.
    const receive = f.transport.receive.bind(f.transport);
    f.transport.receive = async envelope => { await receive(envelope); elapsed += 5000; };
    expect(await f.transport.poll(f.phone.device.id, "connected_connector")).toBe(false);
    expect(elapsed).toBe(40000);
    expect(f.store.through(f.binding, 1, f.phone.device.id)).toBe(8);
    const state = f.store.get<any>(f.binding, "budget");
    expect([state.fetch, state.checks, state.decrypt]).toEqual([1, 8, 8]);
    expect(f.store.get(f.binding, "work_lease")).toBeNull();
  } finally {
    try { await phone?.close(); } finally { await f.close(); }
  }
});

test("membership reset during a poll abandons revoked senders and preserves catch-up", async () => {
  const f = scheduler();
  try {
    f.pump.reset(true, ["a", "b"]);
    await f.pump.run(["a", "b"], async sender => {
      f.fetches.push(sender);
      if (f.fetches.length === 1) f.pump.reset(true, ["a"]);
      return false;
    }, () => 0);
    expect(f.fetches).toEqual(["a"]);
    await f.pump.run(["a"], f.poll, () => 0);
    expect(f.fetches).toEqual(["a", "a"]);
    expect(f.logs.some(row => row.code === "mailbox_epoch_poll_superseded")).toBe(true);
  } finally { f.pump.close(); }
});

test("failed old-epoch poll cannot restore revoked dirty work after reset", async () => {
  const f = scheduler();
  try {
    f.pump.reset(true, ["a", "b"]);
    await f.pump.run(["a", "b"], async () => {
      f.pump.reset(true, ["a"]);
      throw Error("transport_closed");
    }, () => 0);
    await f.pump.run(["a"], f.poll, () => 0);
    expect(f.fetches).toEqual(["a"]);
    expect(f.logs.some(row => row.code === "mailbox_epoch_poll_failed_superseded")).toBe(true);
  } finally { f.pump.close(); }
});

test("live poll failure propagates and backend reconnect re-arms catch-up", async () => {
  const f = scheduler();
  try {
    f.pump.reset(true, ["a", "b"]);
    await expect(f.pump.run(["a", "b"], async () => {
      throw Error("mailbox_closed");
    }, () => 0)).rejects.toThrow("mailbox_closed");
    expect(f.logs.map(row => row.code)).toContain("mailbox_wake_fetch_failed");
    expect(f.logs.map(row => row.code)).not.toContain("mailbox_epoch_poll_failed_superseded");
    // Hosted activation resets the same scheduler after replacing its socket.
    f.pump.reset(true, ["a", "b"]);
    await f.run();
    expect(f.fetches).toEqual(["a", "b"]);
    f.pump.wake("a"); await f.run();
    expect(f.fetches).toEqual(["a", "b", "a"]);
  } finally { f.pump.close(); }
});


test("foreground scheduling observes wakes and respects an admitted budget deferral", async () => {
  const f = scheduler();
  try {
    f.pump.reset(true, ["a", "b"]);
    expect(f.pump.foregroundPending).toBe(true);
    await f.run();
    expect(f.pump.foregroundPending).toBe(false);
    f.pump.wake("a");
    expect(f.pump.foregroundPending).toBe(true);
    await f.pump.run(["a", "b"], f.poll, () => 1000);
    expect(f.pump.foregroundPending).toBe(false);
    f.at(1000);
    expect(f.pump.foregroundPending).toBe(true);
    await f.run();
    expect(f.pump.foregroundPending).toBe(false);
  } finally { f.pump.close(); }
});
