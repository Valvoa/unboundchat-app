// SPDX-License-Identifier: MIT
import { assert, assertEquals } from "@std/assert";
import {
  DEVICE_ID,
  type Fixture,
  TOKEN,
  withFixture,
} from "./index_test_harness.ts";

const WINDOW = "free_tier_client_window_usage";

/** A lifetime address row that the old status treated as exhausted. */
const EXHAUSTED_LIFETIME_ROW = {
  client_hash: "f".repeat(64),
  messages_used: 400,
  total_cost_usd: 9,
  reserved_cost_usd: 0,
  is_exhausted: true,
};

const EXHAUSTED_DEVICE_ROW = {
  device_id: DEVICE_ID,
  messages_used: 10,
  total_cost_usd: 0.2,
  reserved_cost_usd: 0,
  is_exhausted: true,
};

/**
 * Sends GET /status. The lifetime free_tier_client_usage row is served when
 * asked for, so a status that still reads it shows up in the answer.
 */
async function status(
  fixture: Fixture,
): Promise<{ response: Response; lifetimeReads: number }> {
  let lifetimeReads = 0;
  const fetch = globalThis.fetch;
  globalThis.fetch = (input, init) => {
    const request = new Request(input, init);
    if (
      request.method === "GET" &&
      new URL(request.url).pathname === "/rest/v1/free_tier_client_usage"
    ) {
      lifetimeReads++;
      return Promise.resolve(Response.json([EXHAUSTED_LIFETIME_ROW]));
    }
    return fetch(input, init);
  };
  try {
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
    return { response, lifetimeReads };
  } finally {
    globalThis.fetch = fetch;
  }
}

Deno.test("2437a: a full address window with no device row is network_limited", async () => {
  await withFixture(async (fixture) => {
    const { response, lifetimeReads } = await status(fixture);
    assertEquals(response.status, 200);
    const body = await response.json();
    assertEquals(body.network_limited, true);
    assertEquals(body.is_exhausted, false);
    assertEquals(body.messages_used, 0);
    assertEquals(fixture.rpc(WINDOW).length, 1);
    assertEquals(lifetimeReads, 0);
  }, { clientWindow: { messages_used: 20, cost_usd: 0 } });
});

Deno.test("2437b: an exhausted lifetime address row no longer limits an empty window", async () => {
  await withFixture(async (fixture) => {
    const { response, lifetimeReads } = await status(fixture);
    assertEquals(response.status, 200);
    const body = await response.json();
    assertEquals(body.network_limited, false);
    assertEquals(body.is_exhausted, false);
    assertEquals(lifetimeReads, 0);
  }, { clientWindow: { messages_used: 0, cost_usd: 0 } });
});

Deno.test("2437c: window cost at $1.00 with fewer than 20 messages is network_limited", async () => {
  await withFixture(async (fixture) => {
    const { response } = await status(fixture);
    assertEquals(response.status, 200);
    const body = await response.json();
    assertEquals(body.network_limited, true);
    assertEquals(body.is_exhausted, false);
  }, { clientWindow: { messages_used: 3, cost_usd: 1 } });
});

Deno.test("2437d: an exhausted device keeps is_exhausted while the window is fine", async () => {
  await withFixture(async (fixture) => {
    const { response } = await status(fixture);
    assertEquals(response.status, 200);
    const body = await response.json();
    assertEquals(body.network_limited, false);
    assertEquals(body.is_exhausted, true);
    assertEquals(body.messages_used, 10);
  }, {
    deviceUsage: EXHAUSTED_DEVICE_ROW,
    clientWindow: { messages_used: 2, cost_usd: 0.1 },
  });
});

Deno.test("2437e: an exhausted device keeps the device reason when the window is full", async () => {
  await withFixture(async (fixture) => {
    const { response } = await status(fixture);
    assertEquals(response.status, 200);
    const body = await response.json();
    assertEquals(body.network_limited, false);
    assertEquals(body.is_exhausted, true);
  }, {
    deviceUsage: EXHAUSTED_DEVICE_ROW,
    clientWindow: { messages_used: 20, cost_usd: 1 },
  });
});

Deno.test("2437f: a failed window read answers the existing unavailable response", async () => {
  await withFixture(async (fixture) => {
    const { response } = await status(fixture);
    assertEquals(response.status, 503);
    assertEquals((await response.json()).code, "free_tier_unavailable");
    assert(
      fixture.logs.some((args) =>
        String(args[0]).includes('"event":"proxy.status.failed"') &&
        String(args[0]).includes('"error_code":"free_tier_usage_unavailable"')
      ),
    );
    assert(!JSON.stringify(fixture.logs).includes("CONTENT_SENTINEL"));
  }, { clientWindow: "fails" });
});
