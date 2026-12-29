// SPDX-License-Identifier: MIT
import { env, runInDurableObject } from "cloudflare:test";
import { afterEach, beforeEach, expect, test, vi } from "vitest";
import { BootCreationBudget } from "../src/mailbox/boot-creation-budget";
import { MemoryMailboxStorage } from "../src/mailbox/storage";
import { deliverGuestAlerts, type OpsAlertEnvironment } from "../src/mailbox/guest-alerts";
import { createRelayWorker } from "../src/index";
import { DAY } from "../src/mailbox/wire";

const captureLogs = () => vi.spyOn(console, "log").mockImplementation(() => {});
let logs: ReturnType<typeof captureLogs>;
beforeEach(() => { logs = captureLogs(); });
afterEach(() => { vi.restoreAllMocks(); vi.useRealTimers(); });
const date = "2026-10-28";
function emailChannel() {
  const messages: EmailMessageBuilder[] = [];
  const send = vi.fn(async (message: EmailMessage | EmailMessageBuilder) => {
    if (!("subject" in message)) throw new Error("expected_builder");
    messages.push(message);
    return { messageId: "synthetic" };
  });
  const config: OpsAlertEnvironment = {
    OPS_ALERT_EMAIL: { send },
    OPS_ALERT_TO: ["synthetic-owner", "example.invalid"].join("@"),
  };
  return { messages, send, config };
}
function codes() { return logs.mock.calls.map(call => JSON.parse(String(call[0]))); }

test("alert delivery never fetches even with a stray OPS_ALERT_WEBHOOK_URL", async () => {
  const c = emailChannel();
  const fetch = vi.spyOn(globalThis, "fetch").mockRejectedValue(new Error("unexpected_fetch"));
  const environment = { ...c.config, OPS_ALERT_WEBHOOK_URL: "https://push.invalid/private-canary" };
  for (const testAlert of [false, true]) {
    await deliverGuestAlerts(environment, [{ threshold: 80, count: 800, date }], testAlert);
  }
  expect(c.send).toHaveBeenCalledTimes(2);
  expect(fetch).not.toHaveBeenCalled();
});

function configure(instance: object, config: OpsAlertEnvironment) {
  const target = Reflect.get(instance, "env") as OpsAlertEnvironment;
  const saved = { OPS_ALERT_EMAIL: target.OPS_ALERT_EMAIL, OPS_ALERT_TO: target.OPS_ALERT_TO };
  Object.assign(target, { OPS_ALERT_EMAIL: undefined, OPS_ALERT_TO: undefined }, config);
  return () => Object.assign(target, saved);
}

test("80, 95 and 100 send once, retries stay quiet, and UTC rollover re-arms", async () => {
  const c = emailChannel(), store = new MemoryMailboxStorage();
  let now = Date.parse(`${date}T12:00:00Z`);
  const budget = new BootCreationBudget(store, () => now);
  const pending: Promise<void>[] = [];
  for (let day = 0; day < 2; day++) {
    // Seed only usage below the first threshold; exercise every crossing and
    // retry without timing thousands of unrelated full-store snapshot clones.
    store.put(`guest:day:${Math.floor(now / DAY)}`, 799);
    for (let i = 799; i < 1000; i++) {
      const operation = `private-setup-device-198.51.100.7:${day}:${i}`;
      pending.push(deliverGuestAlerts(c.config, budget.global(operation)));
      expect(budget.global(operation)).toEqual([]);
    }
    expect(() => budget.global(`over:${day}`)).toThrow("guest_quota_global");
    now += DAY;
  }
  await Promise.all(pending);
  expect(c.send).toHaveBeenCalledTimes(6);
  const subjects = [
    "UnboundChat: Guest setups at 80% of today's limit (800/1000)",
    "UnboundChat: Guest setups at 95% of today's limit (950/1000)",
    "UnboundChat: Guest setups reached today's limit (1000/1000) — new Guest setups now wait until 00:00 UTC",
  ];
  expect(c.messages.map(message => message.subject)).toEqual([...subjects, ...subjects]);
  for (const [index, message] of c.messages.entries()) {
    expect(message.from).toEqual({ email: "alerts@unboundchat.net", name: "UnboundChat alerts" });
    expect(message.to).toBe(c.config.OPS_ALERT_TO);
    for (const body of [message.text, message.html]) {
      expect(body).toContain(`${[80, 95, 100][index % 3]}%`);
      expect(body).toContain(String([800, 950, 1000][index % 3]));
      expect(body).toContain("1000"); expect(body).toContain(index < 3 ? date : "2026-10-29");
      expect(body).toContain("00:00 UTC"); expect(body).toContain("Paired agents are unaffected");
      expect(body).not.toMatch(/198\.51\.100\.7|private-setup|device|private-canary/);
    }
  }
  expect(codes().filter(event => event.code === "cloud.guest_admission.alert")).toHaveLength(6);
  expect(codes().filter(event => event.code === "ops_alert_email_sent")).toHaveLength(6);
});

test.each(["email", "email_timeout"])("%s failure stays detached and logs safe failure codes", async failure => {
  const c = emailChannel();
  const timedOut = failure === "email_timeout";
  if (failure === "email") c.send.mockRejectedValue(new Error("private-setup-device-secret"));
  if (failure === "email_timeout") { vi.useFakeTimers(); c.send.mockImplementation(() => new Promise(() => {})); }
  const store = new MemoryMailboxStorage(); store.put(`guest:day:${Math.floor(Date.parse(date) / DAY)}`, 799);
  const budget = new BootCreationBudget(store, () => Date.parse(date));
  const pending = deliverGuestAlerts(c.config, budget.global("sensitive-operation"));
  expect(budget.global("sensitive-operation")).toEqual([]);
  expect(store.get(`guest:day:${Math.floor(Date.parse(date) / DAY)}`)).toBe(800);
  if (timedOut) { await vi.advanceTimersByTimeAsync(4999); expect(codes().some(event => event.code === "ops_alert_email_failed")).toBe(false); await vi.advanceTimersByTimeAsync(1); }
  await pending;
  expect(codes()).toContainEqual(expect.objectContaining({ code: "ops_alert_email_failed", errorType: timedOut ? "TimeoutError" : "Error" }));
  expect(JSON.stringify(codes())).not.toMatch(/private-canary|private-setup|sensitive-operation|synthetic-owner/);
});

test.each(["binding", "to", "blank_to", "all"])("missing %s logs unconfigured once per committed threshold without throwing", async missing => {
  const c = emailChannel();
  if (missing === "binding" || missing === "all") delete c.config.OPS_ALERT_EMAIL;
  if (missing === "to" || missing === "all") delete c.config.OPS_ALERT_TO;
  if (missing === "blank_to") c.config.OPS_ALERT_TO = "  ";
  const store = new MemoryMailboxStorage(); store.put(`guest:day:${Math.floor(Date.parse(date) / DAY)}`, 799);
  const budget = new BootCreationBudget(store, () => Date.parse(date));
  for (const op of ["a", "a", "b"]) await deliverGuestAlerts(c.config, budget.global(op));
  const code = "ops_alert_email_unconfigured";
  expect(codes().filter(event => event.code === code)).toEqual([{ code, errorType: "ConfigurationError" }]);
  expect(c.send).not.toHaveBeenCalled();
});

test("rollback never dispatches, and the alert date belongs to the committed counter", async () => {
  const c = emailChannel(), store = new MemoryMailboxStorage(); let now = Date.parse(`${date}T23:59:59.999Z`), fail = true;
  store.put(`guest:day:${Math.floor(now / DAY)}`, 799);
  const budget = new BootCreationBudget({
    get: key => store.get(key), put: (key, value, expires) => store.put(key, value, expires), scan: (prefix, limit) => store.scan(prefix, limit),
    transaction: work => store.transaction(() => { const result = work(); if (fail) throw new Error("commit_failure"); now += 2; return result; }),
  }, () => now);
  expect(() => budget.global("retry")).toThrow("commit_failure"); expect(c.send).not.toHaveBeenCalled(); expect(codes()).toEqual([]);
  fail = false;
  await deliverGuestAlerts(c.config, budget.global("retry"));
  expect(c.messages).toHaveLength(1);
  expect(c.messages[0]!.text).toContain(date);
  expect(c.messages[0]!.html).toContain(date);
});

test.each(["pending", "email", "timeout", "missing"])("Durable Object keeps %s delivery out of the admission result", async scenario => {
  const c = emailChannel();
  let release: (() => void) | undefined;
  if (scenario === "pending") c.send.mockImplementation(async () => { await new Promise<void>(resolve => { release = resolve; }); return { messageId: "synthetic" }; });
  if (scenario === "email") c.send.mockRejectedValue(new Error("private-provider-error"));
  if (scenario === "timeout") { vi.useFakeTimers(); c.send.mockImplementation(() => new Promise(() => {})); }
  if (scenario === "missing") delete c.config.OPS_ALERT_TO;
  const stub = env.ABUSE_GUARD.getByName("guest-global:v1");
  await runInDurableObject(stub, async (instance, state) => {
    await state.storage.deleteAll();
    const restore = configure(instance, c.config);
    state.storage.sql.exec("CREATE TABLE IF NOT EXISTS e2e_mailbox (key TEXT PRIMARY KEY, value TEXT NOT NULL, expires INTEGER)");
    state.storage.sql.exec("INSERT INTO e2e_mailbox VALUES(?, '799', ?)", `guest:day:${Math.floor(Date.now() / DAY)}`, Date.now() + DAY);
    const pending: Promise<unknown>[] = [], original = state.waitUntil.bind(state);
    vi.spyOn(state, "waitUntil").mockImplementation(work => { pending.push(work); original(work); });
    try {
      expect(await instance.guestGlobalPermit("ab".repeat(32))).toEqual({ ok: true });
      expect(pending).toHaveLength(1); expect(c.send).toHaveBeenCalledTimes(scenario === "missing" ? 0 : 1);
    } finally {
      release?.();
      if (scenario === "timeout") await vi.advanceTimersByTimeAsync(5000);
      await Promise.all(pending);
      restore();
    }
    if (scenario === "email") expect(codes()).toContainEqual({ code: "ops_alert_email_failed", errorType: "Error" });
    if (scenario === "timeout") expect(codes()).toContainEqual({ code: "ops_alert_email_failed", errorType: "TimeoutError" });
    if (scenario === "missing") expect(codes()).toContainEqual({ code: "ops_alert_email_unconfigured", errorType: "ConfigurationError" });
  });
});

test("ops_alert_test uses existing operator authentication and marks email as TEST", async () => {
  const c = emailChannel();
  const worker = createRelayWorker();
  const request = (token?: string, body: unknown = { operation: "ops_alert_test" }) => new Request("https://relay.test/internal/v1/operations", { method: "POST", headers: { "content-type": "application/json", ...(token ? { authorization: `Bearer ${token}` } : {}) }, body: JSON.stringify(body) });
  // Keep the real abuse namespace for authentication/rate limiting; only the
  // test dispatch itself is spied through the singleton DO below.
  const live = { ...env };
  expect((await worker.fetch(request(), live)).status).toBe(401);
  expect((await worker.fetch(request("caller-identity"), live)).status).toBe(401);
  expect(codes()).toContainEqual({ code: "cloud.ops_alert_test.blocked", errorType: "AuthorizationError", errorCode: "ops_alert_test_unauthorized" });
  expect((await worker.fetch(request(env.RELAY_DELETION_TOKEN, { operation: "unknown" }), live)).status).toBe(400);
  expect(codes()).toContainEqual({ code: "cloud.ops_alert_test.failed", errorType: "ValidationError", errorCode: "ops_alert_test_invalid_request" });
  const stub = env.ABUSE_GUARD.getByName("guest-global:v1");
  await runInDurableObject(stub, async (instance, state) => {
    await state.storage.deleteAll();
    const restore = configure(instance, c.config);
    const pending: Promise<unknown>[] = [], original = state.waitUntil.bind(state);
    vi.spyOn(state, "waitUntil").mockImplementation(work => { pending.push(work); original(work); });
    try {
      expect((await worker.fetch(request(env.RELAY_DELETION_TOKEN), live)).status).toBe(202);
      await Promise.all(pending);
    } finally { restore(); }
    expect(c.messages).toHaveLength(1); expect(c.messages[0]!.subject).toContain("[TEST]");
    expect(c.messages[0]!.text).toContain("TEST"); expect(c.messages[0]!.html).toContain("TEST");
    expect(state.storage.sql.exec("SELECT name FROM sqlite_master WHERE name='e2e_mailbox'").toArray()).toEqual([]);
  });
});


test("operator dispatch failure returns unavailable and logs a fixed code", async () => {
  const get = env.ABUSE_GUARD.getByName.bind(env.ABUSE_GUARD);
  const environment = {
    ...env,
    ABUSE_GUARD: new Proxy(env.ABUSE_GUARD, {
      get(target, key) {
        if (key === "getByName") return (name: string) => name === "guest-global:v1"
          ? { opsAlertTest: async () => { throw new Error("private-dispatch-message"); } }
          : get(name);
        const value = Reflect.get(target, key);
        return typeof value === "function" ? value.bind(target) : value;
      },
    }),
  };
  const response = await createRelayWorker().fetch(new Request("https://relay.test/internal/v1/operations", {
    method: "POST", headers: { authorization: `Bearer ${env.RELAY_DELETION_TOKEN}`, "content-type": "application/json" },
    body: JSON.stringify({ operation: "ops_alert_test" }),
  }), environment);
  expect(response.status).toBe(503);
  expect(codes()).toContainEqual({ code: "cloud.ops_alert_test.failed", errorType: "Error", errorCode: "ops_alert_test_dispatch_failed" });
  expect(JSON.stringify(codes())).not.toContain("private-dispatch-message");
});


test("installed local send_email binding accepts the generated builder API", async () => {
  const result = await (env as Env).OPS_ALERT_EMAIL!.send({
    from: { email: "alerts@unboundchat.net", name: "UnboundChat alerts" },
    to: ["synthetic-runtime", "example.invalid"].join("@"),
    subject: "[TEST] local binding API contract",
    text: "Synthetic local API verification only.",
    html: "<p>Synthetic local API verification only.</p>",
  });
  expect(result.messageId).toEqual(expect.any(String));
});
