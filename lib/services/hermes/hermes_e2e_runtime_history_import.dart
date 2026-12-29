// SPDX-License-Identifier: MIT
part of 'hermes_e2e_runtime.dart';

/// No auto-import on startup: the owner selects sessions, then advances pages.
extension HermesE2eHistoryImports on HermesE2eRuntime {
  /// Discovers one bounded page without importing any transcript.
  Future<Map<String, dynamic>> listHistory(
    String gatewayId, {
    String after = '',
    int limit = 20,
  }) => _historyImports.listHistory(gatewayId, after: after, limit: limit);

  /// Keep [job] for retries. Each selected session gets its own job.
  Future<Map<String, dynamic>> beginHistoryImport(
    String gatewayId, {
    required String session,
    required String job,
    String? run,
    int? runTotal,
  }) => _historyImports.beginHistoryImport(
    gatewayId,
    session: session,
    job: job,
    run: run,
    runTotal: runTotal,
  );

  /// Advances only from this partition's atomically saved checkpoint.
  Future<Map<String, dynamic>> nextHistoryImportPage(
    String gatewayId,
    int conversationId,
  ) => _historyImports.nextHistoryImportPage(gatewayId, conversationId);

  /// Sends an explicit extension command; cancellation retains imported rows.
  Future<Map<String, dynamic>> historyImportRequest(
    String gatewayId,
    Map<String, dynamic> body, {
    String? run,
    int? runTotal,
  }) => _historyImports.historyImportRequest(
    gatewayId,
    body,
    run: run,
    runTotal: runTotal,
  );
}
