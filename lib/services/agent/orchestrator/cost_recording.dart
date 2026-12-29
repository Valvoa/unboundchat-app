// SPDX-License-Identifier: MIT
part of '../agent_orchestrator_service.dart';

final agentOrchestratorServiceProvider = Provider<AgentOrchestratorService>(
  buildAgentOrchestratorService,
);

/// Production account graph; tests may shorten only the cancellation wait.
@visibleForTesting
AgentOrchestratorService buildAgentOrchestratorService(
  Ref ref, {
  Duration cancelAllRunsTimeout = InteractionBudgets.network,
  Future<void> Function(Duration)? costPollDelay,
}) {
  final runRepository = ref.read(agentRunRepositoryProvider);
  final db = ref.read(databaseProvider);
  final messages = ref.read(messageRepositoryProvider);
  final costs = ref.read(costEventRepositoryProvider);
  final storage = ref.read(secureStorageProvider);
  final budget = ref.read(budgetProvider.notifier);
  final fence = _providerWriteFence(ref);
  bool canWrite() => fence.allows(db.localDataIdentity);
  double? estimatedTurnCost(UnifiedModel model, TokenUsage? usage) {
    final reportedCost = usage?.cost;
    if (reportedCost != null && reportedCost > 0) return reportedCost;
    final models = ref.read(allModelsProvider);
    return estimateCatalogGenerationCost(
          models: models,
          provider: model.provider,
          modelId: model.id,
          usage: usage,
        ) ??
        (usage != null &&
                isKnownFreeModel(
                  models: models,
                  provider: model.provider,
                  modelId: model.id,
                )
            ? 0.0
            : null);
  }

  final writer = _AgentAccountCostWriter(
    db: db,
    runs: runRepository,
    messages: messages,
    costs: costs,
    storage: storage,
    canWrite: canWrite,
    openRouter: () => ref.read(asyncOpenRouterServiceProvider.future),
    models: () => ref.read(modelsProvider),
    estimatedTurnCost: estimatedTurnCost,
    isFreeModel: (model) => isKnownFreeModel(
      models: ref.read(allModelsProvider),
      provider: model.provider,
      modelId: model.id,
    ),
    invalidateConversation: (id) =>
        ref.invalidate(conversationCostProvider(id)),
    pollDelay: costPollDelay,
  );
  final service = AgentOrchestratorService(
    runRepository: runRepository,
    cancelAllRunsTimeout: cancelAllRunsTimeout,
    lifecycleRegistry: ref.read(agentRunLifecycleRegistryProvider),
    backgroundStreamingService: () =>
        ref.read(backgroundStreamingServiceProvider),
    costRecorder: writer.record,
    costReservationWriter:
        ({required model, required generationId, usage, admission}) {
          _requireAgentAccountWrite(canWrite);
          final estimate = estimatedTurnCost(model, usage);
          if (admission != null) {
            budget.promoteGenerationAdmission(
              admission: admission,
              generationId: generationId,
              amount: estimate,
              provider: model.provider,
              modelId: model.id,
            );
            return admission.identity;
          }

          final identity = db.localDataIdentity;
          budget.reserveGenerationCost(
            identity: identity,
            generationId: generationId,
            amount: estimate,
            provider: model.provider,
            modelId: model.id,
          );
          return identity;
        },
    unpricedCostReader: (model, usage) =>
        estimatedTurnCost(model, usage) == null,
    costReconciler:
        ({
          required identity,
          required generationId,
          required exactCost,
          required isNewCostEvent,
          required provider,
        }) {
          if (!canWrite() || identity != db.localDataIdentity) return;
          budget.reconcileGenerationCost(
            identity: identity,
            generationId: generationId,
            exactCost: exactCost,
            isNewCostEvent: isNewCostEvent,
            provider: provider,
          );
        },
    budgetBlockReader: () {
      _requireAgentAccountWrite(canWrite);
      return budget.shouldBlockSending();
    },
    budgetAdmissionReader: ({required model, required identity}) {
      _requireAgentAccountWrite(canWrite);
      return budget.reserveGenerationAdmission(
        identity: identity,
        provider: model.provider,
        modelId: model.id,
      );
    },
    closingAdmissionReader:
        ({required model, required identity, required exemptOperation}) {
          _requireAgentAccountWrite(canWrite);
          return budget.reserveClosingGenerationAdmission(
            identity: identity,
            provider: model.provider,
            modelId: model.id,
            exemptOperation: exemptOperation,
          );
        },
    accountWriteAllowed: (identity) =>
        canWrite() && (identity == null || identity == db.localDataIdentity),
    ref: ref,
  );
  // Recovery (and sync) can commit a bill after the live poll ended. Observe
  // only committed generations; never restart provider polling on a table edit.
  // Startup already calls reconcilePendingCosts. Creating this listener must
  // not start a second recovery clock before any commit has happened.
  final subscription = costs
      .watchCommittedChanges(emitInitial: false)
      .asyncMap((_) async {
        if (!canWrite()) return;
        // Serialize recovery receipts too: several commits can notify while the
        // same pending generation is still updating its message and run totals.
        await boundedOr<void>(
          () async {
            await service._turnLoop.reconcilePendingCosts(
              committedCosts: costs,
            );
          }(),
          fallback: null,
          within: InteractionBudgets.longOperation,
          onFailure: LogEvents.agentCostAttributionDegraded,
        );
      })
      .listen(
        (_) {},
        onError: (Object error, StackTrace stackTrace) {
          AppLogger.instance.event(
            LogEvents.agentCostAttributionDegraded,
            error: error,
            stackTrace: stackTrace,
          );
        },
      );
  ref.onDispose(subscription.cancel);
  return service;
}

const _agentCostMessageUpdatesKey = 'agentCostMessageUpdates';
const _agentCostMessageOperationsKey = 'agentCostMessageOperations';
const _agentCostMessageAppliedKey = 'agentCostMessageApplied';

/// All handles belong to the database captured by the provider builder.
/// The fence stops new calls; immutable handles fence calls already in flight.
class _AgentAccountCostWriter {
  _AgentAccountCostWriter({
    required this.db,
    required this.runs,
    required this.messages,
    required this.costs,
    required this.storage,
    required this.canWrite,
    required this.openRouter,
    required this.models,
    required this.estimatedTurnCost,
    required this.isFreeModel,
    required this.invalidateConversation,
    this.pollDelay,
  });

  final AppDatabase db;
  final AgentRunRepository runs;
  final MessageRepository messages;
  final CostEventRepository costs;
  final SecureStorageService storage;
  final bool Function() canWrite;
  final Future<OpenRouterService?> Function() openRouter;
  final List<UnifiedModel> Function() models;
  final double? Function(UnifiedModel, TokenUsage?) estimatedTurnCost;
  final bool Function(UnifiedModel) isFreeModel;
  final void Function(int) invalidateConversation;
  final Future<void> Function(Duration)? pollDelay;
  Future<void> _tail = Future<void>.value();

  Future<AgentRunCostRecordResult?> record({
    required int runId,
    required UnifiedModel model,
    required String generationId,
    TokenUsage? usage,
  }) {
    // Serialize message aggregation, including concurrent startup retries.
    final result = _tail.then(
      (_) => _record(
        runId: runId,
        model: model,
        generationId: generationId,
        usage: usage,
      ),
    );
    _tail = result.then<void>(
      (_) {},
      onError: (Object error, StackTrace stack) {
        AppLogger.instance.event(
          LogEvents.agentCostAttributionDegraded,
          fields: {'runId': LogValue.ref(LogRef.rowId(runId))},
        );
      },
    );
    return result;
  }

  // Persist the order of first dispatch, not retry time or provider timestamps.
  // Keep these receipts after settlement so a partial older checkpoint cannot
  // reclaim a message when a newer generation has already started writing it.
  Future<int?> _dispatchOperation(AgentRun run, String generationId) async {
    final messageId = run.assistantMessageId;
    if (messageId == null) return null;
    final metadata = runs.decodeMetadata(run.metadata);
    final operations = metadata[_agentCostMessageOperationsKey];
    if (operations is Map && operations[generationId] is int) {
      return operations[generationId] as int;
    }
    final peers = await (db.select(
      db.agentRuns,
    )..where((t) => t.assistantMessageId.equals(messageId))).get();
    if (!canWrite()) return null;
    var next = 1;
    for (final peer in peers) {
      final previous = runs.decodeMetadata(
        peer.metadata,
      )[_agentCostMessageOperationsKey];
      if (previous is! Map) continue;
      for (final value in previous.values.whereType<int>()) {
        if (value >= next) next = value + 1;
      }
    }
    await runs.updateMetadata(
      id: run.id,
      update: (current) {
        if (!canWrite()) return current;
        final previous = current[_agentCostMessageOperationsKey];
        current[_agentCostMessageOperationsKey] = {
          if (previous is Map) ...Map<String, dynamic>.from(previous),
          generationId: next,
        };
        return current;
      },
    );
    return canWrite() ? next : null;
  }

  Future<bool> _mayUpdateMessage({
    required int runId,
    required int messageId,
    required String generationId,
    required int operation,
  }) async {
    if (!canWrite()) return false;
    final peers = await (db.select(
      db.agentRuns,
    )..where((t) => t.assistantMessageId.equals(messageId))).get();
    if (!canWrite()) return false;
    for (final peer in peers) {
      final applied = runs.decodeMetadata(
        peer.metadata,
      )[_agentCostMessageAppliedKey];
      if (applied is Map &&
          applied['messageId'] == messageId &&
          (applied['operation'] as int) > operation) {
        AppLogger.instance.event(
          LogEvents.agentCostAttributionDegraded,
          fields: {
            'runId': LogValue.ref(LogRef.rowId(runId)),
            'generation': LogValue.ref(LogRef.opaque(generationId)),
          },
        );
        return false;
      }
    }
    return true;
  }

  /// Prices a direct-provider generation the way the chat path does: the
  /// provider's own reported cost, else its usage at the catalog price.
  /// Unpriced usage stays unknown, keeping the budget hold.
  GenerationInfo? _directGenerationInfo(
    String generationId,
    UnifiedModel model,
    TokenUsage? usage,
  ) {
    final cost = estimatedTurnCost(model, usage);
    if (usage == null || cost == null) {
      AppLogger.instance.event(
        LogEvents.analyticsCostRecordingBlocked,
        fields: {
          'reason': LogValue.token('pricing_unavailable'),
          'provider': LogValue.name(model.provider),
          'usagePresent': LogValue.flag(usage != null),
        },
      );
      return null;
    }
    return GenerationInfo(
      id: generationId,
      totalCost: cost,
      model: model.id,
      promptTokens: usage.promptTokens,
      completionTokens: usage.completionTokens,
    );
  }

  Future<AgentRunCostRecordResult?> _record({
    required int runId,
    required UnifiedModel model,
    required String generationId,
    TokenUsage? usage,
  }) async {
    if (!canWrite()) return null;
    final run = await runs.getRun(runId);
    if (!canWrite()) return null;
    final operation = await _dispatchOperation(run, generationId);
    if (!canWrite()) return null;
    final runMetadata = runs.decodeMetadata(run.metadata);
    final isPending = AgentPendingCostSettlement.fromMetadata(
      runMetadata,
    ).any((item) => item.generationId == generationId);
    // A ledger insert can outlive a failed message write or provider lookup.
    final recordedEvent = await costs.findGeneration(generationId);
    if (!canWrite()) return null;
    Message? message;
    if (isPending && run.assistantMessageId != null) {
      final id = run.assistantMessageId!;
      message = await (db.select(
        db.messages,
      )..where((table) => table.id.equals(id))).getSingleOrNull();
      if (!canWrite()) return null;
      if (message != null) {
        await messages.holdAgentCost(
          message.id,
          generationId,
          estimatedTurnCost(model, usage),
        );
        if (!canWrite()) return null;
      }
    }
    // A direct provider bills through its own usage, never OpenRouter's
    // `/generation`, which does not know its response IDs.
    final billedByOpenRouter = model.provider == ApiProviderType.openRouter;
    final service = recordedEvent == null && billedByOpenRouter
        ? await openRouter()
        : null;
    if (!canWrite()) return null;
    final reportedCost = usage?.cost;
    final info = recordedEvent != null
        ? GenerationInfo(
            id: generationId,
            totalCost: recordedEvent.cost,
            model: recordedEvent.modelId,
            promptTokens: recordedEvent.promptTokens ?? usage?.promptTokens,
            completionTokens:
                recordedEvent.completionTokens ?? usage?.completionTokens,
          )
        : !billedByOpenRouter
        ? _directGenerationInfo(generationId, model, usage)
        : service?.isFreeTier == true &&
              reportedCost != null &&
              reportedCost > 0
        ? GenerationInfo(
            id: generationId,
            totalCost: reportedCost,
            model: model.id,
            promptTokens: usage?.promptTokens,
            completionTokens: usage?.completionTokens,
          )
        : await _fetchAgentGenerationInfo(
            service,
            generationId,
            modelId: model.id,
            modelIsFree: isFreeModel(model),
            streamedUsage: usage,
            delay: pollDelay,
          );
    // An authoritative zero settles; a missing or invalid cost stays pending.
    if (!canWrite() || info == null || !info.hasSettledCost) return null;

    var apiKeyHash = service?.isFreeTier == true ? 'free_tier' : 'unknown';
    if (!billedByOpenRouter) {
      apiKeyHash = await directProviderCostKeyHash(storage, model.provider);
      if (!canWrite()) return null;
    } else {
      try {
        final key = await storage.getApiKey(ApiProvider.openRouter);
        if (!canWrite()) return null;
        if (key != null && key.isNotEmpty) apiKeyHash = hashApiKey(key);
      } catch (error) {
        if (!canWrite()) return null;
        AppLogger.instance.event(
          LogEvents.agentCostAttributionDegraded,
          fields: {'runId': LogValue.ref(LogRef.rowId(runId))},
        );
      }
    }
    if (!isPending) {
      return AgentRunCostRecordResult(
        cost: info.totalCost,
        isNewCostEvent: false,
      );
    }
    String? conversationSyncId;
    if (run.conversationId case final int id) {
      final conversation = await (db.select(
        db.conversations,
      )..where((table) => table.id.equals(id))).getSingleOrNull();
      if (!canWrite()) return null;
      conversationSyncId = conversation?.syncId;
    }
    double? searchCost = recordedEvent?.searchCost;
    if (recordedEvent == null && (info.numSearchResults ?? 0) > 0) {
      for (final model in models()) {
        if (model.id == info.model) {
          searchCost = model.webSearchPricing;
          break;
        }
      }
    }
    Map<String, dynamic>? localTarget;
    if (message != null) {
      final metadata = runs.decodeMetadata(run.metadata);
      final updates = metadata[_agentCostMessageUpdatesKey];
      final existing = updates is Map ? updates[generationId] : null;
      if (existing is Map) {
        localTarget = Map<String, dynamic>.from(existing);
        if (localTarget['messageId'] != message.id) return null;
      } else {
        // Save intended totals before insertion. A message can gain a sync ID
        // while queueing, so neither a nullable sync ID nor a completed cost
        // insert alone can tell a retry which message updates already ran.
        localTarget = {
          'messageId': message.id,
          'promptTokens':
              (message.promptTokens ?? 0) + (info.promptTokens ?? 0),
          'completionTokens':
              (message.completionTokens ?? 0) + (info.completionTokens ?? 0),
          'searchCost': (message.searchCost ?? 0) + (searchCost ?? 0),
        };
        if (!canWrite()) return null;
        await runs.updateMetadata(
          id: runId,
          update: (current) {
            if (!canWrite()) return current;
            final previous = current[_agentCostMessageUpdatesKey];
            current[_agentCostMessageUpdatesKey] = {
              if (previous is Map) ...Map<String, dynamic>.from(previous),
              generationId: localTarget,
            };
            return current;
          },
        );
      }
    }
    if (!canWrite()) return null;
    final eventId = recordedEvent == null
        ? await costs.recordCostEvent(
            apiKeyHash: apiKeyHash,
            modelId: info.model,
            cost: info.totalCost,
            searchCost: searchCost,
            conversationSyncId: conversationSyncId,
            conversationLocalId: run.conversationId,
            messageSyncId: message?.syncId,
            promptTokens: info.promptTokens,
            completionTokens: info.completionTokens,
            generationId: generationId,
          )
        : -1;
    if (!canWrite()) return null;
    final existingEvent =
        recordedEvent ??
        (eventId == -1 ? await costs.findGeneration(generationId) : null);
    if (!canWrite() || (eventId == -1 && existingEvent == null)) return null;
    final settledCost = existingEvent?.cost ?? info.totalCost;
    final settledSearchCost = existingEvent?.searchCost ?? searchCost ?? 0;

    final result = AgentRunCostRecordResult(
      cost: settledCost,
      searchCost: settledSearchCost,
      isNewCostEvent: eventId != -1,
    );
    AgentRunCostRecordResult? finish() {
      if (!canWrite()) return null;
      if (run.conversationId case final int id) invalidateConversation(id);
      return result;
    }

    if (message != null) {
      Future<AgentRunCostRecordResult?> finishWithMessageCost() async {
        await messages.settleAgentCost(message!.id, generationId, settledCost);
        return canWrite() ? finish() : null;
      }

      Future<bool> mayUpdate() => _mayUpdateMessage(
        runId: runId,
        messageId: message!.id,
        generationId: generationId,
        operation: operation!,
      );
      if (!await mayUpdate()) return finishWithMessageCost();
      await runs.updateMetadata(
        id: runId,
        update: (current) {
          if (!canWrite()) return current;
          current[_agentCostMessageAppliedKey] = {
            'messageId': message!.id,
            'operation': operation,
            'generationId': generationId,
          };
          return current;
        },
      );
      final target = localTarget!;
      final prompt = (target['promptTokens'] as num).toInt();
      final completion = (target['completionTokens'] as num).toInt();
      final search = (target['searchCost'] as num).toDouble();
      if ((message.generationId ?? '').isEmpty) {
        if (!await mayUpdate()) return finishWithMessageCost();
        await messages.updateGenerationId(message.id, generationId);
      }
      if (!await mayUpdate()) return finishWithMessageCost();
      await messages.updateTokenUsage(
        message.id,
        promptTokens: prompt,
        completionTokens: completion,
      );
      if (!await mayUpdate()) return finishWithMessageCost();
      await messages.updateTokenCount(message.id, prompt + completion);
      if (!await mayUpdate()) return finishWithMessageCost();
      await messages.settleAgentCost(message.id, generationId, settledCost);
      if (!canWrite()) return null;
      if (!await mayUpdate()) return finish();
      if (search > 0) {
        await messages.updateWebSearchInfo(
          message.id,
          webSearchUsed: true,
          searchCost: search,
        );
        if (!await mayUpdate()) return finish();
      }
    }
    return finish();
  }
}
