// SPDX-License-Identifier: MIT
import { assertEquals } from "@std/assert";
import { isWithinFreeTierPriceLimits } from "./model_filter.ts";

const PROMPT_LIMIT_PER_MILLION = 1;
const COMPLETION_LIMIT_PER_MILLION = 3.5;

Deno.test("negative OpenRouter pricing sentinel is rejected", () => {
  assertEquals(
    isWithinFreeTierPriceLimits(
      { prompt: "-1", completion: "-1" },
      PROMPT_LIMIT_PER_MILLION,
      COMPLETION_LIMIT_PER_MILLION,
    ),
    false,
  );
});

Deno.test("normal OpenRouter pricing within limits is accepted", () => {
  assertEquals(
    isWithinFreeTierPriceLimits(
      { prompt: "0.000001", completion: "0.0000035" },
      PROMPT_LIMIT_PER_MILLION,
      COMPLETION_LIMIT_PER_MILLION,
    ),
    true,
  );
});
