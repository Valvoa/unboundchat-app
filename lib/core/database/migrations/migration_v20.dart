// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../database.dart';

Future<void> migrateToV20(Migrator m, AppDatabase db) async {
  // Migration from version 19 to 20: Add tool calling support
  // - New ToolData table for persistent memory records
  // - New columns on Messages for tool call metadata
  // - New toolsEnabled flag on SystemPrompts
  // NOTE: Uses idempotent checks — if a partial migration left
  // columns/tables but didn't update schema version, this
  // won't crash on "duplicate column" errors.
  // Create tool_data table
  if (!await db.tableExists('tool_data')) {
    await m.createTable(db.toolData);
  }

  // Add tool calling columns to messages
  if (!await db.columnExists('messages', 'tool_calls')) {
    await m.addColumn(db.messages, db.messages.toolCalls);
  }
  if (!await db.columnExists('messages', 'tool_call_id')) {
    await m.addColumn(db.messages, db.messages.toolCallId);
  }

  // Add toolsEnabled to system_prompts. Raw SQL because the column was
  // dropped from the Dart schema in v35 — the generated column object no
  // longer exists. The v35 step later removes it again for this upgrade
  // path; the intermediate column only feeds the v35 stash.
  if (!await db.columnExists('system_prompts', 'tools_enabled')) {
    await db.customStatement(
      'ALTER TABLE system_prompts ADD COLUMN tools_enabled INTEGER '
      'NOT NULL DEFAULT 0',
    );
  }

  // Add index on tool_data for efficient lookups by conversation
  await db.customStatement('''
    CREATE INDEX IF NOT EXISTS tool_data_conversation_idx
    ON tool_data (conversation_id, category)
    WHERE is_deleted = 0
  ''');
}
