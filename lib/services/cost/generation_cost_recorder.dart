// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/local_data/local_data_identity.dart';
import '../../core/utils/hash_utils.dart';
import '../../features/models/data/repositories/model_repository.dart';
import '../../features/settings/data/providers/budget_provider.dart';
import '../../features/settings/data/providers/budget_warning_localizer.dart';
import '../../features/settings/data/repositories/cost_event_repository.dart';
import '../../shared/providers/app_localizations_provider.dart';
import '../api/gemini_service.dart'
    show GeminiException, GeminiHttpAccessDenied;
import '../api/openai_service.dart' show OpenAIException;
import '../api/openrouter/model_retry_scope.dart';
import '../api/openrouter_service.dart';
import '../api/streaming_chunk.dart';
import 'cost_reservation_ledger.dart';
import 'direct_cost_attribution.dart';
import 'generation_cost_lookup.dart';
import '../free_tier/free_tier_providers.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import '../privacy/ai_transfer_client_admission.dart'
    show AiTransferAdmissionException;
import '../storage/secure_storage_provider.dart';
import '../storage/secure_storage_service.dart';

// runPaid's parent admission type, for callers outside the cost layer.
export 'cost_reservation_ledger.dart' show GenerationAdmissionReservation;

part 'paid_generation_attempt.dart';

/// Provider-neutral metadata needed to settle one paid generation.
class GenerationCostMetadata {
  const GenerationCostMetadata({
    this.generationId,
    this.usage,
    this.totalCost,
    this.identity,
    this.apiKeyHash,
  });

  final String? generationId;
  final TokenUsage? usage;
  final double? totalCost;
  final LocalDataIdentity? identity;

  /// Dispatch-time attribution, retained even if the configured key changes.
  final String? apiKeyHash;
}

/// Records paid helper/provider calls in the same append-only ledger as chat.
class GenerationCostRecorder {
  GenerationCostRecorder(
    this._ref, {
    Future<void> Function(Duration)? pollDelay,
  }) : _pollDelay = pollDelay {
    _ref.onDispose(_lifetime.dispose);
  }

  final Ref _ref;
  final Future<void> Function(Duration)? _pollDelay;
  final _lifetime = CostSettlementLifetime();

  /// Runs one paid helper request under a saved budget hold.
  ///
  /// The hold is admitted and saved as dispatched before [request] may hand
  /// its payload to the provider, then settled under the provider generation
  /// ID. A request that may have been billed but reports no usable cost keeps
  /// its hold as an unknown liability; only a request provably never sent
  /// releases it. [free] calls are not billed to the user and keep the
  /// previous record-after-reply path. A helper running as part of a chat
  /// send passes that send's admission as [parent], so the send's own
  /// unknown cost does not refuse it; see
  /// [BudgetNotifier.reserveNestedGenerationAdmission].
  Future<T> runPaid<T>({
    ApiProviderType provider = ApiProviderType.openRouter,
    required String modelId,
    required Future<T> Function(PaidGenerationAttempt attempt) request,
    OpenRouterService? service,
    bool free = false,
    GenerationAdmissionReservation? parent,
  }) => _runPaid(
    provider: provider,
    modelId: modelId,
    request: request,
    service: service,
    free: free,
    parent: parent,
  );

  Future<void> recordOpenRouter({
    required String modelId,
    required GenerationCostMetadata metadata,
    OpenRouterService? service,
  }) async {
    if (_lifetime.isDisposed) return;
    final LocalDataIdentity originIdentity =
        metadata.identity ?? _ref.read(localDataIdentityProvider);
    try {
      var generationId = metadata.generationId;
      var usage = metadata.usage;
      var totalCost = metadata.totalCost ?? usage?.cost;
      var resolvedModelId = modelId;
      GenerationInfo? settledInfo;
      _reserve(
        identity: originIdentity,
        provider: ApiProviderType.openRouter,
        modelId: modelId,
        generationId: generationId,
        usage: usage,
        knownCost: totalCost,
      );

      if ((totalCost == null || totalCost <= 0) &&
          generationId != null &&
          generationId.isNotEmpty) {
        final openRouter =
            service ?? await _ref.read(asyncOpenRouterServiceProvider.future);
        if (_lifetime.isDisposed ||
            _ref.read(localDataIdentityProvider) != originIdentity) {
          return;
        }
        final info = await _pollGenerationInfo(
          openRouter,
          generationId,
          originIdentity,
          modelId,
          usage,
        );
        if (info != null && info.id == generationId && info.hasSettledCost) {
          settledInfo = info;
          totalCost = info.totalCost;
          resolvedModelId = info.model;
          generationId = info.id;
        }
      }

      if (_lifetime.isDisposed) return;
      await _record(
        modelId: resolvedModelId,
        generationId: generationId,
        usage: usage,
        cost: totalCost,
        pricingAvailable:
            settledInfo != null ||
            (totalCost != null && totalCost.isFinite && totalCost > 0),
        settledInfo: settledInfo,
        resolveApiKeyHash: () async =>
            metadata.apiKeyHash ?? await _openRouterApiKeyHash(),
        identity: originIdentity,
        provider: ApiProviderType.openRouter,
      );
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.analyticsCostRecordingDegraded,
        fields: {'provider': LogValue.token('open_router')},
        error: error,
      );
    }
  }

  Future<void> recordDirect({
    required ApiProviderType provider,
    required String modelId,
    required GenerationCostMetadata metadata,
  }) async {
    if (_lifetime.isDisposed) return;
    final LocalDataIdentity originIdentity =
        metadata.identity ?? _ref.read(localDataIdentityProvider);
    try {
      final usage = metadata.usage;
      final directCost = metadata.totalCost ?? usage?.cost;
      final derivedCost = directCost != null && directCost > 0
          ? directCost
          : estimateCatalogGenerationCost(
              models: _ref.read(allModelsProvider),
              provider: provider,
              modelId: modelId,
              usage: usage,
            );
      _reserve(
        identity: originIdentity,
        provider: provider,
        modelId: modelId,
        generationId: metadata.generationId,
        usage: usage,
        knownCost: derivedCost,
      );

      if (_lifetime.isDisposed) return;
      await _record(
        modelId: modelId,
        generationId: metadata.generationId,
        usage: usage,
        cost: derivedCost,
        pricingAvailable: derivedCost != null && derivedCost > 0,
        resolveApiKeyHash: () async =>
            metadata.apiKeyHash ?? await _directApiKeyHash(provider),
        identity: originIdentity,
        provider: provider,
      );
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.analyticsCostRecordingDegraded,
        fields: {'provider': LogValue.name(provider)},
        error: error,
      );
    }
  }

  void _reserve({
    required LocalDataIdentity identity,
    required ApiProviderType provider,
    required String modelId,
    required String? generationId,
    required TokenUsage? usage,
    required double? knownCost,
  }) {
    if (generationId == null || generationId.isEmpty) return;
    final reportedCost = usage?.cost;
    final estimate = reportedCost != null && reportedCost > 0
        ? reportedCost
        : knownCost != null && knownCost > 0
        ? knownCost
        : estimateCatalogGenerationCost(
            models: _ref.read(allModelsProvider),
            provider: provider,
            modelId: modelId,
            usage: usage,
          );
    _ref
        .read(budgetProvider.notifier)
        .reserveGenerationCost(
          identity: identity,
          generationId: generationId,
          amount: estimate,
          provider: provider,
          modelId: modelId,
        );
  }

  Future<void> _record({
    required String modelId,
    required String? generationId,
    required TokenUsage? usage,
    required double? cost,
    required bool pricingAvailable,
    required Future<String> Function() resolveApiKeyHash,
    required LocalDataIdentity identity,
    required ApiProviderType provider,
    GenerationInfo? settledInfo,
  }) async {
    if (generationId == null && usage == null && cost == null) {
      AppLogger.instance.event(
        LogEvents.analyticsCostRecordingDegraded,
        fields: {'reason': LogValue.token('metadata_unavailable')},
      );
      return;
    }

    if (!pricingAvailable || cost == null) {
      AppLogger.instance.event(
        LogEvents.analyticsCostRecordingBlocked,
        fields: {
          'reason': LogValue.token('pricing_unavailable'),
          'generationIdPresent': LogValue.flag(generationId != null),
        },
      );
      return;
    }

    if (_lifetime.isDisposed ||
        _ref.read(localDataIdentityProvider) != identity) {
      return;
    }
    final repository = _ref.read(costEventRepositoryProvider);
    final budget = _ref.read(budgetProvider.notifier);
    final createdAt = generationId == null
        ? null
        : _ref
              .read(costReservationLedgerProvider)
              .reservation(identity, generationId)
              ?.createdAt;
    final apiKeyHash = await resolveApiKeyHash();
    if (_lifetime.isDisposed ||
        _ref.read(localDataIdentityProvider) != identity) {
      return;
    }
    final eventId = await repository.recordCostEvent(
      apiKeyHash: apiKeyHash,
      modelId: modelId,
      cost: cost,
      promptTokens: settledInfo?.promptTokens ?? usage?.promptTokens,
      completionTokens:
          settledInfo?.completionTokens ?? usage?.completionTokens,
      createdAt: createdAt ?? settledInfo?.createdAt,
      generationId: generationId,
    );
    if (generationId != null && generationId.isNotEmpty) {
      budget.reconcileGenerationCost(
        identity: identity,
        generationId: generationId,
        exactCost: cost,
        isNewCostEvent: eventId != -1,
        provider: provider,
      );
    } else if (eventId != -1 && cost > 0) {
      if (_ref.read(localDataIdentityProvider) == identity) {
        await budget.recordCost(cost);
      }
    }
  }

  Future<String> _openRouterApiKeyHash() async {
    try {
      final apiKey = await _ref
          .read(secureStorageProvider)
          .getApiKey(ApiProvider.openRouter);
      if (apiKey != null && apiKey.isNotEmpty) return hashApiKey(apiKey);
      final isFreeTier = await _ref.read(isFreeTierModeProvider.future);
      return isFreeTier ? 'free_tier' : 'unknown';
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.analyticsCostAttributionDegraded,
        fields: {'provider': LogValue.token('open_router')},
        error: error,
      );
      return 'unknown';
    }
  }

  Future<String> _directApiKeyHash(ApiProviderType provider) =>
      directProviderCostKeyHash(_ref.read(secureStorageProvider), provider);

  Future<GenerationInfo?> _pollGenerationInfo(
    OpenRouterService? service,
    String generationId,
    LocalDataIdentity identity,
    String modelId,
    TokenUsage? usage,
  ) async {
    if (service == null) return null;
    final result = await GenerationCostLookup.poll(
      lookupAvailable: !service.isFreeTier,
      generationId: generationId,
      modelId: modelId,
      modelIsFree: isKnownFreeModel(
        models: _ref.read(allModelsProvider),
        provider: ApiProviderType.openRouter,
        modelId: modelId,
      ),
      streamedUsage: usage,
      isActive: () =>
          !_lifetime.isDisposed &&
          _ref.read(localDataIdentityProvider) == identity,
      delay: (duration) async {
        await _lifetime.wait((_pollDelay ?? _lifetime.delay)(duration));
      },
      lookup: (_) => _lifetime.wait<GenerationInfo?>(
        service.getGenerationInfo(generationId),
      ),
    );
    return result.info;
  }
}

final generationCostRecorderProvider = Provider<GenerationCostRecorder>((ref) {
  return GenerationCostRecorder(ref);
});
