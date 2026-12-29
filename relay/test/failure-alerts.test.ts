// SPDX-License-Identifier: MIT
import { createExecutionContext, env, waitOnExecutionContext } from "cloudflare:test";
import { afterEach, beforeEach, expect, test, vi } from "vitest";
import { createRelayWorker } from "../src/index";
import { deliverFailureAlerts, type FailureAlertEnvironment } from "../src/failure-alerts";

const metric = { source: "client", event: "api.provider.failed", error_code: "provider_invalid_request", rows_hour: 1200, devices_hour: 60, rows_day: 1200, devices_day: 60, previous_rows: 0, first_seen: "2026-10-29T05:00:00Z", versions: ["1.5.190", "1.5.195"], platforms: ["android", "windows", "linux"], device_id: "PRIVATE_DEVICE", message: "CONTENT_SENTINEL" };
let logs: ReturnType<typeof vi.spyOn>;
beforeEach(() => { logs = vi.spyOn(console, "log").mockImplementation(() => {}); });
afterEach(() => { vi.restoreAllMocks(); vi.useRealTimers(); });
function fixture(kinds = ["opened", "recovered", "digest"]) {
  const pending = kinds.map((kind, index) => ({ id: index+1, kind, payload: { keys: [metric], ...(kind === "digest" ? { open_incidents: [metric] } : {}) } }));
  const finished: unknown[] = [], messages: EmailMessageBuilder[] = [];
  const send = vi.fn(async (message: EmailMessage | EmailMessageBuilder) => {
    if (!("subject" in message)) throw new Error("expected_builder");
    messages.push(message); return { messageId: "synthetic" };
  });
  const config: FailureAlertEnvironment = { SUPABASE_URL: "https://supabase.invalid", FAILURE_ALERT_DISPATCH_SECRET: "private-dispatch-sentinel-32-bytes-long", OPS_ALERT_TO: "owner@example.invalid", OPS_ALERT_EMAIL: { send } };
  const fetch = vi.spyOn(globalThis, "fetch").mockImplementation(async (input, init) => {
    const request = new Request(input, init);
    expect(request.headers.get("authorization")).toBe("Bearer private-dispatch-sentinel-32-bytes-long");
    expect(request.headers.get("apikey")).toBeNull();
    expect(request.redirect).toBe("manual");
    const path = new URL(request.url).pathname;
    if (path === "/functions/v1/failure-alert-dispatch/claim") return Response.json(pending.shift() ?? null);
    if (path === "/functions/v1/failure-alert-dispatch/finish") { finished.push(await request.json()); return Response.json(null); }
    throw new Error("unexpected_fetch");
  });
  return { pending, finished, messages, send, config, fetch };
}
test("scheduled handler delivers each incident/recovery/digest once across repeated and concurrent ticks", async () => {
  const f = fixture();
  const worker = createRelayWorker();
  const context = createExecutionContext();
  const controller = { cron: "*/5 * * * *", scheduledTime: Date.now(), noRetry() {} };
  worker.scheduled(controller, { ...env, ...f.config }, context);
  await Promise.all([
    waitOnExecutionContext(context).catch(async error => { for (const result of f.fetch.mock.results) await result.value; throw error; }),
    deliverFailureAlerts(f.config),
  ]);
  await deliverFailureAlerts(f.config);
  expect(f.send).toHaveBeenCalledTimes(3);
  expect(f.finished).toHaveLength(3);
  expect(f.finished).toEqual(expect.arrayContaining([{ id: 1, sent: true }, { id: 2, sent: true }, { id: 3, sent: true }]));
  const wire = JSON.stringify(f.messages);
  expect(wire).toContain("60 devices"); expect(wire).toContain("linux"); expect(wire).toContain("change +1200");
  expect(wire).toContain("Open incidents");
  expect(wire).not.toMatch(/CONTENT_SENTINEL|PRIVATE_DEVICE|private-dispatch-sentinel-32-bytes-long/);
  expect(JSON.stringify(logs.mock.calls)).not.toMatch(/CONTENT_SENTINEL|PRIVATE_DEVICE|private-dispatch-sentinel-32-bytes-long/);
});
test("ambiguous email failure is marked unknown and never automatically retried", async () => {
  const f = fixture(["opened"]);
  f.send.mockRejectedValue(new Error("CONTENT_SENTINEL"));
  await deliverFailureAlerts(f.config); await deliverFailureAlerts(f.config);
  expect(f.send).toHaveBeenCalledTimes(1); expect(f.finished).toEqual([{ id: 1, sent: false }]);
  expect(JSON.stringify(logs.mock.calls)).toContain("ops.failure_alert.unknown");
  expect(JSON.stringify(logs.mock.calls)).not.toContain("CONTENT_SENTINEL");
});
test("missing configuration never consumes outbox items", async () => {
  const f = fixture();
  for (const secret of [undefined, "", "x".repeat(31)]) {
    await deliverFailureAlerts({ ...f.config, FAILURE_ALERT_DISPATCH_SECRET: secret });
  }
  expect(f.fetch).not.toHaveBeenCalled(); expect(f.send).not.toHaveBeenCalled();
  expect(JSON.stringify(logs.mock.calls)).toContain("failure_alert_unconfigured");
});
test("RPC failure and malformed payload are visible and never emailed", async () => {
  const f = fixture();
  f.fetch.mockResolvedValueOnce(new Response(null, { status: 503 }));
  await expect(deliverFailureAlerts(f.config)).rejects.toThrow("failure_alert_dispatch_failed");
  f.fetch.mockResolvedValueOnce(Response.json({ id: 1, kind: "opened", payload: { keys: [{ ...metric, event: "CONTENT_SENTINEL" }] } }));
  await expect(deliverFailureAlerts(f.config)).rejects.toThrow("failure_alert_dispatch_failed");
  expect(f.send).not.toHaveBeenCalled();
  expect(JSON.stringify(logs.mock.calls)).toContain("ops.failure_alert.failed");
});
test("email timeout stays unknown even when its send completes late", async () => {
  vi.useFakeTimers();
  const f = fixture(["opened"]);
  let resolve!: (value: { messageId: string }) => void;
  f.send.mockImplementation(() => new Promise(done => { resolve = done; }));
  const delivery = deliverFailureAlerts(f.config);
  await vi.advanceTimersByTimeAsync(10001); await delivery;
  resolve({ messageId: "late" });
  await deliverFailureAlerts(f.config);
  expect(f.send).toHaveBeenCalledTimes(1); expect(f.finished).toEqual([{ id: 1, sent: false }]);
});
test("acknowledgment failure never resends an already attempted incident", async () => {
  const f = fixture(["opened"]), original = f.fetch.getMockImplementation()!;
  f.fetch.mockImplementation(async (input, init) => {
    if (new URL(new Request(input, init).url).pathname.endsWith("/finish")) return new Response(null, { status: 503 });
    return original(input, init);
  });
  await expect(deliverFailureAlerts(f.config)).rejects.toThrow("failure_alert_dispatch_failed");
  await deliverFailureAlerts(f.config);
  expect(f.send).toHaveBeenCalledTimes(1);
  expect(logs.mock.calls.map((call: unknown[]) => JSON.parse(String(call[0])))).toContainEqual(expect.objectContaining({ event: "ops.failure_alert.failed", stage: "ack" }));
});
test("redirects fail closed without sending mail or following the credential", async () => {
  const f = fixture();
  f.fetch.mockResolvedValueOnce(new Response(null, { status: 302, headers: { location: "https://untrusted.invalid" } }));
  await expect(deliverFailureAlerts(f.config)).rejects.toThrow("failure_alert_dispatch_failed");
  expect(f.fetch).toHaveBeenCalledTimes(1); expect(f.send).not.toHaveBeenCalled();
});
test("a bounded dispatch batch leaves the durable backlog for the next tick", async () => {
  const f = fixture(Array.from({ length: 15 }, () => "opened"));
  await deliverFailureAlerts(f.config); expect(f.send).toHaveBeenCalledTimes(10); expect(f.pending.length).toBe(5);
  await deliverFailureAlerts(f.config); expect(f.send).toHaveBeenCalledTimes(15); expect(f.pending.length).toBe(0);
});

test("current unregistered client codes retain their specific key without content", async () => {
  const f = fixture(["opened", "opened"]);
  f.pending[0]!.payload.keys = [{ ...metric, event: "api.provider.failed", error_code: "new_failure_code" }];
  f.pending[1]!.payload.keys = [{ ...metric, event: "unregistered:api.provider.failed/new_failure_code", error_code: "new_failure_code" }];
  await deliverFailureAlerts(f.config);
  expect(f.send).toHaveBeenCalledTimes(2);
  for (const message of f.messages) expect(message.text).toContain("unregistered:api.provider.failed/new_failure_code: 1200 rows");
  expect(JSON.stringify(f.messages)).not.toMatch(/CONTENT_SENTINEL|PRIVATE_DEVICE/);
});

test("legacy rows render once as a digest summary alongside ten current keys", async () => {
  const f = fixture([]);
  f.fetch.mockResolvedValueOnce(Response.json({ id: 10, kind: "digest", payload: {
    keys: Array.from({length: 10}, () => metric),
    legacy_uncoded: {...metric, event: "legacy_uncoded", error_code: "legacy_uncoded", rows_day: 120, devices_day: 20, versions: ["1.5.168+553", "1.5.198+583"]},
  } }));
  await deliverFailureAlerts(f.config);
  expect(f.send).toHaveBeenCalledTimes(1);
  expect(f.messages[0]!.subject).toBe("UnboundChat failures: digest");
  expect(f.messages[0]!.text).toContain("legacy_uncoded: 120 rows, 20 devices (24h); versions 1.5.168+553, 1.5.198+583.");
  expect(f.messages[0]!.text!.match(/legacy_uncoded/g)).toHaveLength(1);
  expect(JSON.stringify(f.messages)).not.toMatch(/CONTENT_SENTINEL|PRIVATE_DEVICE/);
});

test("legacy metrics in incident payloads fail visibly before sending mail", async () => {
  const f = fixture([]);
  const legacy = {...metric, event: "legacy_uncoded", error_code: "legacy_uncoded"};
  for (const payload of [{keys: [legacy]}, {keys: [], legacy_uncoded: legacy}, {keys: [], open_incidents: [legacy]}]) {
    f.fetch.mockResolvedValueOnce(Response.json({ id: 1, kind: "opened", payload }));
    await expect(deliverFailureAlerts(f.config)).rejects.toThrow("failure_alert_dispatch_failed");
  }
  expect(f.send).not.toHaveBeenCalled();
  expect(logs.mock.calls.map((call: unknown[]) => JSON.parse(String(call[0]))))
    .toContainEqual(expect.objectContaining({event: "ops.failure_alert.failed", stage: "validate"}));
});

test("budget summary renders only the bounded count and registered top keys", async () => {
  const f = fixture([]);
  f.fetch.mockResolvedValueOnce(Response.json({ id: 10, kind: "summary", payload: { keys: [metric], alert_count: 93 } }));
  await deliverFailureAlerts(f.config);
  expect(f.send).toHaveBeenCalledTimes(1);
  expect(f.messages[0]!.text).toContain("93 more alerts — see admin");
  expect(f.messages[0]!.text).toContain("60 devices");
  expect(f.finished).toEqual([{ id: 10, sent: true }]);
});

test("oversized, empty and invalid JSON dispatcher responses fail before email", async () => {
  const f = fixture();
  for (const response of [
    new Response("x".repeat(262145)), new Response(null), new Response("CONTENT_SENTINEL"),
  ]) {
    f.fetch.mockResolvedValueOnce(response);
    await expect(deliverFailureAlerts(f.config)).rejects.toThrow("failure_alert_dispatch_failed");
  }
  expect(f.send).not.toHaveBeenCalled();
  expect(f.finished).toEqual([]);
  expect(logs.mock.calls.map((call: unknown[]) => JSON.parse(String(call[0]))))
    .toContainEqual(expect.objectContaining({ event: "ops.failure_alert.failed", stage: "claim" }));
  expect(JSON.stringify(logs.mock.calls)).not.toContain("CONTENT_SENTINEL");
});


test("scheduled job alerts use fixed registry tokens and omit arbitrary cron content", async () => {
  const f = fixture(["opened"]);
  f.pending[0]!.payload.keys = [{ ...metric, source: "scheduled_job",
    event: "scheduled.unboundchat_engagement_retention_v1.failed", error_code: "scheduled_job_late",
    rows_hour: 1, rows_day: 1, devices_hour: 0, devices_day: 0 }];
  await deliverFailureAlerts(f.config);
  expect(f.send).toHaveBeenCalledTimes(1);
  const wire = JSON.stringify(f.messages);
  expect(wire).toContain("scheduled_job_late: unhealthy");
  expect(wire).not.toMatch(/CONTENT_SENTINEL|PRIVATE_DEVICE|devices/);
  expect(JSON.stringify(logs.mock.calls)).toContain("ops.failure_alert.ok");
});

test("scheduled job alerts reject unknown job names and codes", async () => {
  for (const change of [{ event: "scheduled.CONTENT_SENTINEL.failed" }, { error_code: "CONTENT_SENTINEL" }]) {
    const f = fixture(["opened"]);
    f.pending[0]!.payload.keys = [{ ...metric, source: "scheduled_job",
      event: "scheduled.unboundchat_engagement_retention_v1.failed", error_code: "scheduled_job_late", ...change }];
    await expect(deliverFailureAlerts(f.config)).rejects.toThrow("failure_alert_dispatch_failed");
    expect(f.send).not.toHaveBeenCalled();
    expect(JSON.stringify(logs.mock.calls)).toContain("ops.failure_alert.failed");
    expect(JSON.stringify(logs.mock.calls)).not.toContain("CONTENT_SENTINEL");
  }
});
