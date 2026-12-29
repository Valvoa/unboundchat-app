// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';
import '../database.dart';
import 'migration_guards.dart';

/// Migration from version 34 to 35: drop the four deprecated skill-toggle
/// columns from system_prompts (toolsEnabled v20; webSearchToolEnabled,
/// taskManagerEnabled, calculatorEnabled v24; all deprecated in v32 when
/// chat skills moved to AgentChatSettings).
///
/// The one-time AgentChatSettings fold reads the default prompt's
/// toolsEnabled/taskManagerEnabled values, but it runs in the app after
/// migrations complete — so the values it needs are stashed into
/// LegacyMigrationStash BEFORE the columns are dropped. The fold consumes
/// and deletes the stash rows. Fresh installs never write the stash.
Future<void> migrateToV35(Migrator m, AppDatabase db) async {
  await createTableIfMissing(m, db, db.legacyMigrationStash);

  // Partial databases (test fixtures, interrupted installs) may lack the
  // table entirely; the ladder's style is idempotent, guarded steps.
  if (!await db.tableExists('system_prompts')) return;
  final rowCount = await db
      .customSelect('SELECT COUNT(*) AS row_count FROM system_prompts')
      .getSingle();

  // Stash the default prompt's folded flags (matches
  // SystemPromptRepository.getDefaultPrompt: WHERE is_default = 1).
  // Guarded on column existence: a fresh-but-unversioned or partially
  // migrated database may lack the legacy columns entirely.
  if (await db.columnExists('system_prompts', 'tools_enabled')) {
    await db.customStatement('''
      INSERT OR REPLACE INTO legacy_migration_stash (stash_key, stash_value)
      SELECT 'system_prompts.tools_enabled',
             CASE WHEN tools_enabled = 1 THEN '1' ELSE '0' END
      FROM system_prompts WHERE is_default = 1 LIMIT 1
    ''');
  }
  if (await db.columnExists('system_prompts', 'task_manager_enabled')) {
    await db.customStatement('''
      INSERT OR REPLACE INTO legacy_migration_stash (stash_key, stash_value)
      SELECT 'system_prompts.task_manager_enabled',
             CASE WHEN task_manager_enabled = 1 THEN '1' ELSE '0' END
      FROM system_prompts WHERE is_default = 1 LIMIT 1
    ''');
  }

  // Rebuild system_prompts from the current Dart schema, which no longer
  // carries the four deprecated columns. When an old database skips directly
  // to a newer app, the current Dart table can also contain columns introduced
  // by later migration steps (for example default_model_key in v38). Tell
  // Drift those columns are new so it uses their SQL defaults instead of
  // trying to SELECT columns that do not exist in the v34 source table.
  final existingColumns = {
    for (final row
        in await db
            .customSelect(
              "SELECT name FROM pragma_table_info('system_prompts')",
            )
            .get())
      row.read<String>('name'),
  };
  final laterColumns = db.systemPrompts.$columns
      .where((column) => !existingColumns.contains(column.$name))
      .toList();

  // Shared columns are copied; deprecated columns are discarded (already
  // stashed above); later columns receive their declared SQL defaults.
  await m.alterTable(
    TableMigration(db.systemPrompts, newColumns: laterColumns),
  );
  AppLogger.instance.event(
    LogEvents.storageSchemaMigrationProgress,
    fields: migrationProgressFields(
      fromVersion: 34,
      toVersion: 35,
      step: 'system_prompts_rebuild',
      rowCount: rowCount.read<int>('row_count'),
      tableCount: 1,
    ),
  );
}
