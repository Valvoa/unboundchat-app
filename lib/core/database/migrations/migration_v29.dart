// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';
import '../database.dart';

Future<void> migrateToV29(Migrator m, AppDatabase db) async {
  final changesBefore = await _readTotalChanges(db);
  // Migration from version 28 to 29: Persist whether a conversation
  // runs in Agent Mode. Backfill from existing agent runs and from the
  // request metadata written by Agent Mode messages.
  if (!await db.columnExists('conversations', 'is_agentic')) {
    await m.addColumn(db.conversations, db.conversations.isAgentic);
  }
  await db.backfillAgenticConversations();
  await db.repairAgenticPlaceholderTitles();
  final changesAfter = await _readTotalChanges(db);
  AppLogger.instance.event(
    LogEvents.storageSchemaMigrationProgress,
    fields: migrationProgressFields(
      fromVersion: 28,
      toVersion: 29,
      step: 'agentic_conversation_backfill',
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
