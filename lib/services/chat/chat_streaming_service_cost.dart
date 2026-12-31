// SPDX-License-Identifier: MIT
part of 'chat_streaming_service.dart';

extension ChatStreamingServiceCostFetch on ChatStreamingService {
  /// Fetch generation cost from OpenRouter and store in both the
  /// messages table (backward compat) and the cost_events ledger.
  Future<GenerationInfo?> _fetchAndStoreCost({
    required String generationId,
    required int messageId,
    required int conversationId,
    required String apiKeyHash,
    required LocalDataIdentity originIdentity,
    required bool persistMessageCost,
    GenerationInfo? knownGenerationInfo,
    String? modelId,
    TokenUsage? streamedUsage,
  }) async {
    final originEpoch = _partitionEpoch;
    if (!_isCostTaskActive(originIdentity, originEpoch)) return null;

    try {
      _logger.event(
        LogEvents.chatGenerationCostFetchStarted,
        fields: {
          'generationId': LogValue.ref(LogRef.opaque(generationId)),
          'messageId': LogValue.ref(LogRef.rowId(messageId)),
          'conversationId': LogValue.ref(LogRef.rowId(conversationId)),
        },
      );

      final GenerationInfo? generationInfo;
      GenerationCostLookupOutcome? outcome;
      if (knownGenerationInfo != null) {
        generationInfo = knownGenerationInfo;
      } else {
        final service = await _ref.read(asyncOpenRouterServiceProvider.future);
        if (!_isCostTaskActive(originIdentity, originEpoch)) return null;
        if (service == null) {
          _logger.event(
            LogEvents.chatGenerationCostFetchBlocked,
            fields: {
              'phase': LogValue.token('service_unavailable'),
              'generationId': LogValue.ref(LogRef.opaque(generationId)),
            },
          );
          return null;
        }

        // OpenRouter finalizes a generation's cost asynchronously after the
        // stream ends. The poll deliberately holds no partition lease so
        // account switching never waits for provider settlement.
        final result = await _pollGenerationInfo(
          service,
          generationId,
          originIdentity,
          originEpoch,
          modelId: modelId,
          streamedUsage: streamedUsage,
        );
        if (!_isCostTaskActive(originIdentity, originEpoch)) return null;
        outcome = result.outcome;
        generationInfo = result.info;
      }

      _logger.event(
        LogEvents.chatGenerationCostFetchObserved,
        fields: {
          'generationId': LogValue.ref(LogRef.opaque(generationId)),
          'hasInfo': LogValue.flag(generationInfo != null),
          if (generationInfo != null && generationInfo.hasSettledCost)
            'costMicrounits': LogValue.number(
              (generationInfo.totalCost * 1000000).round(),
            ),
        },
      );

      if (generationInfo == null ||
          generationInfo.id != generationId ||
          !generationInfo.hasSettledCost) {
        _logger.event(
          LogEvents.chatGenerationCostFetchDegraded,
          fields: {
            'phase': LogValue.token(
              outcome == GenerationCostLookupOutcome.unavailable
                  ? outcome!.phase
                  : 'cost_unavailable',
            ),
            if (outcome == GenerationCostLookupOutcome.unavailable)
              'reason': LogValue.token('streamed_cost_missing'),
            'generationId': LogValue.ref(LogRef.opaque(generationId)),
            'messageId': LogValue.ref(LogRef.rowId(messageId)),
            'hasInfo': LogValue.flag(generationInfo != null),
          },
        );
        return null;
      }

      final committed = await _commitGenerationCost(
        generationId: generationId,
        messageId: messageId,
        conversationId: conversationId,
        apiKeyHash: apiKeyHash,
        generationInfo: generationInfo,
        originIdentity: originIdentity,
        originEpoch: originEpoch,
        persistMessageCost: persistMessageCost,
      );
      return committed ? generationInfo : null;
    } catch (e) {
      // Cost fetching failure is not critical - log and continue.
      _logger.event(
        e is TimeoutException
            ? LogEvents.chatGenerationCostFetchTimedOut
            : LogEvents.chatGenerationCostFetchFailed,
        fields: {
          'generationId': LogValue.ref(LogRef.opaque(generationId)),
          'errorRuntimeType': LogValue.errorType(e),
        },
        error: e,
        localErrorDetail: true,
      );
      return null;
    }
  }

  /// Poll OpenRouter's `/generation` endpoint until the cost is finalized.
  ///
  /// Positive streamed usage settles immediately. Only routes supporting
  /// metadata lookup can retry a missing bill. A lookup zero settles only
  /// for a known-free model. Unknown costs keep their budget holds.
  Future<GenerationCostLookupResult> _pollGenerationInfo(
    OpenRouterService service,
    String generationId,
    LocalDataIdentity originIdentity,
    int originEpoch, {
    String? modelId,
    TokenUsage? streamedUsage,
  }) async {
    final servedModelId = modelId ?? 'unknown';
    var attempts = 0;
    final result = await GenerationCostLookup.poll(
      lookupAvailable: !service.isFreeTier,
      generationId: generationId,
      lookup: (attempt) async {
        attempts = attempt;
        try {
          return await _costLifetime.wait<GenerationInfo?>(
            service.getGenerationInfo(generationId),
          );
        } catch (error) {
          _logger.event(
            error is TimeoutException
                ? LogEvents.chatGenerationCostFetchTimedOut
                : LogEvents.chatGenerationCostPollDegraded,
            fields: {
              'attempt': LogValue.count(attempt),
              'generationId': LogValue.ref(LogRef.opaque(generationId)),
              'errorRuntimeType': LogValue.errorType(error),
            },
            error: error,
          );
          return null;
        }
      },
      delay: (delay) =>
          _costLifetime.wait((_costPollDelay ?? _costLifetime.delay)(delay)),
      modelId: servedModelId,
      modelIsFree:
          modelId != null &&
          isKnownFreeModel(
            models: _ref.read(allModelsProvider),
            provider: ApiProviderType.openRouter,
            modelId: modelId,
          ),
      streamedUsage: streamedUsage,
      isActive: () => _isCostTaskActive(originIdentity, originEpoch),
    );
    switch (result.outcome) {
      case GenerationCostLookupOutcome.lookupBill ||
          GenerationCostLookupOutcome.streamedUsageFallback ||
          GenerationCostLookupOutcome.freeModelZero:
        _logger.event(
          LogEvents.chatGenerationCostPollOk,
          fields: {'generationId': LogValue.ref(LogRef.opaque(generationId))},
        );
      case GenerationCostLookupOutcome.unavailable:
      case GenerationCostLookupOutcome.abandoned:
        break;
      case GenerationCostLookupOutcome.unresolved:
        // Only an unresolved cost is degraded; a streamed bill or known-free
        // zero is a settlement. Per-attempt "not indexed yet" stays silent.
        _logger.event(
          LogEvents.chatGenerationCostPollDegraded,
          fields: {
            'phase': LogValue.token(result.outcome.phase),
            'attempt': LogValue.count(attempts),
            'generationId': LogValue.ref(LogRef.opaque(generationId)),
          },
        );
    }
    return result;
  }

  Future<bool> _commitGenerationCost({
    required String generationId,
    required int messageId,
    required int conversationId,
    required String apiKeyHash,
    required GenerationInfo generationInfo,
    required LocalDataIdentity originIdentity,
    required int originEpoch,
    required bool persistMessageCost,
  }) async {
    if (!_isCostTaskActive(originIdentity, originEpoch)) return false;

    final lease = _ref.read(localDataExportOperationBarrierProvider).begin();
    try {
      // No account-bound provider is resolved until the task has entered the
      // switch barrier and revalidated its originating identity.
      if (!_isCostTaskActive(originIdentity, originEpoch)) return false;
      final db = _ref.read(databaseProvider);
      final messageRepo = _ref.read(messageRepositoryProvider);
      final costEventRepo = _ref.read(costEventRepositoryProvider);
      final budget = _ref.read(budgetProvider.notifier);
      final models = _ref.read(modelsProvider);

      double? searchCost;
      if (generationInfo.numSearchResults != null &&
          generationInfo.numSearchResults! > 0) {
        _logger.event(
          LogEvents.chatGenerationCostRecordObserved,
          fields: {
            'phase': LogValue.token('search_results'),
            'resultCount': LogValue.count(generationInfo.numSearchResults!),
            'modelId': LogValue.token(generationInfo.model),
          },
        );
        final modelInfo = models.cast<UnifiedModel?>().firstWhere(
          (model) => model?.id == generationInfo.model,
          orElse: () => null,
        );
        if (modelInfo?.webSearchPricing != null) {
          // numSearchResults is the returned-result count, not a count of
          // billable search operations.
          searchCost = modelInfo!.webSearchPricing!;
        } else {
          _logger.event(
            LogEvents.chatSearchCostRecordDegraded,
            fields: {
              'phase': LogValue.token('pricing_unavailable'),
              'modelId': LogValue.token(generationInfo.model),
            },
          );
        }
      }

      String? conversationSyncId;
      String? messageSyncId;
      Message? existingMessage;
      try {
        final conversation = await (db.select(
          db.conversations,
        )..where((table) => table.id.equals(conversationId))).getSingleOrNull();
        conversationSyncId = conversation?.syncId;

        existingMessage = await (db.select(
          db.messages,
        )..where((table) => table.id.equals(messageId))).getSingleOrNull();
        messageSyncId = existingMessage?.syncId;
      } catch (e) {
        _logger.event(
          LogEvents.chatGenerationCostRecordDegraded,
          fields: {
            'phase': LogValue.token('sync_id_resolution'),
            'errorRuntimeType': LogValue.errorType(e),
          },
          error: e,
        );
      }

      // The append-only ledger remains the idempotency gate for budget
      // accounting. Message aggregation may still be required for a duplicate
      // event that was settled earlier at a tool-loop admission boundary.
      final costEventId = await costEventRepo.recordCostEvent(
        apiKeyHash: apiKeyHash,
        modelId: generationInfo.model,
        cost: generationInfo.totalCost,
        searchCost: searchCost,
        conversationSyncId: conversationSyncId,
        conversationLocalId: conversationId,
        messageSyncId: messageSyncId,
        promptTokens: generationInfo.promptTokens,
        completionTokens: generationInfo.completionTokens,
        generationId: generationId,
        createdAt:
            _ref
                .read(costReservationLedgerProvider)
                .reservation(originIdentity, generationId)
                ?.createdAt ??
            generationInfo.createdAt,
      );
      final isNewCostEvent = costEventId != -1;
      budget.reconcileGenerationCost(
        identity: originIdentity,
        generationId: generationId,
        exactCost: generationInfo.totalCost,
        isNewCostEvent: isNewCostEvent,
        provider: ApiProviderType.openRouter,
      );
      if (!isNewCostEvent && !persistMessageCost) {
        _logger.event(
          LogEvents.chatGenerationCostRecordObserved,
          fields: {
            'phase': LogValue.token('duplicate_skip_aggregation'),
            'generationId': LogValue.ref(LogRef.opaque(generationId)),
          },
        );
        return true;
      }

      if (persistMessageCost) {
        final existingGenerationId = existingMessage?.generationId;

        if (existingGenerationId == null || existingGenerationId.isEmpty) {
          await messageRepo.updateGenerationId(messageId, generationId);
        }
        final costIncremented = await messageRepo.incrementCost(
          messageId,
          generationInfo.totalCost,
        );
        if (!costIncremented) {
          _logger.event(
            LogEvents.chatGenerationCostRecordDegraded,
            fields: {
              'phase': LogValue.token('message_missing'),
              'messageId': LogValue.ref(LogRef.rowId(messageId)),
              'generationId': LogValue.ref(LogRef.opaque(generationId)),
            },
          );
        } else {
          if (searchCost != null) {
            final searchCostIncremented = await messageRepo.incrementSearchCost(
              messageId,
              searchCost,
            );
            if (!searchCostIncremented) {
              _logger.event(
                LogEvents.chatSearchCostRecordDegraded,
                fields: {
                  'phase': LogValue.token('message_missing'),
                  'messageId': LogValue.ref(LogRef.rowId(messageId)),
                  'generationId': LogValue.ref(LogRef.opaque(generationId)),
                },
              );
            }
          }
          _ref.invalidate(conversationCostProvider(conversationId));
        }
      }

      if (isNewCostEvent) {
        _logger.event(
          LogEvents.chatGenerationCostRecordOk,
          fields: {
            'generationId': LogValue.ref(LogRef.opaque(generationId)),
            'costMicrounits': LogValue.number(
              (generationInfo.totalCost * 1000000).round(),
            ),
          },
        );
        if (searchCost != null) {
          _logger.event(
            LogEvents.chatSearchCostRecordOk,
            fields: {
              'costMicrounits': LogValue.number((searchCost * 1000000).round()),
              if (generationInfo.numSearchResults != null)
                'resultCount': LogValue.count(generationInfo.numSearchResults!),
            },
          );
        }
        _logger.event(
          LogEvents.chatBudgetCostRecordOk,
          fields: {
            'generationId': LogValue.ref(LogRef.opaque(generationId)),
            'costMicrounits': LogValue.number(
              (generationInfo.totalCost * 1000000).round(),
            ),
          },
        );
      } else {
        _logger.event(
          LogEvents.chatGenerationCostRecordObserved,
          fields: {
            'phase': LogValue.token('duplicate_message_aggregated'),
            'generationId': LogValue.ref(LogRef.opaque(generationId)),
          },
        );
      }
      return true;
    } finally {
      lease.release();
    }
  }

  bool _isCostTaskActive(LocalDataIdentity originIdentity, int originEpoch) {
    return !_disposed &&
        originEpoch == _partitionEpoch &&
        _ref.read(localDataPartitionAccessProvider) ==
            LocalDataPartitionAccess.ready &&
        _ref.read(localDataIdentityProvider) == originIdentity;
  }
}
