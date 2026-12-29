// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../database.dart';

Future<void> migrateToV24(Migrator m, AppDatabase db) async {
  // Migration from version 23 to 24: Add skill toggle columns
  // Three new boolean columns on system_prompts for granular
  // skill control (web search, task manager, calculator).
  // Raw SQL: these columns were dropped from the Dart schema in v35;
  // the generated column objects no longer exist. The v35 step later
  // removes them again for this upgrade path.
  if (!await db.columnExists('system_prompts', 'web_search_tool_enabled')) {
    await db.customStatement(
      'ALTER TABLE system_prompts ADD COLUMN web_search_tool_enabled INTEGER '
      'NOT NULL DEFAULT 0',
    );
  }
  if (!await db.columnExists('system_prompts', 'task_manager_enabled')) {
    await db.customStatement(
      'ALTER TABLE system_prompts ADD COLUMN task_manager_enabled INTEGER '
      'NOT NULL DEFAULT 0',
    );
  }
  if (!await db.columnExists('system_prompts', 'calculator_enabled')) {
    await db.customStatement(
      'ALTER TABLE system_prompts ADD COLUMN calculator_enabled INTEGER '
      'NOT NULL DEFAULT 0',
    );
  }
}
