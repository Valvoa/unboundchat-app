// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';
import '../database.dart';

/// Migration from version 38 to 39 (P136 sync correctness): pending mutable
/// writes retain the server revision they were based on, while a durable
/// attempt marker distinguishes safe never-written creates from ambiguous
/// remote commits. Existing queue bases remain unknown deliberately and are
/// reconciled against the server before reuse.
Future<void> migrateToV39(Migrator m, AppDatabase db) async {
  if (!await db.tableExists('sync_queue')) return;

  var rowsMigrated = 0;
  if (!await db.columnExists('sync_queue', 'base_revision')) {
    await m.addColumn(db.syncQueue, db.syncQueue.baseRevision);
  }
  if (!await db.columnExists('sync_queue', 'has_attempted_write')) {
    await m.addColumn(db.syncQueue, db.syncQueue.hasAttemptedWrite);
    rowsMigrated += await db.customUpdate(
      'UPDATE sync_queue SET has_attempted_write = 1',
    );
  }
  final repaired = await _repairOrphanedPendingSyncRows(db);
  rowsMigrated += repaired.rowCount;
  AppLogger.instance.event(
    LogEvents.storageSchemaMigrationProgress,
    fields: migrationProgressFields(
      fromVersion: 38,
      toVersion: 39,
      step: 'sync_queue_backfill',
      rowCount: rowsMigrated,
      tableCount: repaired.tableCount,
    ),
  );
}

Future<({int rowCount, int tableCount})> _repairOrphanedPendingSyncRows(
  AppDatabase db,
) async {
  const entities = <({String table, String type})>[
    (table: 'folders', type: 'folder'),
    (table: 'conversations', type: 'conversation'),
    (table: 'messages', type: 'message'),
    (table: 'tool_data', type: 'tool_data'),
    (table: 'agent_memories', type: 'agent_memory'),
  ];
  var rowCount = 0;
  var tableCount = 0;
  for (final entity in entities) {
    if (!await db.tableExists(entity.table)) continue;
    tableCount += 1;
    rowCount += await db.customUpdate('''
      INSERT INTO sync_queue (
        entity_type,
        entity_id,
        sync_id,
        operation,
        base_revision,
        has_attempted_write
      )
      SELECT
        '${entity.type}',
        source.id,
        source.sync_id,
        CASE
          WHEN source.is_deleted = 1 THEN 'delete'
          WHEN source.sync_id IS NULL THEN 'create'
          ELSE 'update'
        END,
        NULL,
        CASE
          WHEN source.is_deleted = 0 AND source.sync_id IS NULL THEN 0
          ELSE 1
        END
      FROM ${entity.table} AS source
      WHERE source.pending_sync = 1
        AND NOT EXISTS (
          SELECT 1
          FROM sync_queue
          WHERE entity_type = '${entity.type}' AND entity_id = source.id
        )
    ''');
  }
  return (rowCount: rowCount, tableCount: tableCount);
}
