// SPDX-License-Identifier: MIT
import { assertEquals } from "@std/assert";
import {
  buildOpenRouterProviderPreferences,
  openRouterZdrProviderPreferences,
  validateOpenRouterProviderPreferences,
} from "./provider_preferences.ts";

Deno.test("forwards the exact deny-retention provider preferences", () => {
  assertEquals(
    validateOpenRouterProviderPreferences({
      zdr: true,
      data_collection: "deny",
      require_parameters: true,
    }),
    openRouterZdrProviderPreferences,
  );
});

Deno.test("omits provider preferences when ZDR routing is absent", () => {
  assertEquals(validateOpenRouterProviderPreferences(undefined), undefined);
});

Deno.test("server price ceiling is present without client preferences", () => {
  assertEquals(
    buildOpenRouterProviderPreferences(undefined, 1, 3.5),
    { max_price: { prompt: 1, completion: 3.5 } },
  );
});

Deno.test("server price ceiling layers onto exact ZDR preferences", () => {
  assertEquals(
    buildOpenRouterProviderPreferences(
      {
        zdr: true,
        data_collection: "deny",
        require_parameters: true,
      },
      1,
      3.5,
    ),
    {
      ...openRouterZdrProviderPreferences,
      max_price: { prompt: 1, completion: 3.5 },
    },
  );
});

Deno.test("rejects weakened or widened provider preferences", () => {
  for (
    const value of [
      null,
      {},
      { zdr: false, data_collection: "deny", require_parameters: true },
      { zdr: true, data_collection: "allow", require_parameters: true },
      { zdr: true, data_collection: "deny", require_parameters: false },
      {
        zdr: true,
        data_collection: "deny",
        require_parameters: true,
        order: ["unknown-provider"],
      },
      {
        zdr: true,
        data_collection: "deny",
        require_parameters: true,
        max_price: { prompt: 0, completion: 0 },
      },
      { max_price: { prompt: 0, completion: 0 } },
    ]
  ) {
    assertEquals(validateOpenRouterProviderPreferences(value), null);
    assertEquals(buildOpenRouterProviderPreferences(value, 1, 3.5), null);
  }
});

Deno.test("quality routing preserves server price limits and ZDR", () => {
  const quality = {
    sort: "exacto",
    quantizations: ["fp16", "bf16", "fp32", "unknown"],
  };
  assertEquals(buildOpenRouterProviderPreferences(quality, 1, 3.5), {
    ...quality,
    max_price: { prompt: 1, completion: 3.5 },
  });
  assertEquals(
    buildOpenRouterProviderPreferences(
      { ...quality, ...openRouterZdrProviderPreferences },
      1,
      3.5,
    ),
    {
      ...quality,
      ...openRouterZdrProviderPreferences,
      max_price: { prompt: 1, completion: 3.5 },
    },
  );
});

Deno.test("quality validation rejects price overrides and malformed filters", () => {
  for (
    const provider of [
      { sort: "price" },
      { sort: "exacto", only: ["unreviewed"] },
      { quantizations: [] },
      { quantizations: "fp16" },
      { quantizations: ["fp8"] },
      { sort: "exacto", zdr: false },
      { sort: "exacto", max_price: {} },
    ]
  ) assertEquals(validateOpenRouterProviderPreferences(provider), null);
});
