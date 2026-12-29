// SPDX-License-Identifier: MIT
part of 'drift_hermes_messenger_repository.dart';

/// Starts background icon repair on the existing partition-owned worker.
extension HermesConversationIconBackfill on DriftHermesMessengerRepository {
  /// The provider admits this only while its captured partition is ready.
  Future<void> backfillConversationIcons({bool Function()? callerIsCurrent}) =>
      _e2eStore.backfillConversationIcons(callerIsCurrent: callerIsCurrent);
}
