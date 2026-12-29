// SPDX-License-Identifier: MIT
part of 'direct_model_pricing.dart';

/// Google Developer API STANDARD list rates from
/// https://ai.google.dev/gemini-api/docs/pricing . Rates are USD/token;
/// output includes thinking. Search/storage/nonstandard tiers are not a
/// provable total token bill and stay unpriced. This is an estimate, not an
/// authoritative provider invoice or a claim that an API key has free tier.
const bundledGoogleDirectPrices = <String, ModelTokenPrice>{
  'google/gemini-3.8-flash': ModelTokenPrice(
    prompt: .75e-6,
    completion: 3.75e-6,
    cachedPrompt: .075e-6,
  ),
  'google/gemini-3.7-flash': ModelTokenPrice(
    prompt: .75e-6,
    completion: 3.75e-6,
    cachedPrompt: .075e-6,
  ),
  'google/gemini-3.6-flash': ModelTokenPrice(
    prompt: .75e-6,
    completion: 3.75e-6,
    cachedPrompt: .075e-6,
  ),
  'google/gemini-3.5-flash': ModelTokenPrice(
    prompt: 1.5e-6,
    completion: 9e-6,
    cachedPrompt: .15e-6,
  ),
  'google/gemini-3.5-flash-lite': ModelTokenPrice(
    prompt: .3e-6,
    completion: 2.5e-6,
    cachedPrompt: .03e-6,
  ),
  'google/gemini-3.1-pro-preview': ModelTokenPrice(
    prompt: 2e-6,
    completion: 12e-6,
    cachedPrompt: .2e-6,
    longContext: ModelTokenPrice(
      prompt: 4e-6,
      completion: 18e-6,
      cachedPrompt: .4e-6,
    ),
  ),
  'google/gemini-3.1-pro-preview-customtools': ModelTokenPrice(
    prompt: 2e-6,
    completion: 12e-6,
    cachedPrompt: .2e-6,
    longContext: ModelTokenPrice(
      prompt: 4e-6,
      completion: 18e-6,
      cachedPrompt: .4e-6,
    ),
  ),
  'google/gemini-3.1-flash-lite': ModelTokenPrice(
    prompt: .25e-6,
    completion: 1.5e-6,
    cachedPrompt: .025e-6,
    audioPrompt: .5e-6,
    cachedAudioPrompt: .05e-6,
  ),
  'google/gemini-3-flash-preview': ModelTokenPrice(
    prompt: .5e-6,
    completion: 3e-6,
    cachedPrompt: .05e-6,
    audioPrompt: 1e-6,
    cachedAudioPrompt: .1e-6,
  ),
  'google/gemini-2.5-pro': ModelTokenPrice(
    prompt: 1.25e-6,
    completion: 10e-6,
    cachedPrompt: .125e-6,
    longContext: ModelTokenPrice(
      prompt: 2.5e-6,
      completion: 15e-6,
      cachedPrompt: .25e-6,
    ),
  ),
  'google/gemini-2.5-flash': ModelTokenPrice(
    prompt: .3e-6,
    completion: 2.5e-6,
    cachedPrompt: .03e-6,
    audioPrompt: 1e-6,
    cachedAudioPrompt: .1e-6,
  ),
  'google/gemini-2.5-flash-lite': ModelTokenPrice(
    prompt: .1e-6,
    completion: .4e-6,
    cachedPrompt: .01e-6,
    audioPrompt: .3e-6,
    cachedAudioPrompt: .03e-6,
  ),
};

/// A direct model must match a verified exact ID, never an inferred snapshot.
/// Old generations outside this table's reviewed date window remain unknown.
ModelTokenPrice? googleDirectTokenPrice(
  String modelId, {
  required DateTime requestStartedAt,
  int promptTokens = 0,
}) {
  final at = requestStartedAt.toUtc();
  if (at.isBefore(DateTime.utc(2026, 10, 1)) ||
      !at.isBefore(DateTime.utc(2027, 2, 1))) {
    return null;
  }
  var id = modelId.trim().toLowerCase();
  if (id.startsWith('models/')) id = id.substring(7);
  var price = bundledGoogleDirectPrices['google/$id'];
  if (price == null) return null;
  if ((id == 'gemini-3.8-flash' ||
          id == 'gemini-3.7-flash' ||
          id == 'gemini-3.6-flash') &&
      !at.isBefore(DateTime.utc(2027, 1, 1))) {
    // Google's documented promotion ends at the UTC year boundary.
    price = const ModelTokenPrice(
      prompt: 1.5e-6,
      completion: 7.5e-6,
      cachedPrompt: .15e-6,
    );
  }
  return promptTokens > 200000 && price.longContext != null
      ? price.longContext
      : price;
}

/// Prices only qualified token usage. Audio/cache counts are conserved;
/// incomplete modalities and unsupported billing stay unknown liability.
double? estimateGoogleDirectCost(String modelId, TokenUsage usage) {
  if (usage.requestStartedAt == null ||
      !usage.costEstimateQualified ||
      usage.promptTokens < 0 ||
      usage.completionTokens < 0 ||
      usage.totalTokens != usage.promptTokens + usage.completionTokens) {
    return null;
  }
  final price = googleDirectTokenPrice(
    modelId,
    requestStartedAt: usage.requestStartedAt!,
    promptTokens: usage.promptTokens,
  );
  if (price == null) return null;
  final cached = usage.cachedTokens ?? 0;
  if (cached < 0 || cached > usage.promptTokens) return null;
  final audio = price.audioPrompt == null ? 0 : usage.audioPromptTokens;
  final cachedAudio = price.audioPrompt == null ? 0 : usage.audioCachedTokens;
  if (audio == null ||
      cachedAudio == null ||
      audio < 0 ||
      audio > usage.promptTokens ||
      cachedAudio < 0 ||
      cachedAudio > cached ||
      cachedAudio > audio ||
      cached - cachedAudio > usage.promptTokens - audio) {
    return null;
  }
  if (cached > 0 && price.cachedPrompt == null ||
      cachedAudio > 0 && price.cachedAudioPrompt == null) {
    return null;
  }
  final nonAudio = usage.promptTokens - audio;
  final cachedNonAudio = cached - cachedAudio;
  final cost =
      (nonAudio - cachedNonAudio) * price.prompt +
      (audio - cachedAudio) * (price.audioPrompt ?? price.prompt) +
      cachedNonAudio * (price.cachedPrompt ?? 0) +
      cachedAudio * (price.cachedAudioPrompt ?? price.cachedPrompt ?? 0) +
      usage.completionTokens * price.completion;
  return cost.isFinite && cost > 0 ? cost : null;
}
