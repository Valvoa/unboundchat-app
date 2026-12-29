// SPDX-License-Identifier: MIT
import { afterEach, describe, expect, it, vi } from "vitest";
import { FcmClient } from "../src/fcm";
import { buildWakePayload } from "../src/push";
import { serviceAccountJson, testFid } from "./fcm-test-helpers";

const oauth = "https://oauth2.googleapis.com/token";
const payload = buildWakePayload({
  gatewayId: "gateway-auth",
  channelId: "channel-auth",
  eventId: "event-auth",
  sequence: 1,
});
function token(value: string) {
  return Response.json({ access_token: value, expires_in: 3600 });
}
function refused() {
  return Response.json({ error: { status: "UNAUTHENTICATED" } }, { status: 401 });
}
function deferred<T>() {
  let resolve!: (value: T) => void;
  const promise = new Promise<T>((done) => { resolve = done; });
  return { promise, resolve };
}
function settled(outcome: "success" | "configuration" | "transient") {
  return { outcome, messageDispatched: true, ioSettlement: "settled" };
}

afterEach(() => vi.restoreAllMocks());

describe("FCM same-revision authentication recovery", () => {
  it("replaces a rejected warm token once, preserving the exact wake and caching recovery", async () => {
    const logs = vi.spyOn(console, "log").mockImplementation(() => {});
    let grants = 0;
    const messages: Request[] = [];
    const client = new FcmClient({
      credentialRevision: "1",
      serviceAccountJson: await serviceAccountJson(),
      fetcher: async (input, init) => {
        const request = new Request(input, init);
        if (request.url === oauth) return token(`synthetic-${++grants}`);
        messages.push(request);
        return messages.length === 2 ? refused() : Response.json({ name: "accepted" });
      },
    });
    expect(await client.send(testFid, payload)).toEqual(settled("success"));
    expect(await client.send(testFid, payload)).toEqual(settled("success"));
    expect(await client.send(testFid, payload)).toEqual(settled("success"));
    expect(grants).toBe(2);
    expect(messages.map(request => request.headers.get("authorization"))).toEqual([
      "Bearer synthetic-1", "Bearer synthetic-1", "Bearer synthetic-2", "Bearer synthetic-2",
    ]);
    expect(new Set(await Promise.all(messages.map(request => request.text()))).size).toBe(1);
    const events = logs.mock.calls.map(([line]) => JSON.parse(String(line)));
    const rejection = events.find(event => event.errorCode === "fcm_auth_refused");
    expect(rejection).toMatchObject({
      event: "push.fcmAuth.degraded", errorType: "AuthenticationError",
      status: 401, reauthorize: true, evicted: true,
    });
    expect(events).toContainEqual(expect.objectContaining({
      event: "push.fcm.ok", operationId: rejection.operationId,
      outcome: "success", ioSettlement: "settled", elapsedMs: expect.any(Number),
    }));
    expect(JSON.stringify(events)).not.toMatch(/synthetic-|Bearer|gateway-auth|channel-auth|event-auth/);
  });

  it("bounds repeated 401s to one retry, evicts the second token and never retires the target", async () => {
    const logs = vi.spyOn(console, "log").mockImplementation(() => {});
    let grants = 0;
    let messages = 0;
    const client = new FcmClient({
      credentialRevision: "1", serviceAccountJson: await serviceAccountJson(),
      fetcher: async (input) => {
        if (String(input) === oauth) return token(`synthetic-${++grants}`);
        messages++;
        // An authentication response cannot authorize target deletion.
        return Response.json({ error: { details: [{ errorCode: "UNREGISTERED" }] } }, { status: 401 });
      },
    });
    expect(await client.send(testFid, payload)).toEqual(settled("configuration"));
    expect(grants).toBe(2);
    expect(messages).toBe(2);
    expect(await client.send(testFid, payload)).toEqual(settled("configuration"));
    expect(grants).toBe(4);
    expect(messages).toBe(4);
    const events = logs.mock.calls.map(([line]) => JSON.parse(String(line)));
    expect(events).toContainEqual(expect.objectContaining({
      event: "push.fcmAuth.degraded", reauthorize: false, evicted: true,
      errorType: "AuthenticationError", errorCode: "fcm_auth_refused",
    }));
    expect(events).toContainEqual(expect.objectContaining({
      event: "push.fcm.degraded", outcome: "configuration",
      errorCode: "fcm_configuration_refused", errorType: "FcmDeliveryError",
    }));
  });

  it("does not evict a newer cached token when a concurrent old-token 401 arrives late", async () => {
    const logs = vi.spyOn(console, "log").mockImplementation(() => {});
    const lateEntered = deferred<void>();
    const lateResponse = deferred<Response>();
    let grants = 0;
    let messages = 0;
    const authorizations: (string | null)[] = [];
    const client = new FcmClient({
      credentialRevision: "1", serviceAccountJson: await serviceAccountJson(),
      fetcher: async (input, init) => {
        if (String(input) === oauth) return token(`synthetic-${++grants}`);
        authorizations.push(new Headers(init?.headers).get("authorization"));
        if (++messages === 2) {
          lateEntered.resolve();
          return lateResponse.promise;
        }
        return messages === 3 ? refused() : Response.json({ name: "accepted" });
      },
    });
    expect(await client.send(testFid, payload)).toEqual(settled("success"));
    const late = client.send(testFid, payload);
    await lateEntered.promise;
    try {
      expect(await client.send(testFid, payload)).toEqual(settled("success"));
    } finally { lateResponse.resolve(refused()); }
    expect(await late).toEqual(settled("success"));
    expect(await client.send(testFid, payload)).toEqual(settled("success"));
    expect(grants).toBe(2);
    expect(authorizations).toEqual([
      "Bearer synthetic-1", "Bearer synthetic-1", "Bearer synthetic-1",
      "Bearer synthetic-2", "Bearer synthetic-2", "Bearer synthetic-2",
    ]);
    expect(logs.mock.calls.map(([line]) => JSON.parse(String(line)))).toContainEqual(
      expect.objectContaining({ event: "push.fcmAuth.degraded", evicted: false }),
    );
  });

  it.each([400, 403, 404, 408, 429, 503])("does not reauthorize or evict on HTTP %s", async status => {
    vi.spyOn(console, "log").mockImplementation(() => {});
    let grants = 0;
    let messages = 0;
    const client = new FcmClient({
      credentialRevision: "1", serviceAccountJson: await serviceAccountJson(),
      fetcher: async input => {
        if (String(input) === oauth) return token(`synthetic-${++grants}`);
        messages++;
        return new Response(null, { status });
      },
    });
    await client.send(testFid, payload);
    await client.send(testFid, payload);
    expect(grants).toBe(1);
    expect(messages).toBe(2);
  });

  it.each([400, 503])("returns a failed recovery grant's HTTP %s outcome without another message", async status => {
    const logs = vi.spyOn(console, "log").mockImplementation(() => {});
    let grants = 0;
    let messages = 0;
    const client = new FcmClient({
      credentialRevision: "1", serviceAccountJson: await serviceAccountJson(),
      fetcher: async input => {
        if (String(input) === oauth) return ++grants === 1 ? token("synthetic") : new Response(null, { status });
        messages++;
        return refused();
      },
    });
    const result = await client.send(testFid, payload);
    expect(result).toMatchObject(settled(status === 400 ? "configuration" : "transient"));
    expect(grants).toBe(2);
    expect(messages).toBe(1);
    expect(logs.mock.calls.map(([line]) => JSON.parse(String(line)))).toContainEqual(
      expect.objectContaining({ event: "push.fcm.degraded", outcome: result.outcome,
        errorType: "FcmDeliveryError", errorCode: expect.any(String) }),
    );
  });

  it("fences a recovery grant superseded while in flight", async () => {
    vi.spyOn(console, "log").mockImplementation(() => {});
    const entered = deferred<void>();
    const released = deferred<Response>();
    let grants = 0;
    let messages = 0;
    const client = new FcmClient({
      credentialRevision: "1", serviceAccountJson: await serviceAccountJson(),
      fetcher: async input => {
        if (String(input) === oauth) {
          if (++grants === 1) return token("synthetic-old");
          entered.resolve();
          return released.promise;
        }
        messages++;
        return refused();
      },
    });
    const pending = client.send(testFid, payload);
    await entered.promise;
    client.invalidate();
    released.resolve(token("synthetic-new"));
    expect(await pending).toEqual(settled("configuration"));
    expect(messages).toBe(1);
    expect(await client.send(testFid, payload)).toEqual({
      outcome: "configuration", messageDispatched: false, ioSettlement: "settled",
    });
    expect(grants).toBe(2);
  });

  it("does not reauthorize after admission changes while consuming the 401 body", async () => {
    vi.spyOn(console, "log").mockImplementation(() => {});
    const entered = deferred<void>();
    const released = deferred<void>();
    let current = true;
    let grants = 0;
    const client = new FcmClient({
      credentialRevision: "1", serviceAccountJson: await serviceAccountJson(),
      isCurrent: () => current,
      fetcher: async input => {
        if (String(input) === oauth) return token(`synthetic-${++grants}`);
        return new Response(new ReadableStream<Uint8Array>({
          async pull(controller) {
            entered.resolve();
            await released.promise;
            controller.close();
          },
        }, { highWaterMark: 0 }), { status: 401 });
      },
    });
    const pending = client.send(testFid, payload);
    await entered.promise;
    current = false;
    released.resolve();
    expect(await pending).toEqual(settled("transient"));
    expect(grants).toBe(1);
  });

  it("evicts a rejected token but forbids retry while 401 body cancellation is unknown", async () => {
    const logs = vi.spyOn(console, "log").mockImplementation(() => {});
    const cancelReleased = deferred<void>();
    let grants = 0;
    let messages = 0;
    const client = new FcmClient({
      credentialRevision: "1", serviceAccountJson: await serviceAccountJson(), requestTimeoutMs: 30,
      fetcher: async input => {
        if (String(input) === oauth) return token(`synthetic-${++grants}`);
        if (++messages > 1) return Response.json({ name: "accepted" });
        return new Response(new ReadableStream<Uint8Array>({
          start(controller) { controller.enqueue(new Uint8Array(20_000)); },
          cancel() { return cancelReleased.promise; },
        }), { status: 401 });
      },
    });
    const result = await client.send(testFid, payload);
    expect(result).toMatchObject({ outcome: "transient", messageDispatched: true, ioSettlement: "unknown" });
    expect(grants).toBe(1);
    expect(messages).toBe(1);
    expect(logs.mock.calls.map(([line]) => JSON.parse(String(line)))).toContainEqual(
      expect.objectContaining({ event: "push.fcm.degraded", ioSettlement: "unknown", outcome: "transient" }),
    );
    cancelReleased.resolve();
    await result.whenSettled;
    expect(await client.send(testFid, payload)).toEqual(settled("success"));
    expect(grants).toBe(2);
  });

  it.each(["rejected", "timedOut"] as const)("keeps a %s retry transport unknown despite the first 401 response", async mode => {
    const logs = vi.spyOn(console, "log").mockImplementation(() => {});
    const lateResponse = deferred<Response>();
    let grants = 0;
    let messages = 0;
    const client = new FcmClient({
      credentialRevision: "1", serviceAccountJson: await serviceAccountJson(), requestTimeoutMs: 30,
      fetcher: async input => {
        if (String(input) === oauth) return token(`synthetic-${++grants}`);
        if (++messages === 1) return refused();
        if (mode === "rejected") throw new Error("synthetic-transport-error");
        return lateResponse.promise;
      },
    });
    const result = await client.send(testFid, payload);
    expect(result).toMatchObject({ outcome: "transient", messageDispatched: true, ioSettlement: "unknown" });
    expect(grants).toBe(2);
    expect(messages).toBe(2);
    expect(logs.mock.calls.map(([line]) => JSON.parse(String(line)))).toContainEqual(
      expect.objectContaining({ event: "push.fcm.degraded", ioSettlement: "unknown",
        errorType: "FcmDeliveryError", errorCode: "fcm_delivery_unavailable" }),
    );
    let settled = false;
    result.observeSettlement!(() => { settled = true; });
    expect(settled).toBe(false);
    if (mode === "timedOut") {
      lateResponse.resolve(Response.json({ name: "accepted" }));
      await result.whenSettled;
      expect(settled).toBe(true);
      expect(messages).toBe(2);
    }
  });
});
