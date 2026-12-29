// SPDX-License-Identifier: MIT
part of 'drift_hermes_messenger_repository.dart';

extension HermesCrashDecisions on DriftHermesMessengerRepository {
  Future<({HermesConversationAddress address, String requestId})>
  prepareCrashDiscard(int localMessageId) =>
      _outboxStore.prepareCrashDiscard(localMessageId);

  Future<void> finishCrashDiscard(int localMessageId) =>
      _outboxStore.finishCrashDiscard(localMessageId);
}
