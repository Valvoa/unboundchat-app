// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';

import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/services/api/streaming_chunk.dart';
import 'package:unboundchat/services/cost/cost_reservation_ledger.dart';
import 'package:unboundchat/services/cost/direct_model_pricing.dart';

void main() {
  final usage = TokenUsage(
    requestStartedAt: DateTime.utc(2026, 10, 1),
    promptTokens: 1000000,
    completionTokens: 1000000,
    totalTokens: 2000000,
  );
  const liveFlash = UnifiedModel(
    id: 'google/gemini-3.8-flash',
    name: 'Gemini 3.8 Flash',
    provider: ApiProviderType.openRouter,
    promptPricing: 0.000001,
    completionPricing: 0.000002,
  );

  double? estimate(
    ApiProviderType provider,
    String modelId, {
    List<UnifiedModel> models = const [],
  }) => estimateCatalogGenerationCost(
    models: models,
    provider: provider,
    modelId: modelId,
    usage: usage,
  );

  test("Google-direct ignores an OpenRouter twin's different tariff", () {
    expect(
      estimate(ApiProviderType.google, 'gemini-3.8-flash', models: [liveFlash]),
      closeTo(4.5, 1e-9),
    );
    // Google's model list may keep the resource prefix and casing.
    expect(
      estimate(
        ApiProviderType.google,
        'models/Gemini-3.8-Flash',
        models: [liveFlash],
      ),
      closeTo(4.5, 1e-9),
    );
  });

  test('an unverified dated Google snapshot remains unknown', () {
    expect(
      estimate(
        ApiProviderType.google,
        'gemini-3.8-flash-09-2026',
        models: [liveFlash],
      ),
      isNull,
    );
  });

  test('Google-direct falls back to the bundled table without a catalog', () {
    expect(bundledGoogleDirectPrices, contains('google/gemini-3.8-flash'));
    // $0.75 + $3.75 for one million tokens each way.
    expect(
      estimate(ApiProviderType.google, 'gemini-3.8-flash'),
      closeTo(4.5, 1e-9),
    );
  });

  test('an unknown Google model stays unpriced', () {
    expect(
      estimate(
        ApiProviderType.google,
        'gemini-9.9-unlisted',
        models: [liveFlash],
      ),
      isNull,
    );
  });

  test('OpenRouter ids match only themselves, never the bundled table', () {
    expect(
      estimate(ApiProviderType.openRouter, 'google/gemini-3.8-flash'),
      isNull,
    );
    expect(
      estimate(
        ApiProviderType.openRouter,
        'gemini-3.8-flash',
        models: [liveFlash],
      ),
      isNull,
    );
    expect(
      estimate(
        ApiProviderType.openRouter,
        'google/gemini-3.8-flash',
        models: [liveFlash],
      ),
      closeTo(3, 1e-9),
    );
  });

  test('OpenAI-direct uses the shared catalog id mapping', () {
    const gpt = UnifiedModel(
      id: 'openai/gpt-4o',
      name: 'GPT-4o',
      provider: ApiProviderType.openRouter,
      promptPricing: 0.0000025,
      completionPricing: 0.00001,
    );
    expect(
      estimate(ApiProviderType.openAi, 'gpt-4o', models: [gpt]),
      closeTo(12.5, 1e-9),
    );
    expect(
      estimate(ApiProviderType.openAi, 'gpt-4o-2024-08-06', models: [gpt]),
      closeTo(12.5, 1e-9),
    );
    // No bundled table for OpenAI.
    expect(estimate(ApiProviderType.openAi, 'gpt-4o'), isNull);
  });
  test(
    'long context selects tiers using full original prompt including cache',
    () {
      TokenUsage tokens(int prompt) => TokenUsage(
        promptTokens: prompt,
        completionTokens: 1000,
        totalTokens: prompt + 1000,
        cachedTokens: 100000,
        requestStartedAt: DateTime.utc(2026, 10, 1),
      );
      expect(
        estimateGoogleDirectCost('gemini-2.5-pro', tokens(200000)),
        closeTo(.1475, 1e-12),
      );
      expect(
        estimateGoogleDirectCost('gemini-2.5-pro', tokens(200001)),
        closeTo(.2900025, 1e-12),
      );
    },
  );

  test('audio and cached audio use their own Google rates', () {
    final tokens = TokenUsage(
      promptTokens: 1000,
      completionTokens: 100,
      totalTokens: 1100,
      cachedTokens: 400,
      audioPromptTokens: 600,
      audioCachedTokens: 200,
      requestStartedAt: DateTime.utc(2026, 10, 1),
    );
    expect(
      estimateGoogleDirectCost('gemini-2.5-flash', tokens),
      closeTo(.000736, 1e-12),
    );
    final unknownAudio = TokenUsage(
      promptTokens: 1000,
      completionTokens: 100,
      totalTokens: 1100,
      requestStartedAt: DateTime.utc(2026, 10, 1),
    );
    expect(estimateGoogleDirectCost('gemini-2.5-flash', unknownAudio), isNull);
  });

  test(
    'tariff period comes from dispatch and has bounded reviewed coverage',
    () {
      TokenUsage at(DateTime started) => TokenUsage(
        promptTokens: 1000000,
        completionTokens: 1000000,
        totalTokens: 2000000,
        requestStartedAt: started,
      );
      expect(
        estimateGoogleDirectCost(
          'gemini-3.8-flash',
          at(DateTime.utc(2026, 12, 31, 23, 59, 59)),
        ),
        closeTo(4.5, 1e-12),
      );
      expect(
        estimateGoogleDirectCost(
          'gemini-3.8-flash',
          at(DateTime.utc(2027, 1, 1)),
        ),
        closeTo(9, 1e-12),
      );
      expect(
        estimateGoogleDirectCost(
          'gemini-3.8-flash',
          at(DateTime.utc(2026, 9, 30)),
        ),
        isNull,
      );
      expect(
        estimateGoogleDirectCost(
          'gemini-3.8-flash',
          at(DateTime.utc(2027, 2, 1)),
        ),
        isNull,
      );
    },
  );

  test(
    'partial prices, wrong provider and invalid numbers are never free proof',
    () {
      for (final model in [
        const UnifiedModel(
          id: 'fixture',
          name: 'fixture',
          provider: ApiProviderType.openRouter,
          promptPricing: 0,
        ),
        const UnifiedModel(
          id: 'fixture',
          name: 'fixture',
          provider: ApiProviderType.google,
          promptPricing: 0,
          completionPricing: 0,
        ),
        const UnifiedModel(
          id: 'fixture',
          name: 'fixture',
          provider: ApiProviderType.openRouter,
          promptPricing: double.nan,
          completionPricing: 0,
        ),
        const UnifiedModel(
          id: 'fixture',
          name: 'fixture',
          provider: ApiProviderType.openRouter,
          promptPricing: -1,
          completionPricing: 0,
        ),
      ]) {
        expect(
          catalogTokenPrice(
            models: [model],
            provider: ApiProviderType.openRouter,
            modelId: 'fixture',
          ),
          isNull,
        );
      }
    },
  );
}
