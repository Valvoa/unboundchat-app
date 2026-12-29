// SPDX-License-Identifier: MIT
part of 'drift_hermes_messenger_repository.dart';

/// Test seam for independently advancing elapsed time and wall metadata.
extension HermesOutboxElapsedTesting on DriftHermesMessengerRepository {
  @visibleForTesting
  void setOutboxElapsedForTesting(Duration Function() elapsed) =>
      _outboxStore.setOutboxElapsedForTesting(elapsed);
}
