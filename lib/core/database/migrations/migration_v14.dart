// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';
import '../database.dart';

Future<void> migrateToV14(Migrator m, AppDatabase db) async {
  // Migration from version 13 to 14: Nuclear fix for SyncState duplicates
  // Previous migrations had complex queries that may have failed silently.
  // This simply clears the table and forces a full resync - most reliable fix.
  // Clear ALL sync_state rows - they will be repopulated on next sync
  final rowsRemoved = await db.customUpdate('DELETE FROM sync_state');

  // Ensure the unique index exists
  await db.customStatement('''
    DROP INDEX IF EXISTS sync_state_entity_type_unique
  ''');
  await db.customStatement('''
    CREATE UNIQUE INDEX sync_state_entity_type_unique
    ON sync_state (entity_type)
  ''');
  AppLogger.instance.event(
    LogEvents.storageSchemaMigrationProgress,
    fields: migrationProgressFields(
      fromVersion: 13,
      toVersion: 14,
      step: 'sync_state_reset',
      rowCount: rowsRemoved,
    ),
  );
}
