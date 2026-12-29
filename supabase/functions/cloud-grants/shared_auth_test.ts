// SPDX-License-Identifier: MIT
import { assert, assertEquals, assertRejects } from "@std/assert";
import { createOperatorClient } from "../_shared/operator_client.ts";
import { liveSessionUser } from "../_shared/live_session.ts";
import { authenticateAccount } from "./account_auth.ts";
import { createAccountGrantsHandler } from "./account_handler.ts";

const account = "11111111-1111-4111-8111-111111111111";
const sentinel = "PRIVATE_AUTH_CONTENT_SENTINEL";
function fixture(auth: Response | Error, live: unknown = true) {
  const requests: Request[] = [];
  const logs: string[] = [];
  const db = createOperatorClient(
    "https://local.test",
    "sb_secret_test_fixture",
    () => {
      throw new Error("unexpected missing configuration");
    },
    (input, init) => {
      const req = new Request(input, init);
      requests.push(req);
      if (req.url.endsWith("/auth/v1/user")) {
        return auth instanceof Error
          ? Promise.reject(auth)
          : Promise.resolve(auth.clone());
      }
      return Promise.resolve(Response.json(live));
    },
  );
  assert(db);
  let operatorCalls = 0;
  const handler = createAccountGrantsHandler({
    authenticate: (req) => authenticateAccount(db, req),
    rpc: () => {
      operatorCalls++;
      return Promise.resolve({ status: "enrolled" });
    },
    sign: () => Promise.resolve(new Uint8Array(64)),
    keyId: "test",
    log: (outcome, code) => logs.push(`${outcome}:${code}`),
  });
  const req = () =>
    new Request("https://local.test/challenge", {
      method: "POST",
      headers: { authorization: "Bearer caller-jwt" },
      body: JSON.stringify({
        action: "enroll",
        device_key: "A".repeat(43),
        data: {},
      }),
    });
  return {
    db,
    requests,
    logs,
    req,
    run: () => handler(req()),
    calls: () => operatorCalls,
  };
}
const accepted = () =>
  Response.json({
    id: account,
    aud: "authenticated",
    created_at: "2026-01-01T00:00:00Z",
  });

Deno.test("vh5vi: revoked live session blocks operator RPCs after remote JWT verification", async () => {
  const f = fixture(accepted(), false);
  assertEquals((await f.run()).status, 401);
  assertEquals(f.calls(), 0);
  assertEquals(f.logs, [
    "started:cloud_account_request",
    "failed:cloud_account_required",
  ]);
});

Deno.test("vh5vi: caller probe preserves the JWT and leaves operator authority isolated", async () => {
  const f = fixture(accepted());
  assertEquals(await authenticateAccount(f.db, f.req()), account);
  assertEquals(f.requests.length, 2);
  assert(f.requests[1].url.endsWith("/rpc/is_own_auth_session_live"));
  assertEquals(f.requests[1].headers.get("authorization"), "Bearer caller-jwt");
  assertEquals(f.requests[1].headers.get("apikey"), "sb_secret_test_fixture");
  await f.db.rpc("cloud_read_challenge");
  assertEquals(f.requests[2].headers.get("authorization"), null);
});

for (const status of [500, 503, 504, 429, 408]) {
  Deno.test(`j573x: Auth ${status} is availability, with sanitized diagnostics`, async () => {
    const f = fixture(Response.json({ message: sentinel }, { status }));
    const response = await f.run();
    const timeout = status === 504 || status === 408;
    assertEquals(response.status, timeout ? 504 : 503);
    assertEquals(await response.json(), {
      error_code: timeout ? "cloud_upstream_timeout" : "cloud_request_failed",
    });
    assertEquals(f.logs, [
      "started:cloud_account_request",
      timeout
        ? "timedOut:cloud_upstream_timeout"
        : "failed:cloud_request_failed",
    ]);
    assertEquals(f.calls(), 0);
    assertEquals(f.requests.length, 1);
    assert(!f.logs.join().includes(sentinel));
  });
}

Deno.test("j573x: shared live-session helper propagates retryable Auth errors", async () => {
  await assertRejects(() =>
    liveSessionUser({
      auth: {
        getUser: () =>
          Promise.resolve({
            data: { user: null },
            error: {
              name: "AuthRetryableFetchError",
              status: 503,
              message: sentinel,
            },
          }),
      },
      rpc: () => {
        throw new Error("probe must not run");
      },
    })
  );
});

for (const name of ["TimeoutError", "AbortError", "TypeError"]) {
  Deno.test(`j573x: operator Auth transport ${name} is sanitized before SDK diagnostics`, async () => {
    const original = console.error;
    const sdkLogs: unknown[][] = [];
    console.error = (...args) => sdkLogs.push(args);
    try {
      const error = name === "TypeError"
        ? new TypeError(sentinel)
        : new DOMException(sentinel, name);
      const f = fixture(error);
      const response = await f.run();
      assertEquals(response.status, name === "TypeError" ? 503 : 504);
      assertEquals(
        f.logs.at(-1),
        name === "TypeError"
          ? "failed:cloud_request_failed"
          : "timedOut:cloud_upstream_timeout",
      );
      assertEquals(f.calls(), 0);
      assertEquals(sdkLogs, []);
    } finally {
      console.error = original;
    }
  });
}

Deno.test("j573x: rejected credentials still fail closed as 401", async () => {
  const f = fixture(Response.json({ message: sentinel }, { status: 401 }));
  assertEquals((await f.run()).status, 401);
  assertEquals(f.calls(), 0);
  assertEquals(f.requests.length, 1);
});
