// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';
import '../database.dart';

Future<void> migrateToV12(Migrator m, AppDatabase db) async {
  // Migration from version 11 to 12: Fix SyncState table - add unique constraint
  // Delete duplicate rows, keeping only the one with the MAX(id) per entityType
  // NOTE: This was buggy - MAX(id) doesn't mean MAX(last_sync_at)
  // Migration 13 below fixes this properly
  final rowsRemoved = await db.customUpdate('''
    DELETE FROM sync_state
    WHERE id NOT IN (
      SELECT MAX(id)
      FROM sync_state
      GROUP BY entity_type
    )
  ''');
  // Add unique index on entity_type (Drift doesn't auto-migrate indexes)
  await db.customStatement('''
    CREATE UNIQUE INDEX IF NOT EXISTS sync_state_entity_type_unique
    ON sync_state (entity_type)
  ''');
  AppLogger.instance.event(
    LogEvents.storageSchemaMigrationProgress,
    fields: migrationProgressFields(
      fromVersion: 11,
      toVersion: 12,
      step: 'sync_state_deduplication',
      rowCount: rowsRemoved,
    ),
  );
}
