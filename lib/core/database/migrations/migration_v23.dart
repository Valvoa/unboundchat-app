// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';
import '../database.dart';

Future<void> migrateToV23(Migrator m, AppDatabase db) async {
  // Migration from version 22 to 23: Add cost_events table
  // Append-only ledger of API costs that survives message/conversation
  // deletion. Backfills from existing messages (including soft-deleted).
  // 1. Create cost_events table
  if (!await db.tableExists('cost_events')) {
    await m.createTable(db.costEvents);
  }

  // 2. Create indexes for efficient querying
  await db.customStatement('''
    CREATE INDEX IF NOT EXISTS idx_cost_events_created
    ON cost_events (created_at)
  ''');
  await db.customStatement('''
    CREATE INDEX IF NOT EXISTS idx_cost_events_conversation
    ON cost_events (conversation_sync_id)
    WHERE conversation_sync_id IS NOT NULL
  ''');
  await db.customStatement('''
    CREATE INDEX IF NOT EXISTS idx_cost_events_api_key
    ON cost_events (api_key_hash, created_at)
  ''');
  await db.customStatement('''
    CREATE UNIQUE INDEX IF NOT EXISTS idx_cost_events_sync_id
    ON cost_events (sync_id) WHERE sync_id IS NOT NULL
  ''');

  // 3. Backfill from existing messages — NO is_deleted filter
  // to capture ALL historical costs including deleted messages
  // The INSERT is atomic: any migrated row proves the whole backfill already
  // committed, even if an old build died before stamping user_version. Do not
  // deduplicate by message or cost: separate charges and deleted-source history
  // must survive unchanged, including rows with null sync IDs.
  final rowsBackfilled = await db.customUpdate('''
    INSERT INTO cost_events (
      created_at, conversation_sync_id, message_sync_id,
      api_key_hash, model_id, cost, search_cost,
      prompt_tokens, completion_tokens, generation_id,
      pending_sync
    )
    SELECT
      m.created_at,
      c.sync_id,
      m.sync_id,
      'migrated',
      COALESCE(m.model_id, 'unknown'),
      m.cost,
      m.search_cost,
      m.prompt_tokens,
      m.completion_tokens,
      m.generation_id,
      1
    FROM messages m
    LEFT JOIN conversations c ON m.conversation_id = c.id
    WHERE m.cost IS NOT NULL AND m.cost > 0
      AND NOT EXISTS (
        SELECT 1 FROM cost_events WHERE api_key_hash = 'migrated'
      )
  ''');
  AppLogger.instance.event(
    LogEvents.storageSchemaMigrationProgress,
    fields: migrationProgressFields(
      fromVersion: 22,
      toVersion: 23,
      step: 'cost_events_backfill',
      rowCount: rowsBackfilled,
    ),
  );
}
