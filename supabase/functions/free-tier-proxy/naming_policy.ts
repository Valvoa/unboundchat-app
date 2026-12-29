// SPDX-License-Identifier: MIT
import { readBoundedJson } from "../_shared/request_body.ts";

export const FREE_TIER_NAMING_PURPOSE = "naming";
export const DEFAULT_FREE_TIER_NAMING_MODEL = "google/gemini-3.5-flash-lite";
export const MAX_FREE_TIER_NAMING_BODY_BYTES = 16 * 1024;
export const MAX_FREE_TIER_NAMING_OUTPUT_TOKENS = 128;

export function isFreeTierNamingPurpose(value: string | null): boolean {
  return value?.trim().toLowerCase() === FREE_TIER_NAMING_PURPOSE;
}

export async function readFreeTierNamingBody(
  request: Request,
): Promise<unknown> {
  return await readBoundedJson(request, MAX_FREE_TIER_NAMING_BODY_BYTES);
}

/**
 * Applies every naming-specific request-shape rule to server-owned values.
 * The caller still performs the shared message and provider validation.
 */
export function applyFreeTierNamingPolicy(
  body: Record<string, unknown>,
  namingModel: string,
): Record<string, unknown> {
  const requestedMaxTokens = body.max_tokens;
  const maxTokens = typeof requestedMaxTokens === "number" &&
      Number.isFinite(requestedMaxTokens)
    ? Math.max(
      1,
      Math.min(
        MAX_FREE_TIER_NAMING_OUTPUT_TOKENS,
        Math.floor(requestedMaxTokens),
      ),
    )
    : MAX_FREE_TIER_NAMING_OUTPUT_TOKENS;

  const sanitized: Record<string, unknown> = {
    ...body,
    model: namingModel,
    max_tokens: maxTokens,
  };

  // Naming never needs capability-bearing tool or web augmentation inputs.
  delete sanitized.tools;
  delete sanitized.tool_choice;
  delete sanitized.plugins;
  delete sanitized.web_search_options;
  return sanitized;
}
