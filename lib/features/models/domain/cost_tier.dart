// SPDX-License-Identifier: MIT
import 'dart:math' as math;

import '../data/repositories/model_repository.dart';

/// Coarse cost classification used to colour the model-row chip.
///
/// Tiers are calibrated against real OpenRouter pricing (max of prompt /
/// completion per 1M tokens). The ladder is intentionally tight at the
/// top end so anything north of $30/1M reads as "premium" rather than
/// being squeezed into a single $20–$60 band.
///
/// | Tier      | $/1M    | Examples                                |
/// | --------- | ------- | --------------------------------------- |
/// | free      | 0       | self-hosted, `:free` ids                |
/// | budget    | <0.5    | Llama 3.x, Mixtral                      |
/// | low       | 0.5–3   | GPT-4o-mini, Haiku                      |
/// | mid       | 3–10    | GPT-4o                                  |
/// | high      | 10–30   | Claude Sonnet                           |
/// | premium   | >30     | GPT-4 Turbo, o3-deep-research, Opus,    |
/// |           |         | o1, o1-pro                              |
/// | unknown   | n/a     | OpenAI direct, Gemini direct            |
enum CostTier { free, budget, low, mid, high, premium, unknown }

/// Resolve the cost tier of [model].
///
/// Self-hosted models and `:free` OpenRouter variants short-circuit to
/// [CostTier.free]. Direct OpenAI / Gemini providers don't expose
/// pricing, so they resolve to [CostTier.unknown] (neutral grey chip).
CostTier costTierFor(UnifiedModel model) {
  if (model.provider == ApiProviderType.selfHosted) return CostTier.free;
  if (model.id.toLowerCase().contains(':free')) return CostTier.free;

  if (model.promptPricing == null && model.completionPricing == null) {
    return CostTier.unknown;
  }

  // OpenRouter exposes prices in $/token. Multiply to $/1M for thresholds.
  final perMillion =
      math.max(model.promptPricing ?? 0, model.completionPricing ?? 0) *
      1000000;

  if (perMillion <= 0) return CostTier.free;
  if (perMillion < 0.5) return CostTier.budget;
  if (perMillion < 3) return CostTier.low;
  if (perMillion < 10) return CostTier.mid;
  if (perMillion < 30) return CostTier.high;
  return CostTier.premium;
}
