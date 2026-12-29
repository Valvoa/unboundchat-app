// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';
import '../database.dart';

Future<void> migrateToV22(Migrator m, AppDatabase db) async {
  final changesBefore = await _readTotalChanges(db);
  // Migration from version 21 to 22: Add builtInKey column + 8 new
  // built-in prompts
  // builtInKey is a stable identifier that survives user renames and
  // enables reset-to-default.
  // 1. Add the new column
  if (!await db.columnExists('system_prompts', 'built_in_key')) {
    await m.addColumn(db.systemPrompts, db.systemPrompts.builtInKey);
  }

  // 2. Backfill keys for existing 6 built-in prompts
  // Match by icon + isBuiltIn (robust to user renames)
  const iconToKey = {
    '🤖': 'assistant',
    '💻': 'coder',
    '✍️': 'writer',
    '🌐': 'translator',
    '🎭': 'roleplay',
    '📚': 'tutor',
  };
  for (final entry in iconToKey.entries) {
    await db.customStatement(
      'UPDATE system_prompts '
      "SET built_in_key = '${entry.value}' "
      'WHERE is_built_in = 1 '
      "AND icon = '${entry.key}' "
      'AND built_in_key IS NULL',
    );
  }

  // 3. Insert new 8 built-in prompts
  await db.insertBuiltInPrompts();
  final changesAfter = await _readTotalChanges(db);
  AppLogger.instance.event(
    LogEvents.storageSchemaMigrationProgress,
    fields: migrationProgressFields(
      fromVersion: 21,
      toVersion: 22,
      step: 'built_in_prompt_backfill',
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
