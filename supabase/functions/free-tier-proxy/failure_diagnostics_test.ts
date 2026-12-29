// SPDX-License-Identifier: MIT
import { assert, assertEquals, assertRejects } from "@std/assert";
import { PGlite } from "@electric-sql/pglite";
import { type ProxyCounter, trackProxyResponse } from "./failure_counters.ts";
import { withFixture } from "./index_test_harness.ts";

const messageCases: [unknown, string][] = [
  [null, "messages_type"],
  [[], "message_count"],
  [
    Array.from({ length: 33 }, () => ({ role: "user", content: "x" })),
    "message_count",
  ],
  [[null], "message_type"],
  [[{ role: "CONTENT_SENTINEL", content: "x" }], "role"],
  [[{ role: "tool", content: "x" }], "tool_call_id"],
  [[{ role: "user", content: {} }], "content_type"],
  [[{ role: "user", content: "x".repeat(8001) }], "conversation_size"],
  [[{ role: "system", content: "x".repeat(24001) }], "system_size"],
  [
    [{ role: "user", content: Array(17).fill({ type: "text", text: "x" }) }],
    "content_part_count",
  ],
  [[{ role: "user", content: [null] }], "content_part_shape"],
  [
    [{ role: "user", content: [{ type: "CONTENT_SENTINEL" }] }],
    "content_part_type",
  ],
  [[{ role: "user", content: [{ type: "text", text: null }] }], "text_type"],
  [[{ role: "user", content: [{ type: "image_url" }] }], "image_shape"],
  [[{
    role: "user",
    content: [{ type: "image_url", image_url: { url: "x".repeat(1_000_001) } }],
  }], "attachment_size"],
  [[{
    role: "user",
    content: [0, 1].map(() => ({
      type: "image_url",
      image_url: { url: "x".repeat(750_001) },
    })),
  }], "attachment_total_size"],
  [[{ role: "user", content: [{ type: "file" }] }], "file_shape"],
  [[{ role: "user", content: [{ type: "input_audio" }] }], "audio_shape"],
  [[{ role: "assistant", tool_calls: [null] }], "tool_call_shape"],
  [[{ role: "user", content: "x", tool_calls: [] }], "tool_call_role"],
  [
    [{ role: "assistant", tool_calls: Array(17).fill(null) }],
    "tool_call_count",
  ],
  [[{
    role: "assistant",
    tool_calls: [{ id: "id", type: "CONTENT_SENTINEL", function: {} }],
  }], "tool_call_type"],
  [[{
    role: "assistant",
    tool_calls: [{
      id: "id",
      function: { name: "calculate", arguments: "x".repeat(4001) },
    }],
  }], "tool_call_arguments"],
  [[{
    role: "user",
    content: [{
      type: "file",
      file: { filename: "x".repeat(257), file_data: "x" },
    }],
  }], "file_name"],
  [[{
    role: "user",
    content: [{ type: "input_audio", input_audio: { data: "x" } }],
  }], "audio_format"],
  [
    [{
      role: "user",
      content: [{ type: "image_url", image_url: { url: "" } }],
    }],
    "attachment_data",
  ],
  [[{
    role: "assistant",
    tool_calls: [{ id: "id", function: { name: "CONTENT_SENTINEL" } }],
  }], "tool_call_name"],
];

for (const [messages, detail] of messageCases) {
  Deno.test(`failure diagnostic: messages ${detail} is bounded and pre-admission`, async () => {
    await withFixture(async (fixture) => {
      const response = await fixture.chat({ body: { messages } });
      assertEquals(response.status, 400);
      assertEquals((await response.json()).reason_detail, detail);
      await fixture.waitFor(() => fixture.outcomes.length === 1, "counter");
      assertEquals(fixture.outcomes[0].p_reason, "messages_invalid");
      assertEquals(fixture.outcomes[0].p_detail, detail);
      assertEquals(fixture.outcomes[0].p_upstream_status, null);
      assertEquals(fixture.rpc("reserve_free_tier_request"), []);
      assert(fixture.logs.some((args) =>
        args[0] === JSON.stringify({
          event: "proxy.response.failed",
          error_code: "messages_invalid",
          operation: "chat",
          reason: "messages_invalid",
          reason_detail: detail,
          status: 400,
          outcome: "failure",
        })
      ));
      assert(!JSON.stringify(fixture.logs).includes("CONTENT_SENTINEL"));
    });
  });
}

Deno.test("failure diagnostic: exact upstream status survives without upstream prose", async () => {
  for (const status of [400, 401, 402, 403, 408, 500, 502, 503]) {
    await withFixture(async (fixture) => {
      const response = await fixture.chat();
      const body = await response.json();
      const operatorFailure = [401, 402, 403].includes(status);
      const responseStatus = operatorFailure ? 503 : status;
      assertEquals(response.status, responseStatus);
      assertEquals(
        body.code,
        operatorFailure
          ? "free_tier_unavailable"
          : status === 400
          ? "free_tier_bad_request"
          : undefined,
      );
      assertEquals(body.reason_detail, `status_${status}`);
      await fixture.waitFor(() => fixture.outcomes.length === 1, "counter");
      assertEquals(fixture.outcomes[0].p_status, responseStatus);
      assertEquals(fixture.outcomes[0].p_upstream_status, status);
      assertEquals(fixture.outcomes[0].p_detail, `status_${status}`);
      assertEquals(
        fixture.outcomes[0].p_reason,
        status === 400 ? "upstream_invalid_request" : "upstream_http_error",
      );
      assertEquals(fixture.outcomes[0].p_outcome, "failure");
      assert(fixture.logs.some((args) => {
        if (typeof args[0] !== "string" || !args[0].startsWith("{")) {
          return false;
        }
        const event = JSON.parse(args[0]);
        return event.event === "proxy.response.failed" &&
          event.status === responseStatus &&
          event.reason_detail === `status_${status}`;
      }));
      assert(!JSON.stringify(fixture.outcomes).includes("CONTENT_SENTINEL"));
      assert(!JSON.stringify(fixture.logs).includes("CONTENT_SENTINEL"));
    }, { upstreamStatus: status });
  }
});

Deno.test("failure diagnostic: terminal kinds preserve SSE bytes and coarse counters", async () => {
  for (
    const [data, detail] of [
      [
        '{"error":{"code":429,"message":"CONTENT_SENTINEL"}}',
        "error_status_429",
      ],
      ['{"error":{"code":"CONTENT_SENTINEL"}}', "error_frame"],
      ['{"choices":[{"finish_reason":"error"}]}', "finish_reason_error"],
      ["CONTENT_SENTINEL", "malformed_json"],
      ["x".repeat(65537), "line_size"],
    ]
  ) {
    const counters: ProxyCounter[] = [], logs: string[] = [];
    const original = console.log;
    console.log = (value) => logs.push(String(value));
    try {
      const text = `data: ${data}\n\ndata: [DONE]\n\n`;
      // Splits exercise the bounded partial-line parser too.
      const stream = new ReadableStream<Uint8Array>({
        start(controller) {
          const bytes = new TextEncoder().encode(text);
          for (let i = 0; i < bytes.length; i += 1000) {
            controller.enqueue(bytes.slice(i, i + 1000));
          }
          controller.close();
        },
      });
      const response = await trackProxyResponse(
        "chat",
        new Response(stream, {
          headers: { "content-type": "text/event-stream" },
        }),
        (counter) => {
          counters.push(counter);
          return Promise.resolve();
        },
      );
      assertEquals(await response.text(), text);
      assertEquals(counters.length, 1);
      const oversized = detail === "line_size";
      assertEquals(
        counters[0].p_reason,
        oversized ? "complete" : "stream_terminal",
      );
      assertEquals(counters[0].p_outcome, oversized ? "success" : "failure");
      assertEquals(counters[0].p_status, oversized ? 200 : 502);
      assertEquals(counters[0].p_detail, detail);
      if (oversized) assertEquals(logs, []);
      else {assert(logs.some((line) =>
          JSON.parse(line).reason_detail === detail
        ));}
      assert(!JSON.stringify(logs).includes("CONTENT_SENTINEL"));
    } finally {
      console.log = original;
    }
  }
});

Deno.test("failure diagnostic: response prose cannot forge diagnostic tokens", async () => {
  const logs: string[] = [], counters: ProxyCounter[] = [];
  const original = console.log;
  console.log = (value) => logs.push(String(value));
  try {
    for (
      const [reason, detail] of [
        ["messages_invalid", "CONTENT_SENTINEL"],
        ["messages_invalid", "private_prompt"],
        ["messages_invalid", "role\n"],
        ["model_unavailable", "https://CONTENT_SENTINEL.test/private"],
        ["model_unavailable", "a".repeat(65)],
        ["upstream_http_error", "status_429\n"],
        ["upstream_http_error", "status_429\r\n"],
        ["upstream_http_error", "status_200"],
        ["upstream_http_error", { private: "CONTENT_SENTINEL" }],
      ]
    ) {
      await trackProxyResponse(
        "chat",
        Response.json({
          reason,
          reason_detail: detail,
        }, { status: 400 }),
        (counter) => {
          counters.push(counter);
          return Promise.resolve();
        },
      );
      assertEquals(counters.at(-1)?.p_reason, reason);
      assertEquals(counters.at(-1)?.p_detail, null);
    }
    assert(!JSON.stringify(counters).includes("CONTENT_SENTINEL"));
    assert(!JSON.stringify(logs).includes("CONTENT_SENTINEL"));
  } finally {
    console.log = original;
  }
});

Deno.test("catalog: malformed successful refresh cannot erase the last good model policy", async () => {
  for (
    const invalid of [{}, { data: null }, {
      data: [{ id: "CONTENT_SENTINEL" }],
    }]
  ) {
    await withFixture(async (fixture) => {
      const first = await fixture.chat();
      await first.text();
      await fixture.waitSettlement();
      await Promise.all(fixture.background);
      fixture.clock.advance(5 * 60 * 1000 + 1);
      const fetch = globalThis.fetch;
      globalThis.fetch = (input, init) =>
        new Request(input, init).url === "https://openrouter.ai/api/v1/models"
          ? Promise.resolve(Response.json(invalid))
          : fetch(input, init);
      const response = await fixture.chat();
      assertEquals(response.status, 200, await response.text());
      assert(
        fixture.logs.some((args) =>
          String(args[0]).includes('"reason_detail":"catalog_invalid"')
        ),
      );
      assert(!JSON.stringify(fixture.logs).includes("CONTENT_SENTINEL"));
    });
  }
});

Deno.test("failure diagnostic: catalog absence, pricing rejection and fetch failure are distinct", async () => {
  for (
    const kind of [
      "not_in_catalog",
      "price_limit",
      "catalog_http_error",
      "catalog_invalid",
      "catalog_timeout",
      "catalog_fetch_failed",
    ]
  ) {
    await withFixture(async (fixture) => {
      const fetch = globalThis.fetch;
      if (kind.startsWith("catalog_")) {
        globalThis.fetch = (input, init) => {
          if (
            new Request(input, init).url !==
              "https://openrouter.ai/api/v1/models"
          ) return fetch(input, init);
          if (kind === "catalog_timeout") {
            return Promise.reject(
              new DOMException("CONTENT_SENTINEL", "TimeoutError"),
            );
          }
          if (kind === "catalog_fetch_failed") {
            return Promise.reject(new Error("CONTENT_SENTINEL"));
          }
          return Promise.resolve(
            Response.json({}, {
              status: kind === "catalog_http_error" ? 503 : 200,
            }),
          );
        };
      }
      const response = await fixture.chat({
        body: { model: "fixture/expensive" },
      });
      assertEquals(response.status, 403);
      assertEquals((await response.json()).reason_detail, kind);
      await fixture.waitFor(() => fixture.outcomes.length === 1, "counter");
      assertEquals(fixture.outcomes[0].p_reason, "model_unavailable");
      assertEquals(fixture.outcomes[0].p_detail, kind);
      assertEquals(fixture.outcomes[0].p_upstream_status, null);
      assertEquals(fixture.rpc("reserve_free_tier_request"), []);
      assert(!JSON.stringify(fixture.logs).includes("CONTENT_SENTINEL"));
    }, {
      models: kind === "price_limit"
        ? [{
          id: "fixture/expensive",
          pricing: { prompt: "1", completion: "1" },
        }]
        : [],
    });
  }
});

Deno.test("catalog: malformed refresh retains exclusions, retries and accepts the next valid policy", async () => {
  await withFixture(async (fixture) => {
    const fetch = globalThis.fetch;
    let refreshes = 0;
    let mode: "initial" | "invalid" | "recovered" = "initial";
    globalThis.fetch = (input, init) => {
      if (
        new Request(input, init).url !== "https://openrouter.ai/api/v1/models"
      ) return fetch(input, init);
      refreshes++;
      if (mode === "invalid") {
        return Promise.resolve(new Response("CONTENT_SENTINEL"));
      }
      if (mode === "recovered") {
        return Promise.resolve(Response.json({ data: [] }));
      }
      return fetch(input, init);
    };
    const first = await fixture.chat();
    assertEquals(first.status, 200);
    await first.text();
    await fixture.waitSettlement();
    await Promise.all(fixture.background);
    fixture.clock.advance(5 * 60 * 1000 + 1);
    mode = "invalid";
    const rejected = await fixture.chat({
      body: { model: "fixture/expensive" },
    });
    assertEquals(rejected.status, 403);
    assertEquals((await rejected.json()).reason_detail, "catalog_stale");
    assertEquals(fixture.completionBodies.length, 1);
    await Promise.all(fixture.background);
    fixture.clock.advance(5001);
    const allowed = await fixture.chat();
    assertEquals(allowed.status, 200, await allowed.text());
    assertEquals(refreshes, 3, "malformed catalogs must not reset freshness");
    await Promise.all(fixture.background);
    fixture.clock.advance(5001);
    mode = "recovered";
    const removed = await fixture.chat();
    assertEquals(removed.status, 403);
    assertEquals((await removed.json()).reason_detail, "not_in_catalog");
    assertEquals(refreshes, 4);
    assert(!JSON.stringify(fixture.logs).includes("CONTENT_SENTINEL"));
  });
});

Deno.test("bucket compatibility: coarse diagnostics retain SQL traffic classes and hourly aggregation", async () => {
  const migration = await Deno.readTextFile(
    new URL(
      "../../migrations/20261029120000_failure_alerts.sql",
      import.meta.url,
    ),
  );
  const start = migration.indexOf(
    "CREATE TABLE public.failure_proxy_buckets (",
  );
  const end = migration.indexOf("CREATE TABLE public.failure_keys (");
  assert(start >= 0 && end > start);
  const db = new PGlite();
  try {
    await db.exec(
      "CREATE ROLE anon; CREATE ROLE authenticated; CREATE ROLE service_role",
    );
    await db.exec(migration.slice(start, end));
    await db.exec(
      await Deno.readTextFile(
        new URL(
          "../../migrations/20261102060602_failure_proxy_details.sql",
          import.meta.url,
        ),
      ),
    );
    const record = (reason: string) =>
      db.query("SELECT record_failure_proxy_outcome('chat',$1,400,'failure')", [
        reason,
      ]);
    await assertRejects(
      () => record("messages_invalid:role"),
      Error,
      "violates check constraint",
    );
    const counters: ProxyCounter[] = [];
    for (
      const [reason, detail, status] of [
        ["messages_invalid", "role", 400],
        ["model_unavailable", "not_in_catalog", 403],
        ["upstream_http_error", "status_429", 429],
      ] as const
    ) {
      for (let i = 0; i < 2; i++) {
        await trackProxyResponse(
          "chat",
          Response.json({ reason, reason_detail: detail }, { status }),
          (counter) => {
            counters.push(counter);
            return Promise.resolve();
          },
          undefined,
          {
            upstreamStatus: reason === "upstream_http_error"
              ? status
              : undefined,
          },
        );
      }
    }
    for (const c of counters) {
      await db.query("SELECT record_failure_proxy_outcome($1,$2,$3,$4,$5,$6)", [
        c.p_operation,
        c.p_reason,
        c.p_status,
        c.p_outcome,
        c.p_upstream_status,
        c.p_detail,
      ]);
    }
    assertEquals(
      (await db.query(
        "SELECT reason,traffic_class,upstream_status,detail FROM failure_proxy_buckets ORDER BY reason",
      )).rows,
      [
        {
          reason: "messages_invalid",
          traffic_class: "pre_admission",
          upstream_status: null,
          detail: "role",
        },
        {
          reason: "model_unavailable",
          traffic_class: "admitted",
          upstream_status: null,
          detail: "not_in_catalog",
        },
        {
          reason: "upstream_http_error",
          traffic_class: "admitted",
          upstream_status: 429,
          detail: "status_429",
        },
      ],
    );
    assertEquals(
      (await db.query<{ total: string }>(
        "SELECT sum(n) total FROM failure_proxy_hours WHERE reason LIKE 'messages_invalid%'",
      )).rows[0].total,
      "2",
    );
  } finally {
    await db.close();
  }
});
