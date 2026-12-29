// SPDX-License-Identifier: MIT
import { afterEach, describe, expect, it, vi } from "vitest";
import { FcmClient, parseFcmCredentialRevision } from "../src/fcm";
import { buildWakePayload } from "../src/push";
import { serviceAccountJson, testFid } from "./fcm-test-helpers";

const oauth = "https://oauth2.googleapis.com/token";
const payload = buildWakePayload({
  gatewayId: "gateway-cutover",
  channelId: "channel-cutover",
  eventId: "event-cutover",
  sequence: 1,
});
function deferred<T>() {
  let resolve!: (value: T) => void;
  const promise = new Promise<T>((done) => {
    resolve = done;
  });
  return { promise, resolve };
}
function accessToken(value = "synthetic-oauth") {
  return Response.json({ access_token: value, expires_in: 3600 });
}
function settledOutcome(
  outcome: "configuration" | "success" | "transient",
  messageDispatched: boolean,
) {
  return { outcome, messageDispatched, ioSettlement: "settled" };
}
function unknownTransient(messageDispatched: boolean) {
  return {
    outcome: "transient",
    messageDispatched,
    ioSettlement: "unknown",
    whenSettled: expect.any(Promise),
    observeSettlement: expect.any(Function),
  };
}
function heldJson(value: unknown) {
  const entered = deferred<void>();
  const released = deferred<void>();
  let sent = false;
  const body = new ReadableStream<Uint8Array>({
    async pull(controller) {
      if (sent) return;
      sent = true;
      entered.resolve();
      await released.promise;
      controller.enqueue(new TextEncoder().encode(JSON.stringify(value)));
      controller.close();
    },
  }, { highWaterMark: 0 });
  return { entered, released, body };
}

afterEach(() => vi.restoreAllMocks());

describe("FCM credential revision fence", () => {
  it.each([
    undefined,
    null,
    1,
    "",
    "0",
    "01",
    "-1",
    "1.0",
    "1e0",
    " 1",
    "1000000000",
  ])(
    "rejects absent or noncanonical revision %s before network or target classification",
    async (revision) => {
      const fetcher = vi.fn(async () => accessToken());
      const client = new FcmClient({
        serviceAccountJson: await serviceAccountJson(),
        credentialRevision: revision,
        fetcher,
      });
      expect(parseFcmCredentialRevision(revision)).toBeNull();
      expect(await client.send(testFid, payload)).toEqual(
        settledOutcome("configuration", false),
      );
      expect(await client.send("invalid-fid", payload)).toEqual(
        settledOutcome("configuration", false),
      );
      expect(fetcher).not.toHaveBeenCalled();
    },
  );

  it("reuses a warm same-revision token but starts new OAuth after explicit supersession", async () => {
    const source = await serviceAccountJson();
    let oauthCalls = 0;
    const authorization: string[] = [];
    const fetcher = async (input: RequestInfo | URL, init?: RequestInit) => {
      const request = new Request(input, init);
      if (request.url === oauth) {
        return accessToken(`synthetic-${++oauthCalls}`);
      }
      authorization.push(request.headers.get("authorization")!);
      return Response.json({ name: "accepted" });
    };
    const old = new FcmClient({
      serviceAccountJson: source,
      credentialRevision: "1",
      fetcher,
    });
    expect(await old.send(testFid, payload)).toEqual(
      settledOutcome("success", true),
    );
    expect(await old.send(testFid, payload)).toEqual(
      settledOutcome("success", true),
    );
    old.invalidate();
    expect(await old.send(testFid, payload)).toEqual(
      settledOutcome("configuration", false),
    );
    const current = new FcmClient({
      serviceAccountJson: source,
      credentialRevision: "999999999",
      fetcher,
    });
    expect(await current.send(testFid, payload)).toEqual(
      settledOutcome("success", true),
    );
    expect(oauthCalls).toBe(2);
    expect(authorization).toEqual([
      "Bearer synthetic-1",
      "Bearer synthetic-1",
      "Bearer synthetic-2",
    ]);
    expect(parseFcmCredentialRevision("999999999")).toBe(999999999);
  });

  it("clears a warm cache when admission pauses and reacquires OAuth after resume", async () => {
    let current = true;
    let oauthCalls = 0;
    const client = new FcmClient({
      serviceAccountJson: await serviceAccountJson(),
      credentialRevision: "1",
      isCurrent: () => current,
      fetcher: async (input) =>
        String(input) === oauth
          ? (oauthCalls++, accessToken())
          : Response.json({ name: "accepted" }),
    });
    expect(await client.send(testFid, payload)).toEqual(
      settledOutcome("success", true),
    );
    current = false;
    expect(await client.send(testFid, payload)).toEqual(
      settledOutcome("configuration", false),
    );
    current = true;
    expect(await client.send(testFid, payload)).toEqual(
      settledOutcome("success", true),
    );
    expect(oauthCalls).toBe(2);
  });

  it("sanitizes a failing trusted guard and makes no request", async () => {
    const fetcher = vi.fn(async () => accessToken());
    const client = new FcmClient({
      serviceAccountJson: await serviceAccountJson(),
      credentialRevision: "1",
      fetcher,
      isCurrent: () => {
        throw new Error("synthetic-private-diagnostic");
      },
    });
    expect(await client.send(testFid, payload)).toEqual(
      settledOutcome("configuration", false),
    );
    expect(fetcher).not.toHaveBeenCalled();
  });

  it.each(["import", "sign"] as const)(
    "fences supersession while JWT %s is awaiting completion",
    async (stage) => {
      const source = await serviceAccountJson();
      const entered = deferred<void>();
      const released = deferred<void>();
      if (stage === "sign") {
        const original = crypto.subtle.sign.bind(crypto.subtle);
        vi.spyOn(crypto.subtle, "sign").mockImplementation(
          async (algorithm, key, data) => {
            const result = await original(algorithm, key, data);
            entered.resolve();
            await released.promise;
            return result;
          },
        );
      } else {
        const original = crypto.subtle.importKey.bind(crypto.subtle);
        vi.spyOn(crypto.subtle, "importKey").mockImplementation(
          async (...args: Parameters<SubtleCrypto["importKey"]>) => {
            const result = await original(...args);
            entered.resolve();
            await released.promise;
            return result;
          },
        );
      }
      const fetcher = vi.fn(async () => accessToken());
      const client = new FcmClient({
        serviceAccountJson: source,
        credentialRevision: "1",
        fetcher,
      });
      const pending = client.send(testFid, payload);
      await entered.promise;
      client.invalidate();
      released.resolve();
      expect(await pending).toEqual(settledOutcome("configuration", false));
      expect(fetcher).not.toHaveBeenCalled();
      expect(await client.send(testFid, payload)).toEqual(
        settledOutcome("configuration", false),
      );
    },
  );

  it("cannot cache a late OAuth response into either superseded or replacement client", async () => {
    const source = await serviceAccountJson();
    const entered = deferred<void>();
    const released = deferred<Response>();
    let oldMessages = 0;
    const old = new FcmClient({
      serviceAccountJson: source,
      credentialRevision: "1",
      fetcher: async (input) => {
        if (String(input) === oauth) {
          entered.resolve();
          return released.promise;
        }
        oldMessages++;
        return Response.json({ name: "accepted" });
      },
    });
    const pending = old.send(testFid, payload);
    await entered.promise;
    old.invalidate();
    let newOauth = 0;
    const current = new FcmClient({
      serviceAccountJson: source,
      credentialRevision: "2",
      fetcher: async (input) =>
        String(input) === oauth
          ? (newOauth++, accessToken("new-synthetic"))
          : Response.json({ name: "accepted" }),
    });
    expect(await current.send(testFid, payload)).toEqual(
      settledOutcome("success", true),
    );
    released.resolve(accessToken("old-synthetic"));
    expect(await pending).toEqual(settledOutcome("configuration", false));
    expect(await old.send(testFid, payload)).toEqual(
      settledOutcome("configuration", false),
    );
    expect(await current.send(testFid, payload)).toEqual(
      settledOutcome("success", true),
    );
    expect(oldMessages).toBe(0);
    expect(newOauth).toBe(1);
  });

  it.each(["held", "rejected"] as const)(
    "retains unknown I/O when stale OAuth body cancellation is %s",
    async (cancellation) => {
      const entered = deferred<void>();
      const response = deferred<Response>();
      const cancelEntered = deferred<void>();
      const cancelReleased = deferred<void>();
      let cancelFinished = false;
      const body = new ReadableStream<Uint8Array>({
        async cancel() {
          cancelEntered.resolve();
          if (cancellation === "rejected") {
            throw new Error("synthetic-cancel-failure");
          }
          await cancelReleased.promise;
          cancelFinished = true;
        },
      }, { highWaterMark: 0 });
      const fetcher = vi.fn(async () => {
        entered.resolve();
        return response.promise;
      });
      const client = new FcmClient({
        serviceAccountJson: await serviceAccountJson(),
        credentialRevision: "1",
        requestTimeoutMs: 30,
        fetcher,
      });
      const pending = client.send(testFid, payload);
      await entered.promise;
      client.invalidate();
      response.resolve(new Response(body));
      await cancelEntered.promise;
      const result = await pending;
      expect(result).toEqual(unknownTransient(false));
      let settled = false;
      result.observeSettlement!(() => {
        settled = true;
      });
      expect(settled).toBe(false);
      expect(cancelFinished).toBe(false);
      expect(fetcher).toHaveBeenCalledTimes(1);
      cancelReleased.resolve();
      if (cancellation === "held") {
        await result.whenSettled;
        expect(cancelFinished).toBe(true);
        expect(settled).toBe(true);
      } else {
        await Promise.resolve();
        expect(cancelFinished).toBe(false);
        expect(settled).toBe(false);
      }
      expect(await client.send(testFid, payload)).toEqual(
        settledOutcome("configuration", false),
      );
      expect(fetcher).toHaveBeenCalledTimes(1);
    },
  );

  it("retains unknown I/O when an already launched stale OAuth fetch times out", async () => {
    const entered = deferred<void>();
    const response = deferred<Response>();
    const fetcher = vi.fn(async () => {
      entered.resolve();
      return response.promise;
    });
    const client = new FcmClient({
      serviceAccountJson: await serviceAccountJson(),
      credentialRevision: "1",
      requestTimeoutMs: 30,
      fetcher,
    });
    const pending = client.send(testFid, payload);
    await entered.promise;
    client.invalidate();
    const result = await pending;
    expect(result).toEqual(unknownTransient(false));
    let settled = false;
    result.observeSettlement!(() => {
      settled = true;
    });
    expect(settled).toBe(false);
    expect(fetcher).toHaveBeenCalledTimes(1);
    response.resolve(accessToken());
    await result.whenSettled;
    expect(settled).toBe(true);
    expect(await client.send(testFid, payload)).toEqual(
      settledOutcome("configuration", false),
    );
    expect(fetcher).toHaveBeenCalledTimes(1);
  });

  it("retains unknown I/O when a stale OAuth body read times out", async () => {
    const entered = deferred<void>();
    const cancelReleased = deferred<void>();
    let cancelFinished = false;
    const body = new ReadableStream<Uint8Array>({
      pull() {
        entered.resolve();
      },
      async cancel() {
        await cancelReleased.promise;
        cancelFinished = true;
      },
    }, { highWaterMark: 0 });
    const fetcher = vi.fn(async () => new Response(body));
    const client = new FcmClient({
      serviceAccountJson: await serviceAccountJson(),
      credentialRevision: "1",
      requestTimeoutMs: 30,
      fetcher,
    });
    const pending = client.send(testFid, payload);
    await entered.promise;
    client.invalidate();
    const result = await pending;
    expect(result).toEqual(unknownTransient(false));
    let settled = false;
    result.observeSettlement!(() => {
      settled = true;
    });
    expect(settled).toBe(false);
    expect(cancelFinished).toBe(false);
    expect(fetcher).toHaveBeenCalledTimes(1);
    cancelReleased.resolve();
    await result.whenSettled;
    expect(cancelFinished).toBe(true);
    expect(settled).toBe(true);
    expect(await client.send(testFid, payload)).toEqual(
      settledOutcome("configuration", false),
    );
    expect(fetcher).toHaveBeenCalledTimes(1);
  });

  it("checks admission after reading an OAuth body before caching or sending", async () => {
    const held = heldJson({ access_token: "late-synthetic", expires_in: 3600 });
    let current = true;
    let oauthCalls = 0;
    let messages = 0;
    const client = new FcmClient({
      serviceAccountJson: await serviceAccountJson(),
      credentialRevision: "1",
      isCurrent: () => current,
      fetcher: async (input) => {
        if (String(input) === oauth) {
          return ++oauthCalls === 1 ? new Response(held.body) : accessToken();
        }
        messages++;
        return Response.json({ name: "accepted" });
      },
    });
    const pending = client.send(testFid, payload);
    await held.entered.promise;
    current = false;
    held.released.resolve();
    expect(await pending).toEqual(settledOutcome("configuration", false));
    expect(messages).toBe(0);
    current = true;
    expect(await client.send(testFid, payload)).toEqual(
      settledOutcome("success", true),
    );
    expect(oauthCalls).toBe(2);
  });

  it.each([200, 400, 429, 503])(
    "never publishes stale provider status %s or its backoff/target signal",
    async (status) => {
      const entered = deferred<void>();
      const released = deferred<Response>();
      const client = new FcmClient({
        serviceAccountJson: await serviceAccountJson(),
        credentialRevision: "1",
        fetcher: async (input) => {
          if (String(input) === oauth) return accessToken();
          entered.resolve();
          return released.promise;
        },
      });
      const pending = client.send(testFid, payload);
      await entered.promise;
      client.invalidate();
      released.resolve(
        Response.json({ error: { details: [{ errorCode: "UNREGISTERED" }] } }, {
          status,
          headers: { "retry-after": "900" },
        }),
      );
      const result = await pending;
      expect(result).toEqual(unknownTransient(true));
      await result.whenSettled;
      let settled = false;
      result.observeSettlement!(() => {
        settled = true;
      });
      expect(settled).toBe(true);
    },
  );

  it.each([200, 400, 429])(
    "rechecks after consuming a held provider body for status %s",
    async (status) => {
      const held = heldJson({
        error: { details: [{ errorCode: "UNREGISTERED" }] },
      });
      let current = true;
      const client = new FcmClient({
        serviceAccountJson: await serviceAccountJson(),
        credentialRevision: "1",
        isCurrent: () => current,
        fetcher: async (input) =>
          String(input) === oauth ? accessToken() : new Response(held.body, {
            status,
            headers: { "retry-after": "900" },
          }),
      });
      const pending = client.send(testFid, payload);
      await held.entered.promise;
      current = false;
      held.released.resolve();
      expect(await pending).toEqual(settledOutcome("transient", true));
    },
  );
});
