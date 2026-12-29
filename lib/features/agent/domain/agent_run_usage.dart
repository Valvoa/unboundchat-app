// SPDX-License-Identifier: MIT
import '../../../services/api/streaming_chunk.dart';

const agentRunUsageMetadataKey = 'agentUsage';

/// Bounded per-turn token-estimate calibration ledger in run metadata.
const agentTokenLedgerMetadataKey = 'agentTokenLedger';

/// Generations whose provider cost has not reached the append-only ledger yet.
const agentPendingCostSettlementsMetadataKey = 'agentPendingCostSettlements';

class AgentPendingCostSettlement {
  const AgentPendingCostSettlement({
    required this.generationId,
    required this.modelId,
    required this.createdAt,
    this.attemptCount = 0,
    this.usage,
    this.provider,
  });

  final String generationId;
  final String modelId;
  final DateTime createdAt;
  final int attemptCount;
  final TokenUsage? usage;

  /// The billing provider's `ApiProviderType.name`, which decides how the
  /// generation is settled. Null on rows saved before it was recorded; those
  /// were OpenRouter generations.
  final String? provider;

  AgentPendingCostSettlement withAttempt() => AgentPendingCostSettlement(
    generationId: generationId,
    modelId: modelId,
    createdAt: createdAt,
    attemptCount: attemptCount + 1,
    usage: usage,
    provider: provider,
  );

  Map<String, dynamic> toJson() => {
    'generationId': generationId,
    'modelId': modelId,
    'createdAt': createdAt.toUtc().toIso8601String(),
    'attemptCount': attemptCount,
    'provider': ?provider,
    if (usage != null)
      'usage': {
        'promptTokens': usage!.promptTokens,
        'completionTokens': usage!.completionTokens,
        'totalTokens': usage!.totalTokens,
        if (usage!.cost != null) 'cost': usage!.cost,
        if (usage!.cachedTokens != null) 'cachedTokens': usage!.cachedTokens,
        if (usage!.requestStartedAt != null)
          'requestStartedAt': usage!.requestStartedAt!
              .toUtc()
              .toIso8601String(),
        if (usage!.audioPromptTokens != null)
          'audioPromptTokens': usage!.audioPromptTokens,
        if (usage!.audioCachedTokens != null)
          'audioCachedTokens': usage!.audioCachedTokens,
        'costEstimateQualified': usage!.costEstimateQualified,
      },
  };

  static List<AgentPendingCostSettlement> fromMetadata(
    Map<String, dynamic>? metadata,
  ) {
    final raw = metadata?[agentPendingCostSettlementsMetadataKey];
    if (raw is! List) return const [];
    return raw
        .whereType<Map>()
        .map((entry) {
          final generationId = entry['generationId'];
          final modelId = entry['modelId'];
          final createdAt = DateTime.tryParse(
            entry['createdAt']?.toString() ?? '',
          );
          if (generationId is! String ||
              generationId.isEmpty ||
              modelId is! String ||
              modelId.isEmpty ||
              createdAt == null) {
            return null;
          }
          final rawUsage = entry['usage'];
          TokenUsage? usage;
          if (rawUsage is Map) {
            int? count(String key) {
              final value = rawUsage[key];
              if (value is int) return value >= 0 ? value : null;
              if (value is! num ||
                  !value.isFinite ||
                  value < 0 ||
                  value != value.truncateToDouble()) {
                return null;
              }
              return value.toInt();
            }

            final promptTokens = count('promptTokens');
            final completionTokens = count('completionTokens');
            final totalTokens = count('totalTokens');
            final optionalCounts = [
              'cachedTokens',
              'audioPromptTokens',
              'audioCachedTokens',
            ];
            final started = rawUsage['requestStartedAt'];
            final requestStartedAt =
                started is String &&
                    RegExp(r'(?:[zZ]|[+-]\d{2}:\d{2})$').hasMatch(started)
                ? DateTime.tryParse(started)?.toUtc()
                : null;
            final reportedCost = rawUsage['cost'];
            final cost =
                reportedCost is num &&
                    reportedCost.isFinite &&
                    reportedCost >= 0
                ? reportedCost.toDouble()
                : null;
            // Old receipts predate the qualification flag. Preserve their
            // count-based contract; never synthesize a missing dispatch date
            // or modality. New receipts always save the explicit flag.
            final qualified =
                !rawUsage.containsKey('costEstimateQualified') ||
                rawUsage['costEstimateQualified'] == true;
            final valid =
                promptTokens != null &&
                completionTokens != null &&
                (!rawUsage.containsKey('totalTokens') ||
                    totalTokens == promptTokens + completionTokens) &&
                optionalCounts.every(
                  (key) => rawUsage[key] == null || count(key) != null,
                ) &&
                (started == null || requestStartedAt != null) &&
                (reportedCost == null || cost != null);
            usage = TokenUsage(
              promptTokens: promptTokens ?? 0,
              completionTokens: completionTokens ?? 0,
              totalTokens:
                  totalTokens ?? (promptTokens ?? 0) + (completionTokens ?? 0),
              cost: cost,
              cachedTokens: count('cachedTokens'),
              requestStartedAt: requestStartedAt,
              audioPromptTokens: count('audioPromptTokens'),
              audioCachedTokens: count('audioCachedTokens'),
              costEstimateQualified: qualified && valid,
            );
          }
          return AgentPendingCostSettlement(
            generationId: generationId,
            modelId: modelId,
            createdAt: createdAt.toUtc(),
            attemptCount:
                (entry['attemptCount'] as num?)?.toInt().clamp(0, 100) ?? 0,
            usage: usage,
            provider: entry['provider'] is String
                ? entry['provider'] as String
                : null,
          );
        })
        .whereType<AgentPendingCostSettlement>()
        .toList(growable: false);
  }
}

class AgentRunUsage {
  const AgentRunUsage({
    this.promptTokens = 0,
    this.completionTokens = 0,
    this.generationCount = 0,
    this.pendingCostCount = 0,
    this.unavailableCostCount = 0,
    this.cost = 0,
    this.searchCost = 0,
  });

  final int promptTokens;
  final int completionTokens;
  final int generationCount;
  final int pendingCostCount;
  final int unavailableCostCount;
  final double cost; // Authoritative, search-inclusive generation cost.
  final double searchCost; // Informational breakdown already included in cost.

  int get totalTokens => promptTokens + completionTokens;
  double get totalCost => cost;
  bool get hasTokens => totalTokens > 0;
  bool get hasCost => totalCost > 0;
  bool get isCostPending => pendingCostCount > 0;
  bool get hasUnavailableCost => unavailableCostCount > 0;

  AgentRunUsage addTurn({TokenUsage? usage, String? generationId}) {
    return AgentRunUsage(
      promptTokens: promptTokens + (usage?.promptTokens ?? 0),
      completionTokens: completionTokens + (usage?.completionTokens ?? 0),
      generationCount: generationCount + (generationId == null ? 0 : 1),
      pendingCostCount: pendingCostCount + (generationId == null ? 0 : 1),
      unavailableCostCount: unavailableCostCount,
      cost: cost,
      searchCost: searchCost,
    );
  }

  AgentRunUsage addCost({required double cost, double searchCost = 0}) {
    return AgentRunUsage(
      promptTokens: promptTokens,
      completionTokens: completionTokens,
      generationCount: generationCount,
      pendingCostCount: pendingCostCount > 0 ? pendingCostCount - 1 : 0,
      unavailableCostCount: unavailableCostCount,
      cost: this.cost + cost,
      searchCost: this.searchCost + searchCost,
    );
  }

  AgentRunUsage markCostUnavailable() {
    return AgentRunUsage(
      promptTokens: promptTokens,
      completionTokens: completionTokens,
      generationCount: generationCount,
      pendingCostCount: pendingCostCount > 0 ? pendingCostCount - 1 : 0,
      unavailableCostCount: unavailableCostCount + 1,
      cost: cost,
      searchCost: searchCost,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'version': 2,
      'promptTokens': promptTokens,
      'completionTokens': completionTokens,
      'totalTokens': totalTokens,
      'generationCount': generationCount,
      'pendingCostCount': pendingCostCount,
      'unavailableCostCount': unavailableCostCount,
      'cost': cost,
      'searchCost': searchCost,
    };
  }

  factory AgentRunUsage.fromMetadata(Map<String, dynamic>? metadata) {
    final raw = metadata?[agentRunUsageMetadataKey];
    if (raw is! Map) return const AgentRunUsage();
    return AgentRunUsage(
      promptTokens: (raw['promptTokens'] as num?)?.toInt() ?? 0,
      completionTokens: (raw['completionTokens'] as num?)?.toInt() ?? 0,
      generationCount: (raw['generationCount'] as num?)?.toInt() ?? 0,
      pendingCostCount: (raw['pendingCostCount'] as num?)?.toInt() ?? 0,
      unavailableCostCount: (raw['unavailableCostCount'] as num?)?.toInt() ?? 0,
      cost: (raw['cost'] as num?)?.toDouble() ?? 0,
      searchCost: (raw['searchCost'] as num?)?.toDouble() ?? 0,
    );
  }
}
