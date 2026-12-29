// SPDX-License-Identifier: MIT
export interface OpenRouterModelPricing {
  prompt?: unknown;
  completion?: unknown;
}

function parseNonNegativePrice(value: unknown): number | null {
  if (typeof value !== "string" && typeof value !== "number") return null;
  if (typeof value === "string" && value.trim().length === 0) return null;

  const price = Number(value);
  return Number.isFinite(price) && price >= 0 ? price : null;
}

export function isWithinFreeTierPriceLimits(
  pricing: OpenRouterModelPricing,
  promptLimitPerMillion: number,
  completionLimitPerMillion: number,
): boolean {
  const promptPrice = parseNonNegativePrice(pricing.prompt);
  const completionPrice = parseNonNegativePrice(pricing.completion);
  if (promptPrice === null || completionPrice === null) return false;

  return promptPrice * 1_000_000 <= promptLimitPerMillion &&
    completionPrice * 1_000_000 <= completionLimitPerMillion;
}
