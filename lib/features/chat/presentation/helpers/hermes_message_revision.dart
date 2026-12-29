// SPDX-License-Identifier: MIT
import '../../../hermes/hermes_rich_message.dart';

/// Exact display/control data, independent of a query's object identities.
/// A wider page recreates joined objects while leaving visible rows unchanged.
/// Callers compare this structurally and keep interaction ownership separate.
List<Object?> hermesMessageRevision(HermesConversationMessage entry) {
  final prompt = entry.prompt;
  final pending = prompt?.pendingAnswer;
  return [
    entry.message,
    entry.textFormat,
    entry.reply?.relayMessageId,
    entry.reply?.targetMessage,
    entry.reactions,
    entry.relayBinding?.relayMessageId,
    if (prompt == null)
      null
    else
      [
        prompt.promptVersion,
        prompt.body,
        prompt.promptId,
        prompt.kind,
        prompt.options,
        prompt.state,
        prompt.ownerEvidence,
        prompt.selectedOptionId,
        if (pending == null)
          null
        else
          [
            pending.answerId,
            pending.optionId,
            pending.deviceId,
            pending.deviceGeneration,
            pending.state,
            pending.attemptFence,
            pending.retryCount,
            pending.hadAmbiguousAttempt,
            pending.failureReason,
            pending.restoreQuarantined,
          ],
      ],
  ];
}
