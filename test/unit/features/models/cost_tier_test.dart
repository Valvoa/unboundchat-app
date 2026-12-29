// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/models/domain/cost_tier.dart';

UnifiedModel _model({
  String id = 'openai/gpt-test',
  ApiProviderType provider = ApiProviderType.openRouter,
  double? prompt,
  double? completion,
}) {
  return UnifiedModel(
    id: id,
    name: 'Test',
    provider: provider,
    promptPricing: prompt,
    completionPricing: completion,
  );
}

void main() {
  group('costTierFor', () {
    test('self-hosted always resolves to free', () {
      expect(
        costTierFor(_model(provider: ApiProviderType.selfHosted)),
        CostTier.free,
      );
    });

    test(':free OpenRouter variant resolves to free', () {
      expect(costTierFor(_model(id: 'meta/llama-3.1-8b:free')), CostTier.free);
    });

    test('null pricing on a non-OpenRouter direct provider → unknown', () {
      expect(
        costTierFor(_model(provider: ApiProviderType.openAi)),
        CostTier.unknown,
      );
      expect(
        costTierFor(_model(provider: ApiProviderType.google)),
        CostTier.unknown,
      );
    });

    test('zero-cost OpenRouter pricing → free', () {
      expect(costTierFor(_model(prompt: 0, completion: 0)), CostTier.free);
    });

    test('sub-\$0.5/1M prices land in budget', () {
      // $0.20/1M output (Llama-ish, very cheap)
      expect(
        costTierFor(_model(prompt: 0.0000001, completion: 0.0000002)),
        CostTier.budget,
      );
      // $0.30/1M output
      expect(
        costTierFor(_model(prompt: 0.0000001, completion: 0.0000003)),
        CostTier.budget,
      );
    });

    test('\$0.5–\$3/1M prices land in low', () {
      // $0.60/1M (GPT-4o-mini-style)
      expect(
        costTierFor(_model(prompt: 0.00000015, completion: 0.0000006)),
        CostTier.low,
      );
      // $2/1M
      expect(
        costTierFor(_model(prompt: 0.000001, completion: 0.000002)),
        CostTier.low,
      );
      // Boundary at $0.5/1M: >= 0.5 lands in low.
      expect(
        costTierFor(_model(prompt: 0.0000005, completion: 0.0000005)),
        CostTier.low,
      );
    });

    test('\$3–\$10/1M prices land in mid', () {
      // $4/1M output (Haiku-style)
      expect(
        costTierFor(_model(prompt: 0.000001, completion: 0.000004)),
        CostTier.mid,
      );
      // $9/1M
      expect(
        costTierFor(_model(prompt: 0.0000025, completion: 0.000009)),
        CostTier.mid,
      );
    });

    test('\$10–\$30/1M prices land in high', () {
      // $15/1M (Claude Sonnet-style)
      expect(
        costTierFor(_model(prompt: 0.000003, completion: 0.000015)),
        CostTier.high,
      );
      // $25/1M
      expect(
        costTierFor(_model(prompt: 0.000005, completion: 0.000025)),
        CostTier.high,
      );
    });

    test('>\$30/1M prices land in premium', () {
      // $30/1M output (GPT-4 Turbo-style — boundary into premium)
      expect(
        costTierFor(_model(prompt: 0.00001, completion: 0.00003)),
        CostTier.premium,
      );
      // $40/1M (o3-deep-research-style)
      expect(
        costTierFor(_model(prompt: 0.00001, completion: 0.00004)),
        CostTier.premium,
      );
      // $75/1M (Claude Opus-style)
      expect(
        costTierFor(_model(prompt: 0.000015, completion: 0.000075)),
        CostTier.premium,
      );
      // Extreme: $600/1M (o1-pro)
      expect(
        costTierFor(_model(prompt: 0.0001, completion: 0.0006)),
        CostTier.premium,
      );
    });

    test('uses max(prompt, completion) for tiering', () {
      // Cheap prompt, expensive completion → tier follows the higher of
      // the two so the chip reflects the reasoning-heavy bill cost.
      final tier = costTierFor(_model(prompt: 0.0000001, completion: 0.00005));
      expect(tier, CostTier.premium);
    });

    test('boundary: just below \$3/1M still low', () {
      // Use 2.999 instead of 3 to dodge the < strict bound.
      expect(
        costTierFor(_model(prompt: 0.000002999, completion: 0.000002999)),
        CostTier.low,
      );
    });

    test('boundary: exactly \$3/1M crosses into mid', () {
      expect(
        costTierFor(_model(prompt: 0.000003, completion: 0.000003)),
        CostTier.mid,
      );
    });
  });
}
