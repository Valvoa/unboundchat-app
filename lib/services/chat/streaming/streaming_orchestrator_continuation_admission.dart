// SPDX-License-Identifier: MIT
part of 'streaming_orchestrator.dart';

/// Owns the paid-turn continuation boundary: settle the completed generation,
/// reserve the next turn, or terminate with the localized budget warning.
extension _StreamingOrchestratorContinuationAdmission on StreamingOrchestrator {
  Future<bool> _finishIfNextPaidTurnBlocked({
    required StreamingSession session,
    required MessageRepository messageRepo,
    required UnifiedModel model,
    required int conversationId,
  }) async {
    // Settle the paid turn that just ended before admitting another one.
    // The ledger's generation-id dedup makes the normal terminal settlement
    // safe after this boundary check.
    await settleCapturedCosts(
      session: session,
      model: model,
      conversationId: conversationId,
      forContinuationAdmission: true,
    );
    final budget = _ref.read(budgetProvider.notifier);
    final servedModel = session.failoverModel ?? model;
    final admission = await budget.reserveGenerationAdmission(
      identity: session.localDataIdentity,
      provider: servedModel.provider,
      modelId: servedModel.id,
    );
    if (admission != null) {
      session.replaceAdmissionReservation(admission);
      return false;
    }

    final message = localizeBudgetWarning(
      budget.getBudgetWarning(),
      _ref.read(appLocalizationsProvider),
    );
    session.updateContent(message);
    if (!await _persist(
      session,
      () => messageRepo.updateContent(session.assistantMessageId, message),
    )) {
      return true;
    }
    _logger.event(
      LogEvents.chatToolLoopBlocked,
      fields: {'phase': LogValue.token('budget_admission')},
    );
    await _finishStream(
      session: session,
      messageRepo: messageRepo,
      model: model,
      conversationId: conversationId,
    );
    return true;
  }
}
