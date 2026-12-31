// SPDX-License-Identifier: MIT
part of '../agent_orchestrator_service.dart';

typedef BackgroundStreamingServiceReader =
    BackgroundStreamingService Function();
typedef _BudgetWarningMessageReader = String Function();

typedef AgentRunCostRecorder =
    Future<AgentRunCostRecordResult?> Function({
      required int runId,
      required UnifiedModel model,
      required String generationId,
      TokenUsage? usage,
    });
typedef AgentRunCostReservationWriter =
    LocalDataIdentity Function({
      required UnifiedModel model,
      required String generationId,
      TokenUsage? usage,
      GenerationAdmissionReservation? admission,
    });
typedef AgentRunBudgetAdmissionReader =
    Future<GenerationAdmissionReservation?> Function({
      required UnifiedModel model,
      required LocalDataIdentity identity,
    });
typedef AgentRunCostReconciler =
    void Function({
      required LocalDataIdentity identity,
      required String generationId,
      required double exactCost,
      required bool isNewCostEvent,
      required ApiProviderType provider,
    });
typedef AgentRunUnpricedCostReader =
    bool Function(UnifiedModel model, TokenUsage? usage);

/// Admits a closing call with the cut call's unknown price set aside; every
/// other hold, priced amount and settled spend still count. `exemptHold`
/// says whether that hold was still unpriced, so really set aside.
typedef AgentRunClosingAdmissionReader =
    Future<({GenerationAdmissionReservation reservation, bool exemptHold})?>
    Function({
      required UnifiedModel model,
      required LocalDataIdentity identity,
      required String exemptOperation,
    });

final class _AgentCostPendingException implements Exception {
  const _AgentCostPendingException();
}

/// Terms for a turn's closing call: it waits a bounded time for the cut
/// call's bill and never fails on that wait. The admission records how the
/// wait ended and whether a hold was set aside, for the closing log.
final class ClosingAdmission {
  ClosingAdmission({required this.settlementWait, required this.atTimeLimit});

  /// The longest wait for the run's own unpriced bill.
  final Duration settlementWait;

  /// Only a closing at the time limit may set the cut call's hold aside; a
  /// research synthesis after a step cap or a failure stays strict.
  final bool atTimeLimit;

  /// `none` (no bill pending), `settled`, `unpriced` (the lookup ended
  /// without a price) or `timedOut`.
  String settlement = 'none';

  /// Whether the closing admission set aside the cut call's unknown price.
  bool exemptHold = false;
}

typedef _RecordOrchestratorStep =
    Future<AgentRunStep> Function({
      required int runId,
      required String action,
      required AgentRunStepStatus status,
      Map<String, dynamic>? input,
      Map<String, dynamic>? output,
      String? capability,
      String? errorMessage,
      bool markCompleted,
    });

typedef _RecordRetry =
    Future<void> Function({
      required int runId,
      required String target,
      required int attempt,
      required Object error,
      String? capability,
    });
typedef _DelayBeforeRetry =
    Future<void> Function(
      AgentRunCancellationToken token,
      int attempt,
      Object error,
    );
typedef _EmitLiveTrace =
    void Function(String runSyncId, AgentRunLiveTraceEntry entry);
typedef _SetProgress = Future<void> Function(int runId, String label);
typedef _ExecuteWithPermissionWait =
    Future<AgentCapabilityResult> Function({
      required AgentRun run,
      required UnifiedModel model,
      required ToolCall toolCall,
      required AgentCapabilityDefinition definition,
      required AgentCapabilityKernel kernel,
      required AgentCapabilityExecutionScope executionScope,
      required AgentRunCancellationToken token,
      required int remainingToolIterations,
      required Set<String> trustedUrlFetchHosts,
    });
typedef _WaitForExternalActionDraft =
    Future<_ExternalActionWaitOutcome> Function({
      required AgentRun run,
      required AgentCapabilityDefinition definition,
      required String draftId,
      required AgentRunCancellationToken token,
    });
typedef _WaitForBrowserRecovery =
    Future<AgentCapabilityResult> Function({
      required AgentRun run,
      required AgentCapabilityDefinition definition,
      required AgentBrowserRecovery recovery,
      required AgentRunCancellationToken token,
    });
typedef _RecordConnectorAuthRecovery =
    Future<void> Function({
      required int runId,
      required AgentConnectorAuthRecovery recovery,
    });
typedef _UpdateLiveTraceEntry =
    void Function({
      required String runSyncId,
      required String entryId,
      required AgentLiveTraceStatus status,
      Map<String, dynamic>? result,
    });

/// Executes an orchestrated run's model turns and tool calls, keeping retries,
/// permission waits, live progress, usage, and cost on one persisted lifecycle.
class AgentTurnLoop {
  AgentTurnLoop._({
    required bool Function() canWrite,
    required AgentRunRepository runRepository,
    required AgentRunCostRecorder? costRecorder,
    required AgentRunCostReservationWriter? costReservationWriter,
    required AgentRunCostReconciler? costReconciler,
    required AgentRunUnpricedCostReader? unpricedCostReader,
    required Duration costSettlementWaitTimeout,
    required void Function(int runId)? onCostSettlementWait,
    required AgentRunBudgetAdmissionReader? budgetAdmissionReader,
    required AgentRunClosingAdmissionReader? closingAdmissionReader,
    required _BudgetWarningMessageReader budgetWarningMessageReader,
    required _RecordOrchestratorStep recordOrchestratorStep,
    required _RecordRetry recordRetry,
    required _DelayBeforeRetry delayBeforeRetry,
    required _EmitLiveTrace emitLiveTrace,
    required _SetProgress setProgress,
    required _ExecuteWithPermissionWait executeWithPermissionWait,
    required _WaitForExternalActionDraft waitForExternalActionDraft,
    required _WaitForBrowserRecovery waitForBrowserRecovery,
    required _RecordConnectorAuthRecovery recordConnectorAuthRecovery,
    required _UpdateLiveTraceEntry updateLiveTraceEntry,
  }) : _canWrite = canWrite,
       _runRepository = runRepository,
       _costRecorder = costRecorder,
       _costReservationWriter = costReservationWriter,
       _costReconciler = costReconciler,
       _unpricedCostReader = unpricedCostReader,
       _costSettlementWaitTimeout = costSettlementWaitTimeout,
       _onCostSettlementWait = onCostSettlementWait,
       _budgetAdmissionReader = budgetAdmissionReader,
       _closingAdmissionReader = closingAdmissionReader,
       _budgetWarningMessageReader = budgetWarningMessageReader,
       _recordOrchestratorStep = recordOrchestratorStep,
       _recordRetry = recordRetry,
       _delayBeforeRetry = delayBeforeRetry,
       _emitLiveTrace = emitLiveTrace,
       _setProgress = setProgress,
       _executeWithPermissionWait = executeWithPermissionWait,
       _waitForExternalActionDraft = waitForExternalActionDraft,
       _waitForBrowserRecovery = waitForBrowserRecovery,
       _recordConnectorAuthRecovery = recordConnectorAuthRecovery,
       _updateLiveTraceEntry = updateLiveTraceEntry;

  final bool Function() _canWrite;
  void _requireAccountWrite() => _requireAgentAccountWrite(_canWrite);
  final AgentRunRepository _runRepository;
  final AgentRunCostRecorder? _costRecorder;
  final AgentRunCostReservationWriter? _costReservationWriter;
  final AgentRunCostReconciler? _costReconciler;
  final AgentRunUnpricedCostReader? _unpricedCostReader;
  final Duration _costSettlementWaitTimeout;
  final void Function(int runId)? _onCostSettlementWait;
  final _ownUnpricedSettlements = <int, Future<bool>>{};
  final _activeCostSettlements = <(int, String), Future<bool>>{};
  final AgentRunBudgetAdmissionReader? _budgetAdmissionReader;
  final AgentRunClosingAdmissionReader? _closingAdmissionReader;

  /// Each run's last non-closing dispatched hold: when the time limit cuts a
  /// call, the hold its closing call may set aside. Process-local only.
  final _lastDispatchedOperation = <int, String>{};
  final _BudgetWarningMessageReader _budgetWarningMessageReader;
  final _RecordOrchestratorStep _recordOrchestratorStep;
  final _RecordRetry _recordRetry;
  final _DelayBeforeRetry _delayBeforeRetry;
  final _EmitLiveTrace _emitLiveTrace;
  final _SetProgress _setProgress;
  final _ExecuteWithPermissionWait _executeWithPermissionWait;
  final _WaitForExternalActionDraft _waitForExternalActionDraft;
  final _WaitForBrowserRecovery _waitForBrowserRecovery;
  final _RecordConnectorAuthRecovery _recordConnectorAuthRecovery;
  final _UpdateLiveTraceEntry _updateLiveTraceEntry;

  /// Reserves one provider attempt and durably marks it dispatched.
  ///
  /// Every paid agent request calls this immediately before its payload is
  /// handed to the provider, so a crash after handoff leaves a saved hold
  /// that restart restores. A hold whose request already left is never
  /// reused; the next attempt reserves its own. Returns null only for
  /// compositions without budget admission.
  ///
  /// A [closing] call waits at most its own bound for the run's unpriced
  /// bill and never throws on that wait; a budget refusal still throws.
  Future<GenerationAdmissionReservation?> dispatchPaidAttempt({
    required UnifiedModel model,
    required AgentRunCancellationToken? token,
    ClosingAdmission? closing,
  }) async {
    token?.throwIfCancelled();
    if (!_isBilledProvider(model.provider)) return null;
    if (token != null) {
      if (closing == null) {
        await _awaitOwnUnpricedSettlement(token.runId);
      } else {
        closing.settlement = await _awaitClosingSettlement(
          token.runId,
          closing.settlementWait,
        );
      }
    }
    token?.throwIfCancelled();
    var admission = token?.budgetAdmissionReservation;
    if (admission != null && admission.isDispatched) {
      // That request's bill is still unknown; keep its hold and retire it.
      admission.transfer();
      admission = null;
    }
    if (admission == null) {
      final reader = _budgetAdmissionReader;
      if (reader == null) return null;
      final identity = token?.localDataIdentity;
      if (token == null || identity == null) {
        throw StateError('Agent budget admission requires an identity');
      }
      final exempt = closing != null && closing.atTimeLimit
          ? _lastDispatchedOperation[token.runId]
          : null;
      final closingReader = _closingAdmissionReader;
      final GenerationAdmissionReservation? next;
      if (exempt != null && closingReader != null) {
        final grant = await closingReader(
          model: model,
          identity: identity,
          exemptOperation: exempt,
        );
        next = grant?.reservation;
        closing?.exemptHold = grant?.exemptHold ?? false;
      } else {
        next = await reader(model: model, identity: identity);
      }
      if (next == null) {
        throw BudgetExceededException(_budgetWarningMessageReader());
      }
      token.replaceBudgetAdmissionReservation(next);
      admission = next;
    }
    if (token != null && (token.isCancelled || !token.accountWritesAllowed)) {
      // Nothing was sent. A switched account's ledger stays fenced.
      if (token.accountWritesAllowed) admission.release();
      throw const AgentRunCancelledException();
    }
    await admission.dispatch();
    if (token != null && (token.isCancelled || !token.accountWritesAllowed)) {
      // The hold was saved but no request was handed off: provably unbilled.
      if (token.accountWritesAllowed) {
        admission.releaseRefusedDispatch();
        await admission.persist();
      }
      throw const AgentRunCancelledException();
    }
    // Only a normal call is recorded, so the id stays the cut call's own:
    // a closing attempt never makes itself or a later attempt exempt.
    if (token != null && closing == null) {
      _lastDispatchedOperation[token.runId] = admission.reservationId;
    }
    return admission;
  }

  /// Settles the hold of an attempt that yielded no provider generation ID.
  Future<void> _settleUnidentifiedAttempt({
    required int runId,
    required GenerationAdmissionReservation admission,
    required Object? failure,
  }) async {
    if (!admission.isActive) return;
    if (!admission.isDispatched) {
      admission.release();
      return;
    }
    if (failure is AiTransferAdmissionException) {
      // The consent fence refuses before any byte leaves the device.
      admission.releaseRefusedDispatch();
      await admission.persist();
      return;
    }
    // The provider may have billed this request; its cost stays unknown.
    admission.transfer();
    await updateRunUsage(
      runId: runId,
      update: (usage) => usage.markCostUnavailable(),
    );
  }

  /// Whether [provider] bills API credit that the budget must hold and settle.
  ///
  /// A ChatGPT subscription consumes account quota and a self-hosted endpoint
  /// runs on the user's own hardware; the chat path records no cost for
  /// either, and neither does the agent.
  static bool _isBilledProvider(ApiProviderType provider) =>
      provider != ApiProviderType.chatGpt &&
      provider != ApiProviderType.selfHosted;

  static int _directGenerationSequence = 0;

  /// The settlement key of a direct-provider attempt the provider reported
  /// usage for but no response ID (Gemini sends none).
  ///
  /// OpenRouter generations always carry their own ID, so they never get one.
  /// The key only has to be unique: a direct generation is settled from its
  /// own usage, never looked up.
  static String? _directGenerationKey(
    int runId,
    UnifiedModel model,
    TokenUsage? usage,
    GenerationAdmissionReservation? admission,
  ) {
    if (model.provider == ApiProviderType.openRouter || usage == null) {
      return null;
    }
    final attempt =
        admission?.reservationId ??
        '${DateTime.now().toUtc().microsecondsSinceEpoch}:'
            '${_directGenerationSequence++}';
    return 'agent-direct:${model.provider.name}:$runId:$attempt';
  }

  /// The provider a saved settlement bills through; rows saved before the
  /// provider was recorded are OpenRouter generations.
  static ApiProviderType _pendingProvider(
    AgentPendingCostSettlement settlement,
  ) {
    for (final provider in ApiProviderType.values) {
      if (provider.name == settlement.provider) return provider;
    }
    return ApiProviderType.openRouter;
  }

  Future<void> recordTurnUsage({
    required int runId,
    required UnifiedModel model,
    // ignore: library_private_types_in_public_api
    required _ModelTurn turn,
    int? toolIterationsUsed,
    GenerationAdmissionReservation? admission,
    AgentRunCancellationToken? token,
  }) async {
    if (!_canWrite() || token?.accountWritesAllowed == false) return;
    admission ??= turn.admission;
    final billed = _isBilledProvider(model.provider);
    if (!billed) {
      // Subscription and self-hosted turns carry no API charge: nothing is
      // held, nothing is looked up and no zero-dollar row is invented.
      admission?.release();
      admission = null;
    }
    final generationId = !billed
        ? null
        : turn.generationId ??
              _directGenerationKey(runId, model, turn.usage, admission);
    if (admission != null && generationId == null) {
      await _settleUnidentifiedAttempt(
        runId: runId,
        admission: admission,
        failure: turn.failure,
      );
    }
    if (turn.usage == null && generationId == null) return;

    _requireAccountWrite();
    LocalDataIdentity? reservationIdentity;
    if (generationId != null) {
      // Map the saved hold to its provider generation before anything else,
      // so a restart can settle it by lookup rather than keep it unknown.
      reservationIdentity = _costReservationWriter?.call(
        model: model,
        generationId: generationId,
        usage: turn.usage,
        admission: admission,
      );
      if (admission != null) {
        try {
          await admission.persist();
        } catch (error, stackTrace) {
          // The failed write blocks further admission; still record the
          // generation below so this run can settle it by lookup.
          AppLogger.instance.event(
            LogEvents.analyticsCostSettlementDegraded,
            error: error,
            stackTrace: stackTrace,
          );
        }
      }
    }
    if (!_canWrite() || token?.accountWritesAllowed == false) return;

    await _runRepository.updateMetadata(
      id: runId,
      update: (metadata) {
        final usage = AgentRunUsage.fromMetadata(
          metadata,
        ).addTurn(usage: turn.usage, generationId: generationId);
        metadata[agentRunUsageMetadataKey] = usage.toJson();
        final turnUsage = turn.usage;
        if (turnUsage != null) {
          final cached = (turnUsage.cachedTokens ?? 0).clamp(
            0,
            turnUsage.promptTokens,
          );
          final effective =
              turnUsage.promptTokens -
              cached +
              (cached / 10).ceil() +
              turnUsage.completionTokens;
          metadata['agentEffectiveTokens'] =
              (metadata['agentEffectiveTokens'] as num? ?? 0).toInt() +
              effective;
        }
        if (toolIterationsUsed != null) {
          metadata['toolIterationsUsed'] = toolIterationsUsed;
        }
        if (generationId != null) {
          final pending = AgentPendingCostSettlement.fromMetadata(metadata);
          if (!pending.any((item) => item.generationId == generationId)) {
            metadata[agentPendingCostSettlementsMetadataKey] = [
              ...pending.map((item) => item.toJson()),
              AgentPendingCostSettlement(
                generationId: generationId,
                modelId: model.id,
                createdAt: DateTime.now().toUtc(),
                usage: turn.usage,
                provider: model.provider.name,
              ).toJson(),
            ];
          }
        }
        return metadata;
      },
    );

    final recorder = _costRecorder;
    if (generationId == null) return;
    if (!_canWrite() || token?.accountWritesAllowed == false) return;
    if (recorder == null) {
      await updateRunUsage(
        runId: runId,
        update: (usage) => usage.markCostUnavailable(),
      );
      return;
    }

    final settlement = settleTurnCost(
      runId: runId,
      model: model,
      generationId: generationId,
      recorder: recorder,
      usage: turn.usage,
      reservationIdentity: reservationIdentity,
      token: token,
    );
    final settlementKey = (runId, generationId);
    _activeCostSettlements[settlementKey] = settlement;
    // Only an OpenRouter lookup can still price an unpriced turn, so only it
    // is worth waiting for before the next paid call. An unpriced direct
    // generation keeps its unknown hold, which admission already counts.
    if (model.provider == ApiProviderType.openRouter &&
        (_unpricedCostReader?.call(model, turn.usage) ?? false)) {
      _ownUnpricedSettlements[runId] = settlement;
    }
    runDetachedAction(
      event: LogEvents.agentCostAttributionDegraded,
      within: InteractionBudgets.longOperation,
      action: () async {
        try {
          final settled = await settlement;
          if (settled &&
              identical(_ownUnpricedSettlements[runId], settlement)) {
            await _ownUnpricedSettlements.remove(runId);
          }
        } finally {
          if (identical(_activeCostSettlements[settlementKey], settlement)) {
            await _activeCostSettlements.remove(settlementKey);
          }
        }
      },
    );
  }

  Future<void> _awaitOwnUnpricedSettlement(int runId) async {
    final settlement = _ownUnpricedSettlements[runId];
    if (settlement == null) return;
    _onCostSettlementWait?.call(runId);
    final settled = await boundedOr<bool>(
      settlement,
      fallback: false,
      within: _costSettlementWaitTimeout,
      onFailure: LogEvents.agentTurnCostSettlementTimedOut,
      fields: {'runId': LogValue.ref(LogRef.rowId(runId))},
    );
    if (!settled) throw const _AgentCostPendingException();
    if (identical(_ownUnpricedSettlements[runId], settlement)) {
      await _ownUnpricedSettlements.remove(runId);
    }
  }

  /// The closing call's bill wait: bounded, logged on timeout, never thrown.
  Future<String> _awaitClosingSettlement(int runId, Duration wait) async {
    final settlement = _ownUnpricedSettlements[runId];
    if (settlement == null) return 'none';
    _onCostSettlementWait?.call(runId);
    var finished = false;
    final settled = await boundedOr<bool>(
      settlement.whenComplete(() => finished = true),
      fallback: false,
      within: wait < _costSettlementWaitTimeout
          ? wait
          : _costSettlementWaitTimeout,
      onFailure: LogEvents.agentTurnCostSettlementTimedOut,
      fields: {
        'runId': LogValue.ref(LogRef.rowId(runId)),
        'phase': LogValue.token('closing'),
      },
    );
    // A lookup that ended without a price leaves the hold unknown; the
    // admission below still counts it like any other hold.
    if (!settled) return finished ? 'unpriced' : 'timedOut';
    if (identical(_ownUnpricedSettlements[runId], settlement)) {
      await _ownUnpricedSettlements.remove(runId);
    }
    return 'settled';
  }

  /// Drops a run's process-local wait after its terminal state is saved.
  void clearRunCostWait(int runId) {
    _ownUnpricedSettlements.removeWhere((id, _) => id == runId);
  }

  /// Forgets the run's exemptable hold once its turn has ended.
  void forgetClosingExemption(int runId) =>
      _lastDispatchedOperation.remove(runId);

  Future<bool> settleTurnCost({
    required int runId,
    required UnifiedModel model,
    required String generationId,
    required AgentRunCostRecorder recorder,
    TokenUsage? usage,
    LocalDataIdentity? reservationIdentity,
    AgentRunCancellationToken? token,
  }) async {
    if (!_canWrite() || token?.accountWritesAllowed == false) return false;
    try {
      final result = await recorder(
        runId: runId,
        model: model,
        generationId: generationId,
        usage: usage,
      );
      if (!_canWrite() || token?.accountWritesAllowed == false) return false;
      if (result != null && reservationIdentity != null) {
        _costReconciler?.call(
          identity: reservationIdentity,
          generationId: generationId,
          exactCost: result.cost,
          isNewCostEvent: result.isNewCostEvent,
          provider: model.provider,
        );
      }
      if (result == null) {
        await _updatePendingSettlement(
          runId: runId,
          generationId: generationId,
          settled: false,
        );
      } else {
        _requireAccountWrite();
        await _runRepository.updateMetadata(
          id: runId,
          update: (metadata) {
            if (!_canWrite()) return metadata;
            final pending = AgentPendingCostSettlement.fromMetadata(metadata);
            if (!pending.any((item) => item.generationId == generationId)) {
              return metadata;
            }
            metadata[agentRunUsageMetadataKey] =
                AgentRunUsage.fromMetadata(metadata)
                    .addCost(cost: result.cost, searchCost: result.searchCost)
                    .toJson();
            final checkpoints = metadata[_agentCostMessageUpdatesKey];
            if (checkpoints is Map) {
              final remaining = Map<String, dynamic>.from(checkpoints)
                ..remove(generationId);
              if (remaining.isEmpty) {
                metadata.remove(_agentCostMessageUpdatesKey);
              } else {
                metadata[_agentCostMessageUpdatesKey] = remaining;
              }
            }
            metadata[agentPendingCostSettlementsMetadataKey] = pending
                .where((item) => item.generationId != generationId)
                .map((item) => item.toJson())
                .toList(growable: false);
            return metadata;
          },
        );
      }
      return result != null;
    } catch (e) {
      if (!_canWrite() || token?.accountWritesAllowed == false) return false;
      final errorType = AgentCapabilityAudit.sanitizeErrorType(
        e.runtimeType.toString(),
      );
      AppLogger.instance.event(
        LogEvents.agentRuntimeCostRecordDegraded,
        fields: {
          'runId': LogValue.ref(LogRef.rowId(runId)),
          'errorType': LogValue.errorType(errorType),
        },
      );
      await _updatePendingSettlement(
        runId: runId,
        generationId: generationId,
        settled: false,
      );
      return false;
    }
  }

  Future<void> _updatePendingSettlement({
    required int runId,
    required String generationId,
    required bool settled,
  }) async {
    _requireAccountWrite();
    await _runRepository.updateMetadata(
      id: runId,
      update: (metadata) {
        if (!_canWrite()) return metadata;
        final pending = AgentPendingCostSettlement.fromMetadata(metadata);
        final current = pending.cast<AgentPendingCostSettlement?>().firstWhere(
          (item) => item?.generationId == generationId,
          orElse: () => null,
        );
        if (current == null) return metadata;
        const maxAttempts = 8;
        const maxAge = Duration(days: 7);
        final attempted = current.withAttempt();
        final expired =
            attempted.attemptCount >= maxAttempts ||
            DateTime.now().toUtc().difference(attempted.createdAt) >= maxAge;
        final remaining = pending
            .where((item) => item.generationId != generationId)
            .toList();
        if (!settled && !expired) remaining.add(attempted);
        metadata[agentPendingCostSettlementsMetadataKey] = remaining
            .map((item) => item.toJson())
            .toList(growable: false);
        if (expired) {
          final usage = AgentRunUsage.fromMetadata(metadata);
          metadata[agentRunUsageMetadataKey] = usage
              .markCostUnavailable()
              .toJson();
        }
        return metadata;
      },
    );
  }

  Future<int> reconcilePendingCosts({
    Set<String>? committedGenerationIds,
    CostEventRepository? committedCosts,
  }) async {
    if (!_canWrite()) return 0;
    final recorder = _costRecorder;
    if (recorder == null) return 0;
    final runs = await _runRepository.listRunsWithPendingCosts();
    if (!_canWrite()) return 0;
    if (committedCosts != null) {
      final pendingIds = <String>{
        for (final run in runs)
          for (final pending in AgentPendingCostSettlement.fromMetadata(
            _runRepository.decodeMetadata(run.metadata),
          ))
            pending.generationId,
      };
      if (pendingIds.isEmpty) return 0;
      final committed = await committedCosts.findGenerations(pendingIds);
      if (!_canWrite()) return 0;
      committedGenerationIds = committed
          .map((event) => event.generationId)
          .nonNulls
          .toSet();
      if (committedGenerationIds.isEmpty) return 0;
    }
    var attempted = 0;
    for (final run in runs) {
      final metadata = _runRepository.decodeMetadata(run.metadata);
      final pending = AgentPendingCostSettlement.fromMetadata(metadata);
      for (final settlement in pending) {
        if (committedGenerationIds != null &&
            !committedGenerationIds.contains(settlement.generationId)) {
          continue;
        }
        if (!_canWrite()) return attempted;
        if (committedGenerationIds != null) {
          // A live insert emits before its message and run receipts finish.
          // Let that settlement finish before recovery touches either receipt.
          await _activeCostSettlements[(run.id, settlement.generationId)];
          if (!_canWrite()) return attempted;
          final latest = await _runRepository.getRun(run.id);
          final remaining = AgentPendingCostSettlement.fromMetadata(
            _runRepository.decodeMetadata(latest.metadata),
          );
          if (!remaining.any(
            (item) => item.generationId == settlement.generationId,
          )) {
            continue;
          }
        }
        attempted++;
        final model = UnifiedModel(
          id: settlement.modelId,
          name: settlement.modelId,
          provider: _pendingProvider(settlement),
        );
        // The budget observes committed rows itself. Do not recreate a hold
        // or reconcile its spend again when merely updating the run receipt.
        final reservationIdentity = committedGenerationIds != null
            ? null
            : _costReservationWriter?.call(
                model: model,
                generationId: settlement.generationId,
                usage: settlement.usage,
                admission: null,
              );
        final settled = await settleTurnCost(
          runId: run.id,
          model: model,
          generationId: settlement.generationId,
          recorder: recorder,
          usage: settlement.usage,
          reservationIdentity: reservationIdentity,
        );
        if (settled && committedGenerationIds != null && _canWrite()) {
          final latest = await _runRepository.getRun(run.id);
          if (AgentPendingCostSettlement.fromMetadata(
            _runRepository.decodeMetadata(latest.metadata),
          ).isEmpty) {
            clearRunCostWait(run.id);
          }
        }
      }
    }
    return attempted;
  }

  Future<void> updateRunUsage({
    required int runId,
    required AgentRunUsage Function(AgentRunUsage usage) update,
    int? toolIterationsUsed,
  }) async {
    _requireAccountWrite();
    await _runRepository.updateMetadata(
      id: runId,
      update: (metadata) {
        final usage = update(AgentRunUsage.fromMetadata(metadata));
        metadata[agentRunUsageMetadataKey] = usage.toJson();
        if (toolIterationsUsed != null) {
          metadata['toolIterationsUsed'] = toolIterationsUsed;
        }
        return metadata;
      },
    );
  }

  // ignore: library_private_types_in_public_api
  Future<_ToolExecutionResult> executeToolCall({
    required AgentRun run,
    required UnifiedModel model,
    required Map<String, dynamic> rawToolCall,
    required AgentCapabilityKernel kernel,
    required AgentCapabilityExecutionScope executionScope,
    required AgentRunCancellationToken token,
    required int remainingToolIterations,
    required int maxCapabilityRetries,
    required Set<String> trustedUrlFetchHosts,
  }) async {
    final runSyncId = run.syncId ?? run.id.toString();
    final rawCapabilityName = _rawToolCallCapabilityName(rawToolCall);
    final rawBoundaryRejection = kernel.executionBoundaryRejection(
      capabilityName: rawCapabilityName,
      executionScope: executionScope,
    );
    if (rawBoundaryRejection != null) {
      return _ToolExecutionResult(
        toolCallId: rawToolCall['id']?.toString() ?? '',
        result: rawBoundaryRejection,
      );
    }

    ToolCall toolCall;
    try {
      toolCall = ToolCall.fromJson(rawToolCall);
    } catch (e) {
      if (!_canWrite()) rethrow;
      final errorType = AgentCapabilityAudit.sanitizeErrorType(
        e.runtimeType.toString(),
      );
      await _recordOrchestratorStep(
        runId: run.id,
        action: AgentOrchestratorProgress.failed,
        status: AgentRunStepStatus.failed,
        capability: 'agent_tool_parse',
        output: {'errorType': errorType},
        errorMessage: 'Tool call parse failed: $errorType',
        markCompleted: true,
      );
      _emitLiveTrace(
        runSyncId,
        AgentRunLiveTraceEntry(
          id: 'tool-parse:${rawToolCall['id'] ?? DateTime.now().microsecondsSinceEpoch}',
          action: AgentOrchestratorProgress.failed,
          capability: 'agent_tool_parse',
          status: AgentLiveTraceStatus.failed,
          startedAt: DateTime.now(),
          result: _safeLiveTraceFields({'errorType': errorType}),
          completedAt: DateTime.now(),
        ),
      );
      return _ToolExecutionResult(
        toolCallId: rawToolCall['id']?.toString() ?? '',
        result: AgentCapabilityResult(
          data: {
            'error_code': 'invalid_tool_call',
            'hint': 'Check the tool arguments JSON and retry.',
          },
          error: _boundedModelToolError(
            e is FormatException
                ? e.message
                : 'Tool call could not be parsed: $errorType',
          ),
        ),
      );
    }

    final boundaryRejection = kernel.executionBoundaryRejection(
      capabilityName: toolCall.name,
      executionScope: executionScope,
    );
    if (boundaryRejection != null) {
      return _ToolExecutionResult(
        toolCallId: toolCall.id,
        result: boundaryRejection,
      );
    }

    final definition = _definitionFor(kernel, toolCall.name);
    if (definition == null) {
      final traceId = 'tool:${toolCall.id}';
      _emitLiveTrace(
        runSyncId,
        AgentRunLiveTraceEntry(
          id: traceId,
          action: AgentOrchestratorProgress.failed,
          capability: toolCall.name,
          status: AgentLiveTraceStatus.failed,
          parameters: _safeLiveTraceFields(toolCall.arguments),
          result: _safeLiveTraceFields({
            'errorType': 'unknown_agent_capability',
          }),
          startedAt: DateTime.now(),
          completedAt: DateTime.now(),
        ),
      );
      await _recordOrchestratorStep(
        runId: run.id,
        action: AgentOrchestratorProgress.failed,
        status: AgentRunStepStatus.failed,
        capability: toolCall.name,
        input: {
          'toolName': toolCall.name,
          'argumentKeys': AgentCapabilityAudit.sortedKeys(toolCall.arguments),
          'argumentCount': toolCall.arguments.length,
        },
        output: {'errorType': 'unknown_agent_capability'},
        errorMessage: 'Unknown agent capability.',
        markCompleted: true,
      );
      return _ToolExecutionResult(
        toolCallId: toolCall.id,
        result: const AgentCapabilityResult(
          data: {
            'error_code': 'unknown_agent_capability',
            'hint': 'Use a listed tool name or request_tools first.',
          },
          error: 'Unknown agent capability.',
        ),
      );
    }

    final progress = _progressFor(definition);
    await _setProgress(run.id, progress);
    final traceId = 'tool:${toolCall.id}';
    _emitLiveTrace(
      runSyncId,
      AgentRunLiveTraceEntry(
        id: traceId,
        action: progress,
        capability: toolCall.name,
        status: AgentLiveTraceStatus.running,
        parameters: _safeLiveTraceFields(toolCall.arguments),
        startedAt: DateTime.now(),
      ),
    );

    var attempt = 0;
    while (true) {
      try {
        var result = await _executeWithPermissionWait(
          run: run,
          model: model,
          toolCall: toolCall,
          definition: definition,
          kernel: kernel,
          executionScope: executionScope,
          token: token,
          remainingToolIterations: remainingToolIterations,
          trustedUrlFetchHosts: trustedUrlFetchHosts,
        );
        final pendingDraftId = _pendingExternalActionDraftId(result);
        if (pendingDraftId != null) {
          final outcome = await _waitForExternalActionDraft(
            run: await _runRepository.getRun(run.id),
            definition: definition,
            draftId: pendingDraftId,
            token: token,
          );
          token.throwIfCancelled();
          if (outcome != _ExternalActionWaitOutcome.confirmed) {
            result = _externalActionWaitFailure(outcome);
          } else {
            result = AgentCapabilityResult.ok({
              ...result.data,
              'status': 'confirmed',
              'draft_status': AgentExternalActionDraftStatus.confirmed.jsonName,
              'can_execute': true,
            });
          }
          await _setProgress(run.id, _progressFor(definition));
        }
        final browserRecovery = AgentBrowserRecovery.fromCapabilityResult(
          capabilityName: definition.name,
          data: result.data,
        );
        if (browserRecovery != null && browserRecovery.isPending) {
          AppLogger.instance.event(
            LogEvents.agentRuntimeBrowserRecoveryObserved,
            fields: {
              'runId': LogValue.ref(LogRef.rowId(run.id)),
              'capability': LogValue.token(definition.name),
              'reason': LogValue.token(browserRecovery.reason.jsonName),
              'action': LogValue.token(browserRecovery.action.jsonName),
            },
          );
          if (browserRecovery.reason ==
                  AgentBrowserBlockedReason.navigationTimeout ||
              browserRecovery.action ==
                  AgentBrowserRecoveryAction.tryHttpFetchFallback) {
            // Fetching still passes through the ordinary URL permission gate.
            // A network/engine failure needs a model retry, not unspecified
            // information or credentials from the user.
            result = AgentCapabilityResult(
              data: {
                ...result.data,
                if (browserRecovery.fallbackUrl case final url?)
                  'fallback_url': url.toString(),
                'recovery_hint':
                    'Use web_extract for the public fallback_url when present, '
                    'or reopen the page with browser_navigate. The previous '
                    'browser session may have been closed. Do not ask the user '
                    'for credentials or missing information for this failure.',
              },
              error: result.error,
              imageAttachments: result.imageAttachments,
            );
          } else {
            result = await _waitForBrowserRecovery(
              run: await _runRepository.getRun(run.id),
              definition: definition,
              recovery: browserRecovery,
              token: token,
            );
            await _setProgress(run.id, AgentOrchestratorProgress.planning);
          }
        }
        if (result.hasError) {
          final connectorAuthRecovery =
              AgentConnectorAuthRecovery.fromCapabilityResult(
                capabilityName: definition.name,
                data: result.data,
              );
          if (connectorAuthRecovery != null) {
            // Unlike browser recovery this never pauses the run: the failure
            // flows back to the model unchanged and the recorded metadata only
            // drives the Connect Google card in the run UI.
            await _recordConnectorAuthRecovery(
              runId: run.id,
              recovery: connectorAuthRecovery,
            );
          }
        }
        _updateLiveTraceEntry(
          runSyncId: runSyncId,
          entryId: traceId,
          status: result.hasError
              ? AgentLiveTraceStatus.failed
              : AgentLiveTraceStatus.completed,
          result: {
            'ok': !result.hasError,
            if (result.error != null) 'error': result.error,
            'result_keys': AgentCapabilityAudit.sortedKeys(result.data),
            ...AgentCapabilityAudit.safeScalarFields(result.data),
          },
        );
        return _ToolExecutionResult(toolCallId: toolCall.id, result: result);
      } catch (e) {
        if (e is AgentRunCancelledException ||
            e is AgentCapabilityCancelledException) {
          if (token.isFeedbackPauseRequested) {
            throw const AgentRunFeedbackPauseException();
          }
          throw const AgentRunCancelledException();
        }
        final canRetry = attempt < maxCapabilityRetries && _isRetryable(e);
        if (!canRetry) rethrow;
        attempt += 1;
        _updateLiveTraceEntry(
          runSyncId: runSyncId,
          entryId: traceId,
          status: AgentLiveTraceStatus.running,
          result: {'retry': attempt},
        );
        await _recordRetry(
          runId: run.id,
          target: 'capability',
          capability: toolCall.name,
          attempt: attempt,
          error: e,
        );
        await _delayBeforeRetry(token, attempt, e);
      }
    }
  }
}

/// Reports authoritative generation cost plus a web-search breakdown.
class AgentRunCostRecordResult {
  const AgentRunCostRecordResult({
    required this.cost,
    this.searchCost = 0,
    this.isNewCostEvent = true,
  });

  final double cost;
  final double searchCost;
  final bool isNewCostEvent;
}

/// Polls OpenRouter until asynchronous generation billing is finalized.
/// A streamed bill settles at once. Free-tier replies have no lookup. A paid
/// zero settles only for a model known to be free. Missing bills stay unknown.
///
/// Exposed so tests can cover the bounded retries without the provider graph.
class AgentGenerationInfoPoller {
  AgentGenerationInfoPoller({Future<void> Function(Duration)? delay})
    : _delay = delay ?? _defaultDelay;

  /// Waits before each lookup; see [GenerationCostLookup.retryDelays].
  static const retryDelays = GenerationCostLookup.retryDelays;

  final Future<void> Function(Duration) _delay;

  static Future<void> _defaultDelay(Duration duration) =>
      Future<void>.delayed(duration);

  /// [modelId] attributes a settlement taken from [streamedUsage];
  /// [modelIsFree] says whether a steady zero is the bill.
  Future<GenerationInfo?> poll(
    OpenRouterService service,
    String generationId, {
    TokenUsage? streamedUsage,
    String modelId = 'unknown',
    bool modelIsFree = false,
  }) async {
    var attempts = 0;
    final result = await GenerationCostLookup.poll(
      lookupAvailable: !service.isFreeTier,
      generationId: generationId,
      lookup: (attempt) async {
        attempts = attempt;
        try {
          return await service.getGenerationInfo(generationId);
        } catch (error) {
          AppLogger.instance.event(
            LogEvents.agentGenerationCostPollDegraded,
            fields: {'attempt': LogValue.count(attempt)},
            error: error,
          );
          return null;
        }
      },
      delay: _delay,
      modelId: modelId,
      modelIsFree: modelIsFree,
      streamedUsage: streamedUsage,
    );
    final unavailable =
        result.outcome == GenerationCostLookupOutcome.unavailable;
    if (unavailable ||
        result.outcome == GenerationCostLookupOutcome.unresolved) {
      // Report a missing bill once: no lookup here, or retries exhausted.
      AppLogger.instance.event(
        LogEvents.agentGenerationCostPollDegraded,
        fields: {
          'phase': LogValue.token(result.outcome.phase),
          'attempt': LogValue.count(attempts),
          if (unavailable) 'reason': LogValue.token('streamed_cost_missing'),
          if (unavailable)
            'generationId': LogValue.ref(LogRef.opaque(generationId)),
        },
      );
    }
    return result.info;
  }
}

Future<GenerationInfo?> _fetchAgentGenerationInfo(
  OpenRouterService? service,
  String generationId, {
  required String modelId,
  required bool modelIsFree,
  TokenUsage? streamedUsage,
  Future<void> Function(Duration)? delay,
}) async {
  if (service == null) return null;
  return AgentGenerationInfoPoller(delay: delay).poll(
    service,
    generationId,
    streamedUsage: streamedUsage,
    modelId: modelId,
    modelIsFree: modelIsFree,
  );
}

AgentCapabilityDefinition? _definitionFor(
  AgentCapabilityKernel kernel,
  String name,
) {
  for (final definition in kernel.definitions) {
    if (definition.name == name) return definition;
  }
  return null;
}

String _progressFor(AgentCapabilityDefinition definition) {
  if (definition.requiredPermissionCategories.any(
    (category) =>
        category == AgentPermissionCategory.workspaceArtifactWrite ||
        category == AgentPermissionCategory.projectVaultWrite ||
        category == AgentPermissionCategory.connectorExternalWrite ||
        category == AgentPermissionCategory.browserInteract ||
        category == AgentPermissionCategory.browserSubmit ||
        category == AgentPermissionCategory.memoryWrite,
  )) {
    return AgentOrchestratorProgress.writingArtifact;
  }
  return switch (definition.requiredPermissionCategory) {
    AgentPermissionCategory.workspaceMetadataList ||
    AgentPermissionCategory.workspaceContentRead ||
    AgentPermissionCategory.projectVaultRead ||
    AgentPermissionCategory.connectorMetadataRead ||
    AgentPermissionCategory.connectorContentRead ||
    AgentPermissionCategory.browserInspect ||
    AgentPermissionCategory.ocrImageExtraction ||
    AgentPermissionCategory.memoryRead ||
    AgentPermissionCategory.historyRead =>
      AgentOrchestratorProgress.readingFile,
    AgentPermissionCategory.workspaceArtifactWrite ||
    AgentPermissionCategory.projectVaultWrite ||
    AgentPermissionCategory.connectorExternalWrite ||
    AgentPermissionCategory.browserInteract ||
    AgentPermissionCategory.browserSubmit ||
    AgentPermissionCategory.memoryWrite =>
      AgentOrchestratorProgress.writingArtifact,
    AgentPermissionCategory.sshAccess ||
    AgentPermissionCategory.codeExecution ||
    AgentPermissionCategory.deviceNotification ||
    AgentPermissionCategory.mcpToolCall =>
      AgentOrchestratorProgress.writingArtifact,
    AgentPermissionCategory.webSearch => AgentOrchestratorProgress.searchingWeb,
    AgentPermissionCategory.urlFetch => AgentOrchestratorProgress.fetchingUrl,
    AgentPermissionCategory.exportShare =>
      AgentOrchestratorProgress.writingArtifact,
  };
}

Map<String, dynamic> _orchestratorSummary({
  required String action,
  AgentRunStepStatus? status,
  String? capability,
  Map<String, dynamic>? fields,
}) {
  final safeFields = _safeSummaryFields(fields);
  return {
    'version': 1,
    'source': 'agent_orchestrator',
    'action': action,
    'status': ?status?.name,
    'capability': ?capability,
    if (safeFields.isNotEmpty) 'safeFields': safeFields,
    'fields': ?(fields == null
        ? null
        : AgentCapabilityAudit.summarizeObject(fields)),
  };
}

Map<String, dynamic> _safeSummaryFields(Map<String, dynamic>? fields) {
  if (fields == null) return const <String, dynamic>{};
  const allowed = {
    'attempt',
    'apiCode',
    'apiMessage',
    'action_type',
    'browser_recovery_action',
    'browser_recovery_reason',
    'browser_recovery_status',
    'category',
    'contentCharCount',
    'errorType',
    'errorCode', // Registry literal validated by errorCodeRegistryViolations.
    'external_action_decision',
    'fallback_available',
    'feedbackByteCount',
    'feedback_byte_count',
    'finishReason',
    'field_count',
    'host',
    'httpStatus',
    'iteration',
    'link_count',
    'maxToolIterations',
    'messageCount',
    'missing_scope_class',
    'modelId',
    'modelProvider',
    'nextAttempt',
    'path',
    'provider_family',
    'permissionDecision',
    'resultCharCount',
    'statusReason',
    'status_code',
    'streamChunkCount',
    'target',
    'target_count',
    'target_id',
    'timed_out',
    'toolCallCount',
    'toolCount',
    'toolIterations',
  };
  return {
    for (final entry in fields.entries)
      if (allowed.contains(entry.key) &&
          (entry.value == null ||
              entry.value is num ||
              entry.value is bool ||
              entry.value is String))
        entry.key: entry.value,
  };
}

Map<String, Object?> _safeLiveTraceFields(Map<String, dynamic>? fields) {
  if (fields == null || fields.isEmpty) return const <String, Object?>{};
  final safe = <String, Object?>{};
  for (final entry in fields.entries.take(24)) {
    final key = entry.key;
    safe[_safeLiveTraceKey(key)] = SensitiveDataRedactor.isSensitiveKey(key)
        ? '[REDACTED]'
        : _safeLiveTraceValue(entry.value);
  }
  return safe;
}

Object? _safeLiveTraceValue(Object? value, {int depth = 0}) {
  if (value == null || value is num || value is bool) return value;
  if (value is String) return _safeLiveTraceString(value);
  if (depth >= 3) return _safeLiveTraceString(value.toString());
  if (value is List) {
    final items = value
        .take(12)
        .map((item) => _safeLiveTraceValue(item, depth: depth + 1))
        .toList(growable: false);
    return value.length > 12 ? [...items, '...'] : items;
  }
  if (value is Map) {
    return {
      for (final entry in value.entries.take(12)) ...{
        _safeLiveTraceKey(
          entry.key.toString(),
        ): SensitiveDataRedactor.isSensitiveKey(entry.key.toString())
            ? '[REDACTED]'
            : _safeLiveTraceValue(entry.value, depth: depth + 1),
      },
      if (value.length > 12) 'truncated': true,
    };
  }
  return _safeLiveTraceString(value.toString());
}

String _safeLiveTraceString(String value) {
  const maxChars = 500;
  final redacted = SensitiveDataRedactor.redactBounded(
    value,
    maxChars: maxChars + SensitiveDataRedactor.boundedRedactionSafetyMargin,
  ).replaceAll(RegExp(r'[\x00-\x1F\x7F]+'), ' ').trim();
  if (redacted.length <= maxChars) return redacted;
  return '${redacted.substring(0, maxChars)}...';
}

@visibleForTesting
String safeAgentLiveTraceStringForTesting(String value) =>
    _safeLiveTraceString(value);

String _safeLiveTraceKey(String value) {
  final key = value.replaceAll(RegExp(r'[^A-Za-z0-9_.-]'), '_');
  if (key.isEmpty) return 'value';
  const maxChars = 64;
  return key.length <= maxChars ? key : key.substring(0, maxChars);
}

Map<String, dynamic> _safeErrorSummary(Object error) {
  final source = error;
  final errorType = AgentCapabilityAudit.sanitizeErrorType(
    source.runtimeType.toString(),
  );
  final summary = <String, dynamic>{
    'errorType': errorType,
    if (source is LoggableError) 'errorCode': source.errorCode,
  };
  if (source is OpenRouterException) {
    if (source.statusCode != null) {
      summary['httpStatus'] = source.statusCode;
    }
    if (source.code != null) {
      summary['apiCode'] = source.code;
    }
    final message = _safeErrorMessage(source.rawMessage ?? source.message);
    if (message != null) {
      summary['apiMessage'] = message;
    }
  }
  return summary;
}

@visibleForTesting
Map<String, dynamic> safeAgentErrorAuditSummaryForTesting(
  Object error, {
  Map<String, dynamic> additionalFields = const {},
}) {
  return _orchestratorSummary(
    action: 'test_error_summary',
    fields: {..._safeErrorSummary(error), ...additionalFields},
  );
}

String? _safeErrorMessage(String value) {
  const maxChars = 300;
  final redacted = SensitiveDataRedactor.redactBounded(
    value,
    maxChars: maxChars + SensitiveDataRedactor.boundedRedactionSafetyMargin,
  ).replaceAll(RegExp(r'\s+'), ' ').trim();
  if (redacted.isEmpty) return null;
  if (redacted.length <= maxChars) return redacted;
  return '${redacted.substring(0, maxChars)}...[truncated]';
}

@visibleForTesting
String? safeAgentErrorMessageForTesting(String value) =>
    _safeErrorMessage(value);

bool _isRetryable(Object error) {
  if (error is HttpException ||
      error is SocketException ||
      error is TimeoutException) {
    return true;
  }
  if (error is OpenRouterException) {
    return const {408, 429, 500, 502, 503, 504}.contains(error.statusCode) ||
        error.code == ApiErrorCode.networkError ||
        error.code == ApiErrorCode.timeout ||
        error.code == ApiErrorCode.rateLimit ||
        error.code == ApiErrorCode.serviceUnavailable ||
        error.code == 'stream_error';
  }
  if (error is DioException) {
    return const {
          408,
          429,
          500,
          502,
          503,
          504,
        }.contains(error.response?.statusCode) ||
        error.type == DioExceptionType.connectionTimeout ||
        error.type == DioExceptionType.receiveTimeout ||
        error.type == DioExceptionType.connectionError;
  }
  return false;
}

String _boundedModelToolError(String value) {
  final redacted = SensitiveDataRedactor.redactBounded(
    value,
    maxChars: 700,
  ).replaceAll(RegExp(r'\s+'), ' ').trim();
  return redacted.length <= 600 ? redacted : '${redacted.substring(0, 597)}...';
}

class _ModelTurn {
  const _ModelTurn({
    required this.content,
    required this.toolCalls,
    required this.finishReason,
    this.usage,
    this.generationId,
    this.admission,
    this.failure,
  });

  final String content;
  final List<Map<String, dynamic>> toolCalls;
  final String? finishReason;
  final TokenUsage? usage;
  final String? generationId;

  /// The hold this provider attempt was dispatched under, when admitted.
  final GenerationAdmissionReservation? admission;

  /// Why the attempt ended without a result; decides whether its hold is
  /// provably unbilled.
  final Object? failure;
}

class _ToolExecutionResult {
  const _ToolExecutionResult({required this.toolCallId, required this.result});

  final String toolCallId;

  final AgentCapabilityResult result;
}

String _rawToolCallCapabilityName(Map<String, dynamic> rawToolCall) {
  final function = rawToolCall['function'];
  if (function is! Map) return '';
  final name = function['name'];
  return name is String ? name : '';
}
