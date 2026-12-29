// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../database.dart';

/// Migration from version 36 to 37: agent runs can belong to a delegated
/// parent run. The nullable self-reference preserves existing top-level runs.
Future<void> migrateToV37(Migrator m, AppDatabase db) async {
  if (!await db.tableExists('agent_runs')) return;

  if (!await db.columnExists('agent_runs', 'parent_run_id')) {
    await m.addColumn(db.agentRuns, db.agentRuns.parentRunId);
  }
}
