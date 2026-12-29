// SPDX-License-Identifier: MIT
part of 'drift_hermes_messenger_repository.dart';

/// Read-only notification fallback for the current E2E repository owner.
extension HermesE2eNavigationLookup on DriftHermesMessengerRepository {
  /// Mailbox cursors identify envelopes, not application event sequences.
  /// Until that association is durable, notification routing uses local activity.
  Future<int?> findLatestE2eConversationId(String gatewayId) =>
      _inboundStore.findLatestE2eConversationId(gatewayId);
}
