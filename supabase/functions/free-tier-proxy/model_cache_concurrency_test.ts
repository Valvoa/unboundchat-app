// SPDX-License-Identifier: MIT
import { assertEquals } from "@std/assert";
import { withFixture } from "./index_test_harness.ts";

Deno.test("one cold catalog burst shares one actual handler-owned upstream fetch", async () => {
  await withFixture(async (fixture) => {
    const pending = Array.from(
      { length: 50 },
      () =>
        fixture.registrations[0](
          new Request("https://edge.test/free-tier-proxy/models", {
            headers: { authorization: "Bearer fake-accepted-key" },
          }),
        ),
    );
    const responses = await Promise.all(pending);
    for (const response of responses) {
      fixture.responses.push(response);
      assertEquals(response.status, 200);
      const body = await response.json();
      assertEquals(body.data.length, 1);
      assertEquals(body.data[0].id, "fixture/cheap");
    }
    assertEquals(fixture.calls.filter((call) => call === "models").length, 1);
  });
});

Deno.test("expired failure has one refresh owner, keeps last good catalog and releases retry", async () => {
  await withFixture(async (fixture) => {
    const fetch = globalThis.fetch;
    let failed = false;
    let upstreamFetches = 0;
    globalThis.fetch = async (input, init) => {
      const request = new Request(input, init);
      if (request.url === "https://openrouter.ai/api/v1/models") {
        upstreamFetches++;
        if (failed) return Response.json({}, { status: 503 });
      }
      return await fetch(input, init);
    };
    const models = async () => {
      const response = await fixture.registrations[0](
        new Request("https://edge.test/free-tier-proxy/models", {
          headers: { authorization: "Bearer fake-accepted-key" },
        }),
      );
      fixture.responses.push(response);
      assertEquals(response.status, 200);
      const body = await response.json();
      assertEquals(body.data[0].id, "fixture/cheap");
    };
    await models();
    assertEquals(upstreamFetches, 1);
    fixture.clock.advance(5 * 60 * 1000 + 1);
    failed = true;
    await Promise.all(Array.from({ length: 50 }, models));
    assertEquals(upstreamFetches, 2);
    failed = false;
    await Promise.all(Array.from({ length: 50 }, models));
    assertEquals(upstreamFetches, 3);
    await models();
    assertEquals(upstreamFetches, 3);
  });
});
