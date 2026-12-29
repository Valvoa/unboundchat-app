// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../../../features/chat/domain/conversation_unread.dart';
import '../database.dart';
import 'migration_guards.dart';

Future<void> migrateToV71(Migrator m, AppDatabase db) async {
  await createTableIfMissing(m, db, db.conversationReadCursors);
  if (await db.tableExists('conversation_preferences')) {
    await addColumnIfMissing(
      m,
      db,
      db.conversationPreferences,
      db.conversationPreferences.readCursorJson,
    );
  }
  if (await db.tableExists('messages')) {
    await addColumnIfMissing(m, db, db.messages, db.messages.hermesTextVisible);
    await addColumnIfMissing(
      m,
      db,
      db.messages,
      db.messages.hermesUnreadEligible,
    );
    // Classify every historical body once, including imported, already-read
    // rows. Future unread projections seek metadata and never hydrate bodies.
    var after = 0;
    while (true) {
      final rows = await db
          .customSelect(
            'SELECT id,content FROM messages WHERE id > ? ORDER BY id LIMIT 256',
            variables: [Variable(after)],
          )
          .get();
      if (rows.isEmpty) break;
      for (final row in rows) {
        after = row.read<int>('id');
        await db.customStatement(
          'UPDATE messages SET hermes_text_visible=? WHERE id=?',
          [
            ConversationUnread.hermesHasVisibleContent(
                  row.read<String>('content'),
                )
                ? 1
                : 0,
            after,
          ],
        );
      }
    }
  }
  // The atomic migration dispatcher installs unread triggers after schema
  // verification repairs any missing dependency tables in sparse old files.
  // Rebuild CHECK constraints as well as adding columns. No parent references
  // point at these device journals; all existing debt retains its exact key.
  if (await db.tableExists('local_file_cleanup_intents')) {
    await m.alterTable(TableMigration(db.localFileCleanupIntents));
  }
  if (await db.tableExists('workspace_publication_stages')) {
    final table = db.workspacePublicationStages;
    final added = <GeneratedColumn>[
      table.sourceLocator,
      table.expectedRevision,
      table.expectedHash,
      table.runId,
      table.workspaceFileId,
    ];
    await m.alterTable(
      TableMigration(
        table,
        newColumns: [
          for (final column in added)
            if (!await db.columnExists(table.actualTableName, column.name))
              column,
        ],
      ),
    );
  }
}
