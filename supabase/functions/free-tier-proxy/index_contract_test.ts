// SPDX-License-Identifier: MIT
import {
  assert,
  assertEquals,
  assertRejects,
  assertStrictEquals,
} from "@std/assert";
import {
  DEVICE_ID,
  type Fixture,
  KNOWN_SSE,
  PARTIAL,
  withFixture,
} from "./index_test_harness.ts";
import { AI_SAFETY_SYSTEM_PROMPT } from "./safety_policy.ts";

Deno.test("offline import exports the exact registered handleRequest", async () => {
  await withFixture(async ({ registrations, module, calls }) => {
    assertEquals(registrations.length, 1);
    assertEquals(typeof module.handleRequest, "function", "missing test seam");
    assertStrictEquals(module.handleRequest, registrations[0]);
    assertEquals(calls, []);
    await Promise.resolve();
  });
});

const ADMIT = "resolve_free_tier_install_admission";
const RESERVE = "reserve_free_tier_request";
const DISPATCH = "mark_free_tier_request_dispatched";
const SETTLE = "settle_free_tier_request";

function assertAccounting(
  fixture: Fixture,
  delivered: boolean,
  cost: number | null,
  attempts = 1,
): void {
  const reservations = fixture.rpc(RESERVE);
  assertEquals(reservations.length, 1);
  const requestId = reservations[0].parameters.p_request_id;
  assert(typeof requestId === "string");
  assert(
    /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/
      .test(requestId),
  );
  assertEquals(reservations[0].parameters.p_device_id, DEVICE_ID);
  assertEquals(fixture.rpc(DISPATCH).map((call) => call.parameters), [{
    p_request_id: requestId,
  }]);
  assertEquals(fixture.rpc(SETTLE).length, attempts);
  for (const call of fixture.rpc(SETTLE)) {
    assertEquals(call.parameters, {
      p_request_id: requestId,
      p_delivered: delivered,
      p_actual_cost_usd: cost,
    });
  }
}

Deno.test("unauthorized chat performs no external I/O", async () => {
  await withFixture(async (fixture) => {
    const response = await fixture.chat({ authorized: false });
    assertEquals(response.status, 401);
    await response.text();
    assertEquals(fixture.calls, []);
  });
});

Deno.test("required admission rejects absent, malformed and revoked tokens before models or billing", async () => {
  for (const token of [null, "malformed", undefined]) {
    await withFixture(async (fixture) => {
      const response = await fixture.chat({ token });
      assertEquals(response.status, 400);
      assertEquals((await response.json()).code, "free_tier_bad_request");
      assertEquals(fixture.calls, token === undefined ? [ADMIT] : []);
    }, { revoked: true });
  }
});

for (const admissionFlag of [null, "false", "", "malformed", "TRUE "]) {
  const label = admissionFlag === null
    ? "unset"
    : JSON.stringify(admissionFlag);
  Deno.test(`installation authority cannot be disabled by ${label} configuration`, async () => {
    await withFixture(async (fixture) => {
      const response = await fixture.registrations[0](
        new Request("https://edge.test/free-tier-proxy/status", {
          headers: {
            authorization: "Bearer fake-accepted-key",
            "x-device-id": DEVICE_ID,
          },
        }),
      );
      fixture.responses.push(response);
      assertEquals(response.status, 400);
      assertEquals((await response.json()).code, "free_tier_bad_request");
      assertEquals(fixture.calls, []);
      assertEquals(fixture.rpcs, []);
    }, { admissionFlag });
    for (const token of [null, "malformed"]) {
      await withFixture(async (fixture) => {
        const response = await fixture.chat({ token });
        assertEquals(response.status, 400);
        assertEquals((await response.json()).code, "free_tier_bad_request");
        assertEquals(fixture.calls, []);
        assertEquals(fixture.rpcs, []);
      }, { admissionFlag });
    }
    await withFixture(async (fixture) => {
      const response = await fixture.chat();
      assertEquals(response.status, 400);
      assertEquals((await response.json()).code, "free_tier_bad_request");
      assertEquals(fixture.calls, [ADMIT]);
      assertEquals(fixture.rpc(RESERVE), []);
      assertEquals(fixture.rpc(DISPATCH), []);
      assertEquals(fixture.rpc(SETTLE), []);
    }, { admissionFlag, revoked: true });
    await withFixture(async (fixture) => {
      // The existing helper sends OTHER_DEVICE_ID. Only the server's DEVICE_ID
      // can own the reservation, including when the old flag says false.
      const response = await fixture.chat();
      assertEquals(response.status, 200);
      assertEquals(await response.text(), KNOWN_SSE);
      await fixture.waitSettlement();
      assertEquals(fixture.calls, [
        ADMIT,
        "models",
        RESERVE,
        DISPATCH,
        "completion",
        SETTLE,
      ]);
      assertAccounting(fixture, true, 0.012345);
      assertEquals(fixture.successfulSettlements, 1);
    }, { admissionFlag });
  });
}

Deno.test("accepted SSE uses authoritative admission, reserves and fences dispatch before completion, then settles exact cost", async () => {
  await withFixture(async (fixture) => {
    const response = await fixture.chat();
    assertEquals(response.status, 200);
    assertEquals(response.headers.get("content-type"), "text/event-stream");
    assertEquals(response.headers.get("x-free-tier-remaining"), "9");
    assertEquals(await response.text(), KNOWN_SSE);
    await fixture.waitSettlement();
    assertEquals(fixture.calls, [
      ADMIT,
      "models",
      RESERVE,
      DISPATCH,
      "completion",
      SETTLE,
    ]);
    assertAccounting(fixture, true, 0.012345);
    assertEquals(fixture.successfulSettlements, 1);
  });
});

Deno.test("web search shares the ten-message allowance and cannot bypass its cap", async () => {
  await withFixture(async (fixture) => {
    for (let index = 0; index < 10; index++) {
      // Search and ordinary chat spend the same allowance.
      const body = index % 2 === 0
        ? {
          plugins: [{ id: "web", max_results: 100, engine: "native" }],
          web_search_options: { search_context_size: "low" },
          max_tokens: 100_000,
        }
        : {};
      const response = await fixture.chat({ body });
      assertEquals(response.status, 200);
      assertEquals(
        response.headers.get("x-free-tier-remaining"),
        String(9 - index),
      );
      assertEquals(await response.text(), KNOWN_SSE);
      await fixture.waitFor(
        () => fixture.successfulSettlements === index + 1,
        "settled message",
      );
      const upstream = fixture.completionBodies[index];
      assertEquals(upstream.max_tokens, 2000);
      if (index % 2 === 0) {
        assertEquals(upstream.plugins, [{
          id: "web",
          max_results: 10,
          engine: "native",
        }]);
        assertEquals(upstream.web_search_options, {
          search_context_size: "low",
        });
      }
      assertEquals(upstream.provider, {
        max_price: { prompt: 1, completion: 3.5 },
      });
      const messages = upstream.messages as { role: string; content: string }[];
      assertEquals(messages[0], {
        role: "system",
        content: AI_SAFETY_SYSTEM_PROMPT,
      });
      assertEquals(fixture.rpc(RESERVE).length, index + 1);
      assertEquals(fixture.rpc(DISPATCH).length, index + 1);
      fixture.clock.advance(5001);
    }
    const response = await fixture.chat({ body: { plugins: [{ id: "web" }] } });
    assertEquals(response.status, 402);
    assertEquals((await response.json()).code, "free_tier_exhausted");
    assertEquals(fixture.rpc(RESERVE).length, 11);
    assertEquals(fixture.rpc(DISPATCH).length, 10);
    assertEquals(fixture.completionBodies.length, 10);
    assertEquals(fixture.rpc(SETTLE).length, 10);
    for (const call of fixture.rpc(SETTLE)) {
      assertEquals(call.parameters.p_delivered, true);
      assertEquals(call.parameters.p_actual_cost_usd, 0.012345);
    }
  }, { messageLimit: 10 });
});

Deno.test("web search keeps the plugin allowlist", async () => {
  await withFixture(async (fixture) => {
    for (
      const plugin of [{ id: "unreviewed" }, {
        id: "web",
        engine: "unreviewed",
      }]
    ) {
      const response = await fixture.chat({ body: { plugins: [plugin] } });
      assertEquals(response.status, 400);
      await response.text();
      fixture.clock.advance(5001);
    }
    assertEquals(fixture.rpc(RESERVE).length, 0);
    assertEquals(fixture.completionBodies.length, 0);
  });
});

Deno.test("reservation denial never dispatches, completes or settles", async () => {
  await withFixture(async (fixture) => {
    const response = await fixture.chat();
    assertEquals(response.status, 402);
    assertEquals((await response.json()).code, "free_tier_exhausted");
    assertEquals(fixture.calls, [ADMIT, "models", RESERVE]);
    assertEquals(fixture.successfulSettlements, 0);
  }, { denied: true });
});

Deno.test("failed dispatch fence cleans up only the never-dispatched reservation", async () => {
  await withFixture(async (fixture) => {
    const response = await fixture.chat();
    assertEquals(response.status, 502);
    await response.text();
    assertEquals(fixture.calls, [ADMIT, "models", RESERVE, DISPATCH, SETTLE]);
    assertAccounting(fixture, false, null);
    assertEquals(fixture.successfulSettlements, 1);
  }, { dispatchFails: true });
});

Deno.test("real 60000ms header deadline returns 502 and retains unknown dispatched charge", async () => {
  await withFixture(async (fixture) => {
    let returned = false;
    const pending = fixture.chat().then((response) => {
      returned = true;
      return response;
    });
    await fixture.waitFor(
      () => fixture.calls.includes("completion"),
      "completion fetch",
    );
    assert(fixture.clock.hasDelay(60_000));
    fixture.clock.advance(59_999);
    await Promise.resolve();
    assertEquals(returned, false);
    assertEquals(fixture.rpc(SETTLE).length, 0);
    assertEquals(fixture.completionSignal?.aborted, false);
    fixture.clock.advance(1);
    const response = await pending;
    assertEquals(response.status, 502);
    await response.text();
    assertEquals(fixture.completionSignal?.aborted, true);
    assertEquals(fixture.calls, [
      ADMIT,
      "models",
      RESERVE,
      DISPATCH,
      "completion",
      SETTLE,
    ]);
    assertAccounting(fixture, true, null);
    assertEquals(fixture.successfulSettlements, 1);
  }, { completion: "headers-stall" });
});

Deno.test("real 120000ms idle deadline errors SSE and retains unknown dispatched charge", async () => {
  await withFixture(async (fixture) => {
    const response = await fixture.chat();
    assertEquals(response.status, 200);
    const reader = response.body!.getReader();
    try {
      fixture.enqueue(PARTIAL);
      assertEquals(
        new TextDecoder().decode((await reader.read()).value),
        PARTIAL,
      );
      const rejected = assertRejects(
        () => reader.read(),
        Error,
        "upstream_stream_idle_timeout",
      );
      await fixture.waitFor(
        () => fixture.clock.hasDelay(120_000),
        "idle deadline",
      );
      fixture.clock.advance(119_999);
      await Promise.resolve();
      assertEquals(fixture.rpc(SETTLE).length, 0);
      fixture.clock.advance(1);
      await rejected;
      await fixture.waitSettlement();
      assertAccounting(fixture, true, null);
      assertEquals(fixture.successfulSettlements, 1);
    } finally {
      reader.releaseLock();
    }
  }, { completion: "controlled" });
});

Deno.test("downstream cancellation after partial SSE settles unknown cost once", async () => {
  await withFixture(async (fixture) => {
    const response = await fixture.chat();
    const reader = response.body!.getReader();
    try {
      fixture.enqueue(PARTIAL);
      assertEquals(
        new TextDecoder().decode((await reader.read()).value),
        PARTIAL,
      );
      await reader.cancel();
      await fixture.waitFor(
        () => fixture.rpc(SETTLE).length === 1,
        "settlement start",
      );
      assertEquals(fixture.successfulSettlements, 0);
      fixture.settlementGate.resolve();
      await fixture.waitSettlement();
      assertAccounting(fixture, true, null);
      assertEquals(fixture.successfulSettlements, 1);
    } finally {
      reader.releaseLock();
    }
  }, { completion: "controlled", holdSettlement: true });
});

Deno.test("EOF racing downstream cancellation shares one in-flight settlement", async () => {
  await withFixture(async (fixture) => {
    const response = await fixture.chat();
    const reader = response.body!.getReader();
    try {
      fixture.enqueue(PARTIAL);
      assertEquals(
        new TextDecoder().decode((await reader.read()).value),
        PARTIAL,
      );
      const pendingRead = reader.read();
      fixture.eof();
      const cancelled = reader.cancel();
      await Promise.all([pendingRead, cancelled]);
      await fixture.waitFor(
        () => fixture.rpc(SETTLE).length === 1,
        "racing settlement",
      );
      fixture.settlementGate.resolve();
      await fixture.waitSettlement();
      assertAccounting(fixture, true, null);
      assertEquals(fixture.successfulSettlements, 1);
    } finally {
      reader.releaseLock();
    }
  }, { completion: "controlled", holdSettlement: true });
});

Deno.test("failed settlement makes three bounded transport attempts with no refund or zero fallback", async () => {
  await withFixture(async (fixture) => {
    const response = await fixture.chat();
    fixture.enqueue(PARTIAL);
    fixture.eof();
    assertEquals(await response.text(), PARTIAL);
    for (let attempt = 1; attempt <= 2; attempt++) {
      await fixture.waitFor(
        () => fixture.clock.hasDelay(50),
        "settlement retry",
      );
      assertEquals(fixture.rpc(SETTLE).length, attempt);
      fixture.clock.advance(49);
      await Promise.resolve();
      assertEquals(fixture.rpc(SETTLE).length, attempt);
      fixture.clock.advance(1);
    }
    await fixture.waitSettlement();
    assertAccounting(fixture, true, null, 3);
    assertEquals(fixture.successfulSettlements, 0);
    assertEquals(fixture.calls, [
      ADMIT,
      "models",
      RESERVE,
      DISPATCH,
      "completion",
      SETTLE,
      SETTLE,
      SETTLE,
    ]);
  }, { completion: "controlled", settlementFails: true });
});

Deno.test("pre-switch admission reaches stored-hash validation with a rotated DB credential", async () => {
  const { deriveAdmissionToken, hashAdmissionToken } = await import(
    "./admission.ts"
  );
  const oldToken = await deriveAdmissionToken(
    DEVICE_ID,
    "22222222-2222-4222-8222-222222222222",
    "synthetic-legacy-hash-salt",
  );
  await withFixture(async (fixture) => {
    const response = await fixture.chat({ token: oldToken });
    assertEquals(response.status, 200);
    await response.text();
    await fixture.waitSettlement();
    assertEquals(fixture.rpc(ADMIT).map((call) => call.parameters), [{
      p_token_hash: await hashAdmissionToken(oldToken),
    }]);
    assertEquals(fixture.rpc(RESERVE)[0].parameters.p_device_id, DEVICE_ID);
  });
});

Deno.test("a second chat inside the device cooldown says when to retry, with a reason and no code", async () => {
  await withFixture(async (fixture) => {
    const first = await fixture.chat();
    assertEquals(first.status, 200);
    assertEquals(await first.text(), KNOWN_SSE);
    await fixture.waitSettlement();
    await Promise.all(fixture.background);
    fixture.clock.advance(2_000);
    const second = await fixture.chat();
    assertEquals(second.status, 429);
    const retryAfter = Number(second.headers.get("Retry-After"));
    assert(Number.isInteger(retryAfter) && retryAfter >= 1 && retryAfter <= 5);
    // Five-second window, two seconds already spent.
    assertEquals(retryAfter, 3);
    assertEquals(
      second.headers.get("Access-Control-Expose-Headers"),
      "Retry-After",
    );
    const body = await second.json();
    assertEquals(body.reason, "client_cooldown");
    // Shipped apps read only a code-less 429 as a plain rate limit.
    assertEquals(Object.hasOwn(body, "code"), false);
    // Refused before any reservation or upstream call.
    assertEquals(fixture.calls, [
      ADMIT,
      "models",
      RESERVE,
      DISPATCH,
      "completion",
      SETTLE,
      ADMIT,
    ]);
  });
});

for (
  const [reservationCode, code, reason] of [
    ["naming_limit", "free_tier_naming_limit", "naming_limit"],
    ["device_busy", "free_tier_busy", "device_busy"],
    ["client_limit", "free_tier_client_limit", "client_limit"],
  ] as const
) {
  Deno.test(`reservation refusal ${reservationCode} keeps its code and names a reason`, async () => {
    await withFixture(async (fixture) => {
      const response = await fixture.chat();
      assertEquals(response.status, 429);
      const body = await response.json();
      assertEquals([body.code, body.reason], [code, reason]);
      assertEquals(fixture.calls, [ADMIT, "models", RESERVE]);
      assertEquals(fixture.successfulSettlements, 0);
    }, { reservationCode });
  });
}

for (
  const [admissionCode, reason] of [
    ["admission_limit", "admission_limit"],
    ["already_issued", "already_issued"],
    ["revoked", "revoked"],
    ["not_an_admission_code", "admission_limit"],
    [undefined, "admission_limit"],
  ] as const
) {
  Deno.test(`admission refusal ${admissionCode ?? "without a code"} keeps its code and names a reason`, async () => {
    await withFixture(async (fixture) => {
      const response = await fixture.registrations[0](
        new Request("https://edge.test/free-tier-proxy/admission", {
          method: "POST",
          headers: {
            authorization: "Bearer fake-accepted-key",
            "x-device-id": DEVICE_ID,
            "x-free-tier-admission-nonce": crypto.randomUUID(),
          },
        }),
      );
      fixture.responses.push(response);
      assertEquals(response.status, 429);
      const body = await response.json();
      assertEquals([body.code, body.reason], [
        "free_tier_admission_limit",
        reason,
      ]);
      assertEquals(fixture.calls, ["issue_free_tier_install_admission"]);
    }, { admissionRefused: true, admissionCode });
  });
}

Deno.test("CORS allows only existing website origins and never emits a native wildcard", async () => {
  await withFixture(async (fixture) => {
    for (
      const origin of [
        null,
        "https://foreign.invalid",
        "null",
        "https://unboundchat.net.evil.invalid",
        "https://unboundchat.net",
        "https://www.unboundchat.net",
      ]
    ) {
      const allowed = origin === "https://unboundchat.net" ||
        origin === "https://www.unboundchat.net";
      for (const method of ["GET", "OPTIONS"]) {
        const headers = new Headers(
          method === "OPTIONS"
            ? {
              "Access-Control-Request-Method": "GET",
              "Access-Control-Request-Headers": "authorization, x-device-id",
            }
            : { authorization: "Bearer fake-accepted-key" },
        );
        if (origin !== null) headers.set("Origin", origin);
        const response = await fixture.registrations[0](
          new Request("https://edge.test/free-tier-proxy/models", {
            method,
            headers,
          }),
        );
        assertEquals(response.status, 200);
        assertEquals(
          response.headers.get("Access-Control-Allow-Origin"),
          allowed ? origin : null,
        );
        assertEquals(response.headers.get("Vary"), "Origin");
        assertEquals(
          response.headers.get("Access-Control-Allow-Methods"),
          "GET, POST, OPTIONS",
        );
        assertEquals(
          response.headers.get("Access-Control-Allow-Headers")?.includes(
            "authorization",
          ),
          true,
        );
        assertEquals(
          response.headers.get("Access-Control-Allow-Credentials"),
          null,
        );
        await response.text();
      }
      const denied = await fixture.registrations[0](
        new Request("https://edge.test/free-tier-proxy/models", {
          headers: origin === null ? {} : { Origin: origin },
        }),
      );
      assertEquals(denied.status, 401);
      assertEquals(
        denied.headers.get("Access-Control-Allow-Origin"),
        allowed ? origin : null,
      );
      assertEquals(denied.headers.get("Vary"), "Origin");
      await denied.text();
    }
  });
});
