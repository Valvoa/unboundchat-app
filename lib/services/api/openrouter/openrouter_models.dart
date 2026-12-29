// SPDX-License-Identifier: MIT
import '../streaming_chunk.dart';

typedef OpenRouterGenerationCallback =
    void Function(String? generationId, TokenUsage? usage);

/// Represents a generated image from an image generation model.
class GeneratedImage {
  final String url;
  final String prompt;
  final String modelId;
  final DateTime createdAt;

  GeneratedImage({
    required this.url,
    required this.prompt,
    required this.modelId,
    DateTime? createdAt,
  }) : createdAt = createdAt ?? DateTime.now();
}

/// Generation metadata and cost information from OpenRouter.
class GenerationInfo {
  final String id;
  final String? upstreamId;
  final double totalCost;

  /// Numeric compatibility is separate from proof of a final provider bill.
  final bool costPresent;
  final bool costValid;
  bool get hasSettledCost =>
      costPresent && costValid && totalCost.isFinite && totalCost >= 0;
  double? get settledCost => hasSettledCost ? totalCost : null;
  final double? cacheDiscount;
  final String model;
  final String? providerName;
  final int? promptTokens;
  final int? completionTokens;
  final int? nativeCachedTokens;
  final int? numSearchResults;
  final double? latencyMs;
  final double? generationTimeMs;
  final String? finishReason;
  final bool? cancelled;
  final DateTime? createdAt;

  const GenerationInfo({
    required this.id,
    this.upstreamId,
    required this.totalCost,
    this.costPresent = true,
    this.costValid = true,
    this.cacheDiscount,
    required this.model,
    this.providerName,
    this.promptTokens,
    this.completionTokens,
    this.nativeCachedTokens,
    this.numSearchResults,
    this.latencyMs,
    this.generationTimeMs,
    this.finishReason,
    this.cancelled,
    this.createdAt,
  });

  factory GenerationInfo.fromJson(Map<String, dynamic> json) {
    final rawCost = json['total_cost'];
    final validCost = rawCost is num && rawCost.isFinite && rawCost >= 0;
    return GenerationInfo(
      id: json['id'] as String,
      upstreamId: json['upstream_id'] as String?,
      totalCost: validCost ? rawCost.toDouble() : 0.0,
      costPresent: json.containsKey('total_cost') && rawCost != null,
      costValid: validCost,
      cacheDiscount: (json['cache_discount'] as num?)?.toDouble(),
      model: json['model'] as String? ?? 'unknown',
      providerName: json['provider_name'] as String?,
      promptTokens: (json['tokens_prompt'] as num?)?.toInt(),
      completionTokens: (json['tokens_completion'] as num?)?.toInt(),
      nativeCachedTokens: (json['native_tokens_cached'] as num?)?.toInt(),
      numSearchResults: (json['num_search_results'] as num?)?.toInt(),
      latencyMs: (json['latency'] as num?)?.toDouble(),
      generationTimeMs: (json['generation_time'] as num?)?.toDouble(),
      finishReason: json['finish_reason'] as String?,
      cancelled: json['cancelled'] as bool?,
      createdAt: json['created_at'] != null
          ? DateTime.tryParse(json['created_at'] as String)
          : null,
    );
  }

  @override
  String toString() =>
      'GenerationInfo(id: $id, cost: \$${totalCost.toStringAsFixed(6)}, '
      'model: $model, tokens: $promptTokens/$completionTokens)';
}
