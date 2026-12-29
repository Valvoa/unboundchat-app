// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../database.dart';
import '../conversation_preferences_store.dart';

Future<void> migrateToV68(Migrator m, AppDatabase db) async {
  if (!await db.tableExists('conversation_preferences')) {
    await m.createTable(db.conversationPreferences);
  }
  // Sparse legacy schemas get their missing core tables in post-upgrade
  // repair. With no conversations yet, there is no bookmark data to backfill.
  if (!await db.tableExists('conversations')) return;
  // Only historical favorites represent an edit. A false default must not
  // erase a preference another device has already uploaded.
  final favorites =
      await (db.select(db.conversations)..where(
            (t) => t.isBookmarked.equals(true) & t.isDeleted.equals(false),
          ))
          .get();
  for (final conversation in favorites) {
    await ConversationPreferencesStore(db).backfill(conversation);
  }
}
