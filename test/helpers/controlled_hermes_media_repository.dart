// SPDX-License-Identifier: MIT
import 'dart:async';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';
import 'package:unboundchat/features/hermes/hermes_recovery.dart';
import 'package:unboundchat/features/hermes/hermes_interactive_messenger.dart';
import 'package:unboundchat/features/hermes/hermes_rich_message.dart';

/// Holds a completed real repository operation at a session await boundary.
/// All persistence and optional session ports still delegate to the real DB.
enum MediaRepositoryBoundary { preparation, readyPersistence, beforeSendRead }

final class ControlledHermesMediaRepository
    implements
        HermesMessengerRepository,
        HermesRelayLifecycleRepository,
        HermesMediaTransferRepository,
        HermesRecoveryRepository,
        HermesInteractiveMessengerRepository,
        HermesRichMessengerRepository,
        HermesOutboxClaimRelease,
        HermesOutboxConnectionRecovery,
        HermesCatchUpSink {
  ControlledHermesMediaRepository(this.delegate);
  final DriftHermesMessengerRepository delegate;
  MediaRepositoryBoundary? boundary;
  bool holdRemoteStart = false;
  final reached = Completer<void>();
  final release = Completer<void>();

  Future<void> _hold(MediaRepositoryBoundary current) async {
    if (boundary != current) return;
    boundary = null;
    await _holdResult();
  }

  Future<void> _holdResult() async {
    reached.complete();
    await release.future;
  }

  @override
  Stream<List<Message>> watchConversationMessages(int conversationId) =>
      delegate.watchConversationMessages(conversationId);

  @override
  Stream<Set<String>> watchPendingGatewayIds() =>
      delegate.watchPendingGatewayIds();

  @override
  Stream<HermesConversationDelivery> watchConversationDelivery(
    int conversationId,
  ) => delegate.watchConversationDelivery(conversationId);

  @override
  Stream<Set<String>> watchAutomaticOutboxGatewayIds() =>
      delegate.watchAutomaticOutboxGatewayIds();

  @override
  Future<void> markConversationRead(
    int conversationId, {
    required DateTime readThrough,
  }) => delegate.markConversationRead(conversationId, readThrough: readThrough);

  @override
  Future<void> renameConversationLocally(int conversationId, String title) =>
      delegate.renameConversationLocally(conversationId, title);

  @override
  Future<void> setBookmarkedLocally(
    int conversationId, {
    required bool bookmarked,
  }) => delegate.setBookmarkedLocally(conversationId, bookmarked: bookmarked);

  @override
  Future<void> setFolderLocally(int conversationId, {required int? folderId}) =>
      delegate.setFolderLocally(conversationId, folderId: folderId);

  @override
  Future<HermesConversationBinding> loadConversationBinding(
    int conversationId,
  ) => delegate.loadConversationBinding(conversationId);

  @override
  Future<void> applyConfirmedChannelRename({
    required int conversationId,
    required String gatewayId,
    required String channelId,
    required String displayName,
  }) => delegate.applyConfirmedChannelRename(
    conversationId: conversationId,
    gatewayId: gatewayId,
    channelId: channelId,
    displayName: displayName,
  );

  @override
  Future<void> deleteConversationLocally(int conversationId) =>
      delegate.deleteConversationLocally(conversationId);

  @override
  Future<HermesConversationBinding> bindChannel({
    required String gatewayId,
    required String localDeviceId,
    required String channelId,
    required String displayName,
  }) => delegate.bindChannel(
    gatewayId: gatewayId,
    localDeviceId: localDeviceId,
    channelId: channelId,
    displayName: displayName,
  );

  @override
  Future<HermesQueuedText> queueText({
    required int conversationId,
    required String text,
  }) => delegate.queueText(conversationId: conversationId, text: text);

  @override
  Future<HermesGatewayDeliverySnapshot?> loadGatewayDeliverySnapshot(
    String gatewayId,
  ) => delegate.loadGatewayDeliverySnapshot(gatewayId);

  @override
  Future<void> applyTopologySnapshot(HermesTopologySnapshot snapshot) =>
      delegate.applyTopologySnapshot(snapshot);

  @override
  Future<HermesOutboxClaimBatch> claimEligibleOutboxAttempts(
    String gatewayId, {
    int maxAttempts = 4,
    Set<String> excludedChannelIds = const {},
  }) => delegate.claimEligibleOutboxAttempts(
    gatewayId,
    maxAttempts: maxAttempts,
    excludedChannelIds: excludedChannelIds,
  );

  @override
  Future<bool> finishOutboxAttempt(
    HermesOutboxAttemptFence fence,
    HermesOutboxOutcome outcome,
  ) => delegate.finishOutboxAttempt(fence, outcome);

  @override
  Future<void> recoverInterruptedOutbox() =>
      delegate.recoverInterruptedOutbox();

  @override
  Future<void> retryMessage(int localMessageId) =>
      delegate.retryMessage(localMessageId);

  @override
  Future<void> cancelMessage(int localMessageId) =>
      delegate.cancelMessage(localMessageId);

  @override
  Future<HermesQueuedText> sendMessageAgainAsNew(int localMessageId) =>
      delegate.sendMessageAgainAsNew(localMessageId);

  @override
  Future<void> markOutboxItemAccepted({
    required String gatewayId,
    required String channelId,
    required String clientMessageId,
    required String relayMessageId,
    required String eventId,
    required int sequence,
  }) => delegate.markOutboxItemAccepted(
    gatewayId: gatewayId,
    channelId: channelId,
    clientMessageId: clientMessageId,
    relayMessageId: relayMessageId,
    eventId: eventId,
    sequence: sequence,
  );

  @override
  Future<void> applyRemoteEventBatch({
    required String gatewayId,
    required int nextCursor,
    required List<HermesRemoteEvent> events,
  }) => delegate.applyRemoteEventBatch(
    gatewayId: gatewayId,
    nextCursor: nextCursor,
    events: events,
  );

  @override
  Future<void> advanceAcknowledgedCursor({
    required String gatewayId,
    required int cursor,
  }) =>
      delegate.advanceAcknowledgedCursor(gatewayId: gatewayId, cursor: cursor);

  @override
  Future<void> applyRelayAvailabilityLoss(HermesRelayAvailabilityLoss loss) =>
      delegate.applyRelayAvailabilityLoss(loss);

  @override
  Future<bool> requestMediaDecline({
    required String gatewayId,
    required int receiptId,
    required int transferFence,
  }) => delegate.requestMediaDecline(
    gatewayId: gatewayId,
    receiptId: receiptId,
    transferFence: transferFence,
  );

  @override
  Future<List<HermesMediaAcknowledgement>> loadMediaAcknowledgements(
    HermesRecoveryFence recovery,
    int target,
  ) => delegate.loadMediaAcknowledgements(recovery, target);

  @override
  Future<HermesGatewayRecoverySnapshot> confirmMediaAcknowledgement(
    HermesRecoveryFence recovery,
    int target,
    List<HermesMediaAcknowledgement> acknowledged,
  ) => delegate.confirmMediaAcknowledgement(recovery, target, acknowledged);

  @override
  Future<bool> finishMediaReceipt(
    HermesMediaReceipt receipt, {
    HermesStoredMedia? verified,
    HermesMediaReasonCode? failure,
  }) => delegate.finishMediaReceipt(
    receipt,
    verified: verified,
    failure: failure,
  );

  @override
  Future<HermesMediaReceipt?> prepareMediaReceipt({
    required HermesRecoveryFence recovery,
    required HermesMediaRemoteIdentity identity,
    required HermesRemoteEvent event,
  }) => delegate.prepareMediaReceipt(
    recovery: recovery,
    identity: identity,
    event: event,
  );

  @override
  Stream<Set<String>> watchMediaCancellationGatewayIds() =>
      delegate.watchMediaCancellationGatewayIds();

  @override
  Future<List<HermesMediaCancellation>> claimMediaCancellations(
    String gatewayId,
    HermesMediaRemoteIdentity identity,
  ) => delegate.claimMediaCancellations(gatewayId, identity);

  @override
  Future<bool> finishMediaCancellation(
    HermesMediaCancellation work, {
    required bool cancelled,
  }) => delegate.finishMediaCancellation(work, cancelled: cancelled);

  @override
  Future<HermesQueuedText> queueMedia({
    required int conversationId,
    required HermesMediaAssetVersion asset,
    String caption = '',
  }) => delegate.queueMedia(
    conversationId: conversationId,
    asset: asset,
    caption: caption,
  );

  @override
  Future<HermesMediaTransfer?> loadOutboundMedia(int localMessageId) async {
    final result = await delegate.loadOutboundMedia(localMessageId);
    if (result?.state == HermesMediaTransferState.ready) {
      await _hold(MediaRepositoryBoundary.beforeSendRead);
    }
    return result;
  }

  @override
  Future<HermesMediaTransfer?> prepareOutboundMedia({
    required HermesOutboxAttemptFence outbox,
    required HermesMediaRemoteIdentity identity,
  }) async {
    final result = await delegate.prepareOutboundMedia(
      outbox: outbox,
      identity: identity,
    );
    await _hold(MediaRepositoryBoundary.preparation);
    return result;
  }

  @override
  Future<bool> beginMediaRemoteAction(
    HermesOutboxAttemptFence outbox,
    HermesMediaTransfer transfer, {
    void Function(HermesMediaRemoteStartReceipt)? onFirstWrite,
  }) async {
    HermesMediaRemoteStartReceipt? receipt;
    final result = await delegate.beginMediaRemoteAction(
      outbox,
      transfer,
      onFirstWrite: onFirstWrite == null ? null : (value) => receipt = value,
    );
    if (result && holdRemoteStart) {
      holdRemoteStart = false;
      await _holdResult();
    }
    if (receipt case final firstWrite?) onFirstWrite!(firstWrite);
    return result;
  }

  @override
  Future<bool> settleAbandonedOutboundMedia({
    required HermesOutboxAttemptFence outbox,
    required HermesMediaTransfer transfer,
    required DateTime retryAt,
    HermesMediaRemoteStartReceipt? refusedFirstUpload,
  }) => delegate.settleAbandonedOutboundMedia(
    outbox: outbox,
    transfer: transfer,
    retryAt: retryAt,
    refusedFirstUpload: refusedFirstUpload,
  );

  @override
  Future<bool> finishOutboundMedia({
    required HermesOutboxAttemptFence outbox,
    required HermesMediaTransfer transfer,
    required HermesMediaTransferState state,
    String? relayMediaId,
    HermesMediaReasonCode? reason,
    HermesOutboxAcceptance? acceptance,
  }) async {
    final result = await delegate.finishOutboundMedia(
      outbox: outbox,
      transfer: transfer,
      state: state,
      relayMediaId: relayMediaId,
      reason: reason,
      acceptance: acceptance,
    );
    if (result &&
        state == HermesMediaTransferState.ready &&
        acceptance == null) {
      await _hold(MediaRepositoryBoundary.readyPersistence);
    }
    return result;
  }

  @override
  Future<HermesGatewayRecoverySnapshot?> loadGatewayRecovery(
    String gatewayId,
  ) => delegate.loadGatewayRecovery(gatewayId);

  @override
  Stream<HermesGatewayRecoverySnapshot?> watchGatewayRecovery(
    String gatewayId,
  ) => delegate.watchGatewayRecovery(gatewayId);

  @override
  Future<HermesGatewayRecoverySnapshot> adoptRecipient(
    HermesRecipientAdoption adoption,
  ) => delegate.adoptRecipient(adoption);

  @override
  Future<HermesGatewayRecoverySnapshot> persistNormalRealPage(
    HermesRecoveryRealPage page,
  ) => delegate.persistNormalRealPage(page);

  @override
  Future<void> projectIndependentChannelEvents(
    HermesRecoveryRealPage page, {
    Set<String> blockedChannels = const {},
  }) => delegate.projectIndependentChannelEvents(
    page,
    blockedChannels: blockedChannels,
  );

  @override
  Future<HermesGatewayRecoverySnapshot> persistNormalGap(
    HermesRecoveryGapPage page,
  ) => delegate.persistNormalGap(page);

  @override
  Future<HermesGatewayRecoverySnapshot> persistRepairRealPage(
    HermesRecoveryRealPage page,
  ) => delegate.persistRepairRealPage(page);

  @override
  Future<HermesGatewayRecoverySnapshot> persistRepairGap(
    HermesRecoveryGapPage page, {
    required int? lastRealCursor,
  }) => delegate.persistRepairGap(page, lastRealCursor: lastRealCursor);

  @override
  Future<HermesGatewayRecoverySnapshot> confirmExactAcknowledgement(
    HermesRecoveryFence fence, {
    required int acknowledgedCursor,
  }) => delegate.confirmExactAcknowledgement(
    fence,
    acknowledgedCursor: acknowledgedCursor,
  );

  @override
  Future<HermesGatewayRecoverySnapshot> blockRecovery(
    HermesRecoveryFence fence, {
    required HermesRecoveryState state,
  }) => delegate.blockRecovery(fence, state: state);

  @override
  Future<void> quarantineRestoredCandidate() =>
      delegate.quarantineRestoredCandidate();

  @override
  Future<HermesPromptAnswerTarget> loadPromptAnswerTarget(
    int promptLocalMessageId,
  ) => delegate.loadPromptAnswerTarget(promptLocalMessageId);

  @override
  Future<HermesPromptAnswerAttempt> preparePromptAnswer({
    required HermesPromptAnswerTarget target,
    required String optionId,
    required String deviceId,
    required String deviceGeneration,
  }) => delegate.preparePromptAnswer(
    target: target,
    optionId: optionId,
    deviceId: deviceId,
    deviceGeneration: deviceGeneration,
  );

  @override
  Future<List<HermesPromptAnswerAttempt>> claimResumablePromptAnswers({
    required String gatewayId,
    required String deviceId,
    required String deviceGeneration,
  }) => delegate.claimResumablePromptAnswers(
    gatewayId: gatewayId,
    deviceId: deviceId,
    deviceGeneration: deviceGeneration,
  );

  @override
  Future<bool> finishPromptAnswerAttempt(
    HermesPromptAnswerAttempt attempt,
    HermesPromptAnswerOutcome outcome,
  ) => delegate.finishPromptAnswerAttempt(attempt, outcome);

  @override
  Future<void> recoverInterruptedPromptAnswers() =>
      delegate.recoverInterruptedPromptAnswers();

  @override
  HermesTranscriptWindow openTranscriptWindow(
    int conversationId,
    int pageSize,
  ) => delegate.openTranscriptWindow(conversationId, pageSize);

  @override
  Stream<List<HermesConversationMessage>> watchRichConversationMessages(
    int conversationId, {
    int? limit,
  }) => delegate.watchRichConversationMessages(conversationId, limit: limit);

  @override
  Future<HermesQueuedText> queueReply({
    required int conversationId,
    required int targetLocalMessageId,
    required String text,
  }) => delegate.queueReply(
    conversationId: conversationId,
    targetLocalMessageId: targetLocalMessageId,
    text: text,
  );

  @override
  Future<bool> releaseUnsentOutboxAttempt(HermesOutboxAttemptFence fence) =>
      delegate.releaseUnsentOutboxAttempt(fence);

  @override
  Future<void> resumeWaitingOutbox(String gatewayId) =>
      delegate.resumeWaitingOutbox(gatewayId);

  @override
  void setGatewayCatchingUp(String gatewayId, {required bool catchingUp}) =>
      delegate.setGatewayCatchingUp(gatewayId, catchingUp: catchingUp);
}
