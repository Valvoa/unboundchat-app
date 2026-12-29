// SPDX-License-Identifier: MIT
import { assertEquals, assertRejects } from "@std/assert";
import {
  consumeAttachmentBudget,
  freeTierBodyErrorStatus,
  MAX_AGGREGATE_ATTACHMENT_CHARS,
  MAX_FREE_TIER_BODY_BYTES,
  readFreeTierBody,
} from "./request_limits.ts";

Deno.test("free-tier JSON is bounded before parsing", async () => {
  const error = await assertRejects(() =>
    readFreeTierBody(
      new Request("https://example.test", {
        method: "POST",
        headers: { "content-length": String(MAX_FREE_TIER_BODY_BYTES + 1) },
        body: "{}",
      }),
    )
  );
  assertEquals(freeTierBodyErrorStatus(error), 413);
});

Deno.test("free-tier JSON accepts a valid bounded object", async () => {
  const body = await readFreeTierBody(
    new Request("https://example.test", {
      method: "POST",
      body: JSON.stringify({ model: "test", messages: [] }),
    }),
  );
  assertEquals(body, { model: "test", messages: [] });
});

Deno.test("attachment budget is aggregate across every content part", () => {
  const budget = { used: 0 };
  assertEquals(
    consumeAttachmentBudget(
      "a".repeat(MAX_AGGREGATE_ATTACHMENT_CHARS - 1),
      budget,
    ),
    true,
  );
  assertEquals(consumeAttachmentBudget("b", budget), true);
  assertEquals(consumeAttachmentBudget("c", budget), false);
  assertEquals(budget.used, MAX_AGGREGATE_ATTACHMENT_CHARS);
});
