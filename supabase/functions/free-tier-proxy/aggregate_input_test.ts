// SPDX-License-Identifier: MIT
import { assertEquals } from "@std/assert";
import { TOKEN, withFixture } from "./index_test_harness.ts";

Deno.test("valid JSON arguments share the budget with schemas before dispatch", async () => {
  const argumentsJson = JSON.stringify({ payload: "a".repeat(3976) });
  assertEquals(argumentsJson.length, 3990);
  assertEquals(JSON.parse(argumentsJson).payload.length, 3976);
  await withFixture(async (fixture) => {
    const response = await fixture.registrations[0](
      new Request("https://edge.test/free-tier-proxy/chat/completions", {
        method: "POST",
        headers: {
          authorization: "Bearer fake-accepted-key",
          "content-type": "application/json",
          "x-free-tier-admission": TOKEN,
        },
        body: JSON.stringify({
          model: "fixture/cheap",
          messages: [{
            role: "assistant",
            tool_calls: [0, 1].map((id) => ({
              id: `call_${id}`,
              type: "function",
              function: { name: "calculate", arguments: argumentsJson },
            })),
          }],
          tools: [{
            type: "function",
            function: {
              name: "calculate",
              description: "calculator",
              parameters: {
                type: "object",
                properties: { payload: { type: "string" } },
              },
            },
          }],
        }),
      }),
    );
    fixture.responses.push(response);
    assertEquals(response.status, 400);
    await response.text();
    assertEquals(fixture.rpc("reserve_free_tier_request"), []);
    assertEquals(fixture.calls.includes("completion"), false);
    assertEquals(fixture.calls.includes("models"), false);
  });
});

Deno.test("aggregate tool history is rejected before catalog fetch reservation or upstream dispatch", async () => {
  await withFixture(async (fixture) => {
    const response = await fixture.registrations[0](
      new Request(
        "https://edge.test/free-tier-proxy/chat/completions",
        {
          method: "POST",
          headers: {
            authorization: "Bearer fake-accepted-key",
            "content-type": "application/json",
            "x-free-tier-admission": TOKEN,
          },
          body: JSON.stringify({
            model: "fixture/cheap",
            messages: [{
              role: "assistant",
              tool_calls: [0, 1, 2].map((id) => ({
                id: `call_${id}`,
                type: "function",
                function: { name: "calculate", arguments: "a".repeat(3000) },
              })),
            }],
          }),
        },
      ),
    );
    fixture.responses.push(response);
    if (response.status === 200) {
      await response.text();
      await fixture.waitSettlement();
    }
    assertEquals(response.status, 400);
    assertEquals(fixture.rpc("reserve_free_tier_request"), []);
    assertEquals(fixture.calls.includes("completion"), false);
    assertEquals(fixture.calls.includes("models"), false);
  });
});

for (
  const [name, extra] of [
    ["tool schemas share the aggregate budget", {
      messages: [{ role: "user", content: "hello" }],
      tools: [0, 1, 2].map(() => ({
        type: "function",
        function: {
          name: "calculate",
          description: "calculator",
          parameters: { type: "object", description: "a".repeat(2900) },
        },
      })),
    }],
    ["message text and arguments share the same budget", {
      messages: [{
        role: "assistant",
        content: "a".repeat(4000),
        tool_calls: [{
          id: "call_one",
          type: "function",
          function: { name: "calculate", arguments: "a".repeat(4000) },
        }],
      }],
    }],
    ["overlong provided arguments are refused rather than replaced", {
      messages: [{
        role: "assistant",
        tool_calls: [{
          id: "call_one",
          type: "function",
          function: { name: "calculate", arguments: "a".repeat(4001) },
        }],
      }],
    }],
  ] as const
) {
  Deno.test(name, async () => {
    await withFixture(async (fixture) => {
      const response = await fixture.registrations[0](
        new Request(
          "https://edge.test/free-tier-proxy/chat/completions",
          {
            method: "POST",
            headers: {
              authorization: "Bearer fake-accepted-key",
              "content-type": "application/json",
              "x-free-tier-admission": TOKEN,
            },
            body: JSON.stringify({ model: "fixture/cheap", ...extra }),
          },
        ),
      );
      fixture.responses.push(response);
      assertEquals(response.status, 400);
      await response.text();
      assertEquals(fixture.rpc("reserve_free_tier_request"), []);
      assertEquals(fixture.calls.includes("completion"), false);
      assertEquals(fixture.calls.includes("models"), false);
    });
  });
}

Deno.test("bounded text and tools retain a separately budgeted attachment", async () => {
  await withFixture(async (fixture) => {
    const response = await fixture.registrations[0](
      new Request(
        "https://edge.test/free-tier-proxy/chat/completions",
        {
          method: "POST",
          headers: {
            authorization: "Bearer fake-accepted-key",
            "content-type": "application/json",
            "x-free-tier-admission": TOKEN,
          },
          body: JSON.stringify({
            model: "fixture/cheap",
            messages: [{
              role: "user",
              content: [
                { type: "text", text: "hello" },
                {
                  type: "image_url",
                  image_url: { url: "a".repeat(20000) },
                },
              ],
            }],
            tools: [{
              type: "function",
              function: {
                name: "calculate",
                description: "calculator",
                parameters: {
                  type: "object",
                  properties: { data: { type: "string" } },
                },
              },
            }],
          }),
        },
      ),
    );
    fixture.responses.push(response);
    assertEquals(response.status, 200);
    await response.text();
    await fixture.waitSettlement();
    assertEquals(fixture.rpc("reserve_free_tier_request").length, 1);
    assertEquals(fixture.calls.includes("completion"), true);
  });
});
