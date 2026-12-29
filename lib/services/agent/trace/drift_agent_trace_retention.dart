// SPDX-License-Identifier: MIT
import '../../../core/database/database.dart';

/// Whole-run age and size eviction. Open runs are pinned by the writer.
final class AgentTraceRetention {
  /// Uses exact JSON byte counts, rather than SQLite file allocation sizes.
  const AgentTraceRetention(this.db, {required this.maxBytes});

  /// Database partition that owns the trace payloads.
  final AppDatabase db;

  /// Total stored payload budget.
  final int maxBytes;

  /// Removes expired closed runs and then the oldest closed runs over quota.
  Future<void> prune({
    required Set<String> openRuns,
    required DateTime now,
    required bool checkAge,
    int reserveBytes = 0,
  }) async {
    final runs = await db
        .customSelect(
          'SELECT run_id, MIN(at) AS started, SUM(bytes) AS size '
          'FROM agent_trace_records GROUP BY run_id ORDER BY started, run_id',
        )
        .get();
    var total = runs.fold(0, (sum, row) => sum + row.read<int>('size'));
    final cutoff = now.subtract(const Duration(days: 14));
    for (final run in runs) {
      final id = run.read<String>('run_id');
      if (openRuns.contains(id)) continue;
      final expired =
          checkAge &&
          DateTime.fromMillisecondsSinceEpoch(
            run.read<int>('started') * 1000,
            isUtc: true,
          ).isBefore(cutoff);
      if (!expired && total <= maxBytes - reserveBytes) continue;
      await (db.delete(
        db.agentTraceRecords,
      )..where((row) => row.runId.equals(id))).go();
      total -= run.read<int>('size');
    }
  }
}
