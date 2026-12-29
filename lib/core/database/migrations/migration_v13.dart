// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';
import '../database.dart';

Future<void> migrateToV13(Migrator m, AppDatabase db) async {
  // Migration from version 12 to 13: Fix SyncState cleanup - keep MAX(last_sync_at) not MAX(id)
  // The v12 migration kept MAX(id) which may have old timestamps
  // This re-cleans and keeps the row with the most recent last_sync_at
  // SQLite approach: For each entity_type, keep only the row with MAX(last_sync_at)
  // First, drop the unique index if it exists (to allow duplicates during fix)
  await db.customStatement('''
    DROP INDEX IF EXISTS sync_state_entity_type_unique
  ''');

  // For each entity_type, keep the row with MAX(last_sync_at)
  // This works by selecting ids where last_sync_at equals the max for that entity_type
  // If multiple rows have same max, we keep the one with highest id
  final rowsRemoved = await db.customUpdate('''
    DELETE FROM sync_state
    WHERE id NOT IN (
      SELECT s1.id
      FROM sync_state s1
      INNER JOIN (
        SELECT entity_type, MAX(COALESCE(last_sync_at, '1970-01-01')) as max_sync
        FROM sync_state
        GROUP BY entity_type
      ) s2 ON s1.entity_type = s2.entity_type
          AND COALESCE(s1.last_sync_at, '1970-01-01') = s2.max_sync
      GROUP BY s1.entity_type
      HAVING s1.id = MAX(s1.id)
    )
  ''');

  // Re-create the unique index
  await db.customStatement('''
    CREATE UNIQUE INDEX IF NOT EXISTS sync_state_entity_type_unique
    ON sync_state (entity_type)
  ''');
  AppLogger.instance.event(
    LogEvents.storageSchemaMigrationProgress,
    fields: migrationProgressFields(
      fromVersion: 12,
      toVersion: 13,
      step: 'sync_state_deduplication',
      rowCount: rowsRemoved,
    ),
  );
}
