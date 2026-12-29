// SPDX-License-Identifier: MIT
import { assertEquals } from "@std/assert";
import { observeOpenRouterUsage } from "./usage_accounting.ts";

const EMPTY = { promptTokens: 0, completionTokens: 0, costUsd: null };

Deno.test("authoritative OpenRouter usage accepts exact total cost", () => {
  assertEquals(
    observeOpenRouterUsage({
      usage: {
        prompt_tokens: 123,
        completion_tokens: 45,
        cost: 0.012345,
        server_tool_use: { web_search_requests: 2 },
      },
    }, EMPTY),
    { promptTokens: 123, completionTokens: 45, costUsd: 0.012345 },
  );
});

Deno.test("missing or malformed cost remains fail-safe unknown", () => {
  assertEquals(
    observeOpenRouterUsage({
      usage: { prompt_tokens: -1, completion_tokens: 1.5, cost: "0" },
    }, EMPTY),
    EMPTY,
  );
});
