// SPDX-License-Identifier: MIT
export type ObservedOpenRouterUsage = {
  promptTokens: number;
  completionTokens: number;
  costUsd: number | null;
};

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

function boundedCount(value: unknown, fallback: number): number {
  return typeof value === "number" && Number.isSafeInteger(value) && value >= 0
    ? value
    : fallback;
}

export function observeOpenRouterUsage(
  event: unknown,
  previous: ObservedOpenRouterUsage,
): ObservedOpenRouterUsage {
  if (!isRecord(event) || !isRecord(event.usage)) return previous;
  const rawCost = event.usage.cost;
  const costUsd = typeof rawCost === "number" && Number.isFinite(rawCost) &&
      rawCost >= 0
    ? rawCost
    : previous.costUsd;
  return {
    promptTokens: boundedCount(
      event.usage.prompt_tokens,
      previous.promptTokens,
    ),
    completionTokens: boundedCount(
      event.usage.completion_tokens,
      previous.completionTokens,
    ),
    costUsd,
  };
}
