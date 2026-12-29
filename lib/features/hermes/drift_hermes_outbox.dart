// SPDX-License-Identifier: MIT
part of 'drift_hermes_messenger_repository.dart';

// Repository adapters preserve the original library boundary for callers.
extension _DriftHermesOutbox on DriftHermesMessengerRepository {
  HermesOutboxStore _createOutboxStore() => HermesOutboxStore(
    _context,
    HermesOutboxStoreHooks(
      validateId: _validateId,
      mediaStore: () => _mediaStore,
      interactiveStore: () => _interactiveStore,
      topologyStore: () => _topologyStore,
      catchingUpGateways: () => _catchingUpGateways,
      catchUpChanges: () => _catchUpChanges,
      conversationSendBlocked: (id) => _conversationStore
          .conversationSendBlocked(id, isolateHistoryDiagnostic: true),
      requireConversationSendAllowed: _requireConversationSendAllowed,
      loadGatewayDeliverySnapshot: loadGatewayDeliverySnapshot,
      loadConversationAddress: loadConversationAddress,
      markOutboxItemAccepted: markOutboxItemAccepted,
      historyDiagnostics: () => historyDiagnostics,
    ),
  );
  Future<T> _durableQueue<T>(Future<T> Function() action) =>
      _context.durableQueue(action);
  Stream<HermesConversationDelivery> _watchConversationDelivery(int id) =>
      _outboxStore.watchConversationDelivery(id);
  Stream<Set<String>> _watchAutomaticOutboxGatewayIds() =>
      _outboxStore.watchAutomaticOutboxGatewayIds();
  Future<HermesOutboxClaimBatch> _claimEligibleOutboxAttempts(
    String gatewayId, {
    required int maxAttempts,
    required Set<String> excludedChannelIds,
  }) => _outboxStore.claimEligibleOutboxAttempts(
    gatewayId,
    maxAttempts: maxAttempts,
    excludedChannelIds: excludedChannelIds,
  );
  Future<HermesOutboxClaimBatch> _claimObservedOutboxAttempts(
    String gatewayId, {
    required int maxAttempts,
    required Set<String> excludedChannelIds,
  }) async {
    final batch = await _claimEligibleOutboxAttempts(
      gatewayId,
      maxAttempts: maxAttempts,
      excludedChannelIds: excludedChannelIds,
    );
    for (final attempt in batch.attempts) {
      _analyticsSendClaims[attempt.outboxId] = attempt;
    }
    return batch;
  }

  Future<bool> _finishOutboxAttempt(
    HermesOutboxAttemptFence fence,
    HermesOutboxOutcome outcome,
  ) => _outboxStore.finishOutboxAttempt(fence, outcome);
  Future<bool> _releaseUnsentOutboxAttempt(HermesOutboxAttemptFence fence) =>
      _outboxStore.releaseUnsentOutboxAttempt(fence);
  Future<void> _resumeWaitingOutbox(String gatewayId) =>
      _outboxStore.resumeWaitingOutbox(gatewayId);
  Future<void> _recoverInterruptedOutbox() =>
      _outboxStore.recoverInterruptedOutbox();
  Future<void> _retryMessage(int id) => _outboxStore.retryMessage(id);
  Future<void> _cancelMessage(int id) => _outboxStore.cancelMessage(id);
  Future<HermesQueuedText> _sendMessageAgainAsNew(int id) =>
      _outboxStore.sendMessageAgainAsNew(id);
  Future<void> _touchConversationForLocalQueue(int id, DateTime now) =>
      _outboxStore.touchConversationForLocalQueue(id, now);
  Future<HermesOutboxActionRecord> _outboxForLocalMessage(int id) =>
      _outboxStore.outboxForLocalMessage(id);
  Future<void> _requireQueueableOutboxAction(HermesOutboxActionRecord record) =>
      _outboxStore.requireQueueableOutboxAction(record);
}

/// A capacity refusal during protocol setup blocks even unclaimed local sends.
extension HermesMailboxOutboxCapacity on DriftHermesMessengerRepository {
  Future<void> deferMailboxFullOutbox(String gatewayId, DateTime retryAt) =>
      _outboxStore.deferMailboxFullOutbox(gatewayId, retryAt);
}

/// A pending encrypted membership change holds sends until recovery settles.
extension HermesEncryptedOutboxHolds on DriftHermesMessengerRepository {
  /// Observes due sends held by the current encrypted device change.
  Future<void> observeEncryptedDeviceChangeHold(String gatewayId) =>
      observeOutboxHolds(
        gatewayId: gatewayId,
        pumpGate: (_, _) => HermesOutboxHoldGate.recoveryBlocked,
      );
}

mixin _DriftHermesOutboxHolds implements HermesOutboxHoldDiagnostics {
  HermesOutboxStore get _outboxStore;

  @override
  Future<void> observeOutboxHolds({
    HermesOutboxHoldGate? Function(String, String)? pumpGate,
    bool legacyPump = false,
    String? gatewayId,
    Set<String> excludedChannelIds = const {},
    int? maxAttempts,
  }) => _outboxStore.observeOutboxHolds(
    pumpGate: pumpGate,
    legacyPump: legacyPump,
    gatewayId: gatewayId,
  );
}
