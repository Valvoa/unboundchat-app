// SPDX-License-Identifier: MIT
import { env } from "cloudflare:test";
import { describe, expect, it } from "vitest";
import { createRelayWorker } from "../src/index";
import { GATEWAY_AUTH_RATE_LIMIT, PRE_AUTH_RATE_LIMIT, SERVICE_DELETE_FAILURE_RATE_LIMIT } from "../src/limits";

const proxy = "203.0.113.210";
function request(path: string, ip = proxy, extra: Record<string, string> = {}) {
  return new Request(`https://relay.test${path}`, {
    method: path === "/relay/enroll" || path.startsWith("/internal/") ? "POST" : "GET",
    headers: { "cf-connecting-ip": ip, ...extra },
  });
}
function configured(ips: string | undefined) {
  const calls: { limit: number; windowMs: number }[] = [];
  const e = { ...env, RELAY_FALLBACK_PROXY_IPS: ips,
    RELAY_PREVIEW_KEYS: JSON.stringify({ active: "k1", keys: {
      k1: "eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHg=",
    } }),
  };
  Object.defineProperty(e, "ABUSE_GUARD", { value: {
    getByName: () => ({ consume: (input: { limit: number; windowMs: number }) => {
      calls.push(input);
      return Promise.resolve({ allowed: true, retryAfter: 0 });
    } }),
  } });
  return { e, calls };
}

describe("TLS passthrough proxy pre-auth budgets", () => {
  it.each([
    ["/v1/relay/gateways", PRE_AUTH_RATE_LIMIT],
    ["/relay/enroll", PRE_AUTH_RATE_LIMIT],
    ["/relay/media", GATEWAY_AUTH_RATE_LIMIT],
    ["/v1/relay/gateways/gateway/devices/device/preview-credential", PRE_AUTH_RATE_LIMIT],
  ] as const)("scales only configured proxy ingress on %s", async (path, limit) => {
    const { e, calls } = configured(` , 192.0.2.1, ${proxy} ,`);
    await createRelayWorker().fetch(request(path), e);
    expect(calls.length).toBeGreaterThan(0);
    expect(calls.every((c) => c.limit === limit * 100 && c.windowMs === 60_000)).toBe(true);
  });

  it.each([undefined, "", "203.0.113.21", "0.0.0.0/0"])(
    "preserves ordinary IP limits with setting %s", async (ips) => {
      const { e, calls } = configured(ips);
      await createRelayWorker().fetch(request("/v1/relay/gateways"), e);
      expect(calls.every((c) => c.limit === PRE_AUTH_RATE_LIMIT)).toBe(true);
    },
  );

  it("ignores forwarded headers and preserves service limits", async () => {
    const { e, calls } = configured(proxy);
    await createRelayWorker().fetch(request("/v1/relay/gateways", "192.0.2.25", {
      "x-forwarded-for": proxy, "x-real-ip": proxy,
    }), e);
    expect(calls.every((c) => c.limit === PRE_AUTH_RATE_LIMIT)).toBe(true);
    calls.length = 0;
    await createRelayWorker().fetch(request(
      "/internal/v1/accounts/00000000-0000-4000-8000-000000000001/purge",
    ), e);
    expect(calls.length).toBeGreaterThan(0);
    expect(calls.every((c) => c.limit === SERVICE_DELETE_FAILURE_RATE_LIMIT)).toBe(true);
  });
  it("keeps authenticated reads and writes on the verified account behind one proxy", async () => {
    const { e } = configured(proxy);
    const calls: { name: string; accountId: string; kind: string }[] = [];
    Object.defineProperty(e, "RELAY_ACCOUNT", { value: {
      getByName: (name: string) => ({
        consumeAppRate: (input: { accountId: string; kind: string }) => {
          calls.push({ name, ...input });
          return Promise.resolve({ allowed: false, retryAfter: 7, deleting: false, terminal: false });
        },
      }),
    } });
    const worker = createRelayWorker(async (req) => ({
      ok: true, account: { accountId: req.headers.get("x-test-account")! },
    }));
    for (const accountId of ["00000000-0000-4000-8000-000000000001", "00000000-0000-4000-8000-000000000002"]) {
      for (const method of ["GET", "POST"]) {
        const req = request("/v1/relay/gateways", proxy, { "x-test-account": accountId });
        const response = await worker.fetch(new Request(req, { method }), e);
        expect(response.status).toBe(429);
        expect(response.headers.get("retry-after")).toBe("7");
      }
    }
    expect(calls).toEqual([
      { name: "00000000-0000-4000-8000-000000000001", accountId: "00000000-0000-4000-8000-000000000001", kind: "read" },
      { name: "00000000-0000-4000-8000-000000000001", accountId: "00000000-0000-4000-8000-000000000001", kind: "write" },
      { name: "00000000-0000-4000-8000-000000000002", accountId: "00000000-0000-4000-8000-000000000002", kind: "read" },
      { name: "00000000-0000-4000-8000-000000000002", accountId: "00000000-0000-4000-8000-000000000002", kind: "write" },
    ]);
  });

});
