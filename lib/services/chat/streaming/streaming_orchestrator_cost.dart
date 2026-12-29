// SPDX-License-Identifier: MIT
part of 'streaming_orchestrator.dart';

extension _StreamingOrchestratorCost on StreamingOrchestrator {
  Future<bool> _settleCapturedOpenRouterCosts({
    required StreamingSession session,
    required UnifiedModel model,
    required int conversationId,
    required bool forContinuationAdmission,
  }) async {
    if (session.isFreeTier &&
        session.usageTracker.hasGenerationIds &&
        model.provider == ApiProviderType.openRouter) {
      for (final genId in session.usageTracker.generationIds) {
        final usage = session.usageTracker.generationUsage[genId];
        final reportedCost = usage?.cost;
        if (reportedCost == null || reportedCost <= 0) {
          _logger.event(
            LogEvents.chatCostSettlementDegraded,
            fields: {
              'phase': LogValue.token('free_tier_reported_cost_missing'),
              'generationId': LogValue.ref(LogRef.opaque(genId)),
              'usagePresent': LogValue.flag(usage != null),
            },
          );
          continue;
        }
        final generationInfo = GenerationInfo(
          id: genId,
          totalCost: reportedCost,
          model: model.id,
          promptTokens: usage?.promptTokens,
          completionTokens: usage?.completionTokens,
        );
        final recorded = await _fetchAndStoreCost(
          generationId: genId,
          messageId: session.assistantMessageId,
          conversationId: conversationId,
          apiKeyHash: session.apiKeyHash,
          originIdentity: session.localDataIdentity,
          persistMessageCost: !forContinuationAdmission,
          knownGenerationInfo: generationInfo,
        );
        if (recorded != null) {
          session.settledOpenRouterCosts[genId] = recorded;
          if (!forContinuationAdmission) {
            session.messageAggregatedOpenRouterGenerationIds.add(genId);
          }
        }
      }
      return true;
    } else if (session.usageTracker.hasGenerationIds &&
        model.provider == ApiProviderType.openRouter) {
      for (final genId in session.usageTracker.generationIds) {
        if (forContinuationAdmission) {
          if (session.settledOpenRouterCosts.containsKey(genId)) continue;
          final hold = _ref
              .read(costReservationLedgerProvider)
              .reservation(session.localDataIdentity, genId);
          // Admission already counts this priced hold. The terminal pass
          // still settles it and adds its bill to the final message.
          if (hold != null && !hold.isUnpriced) continue;
        } else if (session.messageAggregatedOpenRouterGenerationIds.contains(
          genId,
        )) {
          continue;
        }
        if (!session.openRouterCostSettlementInFlight.add(genId)) continue;
        try {
          final generationInfo = await _fetchAndStoreCost(
            generationId: genId,
            messageId: session.assistantMessageId,
            conversationId: conversationId,
            apiKeyHash: session.apiKeyHash,
            originIdentity: session.localDataIdentity,
            persistMessageCost: !forContinuationAdmission,
            knownGenerationInfo: session.settledOpenRouterCosts[genId],
            modelId: model.id,
            streamedUsage: session.usageTracker.generationUsage[genId],
          );
          if (generationInfo != null) {
            session.settledOpenRouterCosts[genId] = generationInfo;
            if (!forContinuationAdmission) {
              session.messageAggregatedOpenRouterGenerationIds.add(genId);
            }
          }
        } finally {
          session.openRouterCostSettlementInFlight.remove(genId);
        }
      }
      return true;
    }
    return false;
  }

  void _requireCurrentSessionIdentity(StreamingSession session) {
    if (_ref.read(localDataIdentityProvider) != session.localDataIdentity ||
        _ref.read(localDataPartitionAccessProvider) !=
            LocalDataPartitionAccess.ready) {
      throw const LocalDataWorkAdmissionException();
    }
  }

  Future<T> _writeForCurrentSessionIdentity<T>(
    StreamingSession session,
    Future<T> Function() write,
  ) async {
    _requireCurrentSessionIdentity(session);
    final admission = _ref
        .read(localDataWorkAdmissionBarrierProvider)
        .acquire(session.localDataIdentity);
    try {
      _requireCurrentSessionIdentity(session);
      return await write();
    } finally {
      admission.release();
    }
  }

  Future<void> _publishContinuationFailure({
    required StreamingSession session,
    required int conversationId,
  }) async {
    session.isComplete = true;
    session.updateStatus(StreamingStatus.failed);
    // Status streams are asynchronous. Give their already-registered UI
    // listeners one event turn to read the matching session before disposal.
    await Future<void>.delayed(Duration.zero);
    await _cleanupSession(session);
  }

  Future<void> _failContinuationForLocalDataChange({
    required StreamingSession session,
    required int conversationId,
  }) async {
    session.failure = const StreamingFailure.localDataChanged();
    session.error = _ref.read(appLocalizationsProvider).failedToSend;
    await _publishContinuationFailure(
      session: session,
      conversationId: conversationId,
    );
  }

  Future<void> _failContinuationForAttachment({
    required StreamingSession session,
    required MessageRepository messageRepo,
    required UnifiedModel model,
    required int conversationId,
    required ChatHistoryAttachmentException error,
  }) async {
    final failure = StreamingFailure.historyAttachment(error);
    final localizations = _ref.read(appLocalizationsProvider);
    session.failure = failure;
    session.error = error.reason == ChatHistoryAttachmentFailure.incompatible
        ? localizations.fileTypeNotSupported(
            model.name,
            error.fileNames.join(', '),
          )
        : localizations.attachmentsNoLongerAvailable(
            error.fileNames.join(', '),
          );

    try {
      final failedMessage = await _writeForCurrentSessionIdentity(
        session,
        () async {
          final created = await messageRepo.createMessage(
            conversationId: conversationId,
            content: '',
            role: tables.MessageRole.assistant,
            status: tables.MessageStatus.failed,
            modelId: model.id,
          );
          if (created != null) {
            await messageRepo.updateRequestMetadata(
              created.id,
              failure.messageMetadataJson,
            );
          }
          return created;
        },
      );
      if (failedMessage == null) {
        await _dropDeletedConversation(session);
        return;
      }
      session.assistantMessageId = failedMessage.id;
    } on LocalDataWorkAdmissionException {
      _logger.event(
        LogEvents.chatMessageHistoryRebuildDegraded,
        fields: {'phase': LogValue.token('identity_changed')},
      );
      await _failContinuationForLocalDataChange(
        session: session,
        conversationId: conversationId,
      );
      return;
    }

    await _publishContinuationFailure(
      session: session,
      conversationId: conversationId,
    );
  }

  /// Helper: rebuild the message history (with the orchestrator's trim
  /// helper), create a new empty assistant message, reset transient session
  /// state, create a re-stream via [createReStream], and call back into
  /// [attachChunkListener] to continue the agentic loop.
  Future<void> _startNextIteration({
    required StreamingSession session,
    required MessageRepository messageRepo,
    required UnifiedModel model,
    required ModelSettings modelSettings,
    required List<Map<String, dynamic>>? tools,
    required bool webSearchEnabled,
    required int conversationId,
    required bool skipEmptyAssistant,
    required String logLabel,
  }) async {
    final rebuilt = <ChatMessage>[];
    try {
      _requireCurrentSessionIdentity(session);
      final allDbMessagesRaw = await messageRepo.getMessages(conversationId);
      _requireCurrentSessionIdentity(session);
      final eligibleMessages = allDbMessagesRaw
          .where((message) {
            if (skipEmptyAssistant &&
                message.content.isEmpty &&
                message.role == tables.MessageRole.assistant &&
                message.toolCalls == null) {
              return false;
            }
            return true;
          })
          .toList(growable: false);
      final allDbMessages = trimMessagesToLimit(
        eligibleMessages,
        session.contextMessageLimit,
      );

      if (session.systemPromptMessage != null) {
        rebuilt.add(session.systemPromptMessage!);
      }

      final historyBuilder = ChatMessageHistoryBuilder(
        cache: _attachmentCache,
        loadAttachments: _ref
            .read(attachmentRepositoryProvider)
            .getAttachmentsForMessage,
        currentIdentity: () => _ref.read(localDataIdentityProvider),
        isPartitionReady: () =>
            _ref.read(localDataPartitionAccessProvider) ==
            LocalDataPartitionAccess.ready,
      );
      final requestModel = session.failoverModel ?? model;
      rebuilt.addAll(
        await historyBuilder.build(
          messages: allDbMessages,
          model: requestModel,
          expectedIdentity: session.localDataIdentity,
          systemPrompt: session.systemPromptMessage,
          tools:
              requestModel.provider == ApiProviderType.openRouter ||
                  requestModel.provider == ApiProviderType.chatGpt ||
                  requestModel.provider == ApiProviderType.selfHosted
              ? tools
              : null,
        ),
      );
    } on ChatHistoryAttachmentException catch (error) {
      _logger.event(
        LogEvents.chatMessageHistoryRebuildDegraded,
        fields: {
          'phase': LogValue.token(error.reason.name),
          'attachmentCount': LogValue.count(error.fileNames.length),
        },
        error: error,
      );
      await _failContinuationForAttachment(
        session: session,
        messageRepo: messageRepo,
        model: model,
        conversationId: conversationId,
        error: error,
      );
      return;
    } on LocalDataWorkAdmissionException {
      _logger.event(
        LogEvents.chatMessageHistoryRebuildDegraded,
        fields: {'phase': LogValue.token('identity_changed')},
      );
      await _failContinuationForLocalDataChange(
        session: session,
        conversationId: conversationId,
      );
      return;
    }

    // Rebuild before writing the placeholder so missing files or an account
    // switch cannot leave a streaming row for a request that never started.
    final int? newMessageId;
    try {
      newMessageId = await _writeForCurrentSessionIdentity(
        session,
        () async => (await messageRepo.createMessage(
          conversationId: conversationId,
          content: '',
          role: tables.MessageRole.assistant,
          status: tables.MessageStatus.streaming,
          modelId: model.id,
        ))?.id,
      );
    } on LocalDataWorkAdmissionException {
      _logger.event(
        LogEvents.chatMessageHistoryRebuildDegraded,
        fields: {'phase': LogValue.token('identity_changed')},
      );
      await _failContinuationForLocalDataChange(
        session: session,
        conversationId: conversationId,
      );
      return;
    }
    if (newMessageId == null) {
      await _dropDeletedConversation(session);
      return;
    }
    session.assistantMessageId = newMessageId;

    _logger.event(
      LogEvents.chatMessageHistoryRebuildObserved,
      fields: {
        'messageCount': LogValue.count(rebuilt.length),
        'phase': LogValue.token(logLabel),
        'iteration': LogValue.count(session.toolIterations),
        'messageId': LogValue.ref(LogRef.rowId(newMessageId)),
        'hasSystemPrompt': LogValue.flag(session.systemPromptMessage != null),
      },
    );
    if (rebuilt.length > 200) {
      _logger.event(
        LogEvents.chatMessageHistoryRebuildDegraded,
        fields: {'messageCount': LogValue.count(rebuilt.length)},
      );
    }

    // Reset transient session state for next iteration.
    session.content = '';
    session.reasoning.reset();
    session.pendingToolCalls = null;
    session.finishReason = null;
    session.usageTracker.beginIteration();
    session.tokenUsage = null;
    session.generationId = null;
    session.contentDirty = false;
    session.toolCallsFinishLogged = false;

    try {
      final newStream = await createReStream(
        transferOperation: session.transferOperation,
        requestIsCurrent: session.requestIsCurrent,
        // A turn that failed over stays on the provider that answered it.
        model: session.failoverModel ?? model,
        messages: rebuilt,
        modelSettings: modelSettings,
        tools: tools,
        webSearchEnabled: webSearchEnabled,
        zdrEnabled: session.zdrEnabled,
        // Each loop iteration is its own provider request, so it gets its own
        // token and becomes the one Stop aborts.
        cancelToken: session.beginProviderRequest(),
        beforeDispatch: () =>
            _preparePaidDispatch(session, isFreeTier: session.isFreeTier),
      );
      if (newStream == null) {
        session.error = '${model.provider.displayName} service unavailable';
        await settleCapturedCosts(
          session: session,
          model: model,
          conversationId: conversationId,
        );
        session.isComplete = true;
        session.updateStatus(StreamingStatus.failed);
        await _cleanupSession(session);
        return;
      }

      attachChunkListener(
        stream: newStream,
        session: session,
        messageRepo: messageRepo,
        model: model,
        modelSettings: modelSettings,
        tools: tools,
        webSearchEnabled: webSearchEnabled,
        conversationId: conversationId,
      );
    } catch (e) {
      _logger.event(
        e is TimeoutException
            ? LogEvents.chatApiRequestTimedOut
            : LogEvents.chatToolLoopFailed,
        fields: {
          'phase': LogValue.token(logLabel),
          'provider': LogValue.name(model.provider),
          'errorRuntimeType': LogValue.errorType(e),
        },
        error: e,
        localErrorDetail: true,
      );
      session.error = 'Tool loop error';
      if (!await _persist(
        session,
        () => messageRepo.updateStatus(
          session.assistantMessageId,
          tables.MessageStatus.failed,
        ),
      )) {
        return;
      }
      await settleCapturedCosts(
        session: session,
        model: model,
        conversationId: conversationId,
        terminalError: e,
      );
      session.isComplete = true;
      session.updateStatus(StreamingStatus.failed);
      await _cleanupSession(session);
    }
  }
}
