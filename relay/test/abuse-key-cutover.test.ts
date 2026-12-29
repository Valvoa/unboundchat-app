// SPDX-License-Identifier: MIT
import { env, runInDurableObject } from "cloudflare:test";
import { afterEach, describe, expect, it, vi } from "vitest";
import { createRelayWorker } from "../src/index";
import { abuseBucketName } from "../src/crypto";
import { PRE_AUTH_RATE_LIMIT } from "../src/limits";
const current = "synthetic-current-abuse-key-at-least32bytes",
  previous = "synthetic-previous-abuse-key-at-least32bytes";
const ip = "203.0.113.202", cutover = 2000000000;
function deferred<T>() {
  let resolve!: (value: T) => void;
  const promise = new Promise<T>((r) => {
    resolve = r;
  });
  return { promise, resolve };
}
function configured() {
  return {
    ...env,
    RELAY_ABUSE_KEY: current,
    RELAY_ABUSE_PREVIOUS_KEY: previous,
    RELAY_ABUSE_CUTOVER_AT: String(cutover),
  };
}
function request(path = "/v1/relay/gateways", includeIp = true) {
  return new Request("https://relay.test" + path, {
    method: path.includes("/purge") || path === "/relay/enroll"
      ? "POST"
      : "GET",
    headers: {
      ...(includeIp ? { "cf-connecting-ip": ip } : {}),
      authorization: "Bearer synthetic-wrong",
    },
  });
}
function fakeEnvironment(
  consume: (name: string) => Promise<unknown> | unknown,
) {
  const e = configured();
  Object.defineProperty(e, "ABUSE_GUARD", {
    value: {
      getByName(name: string) {
        return { consume: () => consume(name) };
      },
    },
  });
  return e;
}
const denied = { allowed: false, retryAfter: 9 },
  allowed = { allowed: true, retryAfter: 0 };
afterEach(() => vi.restoreAllMocks());
describe("ingress abuse key cutover", () => {
  it.each(
    [["/relay/enroll", "enroll"], ["/relay/media", "gateway_auth"]] as const,
  )("preserves %s family admission", async (path, family) => {
    vi.spyOn(Date, "now").mockReturnValue(cutover * 1000);
    const names: string[] = [];
    const e = fakeEnvironment((name) => {
      names.push(name);
      return allowed;
    });
    const req = request(path);
    req.headers.delete("authorization");
    expect((await createRelayWorker().fetch(req, e)).status).toBe(401);
    expect(names.sort()).toEqual(
      (await Promise.all([
        abuseBucketName(previous, family, ip),
        abuseBucketName(current, family, ip),
      ])).sort(),
    );
  });

  it.each([cutover - 1, cutover, cutover + 3599, cutover + 3600])(
    "uses exact authority buckets at second %s",
    async (now) => {
      vi.spyOn(Date, "now").mockReturnValue(now * 1000);
      const names: string[] = [];
      const e = fakeEnvironment((name) => {
        names.push(name);
        return allowed;
      });
      const worker = createRelayWorker(async () => ({
        ok: false as const,
        status: 401 as const,
        code: "unauthorized" as const,
      }));
      expect((await worker.fetch(request(), e)).status).toBe(401);
      const old = await abuseBucketName(previous, "app_auth", ip),
        fresh = await abuseBucketName(current, "app_auth", ip);
      expect(names.sort()).toEqual(
        (now < cutover ? [old] : now < cutover + 3600 ? [old, fresh] : [fresh])
          .sort(),
      );
    },
  );
  it("consumes both buckets even when both deny and returns maximum retryAfter", async () => {
    vi.spyOn(Date, "now").mockReturnValue(cutover * 1000);
    const calls: string[] = [];
    const e = fakeEnvironment((name) => {
      calls.push(name);
      return { allowed: false, retryAfter: calls.length === 1 ? 9 : 37 };
    });
    const r = await createRelayWorker().fetch(request(), e);
    expect(calls).toHaveLength(2);
    expect(new Set(calls).size).toBe(2);
    expect(r.status).toBe(429);
    expect(r.headers.get("retry-after")).toBe("37");
  });
  it.each(
    [
      "throw",
      "null",
      "missing",
      "string",
      "fraction",
      "negative",
      "extra",
      "allowed_wait",
    ] as const,
  )(
    "consumes the other authority on malformed or ambiguous %s outcome",
    async (mode) => {
      vi.spyOn(Date, "now").mockReturnValue(cutover * 1000);
      let calls = 0;
      const e = fakeEnvironment(() => {
        if (++calls === 2) return denied;
        switch (mode) {
          case "throw":
            throw new Error("synthetic-private-bucket-detail");
          case "null":
            return null;
          case "missing":
            return { allowed: true };
          case "string":
            return { allowed: "true", retryAfter: 0 };
          case "fraction":
            return { allowed: false, retryAfter: 1.5 };
          case "negative":
            return { allowed: false, retryAfter: -1 };
          case "extra":
            return { ...allowed, secret: "not-public" };
          case "allowed_wait":
            return { allowed: true, retryAfter: 1 };
        }
      });
      const r = await createRelayWorker().fetch(request(), e);
      expect(calls).toBe(2);
      expect(r.status).toBe(503);
      expect(await r.json()).toEqual({ error: "temporarily_unavailable" });
    },
  );
  it("waits for every authority before concluding denial or ambiguity", async () => {
    vi.spyOn(Date, "now").mockReturnValue(cutover * 1000);
    const entered = deferred<void>(), release = deferred<unknown>();
    let calls = 0, settled = false;
    const e = fakeEnvironment(() => {
      if (++calls === 1) return denied;
      entered.resolve();
      return release.promise;
    });
    const pending = createRelayWorker().fetch(request(), e).then((r) => {
      settled = true;
      return r;
    });
    await entered.promise;
    expect(calls).toBe(2);
    expect(settled).toBe(false);
    release.resolve(allowed);
    expect((await pending).status).toBe(429);
  });
  it.each(["configuration", "phase"] as const)(
    "does not admit a held consume after %s changes and never retries counts",
    async (change) => {
      const clock = vi.spyOn(Date, "now").mockReturnValue(cutover * 1000);
      const entered = deferred<void>(), release = deferred<unknown>();
      let calls = 0;
      const e = fakeEnvironment(() => {
        calls++;
        if (calls === 2) {
          entered.resolve();
          return release.promise;
        }
        return allowed;
      });
      const verifier = vi.fn(async () => ({
        ok: false as const,
        status: 401 as const,
        code: "unauthorized" as const,
      }));
      const pending = createRelayWorker(verifier).fetch(request(), e);
      await entered.promise;
      if (change === "phase") clock.mockReturnValue((cutover + 3600) * 1000);
      else e.RELAY_ABUSE_KEY += "-changed";
      release.resolve(allowed);
      expect((await pending).status).toBe(503);
      expect(calls).toBe(2);
      expect(verifier).not.toHaveBeenCalled();
    },
  );
  it.each(["configuration", "phase"] as const)(
    "rechecks a held hash before invoking any bucket after %s change",
    async (change) => {
      const clock = vi.spyOn(Date, "now").mockReturnValue((cutover - 1) * 1000);
      const entered = deferred<void>(), release = deferred<void>();
      const original = crypto.subtle.sign.bind(crypto.subtle);
      vi.spyOn(crypto.subtle, "sign").mockImplementation(async (...args) => {
        const signed = await original(...args);
        entered.resolve();
        await release.promise;
        return signed;
      });
      let calls = 0;
      const e = fakeEnvironment(() => {
        calls++;
        return allowed;
      });
      const pending = createRelayWorker().fetch(request(), e);
      await entered.promise;
      if (change === "phase") clock.mockReturnValue(cutover * 1000);
      else e.RELAY_ABUSE_CUTOVER_AT = String(cutover + 1);
      release.resolve();
      expect((await pending).status).toBe(503);
      expect(calls).toBe(0);
    },
  );
  it.each([{}, { RELAY_ABUSE_PREVIOUS_KEY: "" }, {
    RELAY_ABUSE_PREVIOUS_KEY: current,
  }, { RELAY_ABUSE_CUTOVER_AT: "02000000000" }])(
    "fails closed on invalid overlap configuration %#",
    async (changes) => {
      vi.spyOn(Date, "now").mockReturnValue(cutover * 1000);
      let calls = 0;
      const e = fakeEnvironment(() => {
        calls++;
        return allowed;
      });
      Object.assign(e, changes);
      if (Object.keys(changes).length === 0) {
        Reflect.deleteProperty(
          e,
          "RELAY_ABUSE_CUTOVER_AT",
        );
      }
      expect((await createRelayWorker().fetch(request(), e)).status).toBe(503);
      expect(calls).toBe(0);
    },
  );
  it("preserves missing-IP bucket handling and service deletion failure response", async () => {
    vi.spyOn(Date, "now").mockReturnValue(cutover * 1000);
    const names: string[] = [];
    const e = fakeEnvironment((name) => {
      names.push(name);
      return allowed;
    });
    const worker = createRelayWorker(async () => ({
      ok: false as const,
      status: 401 as const,
      code: "unauthorized" as const,
    }));
    expect((await worker.fetch(request("/v1/relay/gateways", false), e)).status)
      .toBe(401);
    expect(names.sort()).toEqual(
      (await Promise.all([
        abuseBucketName(previous, "app_auth", null),
        abuseBucketName(current, "app_auth", null),
      ])).sort(),
    );
    names.length = 0;
    expect(
      (await worker.fetch(
        request(
          "/internal/v1/accounts/11111111-1111-4111-8111-111111111111/purge",
        ),
        e,
      )).status,
    ).toBe(401);
    expect(names.sort()).toEqual(
      (await Promise.all([
        abuseBucketName(previous, "service_delete_failure", ip),
        abuseBucketName(current, "service_delete_failure", ip),
      ])).sort(),
    );
  });
  it("keeps a saturated old real bucket authoritative while consuming a new bucket", async () => {
    // Seed the actual existing fixed-window DO; no schema or counter reset.
    const now = Date.now(),
      seconds = Math.floor(now / 1000),
      e = { ...configured(), RELAY_ABUSE_CUTOVER_AT: String(seconds) };
    vi.spyOn(Date, "now").mockReturnValue(now);
    Object.defineProperty(e, "ABUSE_GUARD", {
      value: {
        getByName(name: string) {
          return {
            consume: (input: { limit: number; windowMs: number }) =>
              env.ABUSE_GUARD.getByName(name).consume({ ...input, now }),
          };
        },
      },
    });
    const uniqueIp = "203.0.113.203";
    const oldName = await abuseBucketName(previous, "app_auth", uniqueIp),
      newName = await abuseBucketName(current, "app_auth", uniqueIp);
    const old = env.ABUSE_GUARD.getByName(oldName),
      fresh = env.ABUSE_GUARD.getByName(newName);
    const start = Math.floor(now / 60000) * 60000;
    await runInDurableObject(old, async (_instance, state) => {
      await state.storage.put("window", {
        windowStart: start,
        expiresAt: start + 60000,
        requestCount: PRE_AUTH_RATE_LIMIT,
      });
    });
    const response = await createRelayWorker(async () => ({
      ok: false as const,
      status: 401 as const,
      code: "unauthorized" as const,
    })).fetch(
      new Request("https://relay.test/v1/relay/gateways", {
        headers: {
          authorization: "Bearer wrong",
          "cf-connecting-ip": uniqueIp,
        },
      }),
      e,
    );
    expect(response.status).toBe(429);
    await runInDurableObject(fresh, async (_instance, state) => {
      expect(await state.storage.get("window")).toMatchObject({
        requestCount: 1,
      });
    });
    // A newly constructed worker retains the same authority, not a fresh counter.
    expect(
      (await createRelayWorker(async () => ({
        ok: false as const,
        status: 401 as const,
        code: "unauthorized" as const,
      })).fetch(
        new Request("https://relay.test/v1/relay/gateways", {
          headers: {
            authorization: "Bearer wrong",
            "cf-connecting-ip": uniqueIp,
          },
        }),
        e,
      )).status,
    ).toBe(429);
    await runInDurableObject(fresh, async (_instance, state) => {
      expect(await state.storage.get("window")).toMatchObject({
        requestCount: 2,
      });
    });
  });
});
