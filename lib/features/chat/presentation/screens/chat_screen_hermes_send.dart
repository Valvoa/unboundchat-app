// SPDX-License-Identifier: MIT
part of 'chat_screen.dart';

/// Outbox retry, cancellation and send-again actions retain the original UI
/// owner through recipient admission, durable queueing and presentation settlement.
extension _HermesOutboxActions on _HermesChatScreenState {
  Future<T?> _runScopedAction<T>({
    required HermesMessengerRepository repository,
    bool pendingOnTimeout = false,
    required String Function(AppLocalizations l10n, Object error)
    failureMessage,
    required Future<T> Function() action,
  }) async {
    final uiOwner = _interactionScope;
    final owner = _hermesScope;
    try {
      final settlement = Future<T>.sync(action);
      if (pendingOnTimeout) {
        return await waitForSendAcknowledgement(
          settlement,
          within: InteractionBudgets.storage,
        );
      }
      return await bounded<T>(
        settlement,
        within: InteractionBudgets.storage,
        onTimeout: LogEvents.chatSendMessageFailed,
      );
    } catch (error) {
      if (_isCurrentScope(uiOwner, owner) &&
          identical(repository, owner.messengerRepository)) {
        AppFeedback.error(
          context,
          failureMessage(AppLocalizations.of(context)!, error),
        );
      }
      return null;
    }
  }

  Future<void> _discardUnfinished(int localMessageId) async {
    await _runScopedAction<void>(
      repository: _hermesScope.messengerRepository,
      pendingOnTimeout: true,
      failureMessage: (l10n, _) => l10n.hermesPromptResponseNotConfirmed,
      action: () => ref.read(hermesDiscardRecoveryProvider)(localMessageId),
    );
  }

  Future<void> _retryMessage(int localMessageId) async {
    final repository = _hermesScope.messengerRepository;
    await _runScopedAction<void>(
      repository: repository,
      pendingOnTimeout: true,
      failureMessage: (l10n, error) =>
          error is HermesMessengerException &&
              error.reason == HermesMessengerFailure.replyTargetUnavailable
          ? l10n.hermesReplyTargetUnavailableFailure
          : l10n.failedToSend,
      action: () => repository.retryMessage(localMessageId),
    );
  }

  Future<void> _cancelMessage(int localMessageId) async {
    final repository = _hermesScope.messengerRepository;
    await _runScopedAction<void>(
      repository: repository,
      failureMessage: (l10n, _) => l10n.failed,
      action: () => repository.cancelMessage(localMessageId),
    );
  }

  Future<void> _sendMessageAgain(int localMessageId) async {
    final uiOwner = _interactionScope;
    final owner = _hermesScope;
    final repository = owner.messengerRepository;
    final l10n = AppLocalizations.of(context)!;
    final gatewayId = ref
        .read(hermesNativeConversationAddressProvider(widget.conversationId))
        .asData
        ?.value
        ?.gatewayId;
    final profile = gatewayId == null
        ? AgentProfile.hermesDefaults
        : ref.read(agentProfileProvider(gatewayId));
    final agentName =
        ref.read(agentDisplayNamesProvider)[gatewayId] ?? profile.label;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(l10n.hermesSendAgainTitle),
        content: Text(l10n.agentSendAgainWarning(agentName)),
        actions: [
          TextButton(
            style: TextButton.styleFrom(
              foregroundColor: dialogContext.chroma.textPrimary,
            ),
            onPressed: () => Navigator.pop(dialogContext, false),
            child: Text(l10n.cancel),
          ),
          FilledButton(
            key: const ValueKey('hermes-confirm-send-again'),
            style: FilledButton.styleFrom(
              foregroundColor: dialogContext.chroma.onAccent,
              backgroundColor: dialogContext.chroma.accent,
              overlayColor: dialogContext.chroma.accentPressed,
            ),
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(l10n.hermesSendAgainAction),
          ),
        ],
      ),
    );
    AppLogger.instance.event(
      LogEvents.uiHermesOutboxResendDecisionObserved,
      fields: {
        'localMessageId': LogValue.ref(LogRef.rowId(localMessageId)),
        'reason': LogValue.token(confirmed == true ? 'confirmed' : 'dismissed'),
      },
    );
    if (confirmed != true || !_isCurrentScope(uiOwner, owner)) {
      if (confirmed == true) {
        AppLogger.instance.event(
          LogEvents.uiHermesOutboxResendDecisionObserved,
          fields: {
            'localMessageId': LogValue.ref(LogRef.rowId(localMessageId)),
            'reason': LogValue.token('failed'),
            'state': LogValue.token('owner_changed'),
            'errorCode': LogValue.errorCode(
              AppErrorCode.hermesSendAdmissionFailed,
            ),
          },
        );
      }
      return;
    }
    final queued = await _runScopedAction<HermesQueuedText>(
      repository: repository,
      pendingOnTimeout: true,
      failureMessage: (l10n, error) =>
          error is HermesMessengerException &&
              error.reason == HermesMessengerFailure.replyTargetUnavailable
          ? l10n.hermesReplyTargetUnavailableFailure
          : l10n.failedToSend,
      action: () async {
        final transfer = await admitHermesSend(
          context,
          ProviderScope.containerOf(context, listen: false),
          widget.conversationId,
          callerIsCurrent: () => _isCurrentScope(uiOwner, owner),
          callerOwnsLifetime: () =>
              _ownsStateLifetime(uiOwner, owner) && _isAppInteractionVisible,
        );
        if (transfer == null) {
          throw StateError('Hermes send owner is unavailable');
        }
        return transfer.queue(
          () => repository.sendMessageAgainAsNew(localMessageId),
        );
      },
    );
    AppLogger.instance.event(
      LogEvents.uiHermesOutboxResendDecisionObserved,
      fields: {
        'localMessageId': LogValue.ref(LogRef.rowId(localMessageId)),
        'reason': LogValue.token(queued == null ? 'failed' : 'ok'),
      },
    );
    if (queued == null || !_isCurrentScope(uiOwner, owner)) {
      return;
    }
    _closeSearch(
      navigationTarget: SearchNavigationTarget(
        conversationId: widget.conversationId,
        messageId: queued.localMessageId,
      ),
    );
  }
}
