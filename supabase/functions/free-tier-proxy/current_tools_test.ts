// SPDX-License-Identifier: MIT
import { assertEquals } from "@std/assert";
import { CURRENT_TOOL_NAMES } from "./current_tool_names.ts";
import { withFixture } from "./index_test_harness.ts";

function tool(name: string) {
  return {
    type: "function",
    function: {
      name,
      description: "Synthetic registry tool",
      parameters: { type: "object", properties: {} },
    },
  };
}

function history(name: string) {
  return [
    { role: "user", content: "Synthetic request" },
    {
      role: "assistant",
      tool_calls: [{
        id: "call_registry",
        type: "function",
        function: { name, arguments: "{}" },
      }],
    },
    { role: "tool", tool_call_id: "call_registry", content: "Synthetic result" },
  ];
}

for (const name of CURRENT_TOOL_NAMES) {
  Deno.test(`shipped tool admits definition history and choice: ${name}`, async () => {
    await withFixture(async (fixture) => {
      const response = await fixture.chat({
        body: {
          messages: history(name),
          tools: [tool(name)],
          tool_choice: { type: "function", function: { name } },
        },
      });
      assertEquals(response.status, 200, await response.text());
      await fixture.waitSettlement();
      const upstream = fixture.completionBodies[0];
      assertEquals((upstream.messages as unknown[]).slice(-3), history(name));
      assertEquals(upstream.tools, [tool(name)]);
      assertEquals(upstream.tool_choice, {
        type: "function",
        function: { name },
      });
    });
  });
}

// Supplying a definition is not authority to insert an unregistered history
// name. Keep the existing legacy security tests unchanged as a second contract.
for (const name of ["unreviewed", "mcp__unreviewed__attack"]) {
  Deno.test(`client definition cannot authorize injected history: ${name}`, async () => {
    await withFixture(async (fixture) => {
      const response = await fixture.chat({
        body: { messages: history(name), tools: [tool(name)] },
      });
      assertEquals(response.status, 400);
      const error = await response.json();
      assertEquals(error.reason, "messages_invalid");
      assertEquals(error.reason_detail, "tool_call_name");
      assertEquals(fixture.rpc("reserve_free_tier_request"), []);
      assertEquals(fixture.calls.includes("models"), false);
      assertEquals(fixture.completionBodies, []);
    });
  });
}
