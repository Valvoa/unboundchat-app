// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../database.dart';

/// Add the device-local approval record; it is deliberately absent from sync.
Future<void> migrateToV54(Migrator m, AppDatabase db) async {
  if (!await db.tableExists(db.agentPermissionPauses.actualTableName)) {
    await m.createTable(db.agentPermissionPauses);
  }
  // Some legacy databases did not contain agent runs at this migration step.
  if (await db.tableExists(db.agentRuns.actualTableName)) {
    await createAgentPauseTerminalCleanupTrigger(db);
  }
}

/// Sync may settle a run through Drift directly, so cleanup lives in SQLite.
Future<void> createAgentPauseTerminalCleanupTrigger(AppDatabase db) =>
    db.customStatement('''
CREATE TRIGGER IF NOT EXISTS agent_pause_delete_on_terminal
AFTER UPDATE OF status ON agent_runs
WHEN NEW.status IN ('completed', 'failed', 'cancelled')
BEGIN
  DELETE FROM agent_permission_pauses WHERE run_id = NEW.id;
END
''');
