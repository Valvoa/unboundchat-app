// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';
import '../database.dart';

Future<void> migrateToV19(Migrator m, AppDatabase db) async {
  final messageCount = await db
      .customSelect('SELECT COUNT(*) AS row_count FROM messages')
      .getSingle();
  // Migration from version 18 to 19: Add FTS5 full-text search
  // Creates virtual table and triggers to keep it in sync with messages
  // Create FTS5 virtual table for message content search
  await db.customStatement('''
    CREATE VIRTUAL TABLE IF NOT EXISTS messages_fts USING fts5(
      content,
      content=messages,
      content_rowid=id
    )
  ''');

  // Populate FTS index with existing messages
  await db.customStatement(
    "INSERT INTO messages_fts(messages_fts) VALUES('rebuild')",
  );

  // Trigger: Insert into FTS when message is created
  await db.customStatement('''
    CREATE TRIGGER IF NOT EXISTS messages_ai AFTER INSERT ON messages BEGIN
      INSERT INTO messages_fts(rowid, content) VALUES (new.id, new.content);
    END
  ''');

  // Trigger: Delete from FTS when message is deleted
  await db.customStatement('''
    CREATE TRIGGER IF NOT EXISTS messages_ad AFTER DELETE ON messages BEGIN
      INSERT INTO messages_fts(messages_fts, rowid, content)
        VALUES('delete', old.id, old.content);
    END
  ''');

  // Trigger: Update FTS when message content changes
  await db.customStatement('''
    CREATE TRIGGER IF NOT EXISTS messages_au AFTER UPDATE OF content ON messages BEGIN
      INSERT INTO messages_fts(messages_fts, rowid, content)
        VALUES('delete', old.id, old.content);
      INSERT INTO messages_fts(rowid, content) VALUES (new.id, new.content);
    END
  ''');
  AppLogger.instance.event(
    LogEvents.storageSchemaMigrationProgress,
    fields: migrationProgressFields(
      fromVersion: 18,
      toVersion: 19,
      step: 'message_search_rebuild',
      rowCount: messageCount.read<int>('row_count'),
      tableCount: 1,
    ),
  );
}
