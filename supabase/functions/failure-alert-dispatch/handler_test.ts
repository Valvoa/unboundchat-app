// SPDX-License-Identifier: MIT
import { assertEquals } from "@std/assert";
import {
  createFailureAlertDispatchHandler,
  type DispatchDatabase,
} from "./handler.ts";
import { createDispatchDatabase } from "./database.ts";

const secret = "synthetic-dispatch-secret-at-least-32-bytes";
function fixture(
  config: { secret?: string; database?: DispatchDatabase | null } = {},
) {
  const calls: unknown[] = [], logs: string[] = [];
  let data: unknown = {
    id: 1,
    kind: "opened",
    payload: { keys: [], sentinel: "CONTENT_SENTINEL" },
  };
  let error: unknown = null;
  const database: DispatchDatabase = {
    rpc(name, args) {
      calls.push({ name, args });
      return Promise.resolve({ data, error });
    },
  };
  const handler = createFailureAlertDispatchHandler({
    secret,
    database,
    ...config,
    log: (code) => logs.push(code),
  });
  const request = (
    route = "claim",
    body = "{}",
    auth: string | null = `Bearer ${secret}`,
    method = "POST",
    headers: Record<string, string> = {},
  ) =>
    handler(
      new Request(`https://edge.invalid/failure-alert-dispatch/${route}`, {
        method,
        headers: {
          ...(auth === null ? {} : { authorization: auth }),
          ...headers,
        },
        ...(method === "GET" ? {} : { body }),
      }),
    );
  return {
    calls,
    logs,
    request,
    setData: (value: unknown) => data = value,
    setError: (value: unknown) => error = value,
  };
}

Deno.test("dispatch: refuses missing/short configured secrets and missing database", async () => {
  for (
    const config of [{ secret: "" }, { secret: "x".repeat(31) }, {
      database: null,
    }]
  ) {
    const f = fixture(config);
    assertEquals((await f.request()).status, 403);
    assertEquals(f.calls, []);
    assertEquals(f.logs, ["dispatch_unconfigured"]);
  }
});
Deno.test("dispatch: missing/wrong/malformed bearer cannot call the database", async () => {
  for (
    const auth of [
      null,
      "Bearer wrong",
      `Basic ${secret}`,
      `bearer ${secret}`,
      `Bearer ${secret}x`,
    ]
  ) {
    const f = fixture();
    assertEquals((await f.request("claim", "{}", auth)).status, 401);
    assertEquals(f.calls, []);
    assertEquals(f.logs, ["dispatch_unauthorized"]);
  }
});
Deno.test("dispatch: exact claim JSON including null; finish translates only its two arguments", async () => {
  const f = fixture();
  const first = await (await f.request()).json();
  assertEquals(first, {
    id: 1,
    kind: "opened",
    payload: { keys: [], sentinel: "CONTENT_SENTINEL" },
  });
  f.setData(null);
  assertEquals(await (await f.request()).json(), null);
  for (const sent of [true, false]) {
    assertEquals(
      await (await f.request("finish", JSON.stringify({ id: 42, sent })))
        .json(),
      null,
    );
  }
  assertEquals(f.calls, [
    { name: "claim_failure_alert", args: {} },
    { name: "claim_failure_alert", args: {} },
    { name: "finish_failure_alert", args: { p_id: 42, p_sent: true } },
    { name: "finish_failure_alert", args: { p_id: 42, p_sent: false } },
  ]);
  assertEquals(f.logs, Array(4).fill("dispatch_ok"));
});
Deno.test("dispatch: invalid finish inputs never mutate the database", async () => {
  for (
    const body of [
      "",
      "CONTENT_SENTINEL",
      "null",
      "[]",
      "1",
      "{}",
      ...[
        { id: 0, sent: true },
        { id: -1, sent: false },
        { id: 1.5, sent: true },
        { id: Number.MAX_SAFE_INTEGER + 1, sent: true },
        { id: "1", sent: true },
        { id: 1, sent: 1 },
        { id: 1 },
        { id: 1, sent: true, content: "CONTENT_SENTINEL" },
      ].map((value) => JSON.stringify(value)),
    ]
  ) {
    const f = fixture();
    assertEquals((await f.request("finish", body)).status, 400);
    assertEquals(f.calls, []);
    assertEquals(f.logs, ["dispatch_invalid_input"]);
  }
});
Deno.test("dispatch: bounds both declared and streamed bodies on both routes", async () => {
  for (const route of ["claim", "finish"]) {
    for (
      const headers of [{}, { "content-length": "1025" }] as Record<
        string,
        string
      >[]
    ) {
      const f = fixture();
      assertEquals(
        (await f.request(
          route,
          "x".repeat(1025),
          `Bearer ${secret}`,
          "POST",
          headers,
        )).status,
        413,
      );
      assertEquals(f.calls, []);
      assertEquals(f.logs, ["dispatch_invalid_input"]);
    }
  }
});
Deno.test("dispatch: every other route or method is 404", async () => {
  for (
    const [route, method] of [["claim/", "POST"], ["other", "POST"], [
      "claim",
      "GET",
    ], ["finish", "OPTIONS"]]
  ) {
    const f = fixture();
    assertEquals(
      (await f.request(route, "{}", `Bearer ${secret}`, method)).status,
      404,
    );
    assertEquals(f.calls, []);
    assertEquals(f.logs, ["dispatch_not_found"]);
  }
});
Deno.test("dispatch: database errors and throws log fixed codes only", async () => {
  for (const throws of [false, true]) {
    const logs: string[] = [];
    const handler = createFailureAlertDispatchHandler({
      secret,
      log: (code) => logs.push(code),
      database: {
        rpc() {
          if (throws) throw new Error(`CONTENT_SENTINEL ${secret}`);
          return Promise.resolve({
            data: null,
            error: { message: "CONTENT_SENTINEL", code: secret },
          });
        },
      },
    });
    const response = await handler(
      new Request("https://edge.invalid/failure-alert-dispatch/claim", {
        method: "POST",
        headers: { authorization: `Bearer ${secret}` },
      }),
    );
    assertEquals(response.status, 502);
    assertEquals(await response.json(), null);
    assertEquals(logs, ["dispatch_database_failed"]);
  }
});
Deno.test("dispatch: database uses the new secret API key and fails closed on absent or legacy keys", async () => {
  for (const key of ["", "legacy-jwt-sentinel"]) {
    assertEquals(createDispatchDatabase("https://db.invalid", key), null);
  }
  assertEquals(createDispatchDatabase("", "sb_secret_fixture"), null);
  assertEquals(createDispatchDatabase("not-a-url", "sb_secret_fixture"), null);
  const requests: Request[] = [];
  const db = createDispatchDatabase(
    "https://db.invalid",
    "sb_secret_fixture",
    (input, init) => {
      requests.push(new Request(input, init));
      return Promise.resolve(Response.json(null));
    },
  )!;
  await db.rpc("claim_failure_alert", {});
  await db.rpc("finish_failure_alert", { p_id: 1, p_sent: false });
  assertEquals(requests.map((r) => r.headers.get("apikey")), [
    "sb_secret_fixture",
    "sb_secret_fixture",
  ]);
  assertEquals(requests.map((r) => new URL(r.url).pathname), [
    "/rest/v1/rpc/claim_failure_alert",
    "/rest/v1/rpc/finish_failure_alert",
  ]);
});

Deno.test("dispatch: default logger contains codes only even for private payloads", async () => {
  const lines: unknown[][] = [];
  const original = console.log;
  console.log = (...args: unknown[]) => {
    lines.push(args);
  };
  try {
    const handler = createFailureAlertDispatchHandler({
      secret,
      database: {
        rpc: () =>
          Promise.resolve({
            data: { content: "CONTENT_SENTINEL" },
            error: null,
          }),
      },
    });
    const response = await handler(
      new Request("https://edge.invalid/failure-alert-dispatch/claim", {
        method: "POST",
        headers: { authorization: `Bearer ${secret}` },
      }),
    );
    assertEquals(response.status, 200);
    assertEquals(lines, [[JSON.stringify({ code: "dispatch_ok" })]]);
  } finally {
    console.log = original;
  }
});
Deno.test("dispatch: database timeout is logged as unknown without retry", async () => {
  const logs: string[] = [];
  let calls = 0;
  const handler = createFailureAlertDispatchHandler({
    secret,
    log: (code) => logs.push(code),
    database: {
      rpc() {
        calls++;
        throw new DOMException("CONTENT_SENTINEL", "TimeoutError");
      },
    },
  });
  assertEquals(
    (await handler(
      new Request("https://edge.invalid/failure-alert-dispatch/claim", {
        method: "POST",
        headers: { authorization: `Bearer ${secret}` },
      }),
    )).status,
    502,
  );
  assertEquals(calls, 1);
  assertEquals(logs, ["dispatch_database_unknown"]);
});

Deno.test("dispatch: real database adapter preserves timeout identity and never retries", async () => {
  const logs: string[] = [];
  let calls = 0;
  const database = createDispatchDatabase(
    "https://db.invalid",
    "sb_secret_fixture",
    () => {
      calls++;
      throw new DOMException("CONTENT_SENTINEL", "TimeoutError");
    },
  );
  const handler = createFailureAlertDispatchHandler({
    secret,
    database,
    log: (code) => logs.push(code),
  });
  assertEquals(
    (await handler(
      new Request("https://edge.invalid/failure-alert-dispatch/claim", {
        method: "POST",
        headers: { authorization: `Bearer ${secret}` },
      }),
    )).status,
    502,
  );
  assertEquals(calls, 1);
  assertEquals(logs, ["dispatch_database_unknown"]);
});
