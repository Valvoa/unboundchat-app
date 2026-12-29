// SPDX-License-Identifier: MIT
part of 'chat_screen.dart';

/// Message buttons send their text as a reply to the message that offered
/// them, through the same durable outbox and scope guards as the composer.
///
/// A press must not disturb the composer: the draft, the reply target the
/// user may be writing and the search target all stay as they are.
extension _HermesMessageButtonSend on _HermesChatScreenState {
  /// Entry point for the transcript. [_sendButton] re-checks the current
  /// interaction scope when it runs, as the composer's send does, and the
  /// repository revalidates that the target belongs to this conversation.
  Future<bool> _sendMessageButton(int targetLocalMessageId, String text) async {
    if (!_delivery.canQueue) return false;
    return _sendButton(targetLocalMessageId, text);
  }

  Future<bool> _sendButton(int targetLocalMessageId, String text) async {
    final uiOwner = _interactionScope;
    final owner = _hermesScope;
    if (!_isCurrentScope(uiOwner, owner)) return false;
    try {
      final transfer = await admitHermesSend(
        context,
        ProviderScope.containerOf(context, listen: false),
        widget.conversationId,
        callerIsCurrent: () => _isCurrentScope(uiOwner, owner),
        callerOwnsLifetime: () =>
            _ownsStateLifetime(uiOwner, owner) && _isAppInteractionVisible,
      );
      if (transfer == null) return false;
      await waitForSendAcknowledgement<void>(
        _sendContinuations
            .track<HermesQueuedText>(
              transfer.queue(
                () => owner.richRepository.queueReply(
                  conversationId: widget.conversationId,
                  targetLocalMessageId: targetLocalMessageId,
                  text: text,
                ),
              ),
              uiOwner: uiOwner,
              onValue: (_) {},
            )
            .then<void>((_) {}),
        within: InteractionBudgets.storage,
      );
      return true;
    } catch (error) {
      if (!mounted ||
          !_ownsStateLifetime(uiOwner, owner) ||
          !_isCurrentScope(uiOwner, owner)) {
        return false;
      }
      final l10n = AppLocalizations.of(context)!;
      AppFeedback.error(
        context,
        error is TimeoutException
            ? l10n.hermesProblemTimedOut
            : error is HermesMessengerException &&
                  error.reason == HermesMessengerFailure.replyTargetUnavailable
            ? l10n.hermesReplyTargetUnavailableFailure
            : l10n.failedToSend,
      );
      return false;
    }
  }
}
