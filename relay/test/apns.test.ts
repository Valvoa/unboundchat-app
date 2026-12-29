// SPDX-License-Identifier: MIT
import { describe, expect, it } from "vitest";
import { ApnsClient, type ApnsClientOptions } from "../src/apns";
import { buildWakePayload } from "../src/push";

const target = { token: "a1".repeat(16), environment: "sandbox" as const, topic: "net.unboundchat.app" };
const payload = buildWakePayload({ gatewayId: "gw-synthetic", channelId: "channel-synthetic", eventId: "event-synthetic", sequence: 1 });
function client(fetcher: typeof fetch, overrides: Partial<ApnsClientOptions> = {}) {
  return new ApnsClient({ environment: target.environment, topic: target.topic,
    configurationHash: "1".repeat(64), isCurrent: () => true,
    issue: async () => { const issuedAt = Date.now(); return { token: "head.claims.signature", issuedAt,
      reuseUntil: issuedAt + 40 * 60 * 1000, configurationHash: "1".repeat(64) }; },
    fetcher, ...overrides });
}
const context = () => ({ expiresAt: Date.now() + 60_000, requestId: crypto.randomUUID() });
describe("original-owned APNs wake transport", () => {
  it("sends the captured Apple target with original expiration, opaque wake and no content", async () => {
    const original = context();
    let calls = 0;
    const sender = client(async (input, init) => {
      calls++;
      expect(String(input)).toBe(`https://api.sandbox.push.apple.com/3/device/${target.token}`);
      expect(init?.method).toBe("POST"); expect(init?.redirect).toBe("error");
      expect(init?.signal).toBeInstanceOf(AbortSignal);
      const headers = new Headers(init?.headers);
      expect(headers.get("authorization")).toBe("bearer head.claims.signature");
      expect(headers.get("apns-topic")).toBe(target.topic);
      expect(headers.get("apns-id")).toBe(original.requestId);
      expect(headers.get("apns-expiration")).toBe(String(Math.floor(original.expiresAt / 1000)));
      expect(headers.get("apns-push-type")).toBe("alert"); expect(headers.get("apns-priority")).toBe("10");
      expect(headers.get("apns-collapse-id")).toMatch(/^[0-9a-f]{64}$/);
      expect(JSON.parse(String(init?.body))).toEqual({ aps: { alert: { title: "UnboundChat" }, sound: "default", "content-available": 1 },
        event_type: "unbound_relay_event", gateway_id: payload.gatewayId, channel_id: payload.channelId, event_id: payload.eventId, cursor: "1" });
      return new Response(null, { status: 200 });
    });
    expect(await sender.send(target, payload, "final", original)).toMatchObject({ outcome: "success", ioSettlement: "settled", messageDispatched: true });
    expect(calls).toBe(1); await sender.join();
  });
  it.each(["environment", "topic", "odd", "nonhex", "expired"])("refuses %s before physical dispatch", async kind => {
    let calls = 0, issues = 0;
    const sender = client(async () => { calls++; return new Response(null); },
      { issue: async () => { issues++; throw new Error("must_not_issue"); } });
    const changed = { ...target };
    if (kind === "environment") changed.environment = "production" as typeof changed.environment;
    if (kind === "topic") changed.topic = "foreign.example";
    if (kind === "odd") changed.token = "a".repeat(63);
    if (kind === "nonhex") changed.token = "z".repeat(64);
    expect(await sender.send(changed, payload, "final", { ...context(), ...(kind === "expired" ? { expiresAt: Date.now() - 1 } : {}) }))
      .toMatchObject({ outcome: "configuration", messageDispatched: false, ioSettlement: "settled" });
    expect(calls).toBe(0); expect(issues).toBe(0); await sender.join();
  });
  it("conserves target/body/expiry despite caller mutation while shared issuance is held", async () => {
    let release!: () => void;
    const held = new Promise<void>(resolve => { release = resolve; });
    const originalTarget = { ...target }, originalPayload = { ...payload }, originalContext = context();
    const expiresAt = originalContext.expiresAt;
    const sender = client(async (input, init) => {
      expect(String(input)).toContain(target.token);
      expect(new Headers(init?.headers).get("apns-expiration")).toBe(String(Math.floor(expiresAt / 1000)));
      expect(JSON.parse(String(init?.body)).event_id).toBe(payload.eventId);
      return new Response(null);
    }, { issue: async () => { await held; return { token: "head.claims.signature", issuedAt: Date.now(), reuseUntil: Date.now() + 10000, configurationHash: "1".repeat(64) }; } });
    const pending = sender.send(originalTarget, originalPayload, "final", originalContext);
    originalTarget.token = "bb".repeat(32); originalPayload.eventId = "foreign"; originalContext.expiresAt += 3600000;
    release(); expect(await pending).toMatchObject({ outcome: "success" }); await sender.join();
  });
  it.each([
    [410, { reason: "Unregistered", timestamp: 1 }, "permanent_invalid_target", undefined],
    [410, { reason: "Unregistered" }, "configuration", undefined],
    [410, { reason: "Unregistered", timestamp: Number.MAX_SAFE_INTEGER }, "configuration", undefined],
    [403, { reason: "ExpiredProviderToken" }, "configuration", undefined],
    [400, { reason: "DeviceTokenNotForTopic" }, "configuration", undefined],
    [429, { reason: "TooManyRequests" }, "transient", "job"],
    [429, { reason: "TooManyProviderTokenUpdates" }, "transient", "provider"],
    [503, { reason: "ServiceUnavailable" }, "transient", "provider"],
  ] as const)("classifies %s/%j without deleting uncertain targets", async (status, body, outcome, scope) => {
    const started = Date.now();
    const sender = client(async () => Response.json(body, { status }));
    const result = await sender.send(target, payload, "needs_input", context());
    expect(result).toMatchObject({ outcome, ioSettlement: "settled" });
    expect(result.outcome === "transient" ? result.scope : undefined).toBe(scope);
    if (outcome === "permanent_invalid_target") expect(result.invalidatedAt).toBe(1);
    else expect(result.invalidatedAt).toBeUndefined();
    if (scope === "provider" && result.outcome === "transient") expect(result.providerNotBefore).toBeGreaterThanOrEqual(started + (status === 503 ? 15 : 20) * 60 * 1000);
    await sender.join();
  });
  it("retains actual asynchronous raw body cancellation until the original close settles", async () => {
    let release!: () => void;
    let cancelCalled = 0;
    const held = new Promise<void>(resolve => { release = resolve; });
    const sender = client(async () => new Response(new ReadableStream<Uint8Array>({
      start(controller) { controller.enqueue(new Uint8Array(4097)); },
      cancel() { cancelCalled++; return held; },
    }), { status: 503 }), { requestTimeoutMs: 20 });
    try {
      const result = await sender.send(target, payload, "final", context());
      expect(result).toMatchObject({ outcome: "transient", ioSettlement: "unknown" });
      expect(cancelCalled).toBe(1);
      let joined = false; const join = sender.join().then(() => { joined = true; });
      await Promise.resolve(); expect(joined).toBe(false);
      release(); await result.whenSettled; await join; expect(joined).toBe(true);
    } finally { release(); }
  });
  it("joins original late headers and their raw cancel after foreground timeout", async () => {
    let headers!: (response: Response) => void, release!: () => void;
    const pending = new Promise<Response>(resolve => { headers = resolve; });
    const rawClose = new Promise<void>(resolve => { release = resolve; });
    const sender = client(() => pending, { requestTimeoutMs: 5 });
    try {
      const result = await sender.send(target, payload, "final", context());
      expect(result).toMatchObject({ outcome: "transient", ioSettlement: "unknown", messageDispatched: true });
      let joined = false;
      const join = sender.join().then(() => { joined = true; });
      headers(new Response(new ReadableStream<Uint8Array>({ cancel() { return rawClose; } }), { status: 200 }));
      await Promise.resolve(); await Promise.resolve(); expect(joined).toBe(false);
      release(); await result.whenSettled; await join; expect(joined).toBe(true);
    } finally { release(); headers(new Response(null)); }
  });
  it("retains failed original cancellation instead of returning clean shutdown", async () => {
    const sender = client(async () => new Response(new ReadableStream<Uint8Array>({
      start(controller) { controller.enqueue(new Uint8Array(4097)); },
      cancel() { return Promise.reject(new Error("synthetic_native_close_unknown")); },
    }), { status: 503 }));
    expect(await sender.send(target, payload, "final", context())).toMatchObject({ ioSettlement: "unknown" });
    await expect(sender.join()).rejects.toThrow("apns_native_settlement_unknown");
  });
  it("a synchronous dispatch-adapter failure is unknown and cannot certify clean disposal", async () => {
    const sender = client(() => { throw new Error("synthetic_dispatch_owner_unknown"); });
    expect(await sender.send(target, payload, "final", context())).toMatchObject({ outcome: "transient", ioSettlement: "unknown", messageDispatched: true });
    await expect(sender.join()).rejects.toThrow("apns_native_settlement_unknown");
  });
  it("close joins the original held shared issuance and never dispatches after admission closes", async () => {
    let release!: () => void, entered!: () => void, calls = 0;
    const held = new Promise<void>(resolve => { release = resolve; });
    const began = new Promise<void>(resolve => { entered = resolve; });
    const sender = client(async () => { calls++; return new Response(null); }, {
      issue: async () => { entered(); await held; const issuedAt = Date.now();
        return { token: "head.claims.signature", issuedAt, reuseUntil: issuedAt + 10000, configurationHash: "1".repeat(64) }; },
    });
    const pending = sender.send(target, payload, "final", context());
    await began;
    let joined = false;
    const joining = sender.join().then(() => { joined = true; });
    try {
      await Promise.resolve(); await Promise.resolve(); expect(joined).toBe(false);
      release();
      expect(await pending).toMatchObject({ outcome: "configuration", messageDispatched: false, ioSettlement: "settled" });
      await joining; expect(joined).toBe(true); expect(calls).toBe(0);
      expect(await sender.send(target, payload, "final", context())).toMatchObject({ outcome: "configuration", messageDispatched: false });
    } finally { release(); await pending; await joining; }
  });
  it("refuses a departed configuration after actual shared issuance before fetch", async () => {
    let current = true, calls = 0;
    const sender = client(async () => { calls++; return new Response(null); }, {
      isCurrent: () => current,
      issue: async () => { current = false; return { token: "head.claims.signature", issuedAt: Date.now(), reuseUntil: Date.now() + 10000, configurationHash: "1".repeat(64) }; },
    });
    expect(await sender.send(target, payload, "final", context())).toMatchObject({ outcome: "configuration", messageDispatched: false });
    expect(calls).toBe(0); await sender.join();
  });
});
