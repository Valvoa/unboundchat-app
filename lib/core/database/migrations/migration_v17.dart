// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';
import '../database.dart';

Future<void> migrateToV17(Migrator m, AppDatabase db) async {
  final changesBefore = await _readTotalChanges(db);
  // Genuine pre-v17 databases have no sync-id lookup index yet. The
  // correlated loser/winner queries must be indexed before deduplication;
  // the partial unique indexes replace these migration-local lookups below.
  for (final table in ['folders', 'conversations', 'messages', 'attachments']) {
    final columns = table == 'attachments'
        ? 'sync_id, id DESC'
        : 'sync_id, local_revision DESC, id DESC';
    await db.customStatement(
      'CREATE INDEX IF NOT EXISTS v17_${table}_sync_lookup '
      'ON $table ($columns) WHERE sync_id IS NOT NULL',
    );
  }
  // Migration from version 16 to 17: Fix duplicate syncId bug
  // Adds partial unique indexes to prevent duplicate syncIds (which cause
  // "Bad state: Too many elements" errors in getSingleOrNull queries).
  // Uses partial indexes (WHERE sync_id IS NOT NULL) to allow multiple NULLs.
  // === FOLDERS: Dedupe and add unique index ===
  // Keep the row with highest local_revision for each sync_id
  await db.customStatement('''
    UPDATE conversations
    SET folder_id = (
      SELECT winner.id
      FROM folders loser
      JOIN folders winner ON winner.sync_id = loser.sync_id
      WHERE loser.id = conversations.folder_id
      ORDER BY winner.local_revision DESC, winner.id DESC
      LIMIT 1
    )
    WHERE folder_id IN (
      SELECT f1.id FROM folders f1
      WHERE f1.sync_id IS NOT NULL
        AND EXISTS (
          SELECT 1 FROM folders f2
          WHERE f2.sync_id = f1.sync_id
            AND (f2.local_revision > f1.local_revision
                 OR (f2.local_revision = f1.local_revision AND f2.id > f1.id))
        )
    )
  ''');
  await db.customStatement('''
    UPDATE sync_queue
    SET entity_id = (
      SELECT winner.id
      FROM folders loser
      JOIN folders winner ON winner.sync_id = loser.sync_id
      WHERE loser.id = sync_queue.entity_id
      ORDER BY winner.local_revision DESC, winner.id DESC
      LIMIT 1
    )
    WHERE entity_type = 'folder' AND entity_id IN (
      SELECT f1.id FROM folders f1
      WHERE f1.sync_id IS NOT NULL
        AND EXISTS (
          SELECT 1 FROM folders f2
          WHERE f2.sync_id = f1.sync_id
            AND (f2.local_revision > f1.local_revision
                 OR (f2.local_revision = f1.local_revision AND f2.id > f1.id))
        )
    )
  ''');
  await db.customStatement('''
    DELETE FROM folders WHERE id IN (
      SELECT f1.id FROM folders f1
      WHERE f1.sync_id IS NOT NULL
        AND EXISTS (
          SELECT 1 FROM folders f2
          WHERE f2.sync_id = f1.sync_id
            AND (f2.local_revision > f1.local_revision
                 OR (f2.local_revision = f1.local_revision AND f2.id > f1.id))
        )
    )
  ''');
  await db.customStatement('''
    CREATE UNIQUE INDEX IF NOT EXISTS folders_sync_id_unique
    ON folders (sync_id) WHERE sync_id IS NOT NULL
  ''');

  // === CONVERSATIONS: Dedupe and add unique index ===
  await db.customStatement('''
    UPDATE messages
    SET conversation_id = (
      SELECT winner.id
      FROM conversations loser
      JOIN conversations winner ON winner.sync_id = loser.sync_id
      WHERE loser.id = messages.conversation_id
      ORDER BY winner.local_revision DESC, winner.id DESC
      LIMIT 1
    )
    WHERE conversation_id IN (
      SELECT c1.id FROM conversations c1
      WHERE c1.sync_id IS NOT NULL
        AND EXISTS (
          SELECT 1 FROM conversations c2
          WHERE c2.sync_id = c1.sync_id
            AND (c2.local_revision > c1.local_revision
                 OR (c2.local_revision = c1.local_revision AND c2.id > c1.id))
        )
    )
  ''');
  await db.customStatement('''
    UPDATE sync_queue
    SET entity_id = (
      SELECT winner.id
      FROM conversations loser
      JOIN conversations winner ON winner.sync_id = loser.sync_id
      WHERE loser.id = sync_queue.entity_id
      ORDER BY winner.local_revision DESC, winner.id DESC
      LIMIT 1
    )
    WHERE entity_type = 'conversation' AND entity_id IN (
      SELECT c1.id FROM conversations c1
      WHERE c1.sync_id IS NOT NULL
        AND EXISTS (
          SELECT 1 FROM conversations c2
          WHERE c2.sync_id = c1.sync_id
            AND (c2.local_revision > c1.local_revision
                 OR (c2.local_revision = c1.local_revision AND c2.id > c1.id))
        )
    )
  ''');
  await db.customStatement('''
    DELETE FROM conversations WHERE id IN (
      SELECT c1.id FROM conversations c1
      WHERE c1.sync_id IS NOT NULL
        AND EXISTS (
          SELECT 1 FROM conversations c2
          WHERE c2.sync_id = c1.sync_id
            AND (c2.local_revision > c1.local_revision
                 OR (c2.local_revision = c1.local_revision AND c2.id > c1.id))
        )
    )
  ''');
  await db.customStatement('''
    CREATE UNIQUE INDEX IF NOT EXISTS conversations_sync_id_unique
    ON conversations (sync_id) WHERE sync_id IS NOT NULL
  ''');

  // === MESSAGES: Dedupe and add unique index ===
  for (final table in ['attachments', 'citations', 'search_images']) {
    await db.customStatement('''
      UPDATE $table
      SET message_id = (
        SELECT winner.id
        FROM messages loser
        JOIN messages winner ON winner.sync_id = loser.sync_id
        WHERE loser.id = $table.message_id
        ORDER BY winner.local_revision DESC, winner.id DESC
        LIMIT 1
      )
      WHERE message_id IN (
        SELECT m1.id FROM messages m1
        WHERE m1.sync_id IS NOT NULL
          AND EXISTS (
            SELECT 1 FROM messages m2
            WHERE m2.sync_id = m1.sync_id
              AND (m2.local_revision > m1.local_revision
                   OR (m2.local_revision = m1.local_revision AND m2.id > m1.id))
          )
      )
    ''');
  }
  await db.customStatement('''
    UPDATE sync_queue
    SET entity_id = (
      SELECT winner.id
      FROM messages loser
      JOIN messages winner ON winner.sync_id = loser.sync_id
      WHERE loser.id = sync_queue.entity_id
      ORDER BY winner.local_revision DESC, winner.id DESC
      LIMIT 1
    )
    WHERE entity_type = 'message' AND entity_id IN (
      SELECT m1.id FROM messages m1
      WHERE m1.sync_id IS NOT NULL
        AND EXISTS (
          SELECT 1 FROM messages m2
          WHERE m2.sync_id = m1.sync_id
            AND (m2.local_revision > m1.local_revision
                 OR (m2.local_revision = m1.local_revision AND m2.id > m1.id))
        )
    )
  ''');
  await db.customStatement('''
    DELETE FROM messages WHERE id IN (
      SELECT m1.id FROM messages m1
      WHERE m1.sync_id IS NOT NULL
        AND EXISTS (
          SELECT 1 FROM messages m2
          WHERE m2.sync_id = m1.sync_id
            AND (m2.local_revision > m1.local_revision
                 OR (m2.local_revision = m1.local_revision AND m2.id > m1.id))
        )
    )
  ''');
  await db.customStatement('''
    CREATE UNIQUE INDEX IF NOT EXISTS messages_sync_id_unique
    ON messages (sync_id) WHERE sync_id IS NOT NULL
  ''');

  // === ATTACHMENTS: Dedupe and add unique index ===
  // Attachments don't have local_revision, so just keep highest id
  await db.customStatement('''
    UPDATE sync_queue
    SET entity_id = (
      SELECT winner.id
      FROM attachments loser
      JOIN attachments winner ON winner.sync_id = loser.sync_id
      WHERE loser.id = sync_queue.entity_id
      ORDER BY winner.id DESC
      LIMIT 1
    )
    WHERE entity_type = 'attachment' AND entity_id IN (
      SELECT a1.id FROM attachments a1
      WHERE a1.sync_id IS NOT NULL
        AND EXISTS (
          SELECT 1 FROM attachments a2
          WHERE a2.sync_id = a1.sync_id AND a2.id > a1.id
        )
    )
  ''');
  await db.customStatement('''
    DELETE FROM attachments WHERE id IN (
      SELECT a1.id FROM attachments a1
      WHERE a1.sync_id IS NOT NULL
        AND EXISTS (
          SELECT 1 FROM attachments a2
          WHERE a2.sync_id = a1.sync_id AND a2.id > a1.id
        )
    )
  ''');
  await db.customStatement('''
    CREATE UNIQUE INDEX IF NOT EXISTS attachments_sync_id_unique
    ON attachments (sync_id) WHERE sync_id IS NOT NULL
  ''');
  for (final table in ['folders', 'conversations', 'messages', 'attachments']) {
    await db.customStatement('DROP INDEX v17_${table}_sync_lookup');
  }
  final changesAfter = await _readTotalChanges(db);
  AppLogger.instance.event(
    LogEvents.storageSchemaMigrationProgress,
    fields: migrationProgressFields(
      fromVersion: 16,
      toVersion: 17,
      step: 'sync_id_deduplication',
      rowCount: changesAfter - changesBefore,
      tableCount: 4,
    ),
  );
}

Future<int> _readTotalChanges(AppDatabase db) async {
  final row = await db
      .customSelect('SELECT total_changes() AS row_count')
      .getSingle();
  return row.read<int>('row_count');
}
