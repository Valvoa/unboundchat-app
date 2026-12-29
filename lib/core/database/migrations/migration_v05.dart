// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';
import '../database.dart';
import 'migration_guards.dart';

Future<void> migrateToV5(Migrator m, AppDatabase db) async {
  // Migration from version 4 to 5: Add system prompts table and conversation reference
  await createTableIfMissing(m, db, db.systemPrompts);
  await addColumnIfMissing(
    m,
    db,
    db.conversations,
    db.conversations.systemPromptId,
  );
  // Insert built-in prompts for existing users
  final changesBefore = await _readTotalChanges(db);
  await db.insertBuiltInPrompts();
  final changesAfter = await _readTotalChanges(db);
  AppLogger.instance.event(
    LogEvents.storageSchemaMigrationProgress,
    fields: migrationProgressFields(
      fromVersion: 4,
      toVersion: 5,
      step: 'built_in_prompts',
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
