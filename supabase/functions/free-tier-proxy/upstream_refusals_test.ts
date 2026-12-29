// SPDX-License-Identifier: MIT
import { assert, assertEquals } from "@std/assert";
import { type Fixture, withFixture } from "./index_test_harness.ts";
import { boundedReasonDetail } from "./failure_diagnostics.ts";

async function catalog(fixture: Fixture, path = "models"): Promise<string[]> {
  const response = await fixture.registrations[0](
    new Request(`https://edge.test/free-tier-proxy/${path}`, {
      headers: { authorization: "Bearer fake-accepted-key" },
    }),
  );
  fixture.responses.push(response);
  assertEquals(response.status, 200);
  return (await response.json()).data.map((model: { id: string }) => model.id);
}

function assertRefund(fixture: Fixture): void {
  assertEquals(fixture.completionBodies.length, 1, "no server model retry");
  const reservations = fixture.rpc("reserve_free_tier_request");
  assertEquals(reservations.length, 1);
  assertEquals(
    fixture.rpc("settle_free_tier_request").map((rpc) => rpc.parameters),
    [{
      p_request_id: reservations[0].parameters.p_request_id,
      p_delivered: false,
      p_actual_cost_usd: null,
    }],
  );
}

function assertPrivate(fixture: Fixture, body: unknown): void {
  for (const value of [fixture.logs, fixture.outcomes, body]) {
    assert(!JSON.stringify(value).includes("CONTENT_SENTINEL"));
  }
}

for (const retryAfter of [undefined, "17", "Wed, 04 Nov 2026 12:00:00 GMT"]) {
  Deno.test(`upstream 429 is a retryable refusal with Retry-After ${retryAfter ?? "absent"}`, async () => {
    await withFixture(async (fixture) => {
      const response = await fixture.chat();
      assertEquals(response.status, 429);
      const body = await response.json();
      assertEquals(body, {
        error: "AI service rate limit exceeded",
        code: "rate_limit",
        reason: "upstream_rate_limited",
        reason_detail: "status_429",
      });
      assertEquals(response.headers.get("retry-after"), retryAfter ?? null);
      await fixture.waitFor(() => fixture.outcomes.length === 1, "counter");
      assertEquals(fixture.outcomes, [{
        p_operation: "chat",
        p_reason: "upstream_rate_limited",
        p_status: 429,
        p_outcome: "refused",
        p_upstream_status: 429,
        p_detail: "status_429",
      }]);
      assert(
        fixture.logs.some((args) =>
          String(args[0]).includes('"event":"proxy.response.blocked"') &&
          String(args[0]).includes('"reason":"upstream_rate_limited"')
        ),
      );
      assertRefund(fixture);
      assert(
        !fixture.logs.some((args) => args[0] === "free-tier: OpenRouter error"),
      );
      assertEquals(await catalog(fixture), ["fixture/cheap"]);
      assertPrivate(fixture, body);
    }, {
      upstreamStatus: 429,
      upstreamHeaders: retryAfter ? { "Retry-After": retryAfter } : {},
    });
  });
}

const models = ["fixture/cheap", "fixture/other"].map((id) => ({
  id,
  pricing: { prompt: "0.0000001", completion: "0.0000002" },
}));

Deno.test("upstream 404 uses the model refusal, refunds once and evicts only the missing model from both catalog routes", async () => {
  await withFixture(async (fixture) => {
    assertEquals(await catalog(fixture), ["fixture/cheap", "fixture/other"]);
    const response = await fixture.chat();
    assertEquals(response.status, 403);
    const body = await response.json();
    assertEquals(body, {
      error: "Model not available in free tier",
      code: "free_tier_bad_request",
      reason: "model_unavailable",
      reason_detail: "upstream_not_found",
    });
    await fixture.waitFor(() => fixture.outcomes.length === 2, "counter");
    assertEquals(fixture.outcomes[1], {
      p_operation: "chat",
      p_reason: "model_unavailable",
      p_status: 403,
      p_outcome: "refused",
      p_upstream_status: 404,
      p_detail: "upstream_not_found",
    });
    assert(
      fixture.logs.some((args) =>
        String(args[0]).includes('"event":"proxy.response.blocked"') &&
        String(args[0]).includes('"reason_detail":"upstream_not_found"')
      ),
    );
    assert(
      fixture.logs.some((args) =>
        String(args[0]).includes('"event":"proxy.catalog.degraded"')
      ),
    );
    assertRefund(fixture);
    assert(
      !fixture.logs.some((args) => args[0] === "free-tier: OpenRouter error"),
    );
    assertEquals(await catalog(fixture), ["fixture/other"]);
    assertEquals(await catalog(fixture, "models/user"), ["fixture/other"]);
    assertEquals(fixture.calls.filter((call) => call === "models").length, 1);
    await Promise.all(fixture.background);
    fixture.clock.advance(5001);
    const rejected = await fixture.chat();
    assertEquals(rejected.status, 403);
    assertEquals((await rejected.json()).reason, "model_unavailable");
    assertEquals(fixture.completionBodies.length, 1);
    assertEquals(fixture.rpc("reserve_free_tier_request").length, 1);
    assertPrivate(fixture, body);
  }, { models, upstreamStatus: 404 });
});

Deno.test("new refusal details only accept their fixed content-free diagnostic tokens", () => {
  assertEquals(
    boundedReasonDetail("upstream_rate_limited", "status_429"),
    "status_429",
  );
  assertEquals(
    boundedReasonDetail("model_unavailable", "upstream_not_found"),
    "upstream_not_found",
  );
  for (
    const detail of ["CONTENT_SENTINEL", "status_500", "status_429\n", {}, null]
  ) {
    assertEquals(
      boundedReasonDetail("upstream_rate_limited", detail),
      undefined,
    );
  }
});

Deno.test("404 eviction survives a malformed catalog refresh and a valid refresh can restore the model", async () => {
  await withFixture(async (fixture) => {
    const response = await fixture.chat();
    await response.text();
    await Promise.all(fixture.background);
    fixture.clock.advance(5 * 60 * 1000 + 1);
    const fetch = globalThis.fetch;
    globalThis.fetch = (input, init) =>
      new Request(input, init).url === "https://openrouter.ai/api/v1/models"
        ? Promise.resolve(Response.json({ data: [{ id: "CONTENT_SENTINEL" }] }))
        : fetch(input, init);
    assertEquals(await catalog(fixture), ["fixture/other"]);
    assert(
      fixture.logs.some((args) =>
        String(args[0]).includes('"reason_detail":"catalog_invalid"')
      ),
    );
    globalThis.fetch = fetch;
    assertEquals(await catalog(fixture), ["fixture/cheap", "fixture/other"]);
    assertPrivate(fixture, null);
  }, { models, upstreamStatus: 404 });
});

Deno.test("404 eviction is not undone by a catalog refresh already in flight", async () => {
  await withFixture(async (fixture) => {
    await catalog(fixture);
    await Promise.all(fixture.background);
    fixture.clock.advance(5 * 60 * 1000 - 1000);
    const fetch = globalThis.fetch;
    let complete!: (response: Response) => void;
    let refresh!: (response: Response) => void;
    globalThis.fetch = (input, init) => {
      const url = new Request(input, init).url;
      if (url === "https://openrouter.ai/api/v1/chat/completions") {
        return new Promise<Response>((resolve) => complete = resolve);
      }
      if (url === "https://openrouter.ai/api/v1/models") {
        return new Promise<Response>((resolve) => refresh = resolve);
      }
      return fetch(input, init);
    };
    const pendingChat = fixture.chat();
    await fixture.waitFor(() => complete !== undefined, "completion dispatch");
    fixture.clock.advance(1001);
    const pendingCatalog = catalog(fixture);
    await fixture.waitFor(() => refresh !== undefined, "catalog refresh");
    complete(Response.json({ error: "CONTENT_SENTINEL" }, { status: 404 }));
    const response = await pendingChat;
    await response.text();
    refresh(Response.json({ data: models }));
    assertEquals(await pendingCatalog, ["fixture/other"]);
    assertEquals(await catalog(fixture), ["fixture/other"]);
    assertPrivate(fixture, null);
  }, { models });
});

Deno.test("upstream HTTP errors map operator failures to unavailable and retain diagnostics, refunds and catalog", async () => {
  for (const status of [400, 401, 402, 403, 408, 500, 502, 503]) {
    await withFixture(async (fixture) => {
      const response = await fixture.chat();
      const operatorFailure = [401, 402, 403].includes(status);
      const responseStatus = operatorFailure ? 503 : status;
      assertEquals(response.status, responseStatus);
      const body = await response.json();
      const reason = status === 400
        ? "upstream_invalid_request"
        : "upstream_http_error";
      assertEquals(body, {
        error: operatorFailure
          ? "Free tier temporarily unavailable"
          : "AI service error",
        ...(operatorFailure
          ? { code: "free_tier_unavailable" }
          : status === 400
          ? { code: "free_tier_bad_request" }
          : {}),
        reason,
        reason_detail: `status_${status}`,
      });
      assertEquals(response.headers.get("retry-after"), null);
      await fixture.waitFor(() => fixture.outcomes.length === 1, "counter");
      assertEquals(fixture.outcomes, [{
        p_operation: "chat",
        p_reason: reason,
        p_status: responseStatus,
        p_outcome: "failure",
        p_upstream_status: status,
        p_detail: `status_${status}`,
      }]);
      assert(
        fixture.logs.some((args) => {
          if (typeof args[0] !== "string" || !args[0].startsWith("{")) {
            return false;
          }
          const event = JSON.parse(args[0]);
          return event.event === "proxy.response.failed" &&
            event.status === responseStatus &&
            event.reason === reason &&
            event.reason_detail === `status_${status}`;
        }),
      );
      assertRefund(fixture);
      assertEquals(await catalog(fixture), ["fixture/cheap"]);
      assertPrivate(fixture, body);
    }, { upstreamStatus: status, upstreamHeaders: { "Retry-After": "17" } });
  }
});

function moderationBody(reasons: unknown): string {
  return JSON.stringify({
    error: {
      code: 403,
      message: "CONTENT_SENTINEL requires moderation",
      metadata: { reasons, flagged_input: "CONTENT_SENTINEL" },
    },
  });
}

function openRouterErrorLogged(fixture: Fixture): boolean {
  return fixture.logs.some((args) => args[0] === "free-tier: OpenRouter error");
}

Deno.test("upstream 403 with the moderation marker is a content-policy refusal", async () => {
  await withFixture(async (fixture) => {
    const response = await fixture.chat();
    assertEquals(response.status, 400);
    const body = await response.json();
    assertEquals(body, {
      error: "Request declined by moderation",
      code: "content_policy_violation",
      reason: "upstream_forbidden",
      reason_detail: "status_403",
    });
    assertEquals(response.headers.get("retry-after"), null);
    await fixture.waitFor(() => fixture.outcomes.length === 1, "counter");
    assertEquals(fixture.outcomes, [{
      p_operation: "chat",
      p_reason: "upstream_forbidden",
      p_status: 400,
      p_outcome: "refused",
      p_upstream_status: 403,
      p_detail: "status_403",
    }]);
    assert(
      fixture.logs.some((args) =>
        String(args[0]).includes('"event":"proxy.response.blocked"') &&
        String(args[0]).includes('"reason":"upstream_forbidden"') &&
        String(args[0]).includes('"reason_detail":"status_403"')
      ),
    );
    assert(!openRouterErrorLogged(fixture));
    assertRefund(fixture);
    assertEquals(await catalog(fixture), ["fixture/cheap"]);
    assertPrivate(fixture, body);
  }, {
    upstreamStatus: 403,
    upstreamHeaders: { "Retry-After": "17" },
    upstreamBody: moderationBody(["CONTENT_SENTINEL"]),
  });
});

const unmarked403Bodies: [string, string][] = [
  [
    "a JSON body without metadata",
    JSON.stringify({ error: "CONTENT_SENTINEL" }),
  ],
  [
    "a region restriction body",
    JSON.stringify({
      error: { code: 403, message: "CONTENT_SENTINEL region", metadata: {} },
    }),
  ],
  ["an empty reasons list", moderationBody([])],
  ["a non-list reasons field", moderationBody("CONTENT_SENTINEL")],
  ["an empty body", ""],
  ["a non-JSON body", "<html>CONTENT_SENTINEL</html>"],
  [
    "an oversized body",
    moderationBody(["CONTENT_SENTINEL".padEnd(20 * 1024, "x")]),
  ],
];

for (const [kind, upstreamBody] of unmarked403Bodies) {
  Deno.test(`upstream 403 with ${kind} stays an operator failure`, async () => {
    await withFixture(async (fixture) => {
      const response = await fixture.chat();
      assertEquals(response.status, 503);
      const body = await response.json();
      assertEquals(body, {
        error: "Free tier temporarily unavailable",
        code: "free_tier_unavailable",
        reason: "upstream_http_error",
        reason_detail: "status_403",
      });
      await fixture.waitFor(() => fixture.outcomes.length === 1, "counter");
      assertEquals(fixture.outcomes, [{
        p_operation: "chat",
        p_reason: "upstream_http_error",
        p_status: 503,
        p_outcome: "failure",
        p_upstream_status: 403,
        p_detail: "status_403",
      }]);
      assert(openRouterErrorLogged(fixture));
      assertRefund(fixture);
      assertPrivate(fixture, body);
    }, { upstreamStatus: 403, upstreamBody });
  });
}
