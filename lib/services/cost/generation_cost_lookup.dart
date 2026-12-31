// SPDX-License-Identifier: MIT
import '../../core/async/bounded.dart';
import '../logging/log_events.dart';
import '../../features/models/data/repositories/model_repository.dart';
import '../api/openrouter_service.dart';
import '../api/streaming_chunk.dart';
import 'direct_model_pricing.dart';

/// How a bounded OpenRouter `/generation` lookup settled.
enum GenerationCostLookupOutcome {
  /// The lookup returned a positive bill.
  lookupBill,

  /// The lookup never billed; the cost streamed with the reply settles it.
  streamedUsageFallback,

  /// The lookup returned a settled zero for a model known to be free.
  freeModelZero,

  /// This reply has no generation endpoint. Only streamed usage can bill it.
  unavailable,

  /// No usable bill. The cost stays unknown and is never read as zero.
  unresolved,

  /// The owning task ended before the lookup finished.
  abandoned;

  /// The token logged for an outcome that was not a lookup bill.
  String get phase => switch (this) {
    lookupBill => 'lookup_bill',
    streamedUsageFallback => 'streamed_usage_fallback',
    freeModelZero => 'free_model_zero',
    unavailable => 'lookup_unavailable',
    unresolved => 'lookup_exhausted',
    abandoned => 'abandoned',
  };
}

/// The settled bill, if any, and how it was reached.
final class GenerationCostLookupResult {
  const GenerationCostLookupResult(this.outcome, [this.info]);

  final GenerationCostLookupOutcome outcome;

  /// The generation to record; null when [outcome] settles nothing.
  final GenerationInfo? info;
}

/// The settlement rule for OpenRouter bills, shared by chat and agent turns.
///
/// Streamed positive usage is already a bill and settles immediately. Without
/// it, `/generation` may need time to index. The deadline includes both sleeps
/// and requests. Paid-model zero is provisional; absent billing stays unknown.
abstract final class GenerationCostLookup {
  /// Wall-clock cap, including every request and backoff.
  static const totalBudget = Duration(seconds: 24);

  /// A metadata lookup must not inherit the chat stream's 120-second timeout.
  static const requestBudget = OpenRouterService.generationInfoTimeout;

  /// Backoff when the reply carried no usable bill.
  static const retryDelays = <Duration>[
    Duration(milliseconds: 1500),
    Duration(seconds: 2),
    Duration(seconds: 3),
    Duration(seconds: 5),
    Duration(seconds: 8),
  ];

  /// Polls [lookup] for [generationId] and applies the settlement rule.
  ///
  /// When [lookupAvailable] is false, only a streamed bill can settle.
  /// [lookup] receives the 1-based attempt number. Null means not indexed.
  /// Failed or timed-out waits are logged and leave the cost unknown.
  /// [delay] waits between lookups within the same total deadline.
  /// When [isActive] turns false the result is
  /// [GenerationCostLookupOutcome.abandoned]. [modelId] attributes a
  /// settlement taken from [streamedUsage].
  static Future<GenerationCostLookupResult> poll({
    required String generationId,
    required bool lookupAvailable,
    required Future<GenerationInfo?> Function(int attempt) lookup,
    required Future<void> Function(Duration) delay,
    required String modelId,
    required bool modelIsFree,
    TokenUsage? streamedUsage,
    bool Function()? isActive,
  }) async {
    var finished = false;
    bool active() => !finished && (isActive?.call() ?? true);
    if (!active()) return _abandoned;
    final streamed = streamedBill(generationId, modelId, streamedUsage);
    if (streamed != null) {
      return GenerationCostLookupResult(
        GenerationCostLookupOutcome.streamedUsageFallback,
        streamed,
      );
    }

    if (!lookupAvailable) {
      return const GenerationCostLookupResult(
        GenerationCostLookupOutcome.unavailable,
      );
    }

    Future<GenerationCostLookupResult> attemptLookups() async {
      for (var attempt = 0; attempt < retryDelays.length; attempt++) {
        if (!active()) return _abandoned;
        await delay(retryDelays[attempt]);
        if (!active()) return _abandoned;
        final latest = await boundedOr<GenerationInfo?>(
          lookup(attempt + 1),
          fallback: null,
          within: requestBudget,
          onFailure: LogEvents.chatRecordingSettlementTimedOut,
        );
        if (!active()) return _abandoned;
        if (_isSettled(latest, generationId) &&
            (latest!.totalCost > 0 || modelIsFree)) {
          return GenerationCostLookupResult(
            latest.totalCost > 0
                ? GenerationCostLookupOutcome.lookupBill
                : GenerationCostLookupOutcome.freeModelZero,
            withStreamedTokens(latest, streamedUsage),
          );
        }
      }
      return _unresolved;
    }

    try {
      return await boundedOr(
        attemptLookups(),
        fallback: _unresolved,
        within: totalBudget,
        onFailure: LogEvents.chatRecordingSettlementTimedOut,
      );
    } finally {
      // A late network answer cannot settle or start another retry.
      finished = true;
    }
  }

  static const _unresolved = GenerationCostLookupResult(
    GenerationCostLookupOutcome.unresolved,
  );

  static const _abandoned = GenerationCostLookupResult(
    GenerationCostLookupOutcome.abandoned,
  );

  static bool _isSettled(GenerationInfo? info, String generationId) =>
      info != null && info.id == generationId && info.hasSettledCost;

  /// The bill OpenRouter reported in the stream, when it is a positive cost.
  static GenerationInfo? streamedBill(
    String generationId,
    String modelId,
    TokenUsage? usage,
  ) {
    final cost = usage?.cost;
    if (usage == null || cost == null || !cost.isFinite || cost <= 0) {
      return null;
    }
    return GenerationInfo(
      id: generationId,
      totalCost: cost,
      model: modelId,
      promptTokens: usage.promptTokens,
      completionTokens: usage.completionTokens,
    );
  }

  /// Fills token counts the lookup left out from the streamed usage.
  static GenerationInfo withStreamedTokens(
    GenerationInfo info,
    TokenUsage? usage,
  ) {
    if (usage == null ||
        (info.promptTokens != null && info.completionTokens != null)) {
      return info;
    }
    return GenerationInfo(
      id: info.id,
      upstreamId: info.upstreamId,
      totalCost: info.totalCost,
      costPresent: info.costPresent,
      costValid: info.costValid,
      cacheDiscount: info.cacheDiscount,
      model: info.model,
      providerName: info.providerName,
      promptTokens: info.promptTokens ?? usage.promptTokens,
      completionTokens: info.completionTokens ?? usage.completionTokens,
      nativeCachedTokens: info.nativeCachedTokens,
      numSearchResults: info.numSearchResults,
      latencyMs: info.latencyMs,
      generationTimeMs: info.generationTimeMs,
      finishReason: info.finishReason,
      cancelled: info.cancelled,
      createdAt: info.createdAt,
    );
  }
}

/// Whether [modelId] served by [provider] is known to bill nothing.
///
/// The catalog price is the authority, the same source budget holds are
/// priced from: a model it prices at zero per token is free, and one it
/// prices above zero is not. Without a catalog price, OpenRouter's `:free`
/// variant id is the only accepted proof. A zero reported by the provider is
/// never proof on its own: `/generation` reports a provisional zero for paid
/// generations before their bill settles.
bool isKnownFreeModel({
  required Iterable<UnifiedModel> models,
  required ApiProviderType provider,
  required String modelId,
}) {
  final price = catalogTokenPrice(
    models: models,
    provider: provider,
    modelId: modelId,
  );
  if (price != null) return price.prompt == 0 && price.completion == 0;
  return modelId.toLowerCase().endsWith(':free');
}
