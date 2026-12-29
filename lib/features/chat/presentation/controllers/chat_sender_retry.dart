// SPDX-License-Identifier: MIT
part of 'chat_sender.dart';

/// Retry and entitlement helpers for [ChatSender].
extension ChatSenderRetry on ChatSender {
  ({bool webSearch, bool zdr}) _readEntitledSendToggles() {
    return entitlementMaskedSendToggles(
      webSearchUnlocked: container.read(
        featureUnlockedProvider(PremiumFeature.webSearch),
      ),
      zdrUnlocked: container.read(
        featureUnlockedProvider(PremiumFeature.zeroDataRetention),
      ),
      webSearchEnabled: container.read(webSearchEnabledProvider),
      zdrEnabled: container.read(zdrEnabledProvider),
    );
  }

  Future<void Function()> _captureRetryDraft(Message failed) async {
    final drafts = container.read(draftProvider.notifier);
    final key = failed.conversationId.toString();
    final text = drafts.getDraft(key);
    final snapshot = drafts.captureSubmittedDraft(key);
    final messages = await container
        .read(messageRepositoryProvider)
        .getMessages(failed.conversationId);
    final index = messages.indexWhere((row) => row.id == failed.id);
    final user = index < 0
        ? null
        : messages
              .take(index)
              .where((row) => row.role == tables.MessageRole.user)
              .lastOrNull;
    return () {
      if (user != null && text.trim() == user.content.trim()) {
        // The turn is accepted already. A preference-write failure must not
        // turn a successful retry into another send failure.
        runDetachedAction(
          event: LogEvents.settingsPersistFailed,
          within: InteractionBudgets.storage,
          fields: {'phase': LogValue.token('chat_retry_draft_clear')},
          action: snapshot.clear,
        );
      }
    };
  }

  /// Retry the last failed assistant message in the current
  /// conversation. Invoked from the failure notice's Retry action.
  Future<void> retryLast(AppLocalizations l10n) async {
    final transferOperation = tryCaptureAiTransferOperation(
      container,
      expectedIdentity: ref.read(localDataIdentityProvider),
    );
    final conversationId = getConversationId();
    if (conversationId == null) return;

    // Re-confirm the route still owns this action before reading UI state.
    if (!isMounted()) return;

    if (await _isCurrentHermesConversation()) return;

    final selectedModel = ref.read(selectedModelProvider);
    if (selectedModel == null) {
      showSnackBar(message: l10n.pleaseSelectModelFirst);
      return;
    }

    final messageRepo = ref.read(messageRepositoryProvider);
    final messages = await messageRepo.getMessages(conversationId);

    // Find the last failed assistant message
    Message? failedMessage;
    for (int i = messages.length - 1; i >= 0; i--) {
      if (messages[i].role == tables.MessageRole.assistant &&
          messages[i].status == tables.MessageStatus.failed) {
        failedMessage = messages[i];
        break;
      }
    }

    if (failedMessage == null) return;

    if (!isAiTransferOperationCurrent(container, transferOperation)) {
      showSnackBar(
        message: l10n.aiSharingReviewFailed,
        kind: SnackBarKind.error,
      );
      return;
    }
    await retryMessage(
      l10n,
      failedMessage,
      transferOperation: transferOperation,
    );
  }

  /// Retry the selected failed response through the same send-start cleanup.
  Future<void> retryMessage(
    AppLocalizations l10n,
    Message failedMessage, {
    AiTransferConsentOperation? transferOperation,
  }) async {
    transferOperation ??= tryCaptureAiTransferOperation(
      container,
      expectedIdentity: ref.read(localDataIdentityProvider),
    );
    final conversationId = getConversationId();
    if (conversationId == null || !isMounted()) return;
    if (await _isCurrentHermesConversation()) return;
    if (await _retryRuntimeV2IfNeeded(
      l10n,
      failedMessage,
      transferOperation: transferOperation,
    )) {
      return;
    }
    final selectedModel = container.read(selectedModelProvider);
    if (selectedModel == null) {
      showSnackBar(message: l10n.pleaseSelectModelFirst);
      return;
    }

    if (!await _reviewChatTransfers(
      l10n,
      selectedModel,
      const [],
      failedMessageId: failedMessage.id,
      transferOperation: transferOperation,
    )) {
      return;
    }

    final clearDraft = await _captureRetryDraft(failedMessage);
    final start = _ChatStartCleanup(this, l10n, selectedModel);
    start.begin();
    try {
      final toggles = _readEntitledSendToggles();
      final session = await container
          .read(chatStreamingServiceProvider)
          .retryMessage(
            conversationId: conversationId,
            failedMessageId: failedMessage.id,
            transferOperation: transferOperation,
            model: selectedModel,
            webSearchEnabled: toggles.webSearch,
          );
      if (start.acceptSession(session)) {
        clearDraft();
        if (isMounted()) attachStreamingObservers();
        start.handedOver = true;
      }
      // log-hygiene: ignore surfaced by the missing-attachment recovery flow
    } on ChatHistoryAttachmentException catch (error) {
      start.silent = true;
      _showHistoryAttachmentFailure(
        l10n,
        selectedModel,
        error,
        resend: (excluded) =>
            resendAfterHistoryFailure(l10n, failedMessage.id, excluded),
      );
      // log-hygiene: ignore reported by _ChatStartCleanup.handleError and finish
    } catch (error, stackTrace) {
      start.handleError(error, stackTrace);
    } finally {
      start.finish();
    }
  }
}

/// Owns the gap between marking the composer busy and attaching a live stream.
/// All early returns and throws after begin must pass through finish.
class _ChatStartCleanup {
  _ChatStartCleanup(this.sender, this.l10n, this.model);

  final ChatSender sender;
  final AppLocalizations l10n;
  final UnifiedModel model;
  bool started = false;
  bool handedOver = false;
  bool finishedBeforeAttach = false;
  bool silent = false;
  String? message;
  SnackBarKind kind = SnackBarKind.error;

  void begin() {
    started = true;
    sender.container
        .read(chatStreamingControllerProvider.notifier)
        .markStreamingStarted(modelId: model.id);
  }

  void fail(String value, {SnackBarKind kind = SnackBarKind.error}) {
    message = value;
    this.kind = kind;
  }

  /// Re-derives the typed warning: exception text is not trusted as UI copy,
  /// and a cap reached only by unconfirmed costs needs its own wording.
  void failBudget() {
    final budget = sender.container.read(budgetProvider.notifier);
    fail(
      localizeBudgetWarning(budget.getBudgetWarning(), l10n),
      kind: SnackBarKind.warning,
    );
  }

  bool acceptSession(StreamingSession? session) {
    if (session == null) return false;
    if (session.isCancelled || session.status == StreamingStatus.cancelled) {
      silent = true;
      return false;
    }
    if (!session.isComplete && session.status == StreamingStatus.streaming) {
      return true;
    }
    if (session.status == StreamingStatus.completed) {
      // Preserve new-conversation and observer callbacks even for a fast
      // success, but do not leave the composer waiting on a closed stream.
      finishedBeforeAttach = true;
      silent = true;
      return true;
    }
    message = switch (session.startFailure) {
      StreamingStartFailure.freeTierExhausted => l10n.freeTierExhaustedError,
      StreamingStartFailure.credentialMissing => l10n.apiKeyRequired,
      _ => l10n.failedToSend,
    };
    return false;
  }

  void handleError(Object error, StackTrace stackTrace) {
    AppLogger.instance.event(
      chatSendFailureEvent(error),
      fields: failureReasonFields(
        error,
        fallbackCode: AppErrorCode.chatSendFailed,
      ),
      error: error,
      stackTrace: stackTrace,
    );
    silent = false;
    if (error is BudgetExceededException) {
      failBudget();
    } else if (error is ChatHistoryAttachmentException) {
      fail(
        localizeChatHistoryAttachmentFailure(l10n, model, error),
        kind: SnackBarKind.warning,
      );
    } else if (error is LocalDataWorkAdmissionException) {
      fail(l10n.failedToSend);
    } else {
      fail(l10n.failedToSend);
    }
  }

  void finish() {
    if (!started || (handedOver && !finishedBeforeAttach)) return;
    // Stop resets this state even while service admission is still pending.
    final wasStreaming = sender.container
        .read(chatStreamingControllerProvider)
        .isStreaming;
    sender.container.read(chatStreamingControllerProvider.notifier).reset();
    if (wasStreaming && !silent && sender.isMounted()) {
      sender.showSnackBar(message: message ?? l10n.failedToSend, kind: kind);
    }
  }
}
