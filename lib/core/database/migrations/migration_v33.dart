// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';
import '../database.dart';

Future<void> migrateToV33(Migrator m, AppDatabase db) async {
  final changesBefore = await _readTotalChanges(db);
  // Migration from version 32 to 33: AgentMemories becomes syncable
  // (the ToolData "persistent memory" store was consolidated into it).
  // Add the per-row sync columns; the one-time ToolData -> AgentMemories
  // data backfill runs via _migrateToolDataToAgentMemories() below.
  if (await db.tableExists('agent_memories')) {
    if (!await db.columnExists('agent_memories', 'sync_id')) {
      await m.addColumn(db.agentMemories, db.agentMemories.syncId);
    }
    if (!await db.columnExists('agent_memories', 'local_revision')) {
      await m.addColumn(db.agentMemories, db.agentMemories.localRevision);
    }
    if (!await db.columnExists('agent_memories', 'pending_sync')) {
      await m.addColumn(db.agentMemories, db.agentMemories.pendingSync);
    }
  }
  await db.migrateToolDataToAgentMemories();
  final changesAfter = await _readTotalChanges(db);
  AppLogger.instance.event(
    LogEvents.storageSchemaMigrationProgress,
    fields: migrationProgressFields(
      fromVersion: 32,
      toVersion: 33,
      step: 'agent_memory_backfill',
      rowCount: changesAfter - changesBefore,
    ),
  );
}

Future<int> _readTotalChanges(AppDatabase db) async {
  final row = await db
      .customSelect('SELECT total_changes() AS row_count')
      .getSingle();
  return row.read<int>('row_count');
}
