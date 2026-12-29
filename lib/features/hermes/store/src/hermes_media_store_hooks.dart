// SPDX-License-Identifier: MIT
import '../../../../core/database/database.dart';
import '../../hermes_conversation_repository.dart';
import '../../hermes_messenger.dart';
import '../../hermes_recovery.dart';

/// Structural view of the existing outbox owner; no state is copied.
typedef HermesMediaOutboxRecord = ({
  HermesOutboxItem item,
  HermesMessageBinding binding,
  HermesMessageRichState? richState,
  Message message,
  HermesChannelBinding channel,
  HermesGatewayAccount gateway,
  Conversation conversation,
});

/// Operations still owned by the repository's recovery and outbox stores.
final class HermesMediaStoreHooks {
  const HermesMediaStoreHooks({
    required this.requireRecoveryFence,
    required this.requireRecoveryReady,
    required this.validateId,
    required this.validateRecoveryCursor,
    required this.confirmExactAcknowledgement,
    required this.applyConversationDescriptor,
    required this.outboxForLocalMessage,
    required this.requireQueueableOutboxAction,
    required this.queueLocalMessage,
    required this.validateText,
    required this.validateCanonicalUuid,
    required this.e2eGatewayIds,
    required this.finishOutboxAttempt,
    required this.releaseUnsentOutboxAttempt,
    required this.markOutboxItemAccepted,
  });

  final Future<HermesGatewayAccount> Function(HermesRecoveryFence)
  requireRecoveryFence;
  final void Function(HermesGatewayAccount) requireRecoveryReady;
  final void Function(String) validateId;
  final void Function(int, {bool positive}) validateRecoveryCursor;
  final Future<HermesGatewayRecoverySnapshot> Function(
    HermesRecoveryFence, {
    required int acknowledgedCursor,
  })
  confirmExactAcknowledgement;
  final Future<void> Function(
    HermesGatewayAccount,
    HermesConversationSnapshotEntry,
  )
  applyConversationDescriptor;
  final Future<HermesMediaOutboxRecord> Function(int) outboxForLocalMessage;
  final Future<void> Function(HermesMediaOutboxRecord)
  requireQueueableOutboxAction;
  final Future<HermesQueuedText> Function({
    required int conversationId,
    required String text,
    String? stableClientMessageId,
  })
  queueLocalMessage;
  final void Function(String) validateText;
  final void Function(String) validateCanonicalUuid;
  final Set<String> Function() e2eGatewayIds;
  final Future<bool> Function(HermesOutboxAttemptFence, HermesOutboxOutcome)
  finishOutboxAttempt;
  final Future<bool> Function(HermesOutboxAttemptFence)
  releaseUnsentOutboxAttempt;
  final Future<void> Function({
    required String gatewayId,
    required String channelId,
    required String clientMessageId,
    required String relayMessageId,
    required String eventId,
    required int sequence,
  })
  markOutboxItemAccepted;
}
