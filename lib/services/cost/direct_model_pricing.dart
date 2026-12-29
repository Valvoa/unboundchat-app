// SPDX-License-Identifier: MIT
import '../../features/models/data/repositories/model_repository.dart';
import '../chat/openrouter_catalog_id.dart';
import '../api/streaming_chunk.dart';

part 'google_direct_pricing.dart';

/// USD per token, the unit [UnifiedModel.promptPricing] and the OpenRouter
/// catalog use.
final class ModelTokenPrice {
  const ModelTokenPrice({
    required this.prompt,
    required this.completion,
    this.cachedPrompt,
    this.audioPrompt,
    this.cachedAudioPrompt,
    this.longContext,
  });

  final double prompt;
  final double completion;
  final double? cachedPrompt;
  final double? audioPrompt;
  final double? cachedAudioPrompt;
  final ModelTokenPrice? longContext;
}

/// The per-token price for [modelId] served by [provider], or null when no
/// source knows it.
///
/// Google uses its verified direct-provider tariff. Other providers require
/// both finite, nonnegative catalog components from the matching provider;
/// OpenAI retains its existing catalog-twin estimate. OpenRouter IDs only
/// match their own provider's exact catalog row.
ModelTokenPrice? catalogTokenPrice({
  required Iterable<UnifiedModel> models,
  required ApiProviderType provider,
  required String modelId,
}) {
  if (provider == ApiProviderType.google) {
    return googleDirectTokenPrice(modelId, requestStartedAt: DateTime.now());
  }
  ModelTokenPrice? priceOf(UnifiedModel model) {
    final prompt = model.promptPricing;
    final completion = model.completionPricing;
    if (prompt == null ||
        completion == null ||
        !prompt.isFinite ||
        !completion.isFinite ||
        prompt < 0 ||
        completion < 0) {
      return null;
    }
    return ModelTokenPrice(prompt: prompt, completion: completion);
  }

  for (final candidate in models) {
    if (candidate.provider != provider || candidate.id != modelId) continue;
    final price = priceOf(candidate);
    if (price != null) return price;
  }
  if (provider == ApiProviderType.openRouter) return null;

  final catalogIds = openRouterCatalogIdCandidates(provider, modelId);
  for (final catalogId in catalogIds) {
    for (final candidate in models) {
      if (candidate.provider != ApiProviderType.openRouter ||
          candidate.id.toLowerCase() != catalogId) {
        continue;
      }
      final price = priceOf(candidate);
      if (price != null) return price;
    }
  }
  return null;
}
