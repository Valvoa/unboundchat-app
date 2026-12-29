// SPDX-License-Identifier: MIT
part of 'drift_hermes_messenger_repository.dart';

/// Looks up durable prompt identity for authenticated late acceptance receipts.
extension HermesPromptAnswerReceipts on DriftHermesMessengerRepository {
  Future<void> Function(int, HermesRemoteEvent)
  get _applyHermesEventProjections =>
      _interactiveStore.applyHermesEventProjections;

  /// Repairs only an invalidated prompt from an authenticated historical page.
  /// Receive/ACK receipts stay owned by the normal catch-up path.
  Future<bool> applyOutdatedPromptRefresh(
    HermesPromptAnswerAttempt attempt,
    HermesRemoteEvent event,
  ) => _interactiveStore.applyOutdatedPromptRefresh(attempt, event);

  Future<HermesPromptAnswerAttempt?> loadPendingPromptAnswerReceipt({
    required String gatewayId,
    required String promptMessageId,
  }) => _interactiveStore.loadPendingPromptAnswerReceipt(
    gatewayId: gatewayId,
    promptMessageId: promptMessageId,
  );
}
