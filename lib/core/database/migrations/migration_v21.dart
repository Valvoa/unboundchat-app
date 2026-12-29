// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../database.dart';

Future<void> migrateToV21(Migrator m, AppDatabase db) async {
  // Migration from version 20 to 21: Add performance indexes
  // Indexes on frequently-queried foreign keys and sync columns
  // Messages by conversation (THE most common query)
  await db.customStatement('''
    CREATE INDEX IF NOT EXISTS idx_messages_conversation
    ON messages (conversation_id, created_at)
    WHERE is_deleted = 0
  ''');

  // Attachments by message
  await db.customStatement('''
    CREATE INDEX IF NOT EXISTS idx_attachments_message
    ON attachments (message_id)
  ''');

  // Citations by message
  await db.customStatement('''
    CREATE INDEX IF NOT EXISTS idx_citations_message
    ON citations (message_id)
  ''');

  // Search images by message
  await db.customStatement('''
    CREATE INDEX IF NOT EXISTS idx_search_images_message
    ON search_images (message_id)
  ''');

  // Conversations by folder
  await db.customStatement('''
    CREATE INDEX IF NOT EXISTS idx_conversations_folder
    ON conversations (folder_id)
    WHERE folder_id IS NOT NULL AND is_deleted = 0
  ''');

  // Pending sync: messages
  await db.customStatement('''
    CREATE INDEX IF NOT EXISTS idx_messages_pending_sync
    ON messages (pending_sync)
    WHERE pending_sync = 1 AND is_deleted = 0
  ''');

  // Pending sync: conversations
  await db.customStatement('''
    CREATE INDEX IF NOT EXISTS idx_conversations_pending_sync
    ON conversations (pending_sync)
    WHERE pending_sync = 1 AND is_deleted = 0
  ''');

  // Sync queue processing order
  await db.customStatement('''
    CREATE INDEX IF NOT EXISTS idx_sync_queue_processing
    ON sync_queue (entity_type, created_at)
  ''');
}
