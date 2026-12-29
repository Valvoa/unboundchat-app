// SPDX-License-Identifier: MIT
import { assert, assertEquals, assertRejects } from "@std/assert";
import {
  type ProxyCounter,
  recordProxyCounter,
  trackProxyResponse,
} from "./failure_counters.ts";
import { withFixture } from "./index_test_harness.ts";
import { UpstreamIdleTimeoutError } from "./upstream_timeouts.ts";

for (
  const [reason, body] of [
    ["model_invalid", { model: null }],
    ["messages_invalid", { messages: [] }],
    ["input_limit", {
      messages: [{ role: "user", content: "x".repeat(8000) }],
    }],
    ["tools_invalid", { tools: [{}] }],
    ["tool_choice_invalid", { tool_choice: {} }],
    ["plugins_invalid", { plugins: [{}] }],
    ["web_search_options_invalid", { web_search_options: {} }],
    ["provider_preferences_invalid", { provider: { allow_fallbacks: "bad" } }],
    ["body_invalid", null],
  ] as const
) {
  Deno.test(`proxy counter: 400 ${reason} is counted before admission to billing`, async () => {
    for (
      const rawBody of body === null ? ["{invalid", "null", "[]"] : [undefined]
    ) {
      await withFixture(async (fixture) => {
        const response = body === null
          ? await fixture.registrations[0](
            new Request("https://edge.test/free-tier-proxy/chat/completions", {
              method: "POST",
              headers: {
                authorization: "Bearer fake-accepted-key",
                "x-free-tier-admission": "a".repeat(43),
              },
              body: rawBody,
            }),
          )
          : await fixture.chat({ body });
        assertEquals(response.status, 400);
        await fixture.waitFor(() => fixture.outcomes.length > 0, "counter RPC");
        assertEquals(fixture.outcomes, [{
          p_operation: "chat",
          p_reason: reason,
          p_status: 400,
          p_outcome: "failure",
          p_upstream_status: null,
          p_detail: reason === "messages_invalid" ? "message_count" : null,
        }]);
        assertEquals(fixture.rpc("reserve_free_tier_request"), []);
      });
    }
  });
}
Deno.test("proxy counter: missing and revoked admission is counted", async () => {
  for (const revoked of [false, true]) {
    await withFixture(async (fixture) => {
      const response = await fixture.chat({
        token: revoked ? undefined : null,
      });
      assertEquals(response.status, 400);
      await fixture.waitFor(() => fixture.outcomes.length > 0, "counter RPC");
      assertEquals(fixture.outcomes[0].p_reason, "admission_invalid");
      await fixture.waitFor(() => fixture.outcomes.length > 0, "counter RPC");
      assertEquals(fixture.outcomes[0].p_outcome, "failure");
    }, { revoked });
  }
});
Deno.test("proxy counter: terminal stream errors, incomplete EOF, success, cancellation, timeout", async () => {
  for (
    const [text, reason, outcome] of [
      [
        'data: {"error":{"message":"CONTENT_SENTINEL"}}\n\ndata: [DONE]\n\n',
        "stream_terminal",
        "failure",
      ],
      ['data: {"choices":[]}\n\n', "stream_incomplete", "failure"],
      ["data: [DONE]\n\n", "complete", "success"],
    ] as const
  ) {
    const calls: ProxyCounter[] = [];
    const response = await trackProxyResponse(
      "chat",
      new Response(text, { headers: { "content-type": "text/event-stream" } }),
      (c) => {
        calls.push(c);
        return Promise.resolve();
      },
    );
    assertEquals(await response.text(), text);
    assertEquals(calls.length, 1);
    assertEquals(calls[0].p_reason, reason);
    assertEquals(calls[0].p_outcome, outcome);
    assert(!JSON.stringify(calls).includes("CONTENT_SENTINEL"));
  }
  const cancelled: ProxyCounter[] = [];
  const pending = new ReadableStream<Uint8Array>({
    pull() {
      return new Promise(() => {});
    },
  });
  const response = await trackProxyResponse(
    "chat",
    new Response(pending, { headers: { "content-type": "text/event-stream" } }),
    (c) => {
      cancelled.push(c);
      return Promise.resolve();
    },
  );
  await response.body!.cancel();
  assertEquals(cancelled[0].p_outcome, "cancelled");
  const timed: ProxyCounter[] = [];
  const failed = new ReadableStream<Uint8Array>({
    start(c) {
      c.error(new UpstreamIdleTimeoutError());
    },
  });
  const timeout = await trackProxyResponse(
    "chat",
    new Response(failed, { headers: { "content-type": "text/event-stream" } }),
    (c) => {
      timed.push(c);
      return Promise.resolve();
    },
  );
  await assertRejects(() => timeout.text());
  assertEquals(timed[0].p_outcome, "unknown");
});
Deno.test("proxy counter: upstream 400 increments; expected quota refusal stays separate; write failure logs stable event", async () => {
  const counters: ProxyCounter[] = [];
  for (const status of [400, 429]) {
    await trackProxyResponse(
      "chat",
      Response.json(
        status === 400 ? { reason: "upstream_invalid_request" } : {},
        { status },
      ),
      (c) => {
        counters.push(c);
        return Promise.resolve();
      },
    );
  }
  assertEquals(counters.map((c) => c.p_outcome), ["failure", "refused"]);
  const original = console.error, logs: string[] = [];
  console.error = (value) => logs.push(String(value));
  try {
    await recordProxyCounter(
      counters[0],
      () => Promise.reject(new Error("CONTENT_SENTINEL")),
    );
  } finally {
    console.error = original;
  }
  assert(logs[0].includes("proxy.counter.failed"));
  assert(logs[0].includes("proxy_counter_write_failed"));
  assert(!logs[0].includes("CONTENT_SENTINEL"));
});

Deno.test("proxy counter: admission and status 400 paths retain their reason", async () => {
  for (
    const [path, headers, reason, operation] of [
      ["admission", {}, "admission_invalid", "admission"],
      [
        "admission",
        { "x-device-id": "11111111-1111-4111-8111-111111111111" },
        "admission_nonce_invalid",
        "admission",
      ],
      ["status", {}, "admission_invalid", "status"],
    ] as const
  ) {
    await withFixture(async (fixture) => {
      const response = await fixture.registrations[0](
        new Request(`https://edge.test/free-tier-proxy/${path}`, {
          method: path === "status" ? "GET" : "POST",
          headers: { authorization: "Bearer fake-accepted-key", ...headers },
        }),
      );
      assertEquals(response.status, 400);
      await fixture.waitFor(() => fixture.outcomes.length > 0, "counter RPC");
      assertEquals(fixture.outcomes, [{
        p_operation: operation,
        p_reason: reason,
        p_status: 400,
        p_outcome: "failure",
        p_upstream_status: null,
        p_detail: null,
      }]);
    });
  }
});

Deno.test("proxy counter: other upstream error statuses remain failures, including credential/billing rejections", async () => {
  for (const status of [400, 401, 402, 403, 500]) {
    await withFixture(async (fixture) => {
      const response = await fixture.chat();
      const operatorFailure = [401, 402, 403].includes(status);
      const responseStatus = operatorFailure ? 503 : status;
      assertEquals(response.status, responseStatus);
      const body = await response.json();
      assertEquals(
        body.code,
        operatorFailure
          ? "free_tier_unavailable"
          : status === 400
          ? "free_tier_bad_request"
          : undefined,
      );
      assertEquals(body.reason_detail, `status_${status}`);
      await fixture.waitFor(() => fixture.outcomes.length > 0, "counter RPC");
      assertEquals(fixture.outcomes, [{
        p_operation: "chat",
        p_reason: status === 400
          ? "upstream_invalid_request"
          : "upstream_http_error",
        p_status: responseStatus,
        p_outcome: "failure",
        p_upstream_status: status,
        p_detail: `status_${status}`,
      }]);
      assert(!JSON.stringify(fixture.outcomes).includes("CONTENT_SENTINEL"));
    }, { upstreamStatus: status });
  }
});
Deno.test("proxy counter: planned disable/global quota stay separate from service outages", async () => {
  const calls: ProxyCounter[] = [];
  for (
    const reason of ["service_disabled", "global_limit", "upstream_timeout"]
  ) {
    await trackProxyResponse(
      "chat",
      Response.json({ reason }, { status: 503 }),
      (c) => {
        calls.push(c);
        return Promise.resolve();
      },
    );
  }
  assertEquals(calls.map((c) => c.p_outcome), [
    "refused",
    "refused",
    "unknown",
  ]);
});

Deno.test("proxy counter: actual upstream HTTP status survives terminal SSE outcomes", async () => {
  for (const terminal of [false, true]) {
    await withFixture(async (fixture) => {
      const response = await fixture.chat();
      fixture.enqueue(
        terminal
          ? 'data: {"error":{"code":429,"message":"CONTENT_SENTINEL"}}\n\ndata: [DONE]\n\n'
          : "data: [DONE]\n\n",
      );
      fixture.eof();
      await response.text();
      await Promise.all(fixture.background);
      assertEquals(fixture.outcomes, [{
        p_operation: "chat",
        p_reason: terminal ? "stream_terminal" : "complete",
        p_status: terminal ? 502 : 200,
        p_outcome: terminal ? "failure" : "success",
        p_upstream_status: 200,
        p_detail: terminal ? "error_status_429" : null,
      }]);
      assert(!JSON.stringify(fixture.outcomes).includes("CONTENT_SENTINEL"));
    }, { completion: "controlled" });
  }
});

Deno.test("proxy counter: observational parsing never breaks bytes for unusual upstream choice shapes", async () => {
  for (const choices of [{}, [null]]) {
    const text = `data: ${JSON.stringify({ choices })}\n\ndata: [DONE]\n\n`;
    const response = await trackProxyResponse(
      "chat",
      new Response(text, { headers: { "content-type": "text/event-stream" } }),
      async () => {},
    );
    assertEquals(await response.text(), text);
  }
});

Deno.test("security: unresolved counter writes never hold success or SSE EOF", async () => {
  for (const streaming of [false, true]) {
    let resolve!: () => void;
    const gate = new Promise<void>((done) => {
      resolve = done;
    });
    let timer: ReturnType<typeof setTimeout> | undefined;
    try {
      const completed = (async () => {
        const response = await trackProxyResponse(
          "chat",
          new Response(streaming ? "data: [DONE]\n\n" : "ok", {
            headers: {
              "content-type": streaming ? "text/event-stream" : "text/plain",
            },
          }),
          () => gate,
        );
        await response.text();
        return true;
      })();
      const result = await Promise.race([
        completed,
        new Promise<boolean>((done) => {
          timer = setTimeout(() => done(false), 50);
        }),
      ]);
      assertEquals(
        result,
        true,
        streaming ? "SSE EOF blocked by counter" : "success blocked by counter",
      );
    } finally {
      resolve();
      if (timer !== undefined) clearTimeout(timer);
    }
  }
});

Deno.test("security: background counter deadline aborts I/O and logs unknown without a retry", async () => {
  const logs: string[] = [], tasks: Promise<void>[] = [];
  const original = console.error;
  console.error = (value) => logs.push(String(value));
  let calls = 0, signal: AbortSignal | undefined;
  try {
    const response = await trackProxyResponse(
      "chat",
      new Response("ok"),
      async (_counter, s) => {
        calls++;
        signal = s;
        return await new Promise<void>(() => {});
      },
      (task) => tasks.push(task),
    );
    assertEquals(await response.text(), "ok");
    assertEquals(tasks.length, 1);
    await Promise.all(tasks);
    assertEquals(calls, 1);
    assert(signal?.aborted);
    assertEquals(logs.length, 1);
    assert(logs[0].includes("proxy.counter.timedOut"));
    assert(logs[0].includes("proxy_counter_write_timeout"));
  } finally {
    console.error = original;
  }
});

Deno.test("security: a rejected background writer cannot break SSE and emits a stable diagnostic", async () => {
  const logs: string[] = [], tasks: Promise<void>[] = [];
  const original = console.error;
  console.error = (value) => logs.push(String(value));
  try {
    const response = await trackProxyResponse(
      "chat",
      new Response("data: [DONE]\n\n", {
        headers: { "content-type": "text/event-stream" },
      }),
      () => Promise.reject(new Error("CONTENT_SENTINEL")),
      (task) => tasks.push(task),
    );
    assertEquals(await response.text(), "data: [DONE]\n\n");
    await Promise.all(tasks);
    assertEquals(tasks.length, 1);
    assertEquals(logs.length, 1);
    assert(logs[0].includes("proxy_counter_write_failed"));
    assert(!logs[0].includes("CONTENT_SENTINEL"));
  } finally {
    console.error = original;
  }
});

Deno.test("security: oversized pre-admission rejection spikes remain failures", async () => {
  const counters: ProxyCounter[] = [], tasks: Promise<void>[] = [];
  const response = await trackProxyResponse(
    "chat",
    Response.json({ reason: "body_too_large" }, { status: 413 }),
    (counter) => {
      counters.push(counter);
      return Promise.resolve();
    },
    (task) => tasks.push(task),
  );
  await Promise.all(tasks);
  assertEquals(response.status, 413);
  assertEquals(counters[0].p_outcome, "failure");
  assertEquals(counters[0].p_reason, "body_too_large");
});

Deno.test("proxy counter: our own cooldown 429 is a named refusal, not http_429", async () => {
  await withFixture(async (fixture) => {
    const first = await fixture.chat();
    assertEquals(first.status, 200);
    await first.text();
    await fixture.waitSettlement();
    await fixture.waitFor(() => fixture.outcomes.length === 1, "first counter");
    fixture.clock.advance(2_000);
    const second = await fixture.chat();
    assertEquals(second.status, 429);
    await second.body?.cancel();
    await fixture.waitFor(() => fixture.outcomes.length === 2, "counter RPC");
    assertEquals(fixture.outcomes[1], {
      p_operation: "chat",
      p_reason: "client_cooldown",
      p_status: 429,
      p_outcome: "refused",
      p_upstream_status: null,
      p_detail: null,
    });
  });
});

Deno.test("proxy counter: own allowance 429s record their reason as refusals", async () => {
  for (const reason of ["naming_limit", "device_busy", "client_limit"]) {
    await withFixture(async (fixture) => {
      const response = await fixture.chat();
      assertEquals(response.status, 429);
      await response.body?.cancel();
      await fixture.waitFor(() => fixture.outcomes.length > 0, "counter RPC");
      assertEquals(fixture.outcomes, [{
        p_operation: "chat",
        p_reason: reason,
        p_status: 429,
        p_outcome: "refused",
        p_upstream_status: null,
        p_detail: null,
      }]);
    }, { reservationCode: reason });
  }
  await withFixture(async (fixture) => {
    const response = await fixture.registrations[0](
      new Request("https://edge.test/free-tier-proxy/admission", {
        method: "POST",
        headers: {
          authorization: "Bearer fake-accepted-key",
          "x-device-id": "11111111-1111-4111-8111-111111111111",
          "x-free-tier-admission-nonce": crypto.randomUUID(),
        },
      }),
    );
    assertEquals(response.status, 429);
    await response.body?.cancel();
    await fixture.waitFor(() => fixture.outcomes.length > 0, "counter RPC");
    assertEquals(fixture.outcomes, [{
      p_operation: "admission",
      p_reason: "admission_limit",
      p_status: 429,
      p_outcome: "refused",
      p_upstream_status: null,
      p_detail: null,
    }]);
  }, { admissionRefused: true });
  // Every own refusal reason is allowlisted; an unknown reason still falls
  // back to the bare status.
  const counters: ProxyCounter[] = [];
  for (
    const reason of [
      "client_cooldown",
      "device_busy",
      "naming_limit",
      "client_limit",
      "admission_limit",
      "already_issued",
      "revoked",
      "not_a_proxy_reason",
    ]
  ) {
    await trackProxyResponse(
      "chat",
      Response.json({ reason }, { status: 429 }),
      (c) => {
        counters.push(c);
        return Promise.resolve();
      },
    );
  }
  assertEquals(counters.map((c) => [c.p_reason, c.p_outcome]), [
    ["client_cooldown", "refused"],
    ["device_busy", "refused"],
    ["naming_limit", "refused"],
    ["client_limit", "refused"],
    ["admission_limit", "refused"],
    ["already_issued", "refused"],
    ["revoked", "refused"],
    ["http_429", "refused"],
  ]);
});

Deno.test("proxy counter: oversized SSE lines preserve completion and first actual failure", async () => {
  const oversized = `data: CONTENT_SENTINEL${"x".repeat(65536)}\n\n`;
  const error = 'data: {"error":{"code":429,"message":"CONTENT_SENTINEL"}}\n\n';
  const malformed = "data: CONTENT_SENTINEL\n\n";
  const finishError = 'data: {"choices":[{"finish_reason":"error"}]}\n\n';
  const done = "data: [DONE]\n\n";
  for (
    const [text, reason, outcome, detail] of [
      [oversized + done, "complete", "success", "line_size"],
      [oversized, "stream_incomplete", "failure", "line_size"],
      [
        error + oversized + malformed + done,
        "stream_terminal",
        "failure",
        "error_status_429",
      ],
      [
        oversized + error + malformed + done,
        "stream_terminal",
        "failure",
        "error_status_429",
      ],
      [
        oversized + malformed + error + done,
        "stream_terminal",
        "failure",
        "malformed_json",
      ],
      [
        oversized + finishError + done,
        "stream_terminal",
        "failure",
        "finish_reason_error",
      ],
    ] as const
  ) {
    // Whole and split lines exercise both size checks and discardingLine.
    for (const chunkSize of [text.length, 1000]) {
      const calls: ProxyCounter[] = [], logs: string[] = [];
      const original = console.log;
      console.log = (value) => logs.push(String(value));
      try {
        const bytes = new TextEncoder().encode(text);
        const chunks: Uint8Array[] = [];
        const stream = new ReadableStream<Uint8Array>({
          start(controller) {
            for (let i = 0; i < bytes.length; i += chunkSize) {
              const chunk = bytes.slice(i, i + chunkSize);
              chunks.push(chunk);
              controller.enqueue(chunk);
            }
            controller.close();
          },
        });
        const tasks: Promise<void>[] = [];
        const response = await trackProxyResponse(
          "chat",
          new Response(stream, {
            headers: { "content-type": "text/event-stream" },
          }),
          (counter) => {
            calls.push(counter);
            return Promise.resolve();
          },
          (task) => tasks.push(task),
          { upstreamStatus: 200 },
        );
        const forwarded: Uint8Array[] = [];
        for await (const chunk of response.body!) forwarded.push(chunk);
        await Promise.all(tasks);
        assertEquals(forwarded, chunks);
        assertEquals(calls, [{
          p_operation: "chat",
          p_reason: reason,
          p_outcome: outcome,
          p_status: outcome === "success" ? 200 : 502,
          p_upstream_status: 200,
          p_detail: detail,
        }]);
        assertEquals(
          logs.map((line) => JSON.parse(line)),
          outcome === "success" ? [] : [{
            event: "proxy.response.failed",
            error_code: reason,
            operation: "chat",
            reason,
            reason_detail: detail,
            status: 502,
            outcome,
          }],
        );
        assert(!JSON.stringify({ calls, logs }).includes("CONTENT_SENTINEL"));
      } finally {
        console.log = original;
      }
    }
  }
});
