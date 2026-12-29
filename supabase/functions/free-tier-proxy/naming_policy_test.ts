// SPDX-License-Identifier: MIT
import { assertEquals, assertRejects } from "@std/assert";
import { RequestBodyError } from "../_shared/request_body.ts";
import {
  applyFreeTierNamingPolicy,
  DEFAULT_FREE_TIER_NAMING_MODEL,
  isFreeTierNamingPurpose,
  MAX_FREE_TIER_NAMING_BODY_BYTES,
  MAX_FREE_TIER_NAMING_OUTPUT_TOKENS,
  readFreeTierNamingBody,
} from "./naming_policy.ts";

Deno.test("naming purpose detection is case-insensitive", () => {
  assertEquals(isFreeTierNamingPurpose("NaMiNg"), true);
  assertEquals(isFreeTierNamingPurpose(" naming "), true);
  assertEquals(isFreeTierNamingPurpose("chat"), false);
});

Deno.test("naming policy overwrites model and strips capability inputs", () => {
  const result = applyFreeTierNamingPolicy(
    {
      model: "attacker/expensive-model",
      messages: [{ role: "user", content: "Name this" }],
      tools: [{ type: "function" }],
      tool_choice: "required",
      plugins: [{ id: "web" }],
      web_search_options: { search_context_size: "high" },
    },
    DEFAULT_FREE_TIER_NAMING_MODEL,
  );

  assertEquals(result.model, DEFAULT_FREE_TIER_NAMING_MODEL);
  assertEquals(result.tools, undefined);
  assertEquals(result.tool_choice, undefined);
  assertEquals(result.plugins, undefined);
  assertEquals(result.web_search_options, undefined);
});

Deno.test("naming policy sets and clamps max_tokens", () => {
  assertEquals(
    applyFreeTierNamingPolicy({}, DEFAULT_FREE_TIER_NAMING_MODEL).max_tokens,
    MAX_FREE_TIER_NAMING_OUTPUT_TOKENS,
  );
  assertEquals(
    applyFreeTierNamingPolicy(
      { max_tokens: 1000 },
      DEFAULT_FREE_TIER_NAMING_MODEL,
    ).max_tokens,
    MAX_FREE_TIER_NAMING_OUTPUT_TOKENS,
  );
  assertEquals(
    applyFreeTierNamingPolicy(
      { max_tokens: 64.9 },
      DEFAULT_FREE_TIER_NAMING_MODEL,
    ).max_tokens,
    64,
  );
});

Deno.test("naming body reader enforces the 16 KiB raw-byte limit", async () => {
  const accepted = JSON.stringify({ prompt: "small" });
  assertEquals(
    await readFreeTierNamingBody(
      new Request("https://example.test", { method: "POST", body: accepted }),
    ),
    { prompt: "small" },
  );

  await assertRejects(
    () =>
      readFreeTierNamingBody(
        new Request("https://example.test", {
          method: "POST",
          body: "x".repeat(MAX_FREE_TIER_NAMING_BODY_BYTES + 1),
        }),
      ),
    RequestBodyError,
    "REQUEST_TOO_LARGE",
  );
});
