// SPDX-License-Identifier: MIT
part of 'hermes_outbox_store.dart';

mixin _HermesOutboxDeliveryProjection on _HermesOutboxSupport {
  HermesMediaStore get _mediaStore;
  Set<String> get _catchingUpGateways;

  HermesConversationDelivery _projectDelivery(
    List<TypedResult> rows,
    Expression<bool> hasHistoryGap,
    Expression<bool> deleting,
  ) {
    final channels = _db.hermesChannelBindings;
    final gateways = _db.hermesGatewayAccounts;
    final conversations = _db.conversations;
    final bindings = _db.hermesMessageBindings;
    final messages = _db.messages;
    final outbox = _db.hermesOutboxItems;
    final media = _db.hermesMessageMedia;
    final assets = _db.hermesMediaAssets;
    if (rows.isEmpty) {
      throw const HermesMessengerException(
        HermesMessengerFailure.channelNotFound,
      );
    }
    final channel = rows.first.readTable(channels);
    final gateway = rows.first.readTable(gateways);
    final conversation = rows.first.readTable(conversations);
    if (conversation.kind != ConversationKind.hermesRelay ||
        conversation.isDeleted) {
      throw const HermesMessengerException(
        HermesMessengerFailure.conversationDeleted,
      );
    }
    final delivery = <int, HermesMessageDelivery>{};
    final head = _hermesOutboxHead(
      rows.where((row) => row.readTableOrNull(outbox) != null),
      (row) => row.readTable(outbox),
    );
    final headItem = head?.readTable(outbox);
    final headMessage = head?.readTableOrNull(messages);
    final recoveryReady =
        gateway.recoveryState == HermesRecoveryState.normal &&
        !gateway.restoredAwaitingRecipient;
    final deletePending =
        (rows.first.read(deleting) ?? false) || channel.remoteDeletedAt != null;
    var needsReviewCount = 0;
    for (final row in rows) {
      final item = row.readTableOrNull(outbox);
      final binding = row.readTableOrNull(bindings);
      final message = row.readTableOrNull(messages);
      if (binding == null ||
          message == null ||
          message.isDeleted ||
          message.conversationId != channel.conversationId ||
          binding.author != HermesMessageAuthor.user ||
          binding.direction != HermesMessageDirection.outbound ||
          message.role != MessageRole.user) {
        continue;
      }
      if (item?.state == HermesOutboxState.needsReview) needsReviewCount++;
      delivery[message.id] = _deliveryFor(
        message.id,
        item,
        requestMetadata: message.requestMetadata,
        recoveryReady: recoveryReady && !deletePending,
        mediaRetryable:
            row.readTableOrNull(media) == null ||
            (_mediaStore.canRetryMedia(
                  row.readTable(media),
                  assetReady:
                      row.readTableOrNull(assets)?.state ==
                      HermesMediaAssetState.ready,
                  gateway: gateway,
                ) &&
                (item == null || _insideSafeWindow(item))),
      );
    }
    // Later rows may be claimed past an earlier waiting row, so a row in
    // review need not be the head. Show the first one in local order.
    final review = rows.where((row) {
      final message = row.readTableOrNull(messages);
      return row.readTableOrNull(outbox)?.state ==
              HermesOutboxState.needsReview &&
          delivery.containsKey(message?.id);
    }).firstOrNull;
    return HermesConversationDelivery(
      availability: _conversationAvailability(channel, gateway),
      messages: Map.unmodifiable(delivery),
      recoveryReady: recoveryReady,
      deleting: deletePending,
      hasHistoryGap: rows.first.read(hasHistoryGap) ?? false,
      catchingUp: _catchingUpGateways.contains(gateway.gatewayId),
      needsReviewCount: needsReviewCount,
      blockedReviewOutboxId: review?.readTable(outbox).id,
      blockedReviewMessageId: review?.readTable(messages).id,
      claimHeadOutboxId: headItem?.id,
      claimHeadMessageDeleted: headMessage?.isDeleted,
    );
  }

  bool _needsReviewDecision(HermesOutboxItem item) =>
      item.state == HermesOutboxState.needsReview &&
      (item.reasonCode != HermesOutboxReasonCode.remoteRejected ||
          !_insideSafeWindow(item));

  HermesMessageDelivery _deliveryFor(
    int localMessageId,
    HermesOutboxItem? item, {
    required bool recoveryReady,
    required bool mediaRetryable,
    String? requestMetadata,
  }) {
    final metadata = requestMetadata == null
        ? null
        : jsonDecode(requestMetadata);
    final recovery = metadata is Map
        ? metadata['hermesUnfinished'] as String?
        : null;
    if (metadata is Map && metadata['hermesInterrupted'] == true) {
      return HermesMessageDelivery(
        localMessageId: localMessageId,
        status: HermesMessageDeliveryStatus.sent,
        canRetry: false,
        canCancel: false,
        recoveryState: HermesUnfinishedState.interrupted,
      );
    }
    if (recovery != null) {
      return HermesMessageDelivery(
        localMessageId: localMessageId,
        status: HermesMessageDeliveryStatus.sent,
        canRetry: false,
        canCancel: false,
        recoveryRequestId: recovery,
        recoveryState: _crashDiscards.contains(localMessageId)
            ? HermesUnfinishedState.discarding
            : metadata['hermesDiscard'] == 'unknown'
            ? HermesUnfinishedState.unconfirmed
            : HermesUnfinishedState.awaitingDecision,
      );
    }
    if (item == null) {
      return HermesMessageDelivery(
        localMessageId: localMessageId,
        status: HermesMessageDeliveryStatus.sent,
        canRetry: false,
        canCancel: false,
        reasonCode: null,
      );
    }
    final status = switch (item.state) {
      HermesOutboxState.cancelled when !mediaRetryable =>
        HermesMessageDeliveryStatus.needsReview,
      HermesOutboxState.backoff
          when item.reasonCode == HermesOutboxReasonCode.mailboxFull =>
        HermesMessageDeliveryStatus.notSent,
      HermesOutboxState.queued ||
      HermesOutboxState.backoff => HermesMessageDeliveryStatus.queued,
      HermesOutboxState.attempting => HermesMessageDeliveryStatus.sending,
      HermesOutboxState.failed => HermesMessageDeliveryStatus.notSent,
      HermesOutboxState.needsReview when !_needsReviewDecision(item) =>
        HermesMessageDeliveryStatus.notSent,
      HermesOutboxState.needsReview => HermesMessageDeliveryStatus.needsReview,
      HermesOutboxState.cancelled
          when item.firstAttemptAt == null &&
              item.reasonCode != HermesOutboxReasonCode.userStoppedRetrying =>
        HermesMessageDeliveryStatus.canceled,
      HermesOutboxState.cancelled =>
        HermesMessageDeliveryStatus.stoppedRetrying,
    };
    // A failed row keeps Retry at any age. Inside the safe window Retry
    // queues it again; after the window the store turns the tap into a review
    // and never touches media, so only an in-window Retry needs media ready.
    // Every other retryable state keeps Retry only inside the window.
    final canRetry =
        recoveryReady &&
        item.reasonCode != HermesOutboxReasonCode.replyTargetUnavailable &&
        (item.state == HermesOutboxState.failed
            ? !_insideSafeWindow(item) || mediaRetryable
            : mediaRetryable &&
                  ((item.state == HermesOutboxState.backoff &&
                          item.reasonCode ==
                              HermesOutboxReasonCode.mailboxFull) ||
                      item.state == HermesOutboxState.cancelled ||
                      (item.state == HermesOutboxState.needsReview &&
                          item.reasonCode ==
                              HermesOutboxReasonCode.remoteRejected)) &&
                  _insideSafeWindow(item));
    return HermesMessageDelivery(
      localMessageId: localMessageId,
      status: status,
      canRetry: canRetry,
      canCancel:
          item.state == HermesOutboxState.queued ||
          item.state == HermesOutboxState.backoff ||
          item.state == HermesOutboxState.attempting ||
          item.state == HermesOutboxState.needsReview,
      reasonCode: item.reasonCode,
    );
  }

  HermesConversationAvailability _conversationAvailability(
    HermesChannelBinding channel,
    HermesGatewayAccount gateway,
  ) {
    return switch (channel.availability) {
      HermesChannelAvailability.archived =>
        HermesConversationAvailability.archived,
      HermesChannelAvailability.missing =>
        HermesConversationAvailability.missing,
      HermesChannelAvailability.available
          when gateway.availability == HermesGatewayAvailability.available =>
        HermesConversationAvailability.available,
      HermesChannelAvailability.unknown
          when gateway.availability != HermesGatewayAvailability.unavailable =>
        HermesConversationAvailability.unknown,
      _ => HermesConversationAvailability.unavailable,
    };
  }
}
