// SPDX-License-Identifier: MIT
part of 'drift_hermes_messenger_repository.dart';

extension HermesVerifiedEngineSnapshots on DriftHermesMessengerRepository {
  /// Call only with the binding's authenticated profile.
  Future<void> recordVerifiedAgentProfile(
    String gatewayId,
    AgentProfile profile,
  ) => _e2eStore.recordVerifiedAgentProfile(gatewayId, profile);

  Value<String?> _engineSnapshotSettings(String gatewayId) =>
      _e2eStore.engineSnapshotSettings(gatewayId);
}
