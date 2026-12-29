// SPDX-License-Identifier: MIT
part of 'drift_hermes_messenger_repository.dart';

/// Import commits are separate from the live relay receive/ACK cursor.
extension HermesHistoryImportRepository on DriftHermesMessengerRepository {
  /// Apply only a connector-authenticated history_import_v1 result.
  Future<int> applyHistoryImport(
    String gatewayId,
    Map<String, dynamic> result, {
    String? run,
    int? runTotal,
  }) => _e2eStore.applyHistoryImport(
    gatewayId,
    result,
    run: run,
    runTotal: runTotal,
  );

  /// The checkpoint is stored in the same transaction as the historical text.
  Future<Map<String, dynamic>?> historyImportCheckpoint(int conversationId) =>
      _e2eStore.historyImportCheckpoint(conversationId);

  /// Local-only recovery inventory, scoped to one gateway and partition.
  Future<List<Map<String, dynamic>>> historyImportCheckpoints(
    String gatewayId,
  ) => _e2eStore.historyImportCheckpoints(gatewayId);
}
