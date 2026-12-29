// SPDX-License-Identifier: MIT
part of 'chat_streaming_service.dart';

/// Owns failed-message retry staging, from budget admission through transfer
/// of the prepared history and replacement message into a streaming session.
extension ChatStreamingServiceRetry on ChatStreamingService {
  /// Retry a failed message.
  Future<StreamingSession?> retryMessage({
    required int conversationId,
    required int failedMessageId,
    required UnifiedModel model,
    bool webSearchEnabled = false,
    AiTransferConsentOperation? transferOperation,
  }) async {
    final capturedIdentity = _ref.read(localDataIdentityProvider);
    transferOperation ??= _ref
        .read(aiTransferConsentServiceProvider)
        ?.beginOperation(expectedIdentity: capturedIdentity);
    if (_ref.read(localDataPartitionAccessProvider) !=
        LocalDataPartitionAccess.ready) {
      throw const LocalDataWorkAdmissionException();
    }
    final kindAdmission = _ref
        .read(localDataWorkAdmissionBarrierProvider)
        .acquire(capturedIdentity);
    late final bool isActiveLocalConversation;
    try {
      isActiveLocalConversation = await _isActiveLocalConversation(
        conversationId,
      );
      if (_ref.read(localDataIdentityProvider) != capturedIdentity ||
          _ref.read(localDataPartitionAccessProvider) !=
              LocalDataPartitionAccess.ready) {
        throw const LocalDataWorkAdmissionException();
      }
    } finally {
      kindAdmission.release();
    }
    if (!isActiveLocalConversation) return null;

    final budget = _ref.read(budgetProvider.notifier);
    final budgetAdmission = await budget.reserveGenerationAdmission(
      identity: capturedIdentity,
      provider: model.provider,
      modelId: model.id,
    );
    if (budgetAdmission == null) {
      throw BudgetExceededException(
        localizeBudgetWarning(
          budget.getBudgetWarning(),
          _ref.read(appLocalizationsProvider),
        ),
      );
    }
    var admissionTransferred = false;
    try {
      if (_ref.read(localDataIdentityProvider) != capturedIdentity ||
          _ref.read(localDataPartitionAccessProvider) !=
              LocalDataPartitionAccess.ready) {
        throw const LocalDataWorkAdmissionException();
      }

      final messageRepo = _ref.read(messageRepositoryProvider);
      final conversationRepo = _ref.read(conversationRepositoryProvider);
      final promptRepo = _ref.read(systemPromptRepositoryProvider);
      final allMessages = await messageRepo.getMessages(conversationId);
      if (_ref.read(localDataIdentityProvider) != capturedIdentity ||
          _ref.read(localDataPartitionAccessProvider) !=
              LocalDataPartitionAccess.ready) {
        throw const LocalDataWorkAdmissionException();
      }

      final failedIndex = allMessages.indexWhere(
        (message) => message.id == failedMessageId,
      );
      if (failedIndex < 0 ||
          allMessages[failedIndex].role != tables.MessageRole.assistant) {
        throw StateError('The failed assistant message is unavailable');
      }

      // Cut at the selected response before applying the context limit. A
      // retry of an older response must not inherit the newer branch.
      final modelSettings = _ref
          .read(modelSettingsProvider.notifier)
          .getSettings(model.uniqueKey);
      final messages = selectChatContextMessages(
        allMessages,
        modelSettings.contextMessageLimit,
        failedMessageId: failedMessageId,
      );

      // Find the user message before the failed assistant message
      String userMessage = '';
      final chatMessages = <ChatMessage>[];

      final conversation = await conversationRepo.getConversation(
        conversationId,
      );
      if (_ref.read(localDataIdentityProvider) != capturedIdentity ||
          _ref.read(localDataPartitionAccessProvider) !=
              LocalDataPartitionAccess.ready) {
        throw const LocalDataWorkAdmissionException();
      }
      if (conversation?.systemPromptId != null) {
        final systemPrompt = await promptRepo.getPromptById(
          conversation!.systemPromptId!,
        );
        if (systemPrompt != null) {
          chatMessages.add(
            ChatMessage(role: 'system', content: systemPrompt.content),
          );
        }
      }

      for (final m in messages.reversed) {
        if (m.role == tables.MessageRole.user) {
          userMessage = m.content;
          break;
        }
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
      chatMessages.addAll(
        await historyBuilder.build(
          messages: messages,
          model: model,
          expectedIdentity: capturedIdentity,
        ),
      );

      final streaming = startStreaming(
        transferOperation: transferOperation,
        conversationId: conversationId,
        assistantMessageId: null,
        model: model,
        messages: chatMessages,
        userMessage: userMessage,
        webSearchEnabled: webSearchEnabled,
        capturedIdentity: capturedIdentity,
        admissionReservation: budgetAdmission,
        createAssistantMessage: () async {
          final newMessage = await messageRepo.createMessage(
            conversationId: conversationId,
            content: '',
            role: tables.MessageRole.assistant,
            status: tables.MessageStatus.streaming,
            modelId: model.id,
          );
          if (newMessage == null) {
            _logger.event(
              LogEvents.chatMessagePersistenceBlocked,
              fields: {
                'phase': LogValue.token('retry'),
                'conversationId': LogValue.ref(LogRef.rowId(conversationId)),
              },
            );
          }
          return newMessage;
        },
        onStreamStarted: () => messageRepo.deleteMessage(failedMessageId),
      );
      admissionTransferred = true;
      return streaming;
    } finally {
      if (!admissionTransferred) budgetAdmission.release();
    }
  }
}
