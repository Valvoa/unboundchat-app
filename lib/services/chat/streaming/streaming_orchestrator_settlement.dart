// SPDX-License-Identifier: MIT
part of 'streaming_orchestrator.dart';

extension StreamingOrchestratorSettlement on StreamingOrchestrator {
  Future<bool> _preparePaidDispatch(
    StreamingSession session, {
    bool isFreeTier = false,
  }) async {
    if (session.isCancelled) return false;
    if (isFreeTier ||
        session.model.provider == ApiProviderType.selfHosted ||
        session.model.provider == ApiProviderType.chatGpt) {
      return true;
    }
    return _writeForCurrentSessionIdentity(session, () async {
      final admission = session.admissionReservation;
      if (admission != null) {
        session.unpricedCostReservationId = admission.reservationId;
        await admission.dispatch();
      }
      return !session.isCancelled;
    });
  }

  void _rememberOpenRouterRefusal(
    StreamingSession session,
    UnifiedModel servedModel,
    Object? error,
  ) {
    final admission = session.admissionReservation;
    if (servedModel.provider == ApiProviderType.openRouter &&
        error is OpenRouterException &&
        error.rejectedBeforeOutput &&
        session.generationId == null &&
        session.tokenUsage == null &&
        admission != null &&
        admission.isDispatched &&
        admission.reservationId == session.unpricedCostReservationId) {
      session.refusedOpenRouterAdmissionId = admission.reservationId;
    }
  }

  /// Durably settle every billed generation captured by this session.
  ///
  /// This is intentionally independent of message persistence: the append-only
  /// cost ledger survives message and conversation deletion.
  Future<void> settleCapturedCosts({
    required StreamingSession session,
    required UnifiedModel model,
    required int conversationId,
    bool forContinuationAdmission = false,
    Object? terminalError,
  }) async {
    if (_costLifetime.isDisposed) return;
    // After a failover the hold and the billed generation belong to the
    // provider that actually answered, not the one the user selected.
    final servedModel = session.failoverModel ?? model;
    if (servedModel.provider == ApiProviderType.chatGpt) {
      // Subscription usage is not an API charge. Release its admission hold
      // without creating a fabricated zero-dollar cost event.
      session.takeAdmissionReservation()?.release();
      return;
    }
    // OpenRouter refused every attempt of this own-key call with its
    // documented JSON error before any output, which it does not charge.
    _rememberOpenRouterRefusal(session, servedModel, terminalError);
    final currentAdmission = session.admissionReservation;
    final beforeOutput =
        session.generationId == null && session.tokenUsage == null;
    final openRouterRefused =
        beforeOutput &&
        servedModel.provider == ApiProviderType.openRouter &&
        (session.hasSettledOpenRouterRefusal ||
            (currentAdmission != null &&
                currentAdmission.isDispatched &&
                currentAdmission.reservationId ==
                    session.refusedOpenRouterAdmissionId));
    if (openRouterRefused ||
        (beforeOutput &&
            terminalError is GeminiException &&
            terminalError.rejectedBeforeOutput)) {
      // The provider answered with an error status instead of a stream: this
      // attempt produced no generation, so its dispatched hold is known to be
      // unbilled and must not linger as an unknown cost.
      session.takeAdmissionReservation()?.releaseRefusedDispatch();
      final refusedAdmissionId = openRouterRefused
          ? session.refusedOpenRouterAdmissionId
          : null;
      if (refusedAdmissionId == null ||
          session.confirmedOpenRouterRefusalAdmissionId != refusedAdmissionId) {
        await _ref
            .read(costReservationLedgerProvider)
            .flush(
              session.localDataIdentity,
              refusedOpenRouterAdmissionId: refusedAdmissionId,
            );
        session.confirmedOpenRouterRefusalAdmissionId = refusedAdmissionId;
      }
      if (session.unsettledDirectUsage == null &&
          !session.usageTracker.hasGenerationIds) {
        return;
      }
    }
    final admission = session.admissionReservation;
    if (admission != null &&
        session.generationId == null &&
        session.tokenUsage == null) {
      // The consent fence runs inside the provider client, after the hold is
      // persisted as dispatched, because only the client knows the final
      // route and payload. Its refusal is raised before any byte leaves the
      // device, so that hold is the one dispatched hold that is provably
      // non-billable and must not linger as an unknown cost.
      if (terminalError is AiTransferAdmissionException) {
        admission.releaseRefusedDispatch();
        await _ref
            .read(costReservationLedgerProvider)
            .flush(session.localDataIdentity);
        return;
      }
      if (!admission.isDispatched) {
        admission.release();
        return;
      }
    }
    session.usageTracker.settleTerminalUsage(
      generationId: session.generationId,
      usage: session.tokenUsage,
      model: servedModel,
    );
    await _reserveCapturedCosts(
      session: session,
      model: model,
      refusalReleaseConfirmed: openRouterRefused,
    );
    if (_costLifetime.isDisposed) return;
    session.currentGenerationWebSearchUsed = false;
    _logger.event(
      LogEvents.chatCostSettlementObserved,
      fields: {
        'phase': LogValue.token('captured'),
        'generationCount': LogValue.count(
          session.usageTracker.generationIds.length,
        ),
        'provider': LogValue.name(servedModel.provider),
        'messageId': LogValue.ref(LogRef.rowId(session.assistantMessageId)),
      },
    );
    if (await _settleCapturedOpenRouterCosts(
      session: session,
      model: servedModel,
      conversationId: conversationId,
      forContinuationAdmission: forContinuationAdmission,
    )) {
      return;
    }
    if (servedModel.provider == ApiProviderType.openAi ||
        servedModel.provider == ApiProviderType.google) {
      final iterations = session.usageTracker.iterations;
      while (session.settledDirectIterationCount < iterations.length) {
        final iteration = iterations[session.settledDirectIterationCount];
        await _ref
            .read(generationCostRecorderProvider)
            .recordDirect(
              provider: iteration.provider ?? servedModel.provider,
              modelId: iteration.modelId ?? servedModel.id,
              metadata: GenerationCostMetadata(
                generationId: session.directCostReservationKey,
                identity: session.localDataIdentity,
                usage: iteration.usage,
              ),
            );
        session.settledDirectPromptTokens += iteration.usage?.promptTokens ?? 0;
        session.settledDirectCompletionTokens +=
            iteration.usage?.completionTokens ?? 0;
        session.settledDirectIterationCount++;
        session.completeDirectCostReservation();
      }
    } else if (!session.usageTracker.hasGenerationIds) {
      _logger.event(
        LogEvents.chatCostSettlementBlocked,
        fields: {
          'phase': LogValue.token('generation_id_unavailable'),
          'chunkCount': LogValue.count(session.chunkCount),
          'provider': LogValue.name(servedModel.provider),
          'messageId': LogValue.ref(LogRef.rowId(session.assistantMessageId)),
        },
      );
    } else {
      _logger.event(
        LogEvents.chatCostSettlementBlocked,
        fields: {
          'phase': LogValue.token('provider_unsupported'),
          'provider': LogValue.name(servedModel.provider),
          'generationCount': LogValue.count(
            session.usageTracker.generationIds.length,
          ),
          'messageId': LogValue.ref(LogRef.rowId(session.assistantMessageId)),
        },
      );
    }
  }

  Future<void> _reserveCapturedCosts({
    required StreamingSession session,
    required UnifiedModel model,
    bool refusalReleaseConfirmed = false,
  }) async {
    final servedModel = session.failoverModel ?? model;
    if (servedModel.provider == ApiProviderType.selfHosted) return;
    if (session.generationId == null && session.admissionReservation != null) {
      session.unpricedCostReservationId =
          session.admissionReservation!.reservationId;
    }
    final fallbackId = servedModel.provider == ApiProviderType.openRouter
        ? session.usageTracker.hasGenerationIds ||
                  session.hasSettledOpenRouterRefusal
              ? null
              : session.unpricedCostReservationKey
        : session.directCostReservationKey;
    // Only this turn's ID can take ownership of this turn's admission.
    // Prior unresolved IDs remain queryable, but cannot consume its hold.
    final currentId = servedModel.provider == ApiProviderType.openRouter
        ? session.generationId ?? session.admissionReservation?.reservationId
        : fallbackId;
    final requests = planGenerationCostReservations(
      models: _ref.read(allModelsProvider),
      model: servedModel,
      generationIds: {
        ?currentId,
        ...session.usageTracker.generationIds,
      }.where((id) => !session.settledOpenRouterCosts.containsKey(id)),
      generationUsage: {
        ...session.usageTracker.generationUsage,
        if (session.generationId != null && session.tokenUsage != null)
          session.generationId!: session.tokenUsage!,
      },
      fallbackGenerationId: fallbackId,
      directUsage: session.unsettledDirectUsage,
      directReportedCost: session.tokenUsage?.cost,
      webSearchUsed: session.currentGenerationWebSearchUsed,
    );
    if (refusalReleaseConfirmed && requests.isEmpty) return;
    final budget = _ref.read(budgetProvider.notifier);
    final admission =
        requests.any((request) => request.generationId == currentId)
        ? session.takeAdmissionReservation()
        : null;
    for (var index = 0; index < requests.length; index++) {
      final request = requests[index];
      if (request.generationId == currentId && admission != null) {
        budget.promoteGenerationAdmission(
          admission: admission,
          generationId: request.generationId,
          amount: request.amount,
          provider: servedModel.provider,
          modelId: servedModel.id,
        );
      } else {
        budget.reserveGenerationCost(
          identity: session.localDataIdentity,
          generationId: request.generationId,
          amount: request.amount,
          provider: servedModel.provider,
          modelId: servedModel.id,
        );
      }
    }
    await _ref
        .read(costReservationLedgerProvider)
        .flush(
          session.localDataIdentity,
          recoverAfterRefusalRelease: refusalReleaseConfirmed,
        );
  }
}
