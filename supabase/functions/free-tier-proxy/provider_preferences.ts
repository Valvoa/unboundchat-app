// SPDX-License-Identifier: MIT
export const openRouterZdrProviderPreferences = Object.freeze({
  zdr: true,
  data_collection: "deny",
  require_parameters: true,
});

export function validateOpenRouterProviderPreferences(
  value: unknown,
): Record<string, unknown> | null | undefined {
  if (value === undefined) return undefined;
  if (value === null || typeof value !== "object" || Array.isArray(value)) {
    return null;
  }

  const preferences = value as Record<string, unknown>;
  const allowed = new Set([
    "zdr",
    "data_collection",
    "require_parameters",
    "sort",
    "quantizations",
  ]);
  if (Object.keys(preferences).some((key) => !allowed.has(key))) return null;
  const hasPrivacy = ["zdr", "data_collection", "require_parameters"]
    .some((key) => key in preferences);
  if (
    hasPrivacy && (
      preferences.zdr !== true || preferences.data_collection !== "deny" ||
      ("require_parameters" in preferences &&
        preferences.require_parameters !== true)
    )
  ) return null;
  if ("sort" in preferences && preferences.sort !== "exacto") return null;
  if ("quantizations" in preferences) {
    const levels = preferences.quantizations;
    const supported = new Set(["fp16", "bf16", "fp32", "unknown"]);
    if (
      !Array.isArray(levels) || levels.length === 0 ||
      levels.some((level) => typeof level !== "string" || !supported.has(level))
    ) {
      return null;
    }
  }
  if (Object.keys(preferences).length === 0) return null;
  if (hasPrivacy && !("require_parameters" in preferences)) {
    // 1.5.168 chat omitted this flag. Always supply the stricter server value;
    // explicit false/null and every unreviewed routing field remain invalid.
    console.log(JSON.stringify({
      event: "proxy.provider.normalized",
      compatibility: "legacy_zdr",
      require_parameters: true,
    }));
  }
  return {
    ...(hasPrivacy ? openRouterZdrProviderPreferences : {}),
    ...("sort" in preferences ? { sort: "exacto" } : {}),
    ...("quantizations" in preferences
      ? { quantizations: [...preferences.quantizations as string[]] }
      : {}),
  };
}

export function buildOpenRouterProviderPreferences(
  clientProvider: unknown,
  maxPricePromptPerM: number,
  maxPriceCompletionPerM: number,
): Record<string, unknown> | null {
  const validated = validateOpenRouterProviderPreferences(clientProvider);
  if (validated === null) return null;

  return {
    ...validated,
    // OpenRouter provider.max_price uses USD per million tokens.
    max_price: {
      prompt: maxPricePromptPerM,
      completion: maxPriceCompletionPerM,
    },
  };
}
