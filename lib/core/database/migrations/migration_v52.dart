// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../database.dart';

/// Migration from version 51 to 52: stable persona sync identities.
///
/// Names can change and deleted personas must eventually converge across
/// devices. Add identity, revision and tombstone state without changing any
/// repository behavior yet. Guards allow interrupted upgrades to be replayed.
Future<void> migrateToV52(Migrator m, AppDatabase db) async {
  if (!await db.tableExists('system_prompts')) return;

  for (final column in const {
    'sync_id': 'TEXT',
    'local_revision': 'INTEGER NOT NULL DEFAULT 0',
    'pending_sync': 'INTEGER NOT NULL DEFAULT 0',
    'is_deleted': 'INTEGER NOT NULL DEFAULT 0',
  }.entries) {
    if (!await db.columnExists('system_prompts', column.key)) {
      await db.customStatement(
        'ALTER TABLE system_prompts ADD COLUMN ${column.key} ${column.value}',
      );
    }
  }
  await db.backfillSystemPromptSyncIds();
}
