// SPDX-License-Identifier: MIT
import { assert, assertEquals, assertRejects } from "@std/assert";
import { PARTIAL, TOKEN, withFixture } from "./index_test_harness.ts";

const SETTLE = "settle_free_tier_request";

for (const status of [401, 402, 403]) {
  Deno.test(`kdwwv: operator HTTP ${status} uses the existing unavailable code`, async () => {
    await withFixture(async (fixture) => {
      const response = await fixture.chat();
      assertEquals(response.status, 503);
      const body = await response.json();
      assertEquals(body.code, "free_tier_unavailable");
      await fixture.waitFor(() => fixture.outcomes.length === 1, "counter");
      assertEquals(fixture.outcomes[0].p_upstream_status, status);
      assertEquals(fixture.outcomes[0].p_reason, "upstream_http_error");
      assert(
        fixture.logs.some((args) =>
          String(args[0]).includes('"event":"proxy.response.failed"')
        ),
      );
      assertEquals(fixture.rpc(SETTLE)[0].parameters.p_delivered, false);
      assert(
        !JSON.stringify([fixture.logs, fixture.outcomes, body]).includes(
          "CONTENT_SENTINEL",
        ),
      );
    }, { upstreamStatus: status });
  });
}

for (const ending of ["eof", "cancel", "race"] as const) {
  Deno.test(`i5c02: ${ending} owns one pending settlement with waitUntil`, async () => {
    await withFixture(async (fixture) => {
      const response = await fixture.chat();
      const reader = response.body!.getReader();
      try {
        fixture.enqueue(PARTIAL);
        await reader.read();
        const before = fixture.background.length;
        if (ending === "eof") {
          fixture.eof();
          assertEquals((await reader.read()).done, true);
        } else if (ending === "cancel") {
          await reader.cancel();
        } else {
          const pending = reader.read();
          fixture.eof();
          await Promise.all([pending, reader.cancel()]);
        }
        await fixture.waitFor(
          () => fixture.rpc(SETTLE).length === 1,
          "settlement start",
        );
        // One counter task and one settlement task must survive the response.
        assertEquals(fixture.background.length - before, 2);
        let backgroundDone = false;
        const owned = Promise.all(fixture.background).then(() =>
          backgroundDone = true
        );
        await Promise.resolve();
        assertEquals(backgroundDone, false);
        fixture.settlementGate.resolve();
        await owned;
        assertEquals(fixture.successfulSettlements, 1);
        assertEquals(fixture.rpc(SETTLE).length, 1);
        assertEquals(fixture.rpc(SETTLE)[0].parameters.p_delivered, true);
        assertEquals(fixture.rpc(SETTLE)[0].parameters.p_actual_cost_usd, null);
      } finally {
        fixture.settlementGate.resolve();
        await fixture.waitSettlement();
        reader.releaseLock();
      }
    }, { completion: "controlled", holdSettlement: true });
  });
}

Deno.test("bp21o: cancellation before upstream headers aborts generation promptly", async () => {
  await withFixture(async (fixture) => {
    const abort = new AbortController();
    const pending = fixture.chat({ signal: abort.signal });
    await fixture.waitFor(() => fixture.completionSignal !== null, "dispatch");
    abort.abort(new DOMException("client_cancelled", "AbortError"));
    try {
      assertEquals(fixture.completionSignal?.aborted, true);
    } finally {
      // Drain the old implementation on red without waiting a real minute.
      if (!fixture.completionSignal?.aborted) fixture.clock.advance(60_000);
      const response = await pending;
      await response.text();
    }
    assertEquals(fixture.rpc(SETTLE)[0].parameters.p_delivered, true);
    assertEquals(fixture.rpc(SETTLE)[0].parameters.p_actual_cost_usd, null);
    assert(
      fixture.logs.some((args) =>
        String(args[0]).includes('"event":"proxy.upstream.cancelled"')
      ),
    );
  }, { completion: "headers-stall" });
});

for (const boundary of ["reserved", "marked"] as const) {
  Deno.test(`bp21o: cancellation at ${boundary} prevents provider dispatch and refunds`, async () => {
    await withFixture(async (fixture) => {
      const abort = new AbortController();
      const fetch = globalThis.fetch;
      globalThis.fetch = async (input, init) => {
        const response = await fetch(input, init);
        const url = new Request(input, init).url;
        const rpc = boundary === "reserved"
          ? "reserve_free_tier_request"
          : "mark_free_tier_request_dispatched";
        if (url.endsWith(`/rpc/${rpc}`)) abort.abort();
        return response;
      };
      const response = await fixture.chat({ signal: abort.signal });
      await response.text();
      assertEquals(fixture.completionBodies.length, 0);
      assertEquals(fixture.rpc(SETTLE)[0].parameters.p_delivered, false);
    });
  });
}

for (
  const failedTable of [
    "free_tier_usage",
    "free_tier_client_window_usage",
    null,
  ]
) {
  Deno.test(`69lre: status distinguishes ${failedTable ?? "missing records"}`, async () => {
    await withFixture(async (fixture) => {
      const fetch = globalThis.fetch;
      globalThis.fetch = (input, init) => {
        const request = new Request(input, init);
        if (
          request.method === "GET" &&
          request.url.includes("/rest/v1/free_tier_")
        ) {
          const table = new URL(request.url).pathname.split("/").at(-1);
          return Promise.resolve(
            table === failedTable
              ? Response.json({
                code: "fixture_read_failed",
                message: "CONTENT_SENTINEL",
              }, { status: 400 })
              : Response.json(null),
          );
        }
        return fetch(input, init);
      };
      const response = await fixture.registrations[0](
        new Request("https://edge.test/free-tier-proxy/status", {
          headers: {
            authorization: "Bearer fake-accepted-key",
            "x-free-tier-admission": TOKEN,
            "x-forwarded-for": "192.0.2.1",
          },
        }),
      );
      fixture.responses.push(response);
      const body = await response.json();
      assertEquals(response.status, failedTable ? 503 : 200);
      if (failedTable) {
        assertEquals(body.code, "free_tier_unavailable");
        assert(
          fixture.logs.some((args) =>
            String(args[0]).includes('"event":"proxy.status.failed"') &&
            String(args[0]).includes(
              '"error_code":"free_tier_usage_unavailable"',
            )
          ),
        );
        assert(
          fixture.logs.some((args) =>
            String(args[0]).includes('"event":"proxy.response.failed"')
          ),
        );
      } else {
        assertEquals(body.messages_used, 0);
        assertEquals(body.is_exhausted, false);
      }
      assert(!JSON.stringify(fixture.logs).includes("CONTENT_SENTINEL"));
    }, {
      // The address window is an RPC, so the fixture fails it.
      clientWindow: failedTable === "free_tier_client_window_usage"
        ? "fails"
        : undefined,
    });
  });
}

Deno.test("p16iw: a stalled settlement cannot delay a failed stream indefinitely", async () => {
  await withFixture(async (fixture) => {
    const response = await fixture.chat();
    const reader = response.body!.getReader();
    const rejected = assertRejects(
      () => reader.read(),
      Error,
      "upstream_stream_idle_timeout",
    );
    try {
      await fixture.waitFor(
        () => fixture.clock.hasDelay(120_000),
        "idle timer",
      );
      fixture.clock.advance(120_000);
      await fixture.waitFor(
        () => fixture.rpc(SETTLE).length === 1,
        "settlement start",
      );
      assertEquals(
        fixture.background.length,
        1,
        "failed stream settlement has no runtime owner",
      );
      for (let tick = 0; tick < 20; tick++) {
        fixture.clock.advance(1000);
        // Allow aborted PostgREST fetch and retry continuations to drain.
        await fixture.waitFor(() => true, "tick");
        for (let turn = 0; turn < 30; turn++) await Promise.resolve();
        if (
          fixture.logs.some((args) =>
            String(args[0]).includes('"event":"proxy.settlement.timedOut"')
          )
        ) break;
      }
      assert(
        fixture.logs.some((args) =>
          String(args[0]).includes('"event":"proxy.settlement.timedOut"')
        ),
      );
      assertEquals(fixture.successfulSettlements, 0);
      assert(fixture.settlementSignals.every((signal) => signal.aborted));
      assert(fixture.rpc(SETTLE).length <= 3);
      const id =
        fixture.rpc("reserve_free_tier_request")[0].parameters.p_request_id;
      for (const call of fixture.rpc(SETTLE)) {
        assertEquals(call.parameters, {
          p_request_id: id,
          p_delivered: true,
          p_actual_cost_usd: null,
        });
      }
      await rejected;
    } finally {
      fixture.settlementGate.resolve();
      await rejected;
      reader.releaseLock();
    }
  }, { completion: "controlled", holdSettlement: true });
});

Deno.test("p16iw: returned settlement failures retain a pending reservation and log its stable code", async () => {
  await withFixture(async (fixture) => {
    const response = await fixture.chat();
    fixture.enqueue(PARTIAL);
    fixture.eof();
    await response.text();
    for (let attempt = 1; attempt < 3; attempt++) {
      await fixture.waitFor(() => fixture.clock.hasDelay(50), "retry delay");
      fixture.clock.advance(50);
    }
    await fixture.waitSettlement();
    assertEquals(fixture.rpc(SETTLE).length, 3);
    assertEquals(fixture.successfulSettlements, 0);
    assert(
      fixture.logs.some((args) =>
        String(args[0]).includes('"event":"proxy.settlement.failed"') &&
        String(args[0]).includes('"error_code":"free_tier_settlement_failed"')
      ),
    );
  }, { completion: "controlled", settlementFails: true });
});
