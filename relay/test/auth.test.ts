// SPDX-License-Identifier: MIT
import { env, listDurableObjectIds } from "cloudflare:test";
import { describe, expect, it, vi } from "vitest";
import {
  parseBearer,
  verifySupabaseBearer,
} from "../src/auth";
import { createRelayWorker } from "../src";

const TEST_ACCOUNT_A = "11111111-1111-4111-8111-111111111111";

describe("account authentication", () => {
  it("accepts only the exact bearer grammar", () => {
    expect(parseBearer("Bearer exact-token")).toBe("exact-token");
    for (const value of [
      null,
      "",
      "bearer exact-token",
      "Bearer",
      "Bearer  token",
      "Bearer token space",
      "Bearer\ttoken",
      " Bearer token",
      "Bearer token ",
    ]) {
      expect(parseBearer(value)).toBeNull();
    }
  });

  it("uses the verified Supabase user UUID and required headers", async () => {
    const seen: Request[] = [];
    const result = await verifySupabaseBearer("Bearer user-jwt", {
      supabaseUrl: "https://project.supabase.co/path-is-ignored",
      publishableKey: "publishable-test-key",
      fetchFn: async (input, init) => {
        seen.push(new Request(input, init));
        return Response.json(seen.length === 1 ? { id: TEST_ACCOUNT_A } : true);
      },
    });
    expect(result).toEqual({
      ok: true,
      account: { accountId: TEST_ACCOUNT_A },
    });
    expect(seen.map(request => request.url)).toEqual([
      "https://project.supabase.co/auth/v1/user",
      "https://project.supabase.co/rest/v1/rpc/is_own_auth_session_live",
    ]);
    for (const request of seen) {
      expect(request.headers.get("authorization")).toBe("Bearer user-jwt");
      expect(request.headers.get("apikey")).toBe("publishable-test-key");
    }
    expect(seen[1]!.method).toBe("POST");
    expect(seen[1]!.headers.get("content-type")).toBe("application/json");
    expect(await seen[1]!.text()).toBe("{}");
  });

  it.each([false, true])("requires a live session before account reads, writes and purge (live=%s)", async live => {
    const fetchFn = vi.fn(async (input: RequestInfo | URL) =>
      String(input).endsWith("/auth/v1/user") ? Response.json({ id: TEST_ACCOUNT_A }) : Response.json(live));
    const logs = vi.spyOn(console, "log").mockImplementation(() => {});
    const accounts = vi.spyOn(env.RELAY_ACCOUNT, "getByName");
    const tokens = vi.spyOn(env.ENROLLMENT_TOKEN, "getByName");
    const worker = createRelayWorker(request => verifySupabaseBearer(request.headers.get("authorization"), {
      supabaseUrl: "https://project.supabase.co", publishableKey: "publishable-test-key", fetchFn,
    }));
    try {
      if (live) {
        expect(await verifySupabaseBearer("Bearer user-jwt", {
          supabaseUrl: "https://project.supabase.co", publishableKey: "publishable-test-key", fetchFn,
        })).toEqual({ ok: true, account: { accountId: TEST_ACCOUNT_A } });
        expect(fetchFn).toHaveBeenCalledTimes(2);
      } else {
        for (const [method, path] of [["GET", "/gateways"], ["POST", "/enrollment-tokens"], ["DELETE", "/account"]]) {
          const response = await worker.fetch(new Request(`https://relay.test/v1/relay${path}`, {
            method, headers: { authorization: "Bearer user-jwt", "if-match": '"1"' },
          }), env);
          expect(response.status).toBe(401);
          expect(await response.json()).toEqual({ error: "unauthorized" });
        }
        expect(accounts).not.toHaveBeenCalled(); expect(tokens).not.toHaveBeenCalled();
        expect(logs.mock.calls.map(([line]) => JSON.parse(String(line)))).toContainEqual(
          expect.objectContaining({ code: "relay.account_auth.blocked", errorCode: "unauthorized", stage: "session" }));
      }
    } finally { logs.mockRestore(); accounts.mockRestore(); tokens.mockRestore(); }
  });

  it("rechecks the same unexpired bearer after remote revocation", async () => {
    let live = true;
    const fetchFn = vi.fn(async (input: RequestInfo | URL) => String(input).endsWith("/auth/v1/user")
      ? Response.json({ id: TEST_ACCOUNT_A }) : Response.json(live));
    const verify = () => verifySupabaseBearer("Bearer unchanged-jwt", {
      supabaseUrl: "https://project.supabase.co", publishableKey: "publishable-test-key", fetchFn,
    });
    expect(await verify()).toMatchObject({ ok: true });
    live = false;
    expect(await verify()).toMatchObject({ ok: false, status: 401, code: "unauthorized" });
    expect(fetchFn).toHaveBeenCalledTimes(4);
  });

  it.each([401, 403, 404, 429, 500, 503, "malformed", "oversized", "stalled", "network"])("fails closed on live-session verification fault %s", async fault => {
    const logs = vi.spyOn(console, "log").mockImplementation(() => {});
    try {
      const result = await verifySupabaseBearer("Bearer user-jwt", {
        supabaseUrl: "https://project.supabase.co", publishableKey: "publishable-test-key", timeoutMs: 10,
        fetchFn: async input => {
          if (String(input).endsWith("/auth/v1/user")) return Response.json({ id: TEST_ACCOUNT_A });
          if (fault === "network") throw Error("private-upstream-sentinel");
          if (fault === "stalled") return new Response(new ReadableStream<Uint8Array>({ start(controller) { controller.enqueue(new TextEncoder().encode("t")); } }));
          if (fault === "oversized") return new Response(" ".repeat(65537), { headers: { "content-length": "1" } });
          if (fault === "malformed") return Response.json({ live: true });
          return new Response(null, { status: typeof fault === "number" ? fault : 503 });
        },
      });
      expect(result).toMatchObject(fault === 401
        ? { ok: false, status: 401, code: "unauthorized" }
        : { ok: false, status: 503, code: "auth_unavailable", retryAfter: 1 });
      expect(logs.mock.calls.map(([line]) => JSON.parse(String(line)))).toContainEqual(
        expect.objectContaining(fault === 401
          ? { code: "relay.account_auth.blocked", errorCode: "unauthorized" }
          : { code: fault === "stalled" ? "relay.account_auth.timedOut" : "relay.account_auth.degraded", errorCode: "auth_unavailable" }));
      expect(JSON.stringify(logs.mock.calls)).not.toContain("private-upstream-sentinel");
    } finally { logs.mockRestore(); }
  });

  it("maps invalid users to 401 and upstream faults to 503", async () => {
    const verify = (response: Response | Error) =>
      verifySupabaseBearer("Bearer user-jwt", {
        supabaseUrl: "https://project.supabase.co",
        publishableKey: "publishable-test-key",
        fetchFn: async () => {
          if (response instanceof Error) throw response;
          return response;
        },
      });
    await expect(verify(new Response(null, { status: 401 }))).resolves.toMatchObject({
      ok: false,
      status: 401,
    });
    for (const response of [
      new Response(null, { status: 429 }),
      new Response(null, { status: 503 }),
      Response.json({}, { status: 200 }),
      new Response("not-json", { status: 200 }),
      new Error("network is private test detail"),
    ]) {
      await expect(verify(response)).resolves.toMatchObject({
        ok: false,
        status: 503,
        retryAfter: 1,
      });
    }
  });

  it("cancels every unused upstream body on status and length rejection", async () => {
    for (const status of [302, 401, 404, 429, 503]) {
      let cancelled = false;
      const response = new Response(
        new ReadableStream<Uint8Array>({
          start(controller) {
            controller.enqueue(new TextEncoder().encode("unused auth body"));
          },
          cancel() {
            cancelled = true;
          },
        }),
        { status },
      );
      const result = await verifySupabaseBearer("Bearer user-jwt", {
        supabaseUrl: "https://project.supabase.co",
        publishableKey: "publishable-test-key",
        fetchFn: async () => response,
      });
      expect(result).toMatchObject({
        ok: false,
        status: status === 429 || status >= 500 ? 503 : 401,
      });
      expect(cancelled).toBe(true);
    }

    let rejectedLengthCancelled = false;
    const result = await verifySupabaseBearer("Bearer user-jwt", {
      supabaseUrl: "https://project.supabase.co",
      publishableKey: "publishable-test-key",
      maximumResponseBytes: 8,
      fetchFn: async () =>
        new Response(
          new ReadableStream<Uint8Array>({
            start(controller) {
              controller.enqueue(new TextEncoder().encode("unused auth body"));
            },
            cancel() {
              rejectedLengthCancelled = true;
            },
          }),
          { status: 200, headers: { "content-length": "9" } },
        ),
    });
    expect(result).toMatchObject({ ok: false, status: 503 });
    expect(rejectedLengthCancelled).toBe(true);
  });

  it("times out and bounds a false-length successful response", async () => {
    const timedOut = await verifySupabaseBearer("Bearer user-jwt", {
      supabaseUrl: "https://project.supabase.co",
      publishableKey: "publishable-test-key",
      timeoutMs: 1,
      fetchFn: async (_input, init) =>
        new Promise<Response>((_resolve, reject) => {
          init?.signal?.addEventListener("abort", () => reject(new Error("aborted")));
        }),
    });
    expect(timedOut).toMatchObject({ ok: false, status: 503 });

    const oversized = await verifySupabaseBearer("Bearer user-jwt", {
      supabaseUrl: "https://project.supabase.co",
      publishableKey: "publishable-test-key",
      maximumResponseBytes: 8,
      fetchFn: async () =>
        new Response(JSON.stringify({ id: TEST_ACCOUNT_A }), {
          status: 200,
          headers: { "content-length": "1" },
        }),
    });
    expect(oversized).toMatchObject({ ok: false, status: 503 });
  });

  it("keeps the timeout active while a successful body stalls", async () => {
    const stalledResponse = (): Response =>
      new Response(
        new ReadableStream<Uint8Array>({
          start(controller) {
            controller.enqueue(new TextEncoder().encode('{"id":"'));
          },
        }),
        { status: 200 },
      );
    const result = await verifySupabaseBearer("Bearer user-jwt", {
      supabaseUrl: "https://project.supabase.co",
      publishableKey: "publishable-test-key",
      timeoutMs: 5,
      fetchFn: async () => stalledResponse(),
    });
    expect(result).toMatchObject({ ok: false, status: 503, retryAfter: 1 });

    const beforeTokens = await listDurableObjectIds(env.ENROLLMENT_TOKEN);
    const beforeAccounts = await listDurableObjectIds(env.RELAY_ACCOUNT);
    const worker = createRelayWorker((request) =>
      verifySupabaseBearer(request.headers.get("authorization"), {
        supabaseUrl: "https://project.supabase.co",
        publishableKey: "publishable-test-key",
        timeoutMs: 5,
        fetchFn: async () => stalledResponse(),
      })
    );
    const response = await worker.fetch(
      new Request("https://relay.test/v1/relay/enrollment-tokens", {
        method: "POST",
        headers: {
          authorization: "Bearer user-jwt",
          "content-type": "application/json",
        },
        body: "{}",
      }),
      env,
    );
    expect(response.status).toBe(503);
    expect(await listDurableObjectIds(env.ENROLLMENT_TOKEN)).toHaveLength(
      beforeTokens.length,
    );
    expect(await listDurableObjectIds(env.RELAY_ACCOUNT)).toHaveLength(
      beforeAccounts.length,
    );
  });

  it("does not touch token or tenant state during an auth outage", async () => {
    const beforeTokens = await listDurableObjectIds(env.ENROLLMENT_TOKEN);
    const beforeAccounts = await listDurableObjectIds(env.RELAY_ACCOUNT);
    const worker = createRelayWorker(async () => ({
      ok: false,
      status: 503,
      code: "auth_unavailable",
      retryAfter: 1,
    }));
    const response = await worker.fetch(
      new Request("https://relay.test/v1/relay/enrollment-tokens", {
        method: "POST",
        headers: {
          authorization: "Bearer caller-token",
          "content-type": "application/json",
        },
        body: "{}",
      }),
      env,
    );
    expect(response.status).toBe(503);
    expect(response.headers.get("retry-after")).toBe("1");
    expect(await listDurableObjectIds(env.ENROLLMENT_TOKEN)).toHaveLength(
      beforeTokens.length,
    );
    expect(await listDurableObjectIds(env.RELAY_ACCOUNT)).toHaveLength(
      beforeAccounts.length,
    );
  });

});
